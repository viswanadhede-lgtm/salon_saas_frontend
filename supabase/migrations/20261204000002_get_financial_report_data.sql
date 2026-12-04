-- Migration: 20261204000002_get_financial_report_data
-- Purpose:   Create hardened, single-pass Master Financial Report RPC
--            (`app.get_financial_report_data` + `public.get_financial_report_data`).
-- Sources:   Reads ONLY the 4 authoritative domain tables + discount_usages:
--              1. app.bookings_for_business_transaction (with native payment_method & refund_method)
--              2. app.sales_for_business_transactions + app.discount_usages
--              3. app.membership_purchases
--              4. app.expenses
--            Completely bypasses `app.business_transactions` (eliminates orphan/sign drift).
-- Security:  Enforces full 7-check fail-fast Section 1 gates + locks legacy
--            `public.get_financial_report` against anonymous execution.

DROP FUNCTION IF EXISTS public.get_financial_report_data(uuid, uuid, date, date);
DROP FUNCTION IF EXISTS app.get_financial_report_data(uuid, uuid, date, date);

CREATE OR REPLACE FUNCTION app.get_financial_report_data(
    p_company_id uuid,
    p_branch_id  uuid DEFAULT NULL::uuid,
    p_start_date date DEFAULT NULL::date,
    p_end_date   date DEFAULT NULL::date
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
/*
================================================================================
CALCULATION LOGIC & AUDIT NOTES (FINANCIAL REPORT)
================================================================================
Date Window & Timezone Policy:
  - NULL p_start_date / p_end_date default to today in IST ('Asia/Kolkata').
  - Inverted bounds (p_start_date > p_end_date) are silently swapped.
  - Stream date attribution matches each dedicated module report identically:
      * Bookings    : app.bookings_for_business_transaction.booking_date
      * Products    : (app.sales_for_business_transactions.created_at AT TIME ZONE 'Asia/Kolkata')::date
      * Memberships : app.membership_purchases.purchase_date
      * Expenses    : app.expenses.date (excluding status = 'deleted')

Stream Revenue Rules:
  1. Bookings (app.bookings_for_business_transaction, deduplicated per booking_id):
       - Paid row      : Gross = total_price, Discount = discount_amount, Refund = 0, Net = Gross - Discount
       - Refunded row  : In-place refund -> Gross = total_price, Discount = discount_amount,
                         Refund = COALESCE(final_amount, total_price), Net = Gross - Discount - Refund
       - Unpaid row    : Gross/Discount/Refund/Net = 0; Due = GREATEST(0, COALESCE(final_amount, total_price))
       - Performance   : Total Bookings = completed + cancelled + no-shows;
                         Avg Booking Value = Bookings Net Revenue / completed_count.
       - Group A sub   : Paid Bookings Count (`paid_count`).

  2. Product Sales (app.sales_for_business_transactions + app.discount_usages):
       - Scoped to payment_status IN ('paid', 'refunded') within IST created_at range.
       - Paid row      : Gross = total_price, Discount = original du.discount_amount when sfbt.discount_amount <> 0,
                         Refund = 0, Net = Gross - Discount, SignedQty = +total_quantity
       - Refunded row  : Gross = 0, Discount = 0, Refund = final_amount (positive),
                         Net = -final_amount, SignedQty = -total_quantity
       - Total Units   : Net Units Sold = SUM(SignedQty); Products count = DISTINCT product_id from paid UNNEST(product_ids)
       - Avg Sale Val  : Products Net Revenue / Total POS Transactions (paid + refunded).

  3. Memberships (app.membership_purchases):
       - Gross         : SUM(price) across all purchases in period
       - Discounts     : SUM(discount_amount) WHERE payment_status IN ('paid', 'refunded')
       - Refunds       : SUM(COALESCE(NULLIF(refund_amount, 0), final_amount, 0)) WHERE payment_status = 'refunded'
       - Net           : Gross - Discounts - Refunds (negative net preserved)
       - Group A sub   : Memberships Sold = active + expired
       - Group B3      : Memberships Sold = active + expired + cancelled;
                         Average Membership Value = Membership Net Revenue / (active + expired + cancelled).

  4. Operating Expenses (app.expenses WHERE LOWER(COALESCE(status, '')) <> 'deleted'):
       - Total Expenses, % of All-Streams Net Revenue, Top Expense Category,
         Average Expense Entry, Highest Single Expense, Total Expense Entries across N Categories.

Negative Preservation:
  - Negative stream nets, negative total net revenue, and negative net profit are preserved as-is.
  - Share % and Margin % return 0 when denominator <= 0.
================================================================================
*/
DECLARE
    v_ist_today    date := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
    v_start_date   date := COALESCE(p_start_date, v_ist_today);
    v_end_date     date := COALESCE(p_end_date,   v_ist_today);
    v_temp_date    date;

    v_caller_role  text := COALESCE(
                               NULLIF(current_setting('request.jwt.claim.role', true), ''),
                               NULLIF(auth.role(), ''),
                               ''
                           );

    v_payload      jsonb;
BEGIN
    -- =========================================================================
    -- SECTION 1: SECURITY & TENANT ISOLATION GATES (FAIL-FAST)
    -- =========================================================================

    -- Gate 1.1: Block anonymous callers explicitly
    IF v_caller_role = 'anon' THEN
        RAISE EXCEPTION 'UNAUTHENTICATED: Authentication is required to access financial reports'
            USING ERRCODE = '42501';
    END IF;

    -- Gate 1.2: Mandatory company identifier
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory'
            USING ERRCODE = 'P0001';
    END IF;

    -- Gate 1.3: Tenant & branch access authorization
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Caller does not have permission to access company % or branch %',
            p_company_id, p_branch_id
            USING ERRCODE = '42501';
    END IF;

    -- Gate 1.4: Branch ownership verification when branch filter is supplied
    IF p_branch_id IS NOT NULL AND NOT EXISTS (
        SELECT 1
        FROM shared.branches
        WHERE branch_id  = p_branch_id
          AND company_id = p_company_id
    ) THEN
        RAISE EXCEPTION 'Unauthorized: branch % does not belong to company %',
            p_branch_id, p_company_id
            USING ERRCODE = '42501';
    END IF;

    -- Gate 1.5: Active SaaS subscription verification
    PERFORM shared.check_subscription(p_company_id);

    -- Gate 1.6: Plan Feature verification (`report_financial`)
    PERFORM shared.check_plan_feature(p_company_id, 'report_financial');

    -- Gate 1.7: RBAC Permission verification (`report_financial_view`)
    PERFORM shared.check_permission(p_company_id, 'report_financial_view');


    -- =========================================================================
    -- SECTION 2: SINGLE-PASS FINANCIAL AGGREGATION & ROW EXTRACTION
    -- =========================================================================
    IF v_start_date > v_end_date THEN
        v_temp_date  := v_start_date;
        v_start_date := v_end_date;
        v_end_date   := v_temp_date;
    END IF;

    WITH
    -- ── 1. BOOKINGS (app.bookings_for_business_transaction) ──────────────────
    scoped_bk_dedup AS (
        SELECT DISTINCT ON (b.booking_id)
            b.booking_id,
            b.booking_date,
            b.start_time,
            b.created_at,
            b.customer_id,
            COALESCE(NULLIF(TRIM(b.customer_name), ''), 'Walk-in') AS customer_name,
            COALESCE(NULLIF(TRIM(b.service_name), ''), '-')        AS service_name,
            COALESCE(NULLIF(TRIM(b.staff_name), ''), '-')          AS staff_name,
            COALESCE(b.total_price, 0)::numeric                    AS total_price,
            COALESCE(b.discount_amount, 0)::numeric                AS discount_amount,
            COALESCE(b.final_amount, b.total_price, 0)::numeric    AS final_amount,
            LOWER(TRIM(COALESCE(b.payment_method, '')))            AS payment_method,
            LOWER(TRIM(COALESCE(b.refund_method, '')))             AS refund_method,
            LOWER(TRIM(COALESCE(b.payment_status, '')))            AS payment_status,
            LOWER(TRIM(COALESCE(b.booking_status, '')))            AS booking_status
        FROM app.bookings_for_business_transaction b
        WHERE b.company_id = p_company_id
          AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
          AND b.booking_date BETWEEN v_start_date AND v_end_date
        ORDER BY b.booking_id, b.booking_date DESC, b.start_time DESC, b.updated_at DESC
    ),
    scoped_bk AS (
        SELECT
            *,
            CASE
                WHEN payment_status IN ('paid', 'refunded') THEN total_price
                ELSE 0::numeric
            END AS calc_gross,
            CASE
                WHEN payment_status IN ('paid', 'refunded') THEN discount_amount
                ELSE 0::numeric
            END AS calc_discount,
            CASE
                WHEN payment_status = 'refunded' THEN final_amount
                ELSE 0::numeric
            END AS calc_refund,
            CASE
                WHEN payment_status = 'paid'     THEN total_price - discount_amount
                WHEN payment_status = 'refunded' THEN total_price - discount_amount - final_amount
                ELSE 0::numeric
            END AS calc_net,
            CASE
                WHEN payment_status NOT IN ('paid', 'refunded') THEN GREATEST(0::numeric, final_amount)
                ELSE 0::numeric
            END AS calc_due
        FROM scoped_bk_dedup
    ),
    bk_agg AS (
        SELECT
            ROUND(COALESCE(SUM(calc_gross), 0), 2)                             AS gross_revenue,
            ROUND(COALESCE(SUM(calc_discount), 0), 2)                          AS discounts_given,
            ROUND(COALESCE(SUM(calc_refund), 0), 2)                            AS refunds_given,
            ROUND(COALESCE(SUM(calc_net), 0), 2)                               AS net_revenue,
            ROUND(COALESCE(SUM(calc_due), 0), 2)                               AS pending_dues,
            COUNT(*) FILTER (WHERE payment_status = 'paid')                    AS paid_count,
            COUNT(*) FILTER (WHERE booking_status = 'completed')               AS completed_count,
            COUNT(*) FILTER (WHERE booking_status = 'cancelled')               AS cancelled_count,
            COUNT(*) FILTER (WHERE booking_status IN ('no-show','noshow','no_show')) AS noshow_count
        FROM scoped_bk
    ),

    -- ── 2. PRODUCT SALES (app.sales_for_business_transactions + discount_usages)
    du_per_sale AS (
        SELECT
            du.reference_id AS sale_id,
            COALESCE(SUM(COALESCE(du.discount_amount, 0)), 0) AS du_discount_amount
        FROM app.discount_usages du
        WHERE du.company_id     = p_company_id
          AND du.reference_type = 'pos_sale'
        GROUP BY du.reference_id
    ),
    scoped_ps AS (
        SELECT
            sfbt.sale_id,
            sfbt.refund_reference_id,
            sfbt.created_at,
            (sfbt.created_at AT TIME ZONE 'Asia/Kolkata')::date       AS raw_date,
            COALESCE(sfbt.product_ids,    ARRAY[]::uuid[])             AS product_ids,
            COALESCE(sfbt.product_names,  ARRAY[]::text[])             AS product_names,
            COALESCE(sfbt.category_names, ARRAY[]::text[])             AS category_names,
            sfbt.customer_id,
            COALESCE(NULLIF(TRIM(sfbt.customer_name), ''), 'Walk-in')  AS customer_name,
            COALESCE(NULLIF(TRIM(sfbt.staff_name), ''), '—')           AS staff_name,
            COALESCE(sfbt.total_quantity, 0)::bigint                   AS total_quantity,
            COALESCE(sfbt.total_price, 0)::numeric                     AS total_price,
            COALESCE(sfbt.discount_amount, 0)::numeric                 AS sfbt_discount_amount,
            COALESCE(sfbt.final_amount, 0)::numeric                    AS final_amount,
            LOWER(TRIM(COALESCE(sfbt.payment_method, '')))             AS payment_method,
            LOWER(TRIM(COALESCE(sfbt.payment_status, '')))             AS payment_status,
            CASE
                WHEN LOWER(TRIM(COALESCE(sfbt.payment_status, ''))) = 'paid'
                 AND COALESCE(sfbt.discount_amount, 0) <> 0
                THEN COALESCE(du.du_discount_amount, 0)::numeric
                ELSE 0::numeric
            END AS calc_discount_paid
        FROM app.sales_for_business_transactions sfbt
        LEFT JOIN du_per_sale du
               ON du.sale_id = sfbt.sale_id
              AND LOWER(TRIM(COALESCE(sfbt.payment_status, ''))) = 'paid'
        WHERE sfbt.company_id = p_company_id
          AND (p_branch_id IS NULL OR sfbt.branch_id = p_branch_id)
          AND (sfbt.created_at AT TIME ZONE 'Asia/Kolkata')::date BETWEEN v_start_date AND v_end_date
          AND LOWER(TRIM(COALESCE(sfbt.payment_status, ''))) IN ('paid', 'refunded')
    ),
    scoped_ps_metrics AS (
        SELECT
            *,
            CASE WHEN payment_status = 'paid' THEN total_price       ELSE 0::numeric END AS calc_gross,
            CASE WHEN payment_status = 'paid' THEN calc_discount_paid ELSE 0::numeric END AS calc_discount,
            CASE WHEN payment_status = 'refunded' THEN final_amount  ELSE 0::numeric END AS calc_refund,
            CASE
                WHEN payment_status = 'paid'     THEN total_price - calc_discount_paid
                WHEN payment_status = 'refunded' THEN -final_amount
                ELSE 0::numeric
            END AS calc_net,
            CASE
                WHEN payment_status = 'paid'     THEN total_quantity
                WHEN payment_status = 'refunded' THEN -total_quantity
                ELSE 0::bigint
            END AS signed_qty
        FROM scoped_ps
    ),
    ps_unique_prods AS (
        SELECT COUNT(DISTINCT prod_uid)::bigint AS unique_products
        FROM scoped_ps_metrics p
        CROSS JOIN LATERAL UNNEST(p.product_ids) AS prod_uid
        WHERE p.payment_status = 'paid'
    ),
    ps_agg AS (
        SELECT
            ROUND(COALESCE(SUM(calc_gross), 0), 2)         AS gross_revenue,
            ROUND(COALESCE(SUM(calc_discount), 0), 2)      AS discounts_given,
            ROUND(COALESCE(SUM(calc_refund), 0), 2)        AS refunds_given,
            ROUND(COALESCE(SUM(calc_net), 0), 2)           AS net_revenue,
            COALESCE(SUM(signed_qty), 0)::bigint           AS units_sold,
            COUNT(*)::bigint                               AS txn_count,
            COALESCE((SELECT unique_products FROM ps_unique_prods), 0)::bigint AS unique_products
        FROM scoped_ps_metrics
    ),

    -- ── 3. MEMBERSHIPS (app.membership_purchases) ────────────────────────────
    scoped_mem AS (
        SELECT
            mp.purchase_id,
            mp.purchase_date,
            mp.created_at,
            mp.customer_id,
            COALESCE(NULLIF(TRIM(mp.customer_name), ''), 'Walk-in')           AS customer_name,
            COALESCE(NULLIF(TRIM(mp.plan_name), ''), '—')                     AS plan_name,
            COALESCE(mp.duration, 0)::bigint                                  AS duration,
            COALESCE(mp.price, 0)::numeric                                    AS price,
            COALESCE(mp.discount_amount, 0)::numeric                          AS discount_amount,
            COALESCE(mp.final_amount, 0)::numeric                             AS final_amount,
            COALESCE(mp.refund_amount, 0)::numeric                            AS refund_amount,
            COALESCE(NULLIF(TRIM(mp.assigned_by_user_name), ''), '—')         AS staff_name,
            LOWER(TRIM(COALESCE(mp.payment_method, '')))                      AS payment_method,
            LOWER(TRIM(COALESCE(mp.payment_status, '')))                      AS payment_status,
            LOWER(TRIM(COALESCE(mp.status, '')))                              AS status
        FROM app.membership_purchases mp
        WHERE mp.company_id = p_company_id
          AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
          AND mp.purchase_date BETWEEN v_start_date AND v_end_date
    ),
    scoped_mem_metrics AS (
        SELECT
            *,
            price AS calc_gross,
            CASE
                WHEN payment_status IN ('paid', 'refunded') THEN discount_amount
                ELSE 0::numeric
            END AS calc_discount,
            CASE
                WHEN payment_status = 'refunded' THEN COALESCE(NULLIF(refund_amount, 0), final_amount, 0)
                ELSE 0::numeric
            END AS calc_refund,
            price
              - (CASE WHEN payment_status IN ('paid', 'refunded') THEN discount_amount ELSE 0::numeric END)
              - (CASE WHEN payment_status = 'refunded' THEN COALESCE(NULLIF(refund_amount, 0), final_amount, 0) ELSE 0::numeric END) AS calc_net
        FROM scoped_mem
    ),
    mem_agg AS (
        SELECT
            ROUND(COALESCE(SUM(calc_gross), 0), 2)                                AS gross_revenue,
            ROUND(COALESCE(SUM(calc_discount), 0), 2)                             AS discounts_given,
            ROUND(COALESCE(SUM(calc_refund), 0), 2)                               AS refunds_given,
            ROUND(COALESCE(SUM(calc_net), 0), 2)                                  AS net_revenue,
            COUNT(*) FILTER (WHERE status = 'active')::bigint                     AS active_members,
            COUNT(*) FILTER (WHERE status = 'expired')::bigint                    AS expired_members,
            COUNT(*) FILTER (WHERE status = 'cancelled')::bigint                  AS cancelled_members,
            COUNT(*) FILTER (WHERE status IN ('active', 'expired'))::bigint       AS valid_sold_count,
            COUNT(*) FILTER (WHERE status IN ('active', 'expired', 'cancelled'))::bigint AS total_sold_count
        FROM scoped_mem_metrics
    ),

    -- ── 4. OPERATING EXPENSES (app.expenses) ─────────────────────────────────
    scoped_exp AS (
        SELECT
            e.expense_id,
            e.date,
            e.created_at,
            COALESCE(NULLIF(TRIM(e.category), ''), 'Other')    AS category,
            ROUND(COALESCE(e.amount, 0), 2)                    AS amount,
            COALESCE(NULLIF(TRIM(e.staff_name), ''), 'Admin')  AS staff_name,
            COALESCE(TRIM(e.notes), '')                        AS notes
        FROM app.expenses e
        WHERE e.company_id = p_company_id
          AND (p_branch_id IS NULL OR e.branch_id = p_branch_id)
          AND e.date BETWEEN v_start_date AND v_end_date
          AND LOWER(COALESCE(e.status, '')) <> 'deleted'
    ),
    exp_by_cat AS (
        SELECT
            category,
            ROUND(COALESCE(SUM(amount), 0), 2) AS cat_total,
            COUNT(*)::bigint                   AS cat_count
        FROM scoped_exp
        GROUP BY category
        ORDER BY cat_total DESC, cat_count DESC, category ASC
        LIMIT 1
    ),
    exp_highest AS (
        SELECT
            amount   AS max_amount,
            category AS max_category
        FROM scoped_exp
        ORDER BY amount DESC, date DESC, created_at DESC
        LIMIT 1
    ),
    exp_agg AS (
        SELECT
            ROUND(COALESCE(SUM(amount), 0), 2)   AS total_expenses,
            COUNT(*)::bigint                     AS expense_entries,
            COUNT(DISTINCT category)::bigint     AS category_count
        FROM scoped_exp
    ),

    -- ── 5. ALL-STREAMS SUMMARY TOTALS ────────────────────────────────────────
    all_totals AS (
        SELECT
            ROUND(b.gross_revenue + p.gross_revenue + m.gross_revenue, 2)               AS total_gross_revenue,
            ROUND(b.discounts_given + p.discounts_given + m.discounts_given, 2)         AS total_discounts,
            ROUND(b.refunds_given + p.refunds_given + m.refunds_given, 2)               AS total_refunds,
            ROUND(
                b.discounts_given + p.discounts_given + m.discounts_given
                + b.refunds_given + p.refunds_given + m.refunds_given,
                2
            )                                                                            AS total_deductions,
            ROUND(b.net_revenue + p.net_revenue + m.net_revenue, 2)                     AS total_net_revenue,
            b.pending_dues                                                               AS pending_dues
        FROM bk_agg b
        CROSS JOIN ps_agg p
        CROSS JOIN mem_agg m
    ),

    -- ── 6. DAILY P&L BREAKDOWN (All Streams Table) ───────────────────────────
    daily_union AS (
        SELECT booking_date AS raw_date, calc_net AS bk_net, 0::numeric AS ps_net, 0::numeric AS mem_net, 0::numeric AS exp_amt
        FROM scoped_bk
        WHERE payment_status IN ('paid', 'refunded')
        UNION ALL
        SELECT raw_date, 0::numeric, calc_net, 0::numeric, 0::numeric
        FROM scoped_ps_metrics
        UNION ALL
        SELECT purchase_date, 0::numeric, 0::numeric, calc_net, 0::numeric
        FROM scoped_mem_metrics
        UNION ALL
        SELECT date, 0::numeric, 0::numeric, 0::numeric, amount
        FROM scoped_exp
    ),
    daily_grouped AS (
        SELECT
            raw_date,
            ROUND(SUM(bk_net), 2)                                                       AS bookings_net,
            ROUND(SUM(ps_net), 2)                                                       AS products_net,
            ROUND(SUM(mem_net), 2)                                                      AS memberships_net,
            ROUND(SUM(bk_net) + SUM(ps_net) + SUM(mem_net), 2)                          AS total_net_revenue,
            ROUND(SUM(exp_amt), 2)                                                      AS expenses,
            ROUND((SUM(bk_net) + SUM(ps_net) + SUM(mem_net)) - SUM(exp_amt), 2)         AS net_profit
        FROM daily_union
        WHERE raw_date IS NOT NULL
        GROUP BY raw_date
    ),
    daily_pl_json AS (
        SELECT COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'raw_date',          d.raw_date::text,
                    'date',              TO_CHAR(d.raw_date, 'DD Mon YYYY'),
                    'bookings_net',      d.bookings_net,
                    'products_net',      d.products_net,
                    'memberships_net',   d.memberships_net,
                    'total_net_revenue', d.total_net_revenue,
                    'expenses',          d.expenses,
                    'net_profit',        d.net_profit,
                    'margin_pct',        CASE
                                             WHEN d.total_net_revenue > 0
                                             THEN ROUND((d.net_profit / d.total_net_revenue) * 100, 1)
                                             ELSE 0::numeric
                                         END
                )
                ORDER BY d.raw_date DESC
            ),
            '[]'::jsonb
        ) AS data
        FROM daily_grouped d
    ),

    -- ── 7. TRANSACTION ARRAYS (For Stream Views + Mode/Status Filtering) ───────
    bk_rows_json AS (
        SELECT COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'booking_id',     b.booking_id::text,
                    'raw_date',       b.booking_date::text,
                    'date',           TO_CHAR(b.booking_date, 'DD Mon YYYY'),
                    'time',           COALESCE(TO_CHAR(b.start_time, 'HH12:MI AM'), '—'),
                    'customer',       b.customer_name,
                    'customer_id',    COALESCE(b.customer_id::text, ''),
                    'service',        b.service_name,
                    'staff',          b.staff_name,
                    'amount',         ROUND(b.total_price, 2),
                    'discount',       ROUND(b.discount_amount, 2),
                    'final_amount',   ROUND(b.final_amount, 2),
                    'payment_method', b.payment_method,
                    'refund_method',  b.refund_method,
                    'payment_status', b.payment_status,
                    'booking_status', b.booking_status
                )
                ORDER BY b.booking_date DESC, b.start_time DESC, b.created_at DESC
            ),
            '[]'::jsonb
        ) AS data
        FROM scoped_bk b
    ),
    ps_rows_json AS (
        SELECT COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'sale_id',             p.sale_id::text,
                    'refund_reference_id', COALESCE(p.refund_reference_id::text, ''),
                    'raw_date',            p.raw_date::text,
                    'date',                TO_CHAR(p.created_at AT TIME ZONE 'Asia/Kolkata', 'DD Mon YYYY'),
                    'time',                TO_CHAR(p.created_at AT TIME ZONE 'Asia/Kolkata', 'HH12:MI AM'),
                    'customer',            p.customer_name,
                    'customer_id',         COALESCE(p.customer_id::text, ''),
                    'product_ids',         to_jsonb(p.product_ids),
                    'products',            to_jsonb(p.product_names),
                    'categories',          to_jsonb(p.category_names),
                    'staff',               p.staff_name,
                    'qty',                 p.total_quantity,
                    'signed_qty',          p.signed_qty,
                    'amount',              ROUND(p.total_price, 2),
                    'discount',            ROUND(CASE WHEN p.payment_status = 'paid' THEN p.calc_discount_paid ELSE p.sfbt_discount_amount END, 2),
                    'final_amount',        ROUND(p.final_amount, 2),
                    'payment_method',      p.payment_method,
                    'payment_status',      p.payment_status
                )
                ORDER BY p.created_at DESC
            ),
            '[]'::jsonb
        ) AS data
        FROM scoped_ps_metrics p
    ),
    mem_rows_json AS (
        SELECT COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'purchase_id',    m.purchase_id::text,
                    'raw_date',       m.purchase_date::text,
                    'date',           TO_CHAR(m.purchase_date, 'DD Mon YYYY'),
                    'customer',       m.customer_name,
                    'customer_id',    COALESCE(m.customer_id::text, ''),
                    'plan_name',      m.plan_name,
                    'duration',       m.duration,
                    'amount',         ROUND(m.price, 2),
                    'discount',       ROUND(m.discount_amount, 2),
                    'final_amount',   ROUND(m.final_amount, 2),
                    'refund_amount',  ROUND(m.refund_amount, 2),
                    'staff',          m.staff_name,
                    'payment_method', m.payment_method,
                    'payment_status', m.payment_status,
                    'status',         m.status
                )
                ORDER BY m.purchase_date DESC, m.created_at DESC
            ),
            '[]'::jsonb
        ) AS data
        FROM scoped_mem_metrics m
    ),
    exp_rows_json AS (
        SELECT COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'expense_id', e.expense_id::text,
                    'raw_date',   e.date::text,
                    'date',       TO_CHAR(e.date, 'DD Mon YYYY'),
                    'category',   e.category,
                    'amount',     e.amount,
                    'staff',      e.staff_name,
                    'notes',      e.notes
                )
                ORDER BY e.date DESC, e.created_at DESC
            ),
            '[]'::jsonb
        ) AS data
        FROM scoped_exp e
    )

    SELECT jsonb_build_object(
        'period', jsonb_build_object(
            'start_date', v_start_date::text,
            'end_date',   v_end_date::text
        ),
        'stat_cards', jsonb_build_object(
            'all', jsonb_build_object(
                'net_revenue',            at.total_net_revenue,
                'gross_revenue',          at.total_gross_revenue,
                'total_discounts',        at.total_discounts,
                'total_refunds',          at.total_refunds,
                'total_deductions',       at.total_deductions,
                'pending_dues',           at.pending_dues,
                'bookings_net',           ba.net_revenue,
                'bookings_share_pct',     CASE WHEN at.total_net_revenue > 0 AND ba.net_revenue > 0
                                               THEN ROUND((ba.net_revenue / at.total_net_revenue) * 100, 1) ELSE 0::numeric END,
                'bookings_paid_count',    ba.paid_count,
                'pos_net',                pa.net_revenue,
                'pos_share_pct',          CASE WHEN at.total_net_revenue > 0 AND pa.net_revenue > 0
                                               THEN ROUND((pa.net_revenue / at.total_net_revenue) * 100, 1) ELSE 0::numeric END,
                'pos_items_sold',         pa.units_sold,
                'membership_net',         ma.net_revenue,
                'membership_share_pct',   CASE WHEN at.total_net_revenue > 0 AND ma.net_revenue > 0
                                               THEN ROUND((ma.net_revenue / at.total_net_revenue) * 100, 1) ELSE 0::numeric END,
                'memberships_sold_valid', ma.valid_sold_count,
                'net_expenses',           ea.total_expenses,
                'expense_entries',        ea.expense_entries,
                'top_expense_category',   COALESCE((SELECT category FROM exp_by_cat), '—')
            ),
            'bookings', jsonb_build_object(
                'net_revenue',         ba.net_revenue,
                'gross_revenue',       ba.gross_revenue,
                'revenue_share_pct',   CASE WHEN at.total_net_revenue > 0 AND ba.net_revenue > 0
                                            THEN ROUND((ba.net_revenue / at.total_net_revenue) * 100, 1) ELSE 0::numeric END,
                'total_net_revenue',   at.total_net_revenue,
                'discounts_and_refunds', ROUND(ba.discounts_given + ba.refunds_given, 2),
                'discounts_given',     ba.discounts_given,
                'refunds_given',       ba.refunds_given,
                'total_bookings',      (ba.completed_count + ba.cancelled_count + ba.noshow_count),
                'completed_count',     ba.completed_count,
                'cancelled_count',     ba.cancelled_count,
                'noshow_count',        ba.noshow_count,
                'paid_count',          ba.paid_count,
                'avg_booking_value',   CASE WHEN ba.completed_count > 0
                                            THEN ROUND(ba.net_revenue / ba.completed_count, 2) ELSE 0::numeric END
            ),
            'products', jsonb_build_object(
                'net_revenue',           pa.net_revenue,
                'gross_revenue',         pa.gross_revenue,
                'revenue_share_pct',     CASE WHEN at.total_net_revenue > 0 AND pa.net_revenue > 0
                                              THEN ROUND((pa.net_revenue / at.total_net_revenue) * 100, 1) ELSE 0::numeric END,
                'total_net_revenue',     at.total_net_revenue,
                'discounts_and_refunds', ROUND(pa.discounts_given + pa.refunds_given, 2),
                'discounts_given',       pa.discounts_given,
                'refunds_given',         pa.refunds_given,
                'total_units_sold',      pa.units_sold,
                'transactions_count',    pa.txn_count,
                'unique_products',       pa.unique_products,
                'avg_sale_value',        CASE WHEN pa.txn_count > 0
                                              THEN ROUND(pa.net_revenue / pa.txn_count, 2) ELSE 0::numeric END
            ),
            'memberships', jsonb_build_object(
                'net_revenue',           ma.net_revenue,
                'gross_revenue',         ma.gross_revenue,
                'revenue_share_pct',     CASE WHEN at.total_net_revenue > 0 AND ma.net_revenue > 0
                                              THEN ROUND((ma.net_revenue / at.total_net_revenue) * 100, 1) ELSE 0::numeric END,
                'total_net_revenue',     at.total_net_revenue,
                'discounts_and_refunds', ROUND(ma.discounts_given + ma.refunds_given, 2),
                'discounts_given',       ma.discounts_given,
                'refunds_given',         ma.refunds_given,
                'memberships_sold',      ma.total_sold_count,
                'active_count',          ma.active_members,
                'expired_count',         ma.expired_members,
                'cancelled_count',       ma.cancelled_members,
                'avg_membership_value',  CASE WHEN ma.total_sold_count > 0
                                              THEN ROUND(ma.net_revenue / ma.total_sold_count, 2) ELSE 0::numeric END
            ),
            'expenses', jsonb_build_object(
                'total_expenses',          ea.total_expenses,
                'pct_of_net_revenue',      CASE WHEN at.total_net_revenue > 0 AND ea.total_expenses > 0
                                                THEN ROUND((ea.total_expenses / at.total_net_revenue) * 100, 1) ELSE 0::numeric END,
                'top_category_name',       COALESCE((SELECT category FROM exp_by_cat), '—'),
                'top_category_amount',     COALESCE((SELECT cat_total FROM exp_by_cat), 0),
                'top_category_pct',        CASE WHEN ea.total_expenses > 0 AND (SELECT cat_total FROM exp_by_cat) IS NOT NULL
                                                THEN ROUND(((SELECT cat_total FROM exp_by_cat) / ea.total_expenses) * 100, 1) ELSE 0::numeric END,
                'avg_expense_entry',       CASE WHEN ea.expense_entries > 0
                                                THEN ROUND(ea.total_expenses / ea.expense_entries, 2) ELSE 0::numeric END,
                'highest_single_amount',   COALESCE((SELECT max_amount FROM exp_highest), 0),
                'highest_single_category', COALESCE((SELECT max_category FROM exp_highest), '—'),
                'total_entries',           ea.expense_entries,
                'category_count',          ea.category_count
            )
        ),
        'daily_pl', COALESCE((SELECT data FROM daily_pl_json), '[]'::jsonb),
        'transactions', jsonb_build_object(
            'bookings',    COALESCE((SELECT data FROM bk_rows_json), '[]'::jsonb),
            'products',    COALESCE((SELECT data FROM ps_rows_json), '[]'::jsonb),
            'memberships', COALESCE((SELECT data FROM mem_rows_json), '[]'::jsonb),
            'expenses',    COALESCE((SELECT data FROM exp_rows_json), '[]'::jsonb)
        )
    )
    INTO v_payload
    FROM all_totals at
    CROSS JOIN bk_agg  ba
    CROSS JOIN ps_agg  pa
    CROSS JOIN mem_agg ma
    CROSS JOIN exp_agg ea;

    RETURN COALESCE(v_payload, '{}'::jsonb);
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_financial_report_data(
    p_company_id uuid,
    p_branch_id  uuid DEFAULT NULL::uuid,
    p_start_date date DEFAULT NULL::date,
    p_end_date   date DEFAULT NULL::date
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'app', 'public', 'pg_temp'
AS $function$
BEGIN
    RETURN app.get_financial_report_data(
        p_company_id := p_company_id,
        p_branch_id  := p_branch_id,
        p_start_date := p_start_date,
        p_end_date   := p_end_date
    );
END;
$function$;

REVOKE ALL ON FUNCTION app.get_financial_report_data(uuid, uuid, date, date) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_financial_report_data(uuid, uuid, date, date) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION app.get_financial_report_data(uuid, uuid, date, date) TO postgres, service_role;
GRANT EXECUTE ON FUNCTION public.get_financial_report_data(uuid, uuid, date, date) TO authenticated, postgres, service_role;

-- Harden legacy public.get_financial_report against anonymous execution
DO $$
BEGIN
    IF to_regprocedure('public.get_financial_report(uuid,uuid,date,date)') IS NOT NULL THEN
        REVOKE ALL ON FUNCTION public.get_financial_report(uuid, uuid, date, date) FROM PUBLIC, anon;
        GRANT EXECUTE ON FUNCTION public.get_financial_report(uuid, uuid, date, date) TO authenticated, postgres, service_role;
    END IF;
END $$;
