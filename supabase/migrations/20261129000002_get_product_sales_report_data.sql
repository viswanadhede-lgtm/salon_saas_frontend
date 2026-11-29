-- Migration: 20261129000002_get_product_sales_report_data
-- Purpose:   Create hardened Product Sales Report RPC (app.get_product_sales_report_data
--            + public.get_product_sales_report_data wrapper), matching the architecture of
--            get_bookings_report_data.
-- Scope:     Non-destructive addition only. Existing tables (sales,
--            sales_for_business_transactions, discount_usages) and existing checkout/refund
--            RPCs remain completely untouched.

DROP FUNCTION IF EXISTS public.get_product_sales_report_data(uuid, uuid, date, date);
DROP FUNCTION IF EXISTS app.get_product_sales_report_data(uuid, uuid, date, date);

CREATE OR REPLACE FUNCTION app.get_product_sales_report_data(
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
CALCULATION LOGIC & AUDIT NOTES (PRODUCT SALES REPORT)
================================================================================
Source Tables:
  1. app.sales_for_business_transactions (sfbt) — Bill-level paid & refund summary rows
  2. app.discount_usages (du)                    — Original checkout discount records
  3. app.sales (s)                               — Line-item product & category rows
                                                   (INNER JOINed strictly to scoped sfbt)

Date & Timezone Policy (IST Event-Date Attribution):
  - All timestamps are evaluated in 'Asia/Kolkata' IST date:
      (created_at AT TIME ZONE 'Asia/Kolkata')::date BETWEEN v_start_date AND v_end_date
  - Each transaction row ('paid' sale or 'refunded' return) counts on the date that
    event occurred. If a customer returns an older bill today, that refund appears
    on today's report, and negative Net Sales / Units Sold are preserved as-is
    (NOT clamped to 0).

Core 4 Bill-Level Financial Calculations (All Categories):
  For a given sale_id in app.sales_for_business_transactions (1 'paid' row and
  0, 1, or multiple 'refunded' rows):

  1. Gross Sale:
     - Source: app.sales_for_business_transactions where payment_status = 'paid'
     - Column: SUM(COALESCE(sfbt.total_price, 0))

  2. Total Discount Amount Given:
     - Check paid row in app.sales_for_business_transactions (payment_status = 'paid'):
       * If COALESCE(sfbt.discount_amount, 0) = 0 -> Discount = 0 for that sale.
       * If COALESCE(sfbt.discount_amount, 0) <> 0 -> Look up the matching row in
         app.discount_usages where:
           du.reference_id   = sfbt.sale_id
           du.reference_type = 'pos_sale'
           du.company_id     = p_company_id
         and take COALESCE(du.discount_amount, 0).
     - NOTE: Use original du.discount_amount (do NOT subtract du.reversal_amount),
       because refund rows use sfbt.final_amount which already reflects proportional
       discount reversal. Subtracting reversal_amount here would double-count it.

  3. Total Refunds Amount Given:
     - Source: app.sales_for_business_transactions where payment_status = 'refunded'
       (across all refund rows matching the filter; refund values are stored positive)
     - Column: SUM(COALESCE(sfbt.final_amount, 0))

  4. Net Sale:
     - Formula: Gross Sale - Total Discount Amount Given - Total Refunds Amount Given
     - Negative net amounts are preserved and NOT clamped to 0.

Product & Category Breakdown Logic (via app.sales INNER JOIN scoped sfbt):
  - Because app.sales_for_business_transactions stores rolled-up arrays without per-item
    quantities or line prices, app.sales is INNER JOINed strictly to scoped sfbt rows:
      * Paid lines:     s.sale_id = sfbt.sale_id AND s.status = 'paid'
                        AND s.refund_reference_id IS NULL
      * Refunded lines: s.sale_id = sfbt.sale_id AND s.status = 'refunded'
                        AND s.refund_reference_id = sfbt.refund_reference_id
  - Line Units      = SUM(s.quantity WHERE paid) - SUM(s.quantity WHERE refunded)
  - Line Gross      = COALESCE(s.total_amount, 0) (when paid)
  - Line Discount   = bill_du_discount * (s.total_amount / sfbt_paid.total_price)
  - Line Refund     = sfbt_ref.final_amount * (s.total_amount / sfbt_ref.total_price)
  - Category / Product Net Revenue = Line Gross - Line Discount - Line Refund
  - Sum of all Category Net Sales reconciles identically to Total POS Net Sales.
================================================================================
*/
DECLARE
    v_ist_today         date := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
    v_start_date        date := COALESCE(p_start_date, v_ist_today);
    v_end_date          date := COALESCE(p_end_date,   v_ist_today);
    v_temp_date         date;

    v_caller_role       text := COALESCE(
                                    NULLIF(current_setting('request.jwt.claim.role', true), ''),
                                    NULLIF(auth.role(), ''),
                                    ''
                                );

    -- All-Categories Core KPI Totals
    v_gross_sales       numeric := 0;
    v_total_discounts   numeric := 0;
    v_total_refunds     numeric := 0;
    v_net_sales         numeric := 0;
    v_deductions        numeric := 0;

    v_gross_units       bigint  := 0;
    v_returned_units    bigint  := 0;
    v_net_units         bigint  := 0;
    v_unique_products   bigint  := 0;

    v_paid_bills        bigint  := 0;
    v_refund_bills      bigint  := 0;

    -- All-Categories Top Category & Top Product
    v_top_cat_name      text    := '—';
    v_top_cat_units     bigint  := 0;
    v_top_cat_rev       numeric := 0;

    v_top_prod_name     text    := '—';
    v_top_prod_units    bigint  := 0;
    v_top_prod_rev      numeric := 0;

    -- Category Breakdown & Table Rows
    v_by_category       jsonb   := '[]'::jsonb;
    v_rows              jsonb   := '[]'::jsonb;
BEGIN
    -- =========================================================================
    -- SECTION 1: SECURITY & TENANT ISOLATION GATES (FAIL-FAST)
    -- =========================================================================

    -- Gate 1.1: Explicitly block anonymous callers
    IF v_caller_role = 'anon' THEN
        RAISE EXCEPTION 'UNAUTHENTICATED: Authentication is required to access product sales reports'
            USING ERRCODE = '42501';
    END IF;

    -- Gate 1.2: Mandatory company identifier
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory'
            USING ERRCODE = 'P0001';
    END IF;

    -- Gate 1.3: Tenant & branch authorization
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Caller does not have permission to access company % or branch %',
            p_company_id, p_branch_id
            USING ERRCODE = '42501';
    END IF;

    -- Gate 1.4: Branch ownership verification when a specific branch is requested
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

    -- =========================================================================
    -- SECTION 2: DATE NORMALIZATION
    -- =========================================================================
    IF v_start_date > v_end_date THEN
        v_temp_date  := v_start_date;
        v_start_date := v_end_date;
        v_end_date   := v_temp_date;
    END IF;

    -- =========================================================================
    -- SECTION 3: CORE BILL-LEVEL METRICS & ITEM BREAKDOWN (SINGLE SCOPED PASS)
    -- =========================================================================
    WITH du_per_sale AS (
        SELECT
            du.reference_id AS sale_id,
            COALESCE(SUM(COALESCE(du.discount_amount, 0)), 0) AS du_discount_amount
        FROM app.discount_usages du
        WHERE du.company_id     = p_company_id
          AND du.reference_type = 'pos_sale'
        GROUP BY du.reference_id
    ),
    scoped_sfbt AS (
        SELECT
            sfbt.id,
            sfbt.company_id,
            sfbt.branch_id,
            sfbt.sale_id,
            sfbt.refund_reference_id,
            COALESCE(sfbt.product_names,  ARRAY[]::text[]) AS product_names,
            COALESCE(sfbt.category_names, ARRAY[]::text[]) AS category_names,
            COALESCE(sfbt.category_ids,   ARRAY[]::uuid[]) AS category_ids,
            sfbt.customer_id,
            COALESCE(NULLIF(TRIM(sfbt.customer_name), ''), 'Walk-in') AS customer_name,
            COALESCE(sfbt.total_quantity, 0) AS total_quantity,
            COALESCE(sfbt.total_price, 0)    AS total_price,
            LOWER(TRIM(COALESCE(sfbt.payment_method, ''))) AS payment_method,
            LOWER(TRIM(COALESCE(sfbt.payment_status, ''))) AS payment_status,
            sfbt.staff_id,
            COALESCE(NULLIF(TRIM(sfbt.staff_name), ''), '—') AS staff_name,
            COALESCE(sfbt.discount_name, '') AS discount_name,
            COALESCE(sfbt.discount_amount, 0) AS sfbt_discount_amount,
            -- Discount Calculation Note:
            -- Paid row only: if sfbt.discount_amount = 0 or NULL -> 0;
            -- otherwise pull original du.discount_amount for sale_id.
            CASE
                WHEN LOWER(TRIM(COALESCE(sfbt.payment_status, ''))) = 'paid'
                 AND COALESCE(sfbt.discount_amount, 0) <> 0
                THEN COALESCE(du.du_discount_amount, 0)
                ELSE 0::numeric
            END AS calc_discount_amount,
            COALESCE(sfbt.final_amount, 0) AS final_amount,
            sfbt.created_at
        FROM app.sales_for_business_transactions sfbt
        LEFT JOIN du_per_sale du
               ON du.sale_id = sfbt.sale_id
              AND LOWER(TRIM(COALESCE(sfbt.payment_status, ''))) = 'paid'
        WHERE sfbt.company_id = p_company_id
          AND (p_branch_id IS NULL OR sfbt.branch_id = p_branch_id)
          AND (sfbt.created_at AT TIME ZONE 'Asia/Kolkata')::date BETWEEN v_start_date AND v_end_date
          AND LOWER(TRIM(COALESCE(sfbt.payment_status, ''))) IN ('paid', 'refunded')
    ),
    bill_totals AS (
        SELECT
            COUNT(*) FILTER (WHERE payment_status = 'paid')     AS paid_bills,
            COUNT(*) FILTER (WHERE payment_status = 'refunded') AS refund_bills,
            COALESCE(SUM(total_price)          FILTER (WHERE payment_status = 'paid'), 0)     AS gross_sales,
            COALESCE(SUM(calc_discount_amount) FILTER (WHERE payment_status = 'paid'), 0)     AS total_discounts,
            COALESCE(SUM(final_amount)         FILTER (WHERE payment_status = 'refunded'), 0) AS total_refunds,
            COALESCE(SUM(total_quantity)       FILTER (WHERE payment_status = 'paid'), 0)     AS gross_units,
            COALESCE(SUM(total_quantity)       FILTER (WHERE payment_status = 'refunded'), 0) AS returned_units
        FROM scoped_sfbt
    ),
    scoped_lines AS (
        SELECT
            s.id AS line_id,
            sfbt.payment_status AS event_status,
            s.product_id,
            COALESCE(NULLIF(TRIM(s.product_name), ''), 'Unknown Product') AS product_name,
            COALESCE(s.product_id::text, LOWER(COALESCE(NULLIF(TRIM(s.product_name), ''), 'unknown'))) AS prod_key,
            s.category_id,
            COALESCE(
                NULLIF(TRIM(pc.category_name), ''),
                NULLIF(TRIM(s.category_name), ''),
                'Uncategorized'
            ) AS category_name,
            COALESCE(
                s.category_id::text,
                LOWER(COALESCE(NULLIF(TRIM(pc.category_name), ''), NULLIF(TRIM(s.category_name), ''), 'uncategorized'))
            ) AS cat_key,
            COALESCE(s.quantity, 0) AS quantity,
            CASE
                WHEN sfbt.payment_status = 'paid' THEN COALESCE(s.total_amount, 0)
                ELSE 0::numeric
            END AS line_gross,
            CASE
                WHEN sfbt.payment_status = 'paid' AND sfbt.total_price > 0
                THEN sfbt.calc_discount_amount * (COALESCE(s.total_amount, 0) / sfbt.total_price)
                ELSE 0::numeric
            END AS line_discount,
            CASE
                WHEN sfbt.payment_status = 'refunded' AND sfbt.total_price > 0
                THEN sfbt.final_amount * (COALESCE(s.total_amount, 0) / sfbt.total_price)
                ELSE 0::numeric
            END AS line_refund
        FROM scoped_sfbt sfbt
        INNER JOIN app.sales s
                ON s.company_id = sfbt.company_id
               AND s.sale_id    = sfbt.sale_id
               AND LOWER(TRIM(COALESCE(s.status, ''))) = sfbt.payment_status
               AND (
                   (sfbt.payment_status = 'paid'     AND s.refund_reference_id IS NULL AND sfbt.refund_reference_id IS NULL)
                   OR
                   (sfbt.payment_status = 'refunded' AND s.refund_reference_id = sfbt.refund_reference_id)
               )
        LEFT JOIN app.product_categories pc
               ON pc.category_id = s.category_id
              AND pc.company_id  = p_company_id
    ),
    line_agg_all AS (
        SELECT
            COUNT(DISTINCT product_id) FILTER (WHERE event_status = 'paid') AS unique_products
        FROM scoped_lines
    ),
    cat_agg AS (
        SELECT
            cat_key,
            MAX(category_id::text) AS category_id,
            MAX(category_name)     AS category_name,
            COALESCE(SUM(quantity) FILTER (WHERE event_status = 'paid'), 0)
              - COALESCE(SUM(quantity) FILTER (WHERE event_status = 'refunded'), 0) AS units_sold,
            COUNT(DISTINCT product_id) FILTER (WHERE event_status = 'paid')         AS unique_products_sold,
            ROUND(COALESCE(SUM(line_gross), 0), 2)                                  AS gross_sales,
            ROUND(COALESCE(SUM(line_discount), 0), 2)                               AS discounts_given,
            ROUND(COALESCE(SUM(line_refund), 0), 2)                                 AS refunds_given,
            ROUND(COALESCE(SUM(line_gross) - SUM(line_discount) - SUM(line_refund), 0), 2) AS net_sales
        FROM scoped_lines
        GROUP BY cat_key
    ),
    top_cat AS (
        SELECT
            category_name,
            units_sold,
            net_sales
        FROM cat_agg
        ORDER BY units_sold DESC, net_sales DESC, category_name ASC
        LIMIT 1
    ),
    prod_agg_all AS (
        SELECT
            prod_key,
            MAX(product_name) AS product_name,
            COALESCE(SUM(quantity) FILTER (WHERE event_status = 'paid'), 0)
              - COALESCE(SUM(quantity) FILTER (WHERE event_status = 'refunded'), 0) AS units_sold,
            ROUND(COALESCE(SUM(line_gross) - SUM(line_discount) - SUM(line_refund), 0), 2) AS net_sales
        FROM scoped_lines
        GROUP BY prod_key
    ),
    top_prod_all AS (
        SELECT
            product_name,
            units_sold,
            net_sales
        FROM prod_agg_all
        ORDER BY units_sold DESC, net_sales DESC, product_name ASC
        LIMIT 1
    ),
    cat_prod_agg AS (
        SELECT
            cat_key,
            MAX(product_name) AS product_name,
            COALESCE(SUM(quantity) FILTER (WHERE event_status = 'paid'), 0)
              - COALESCE(SUM(quantity) FILTER (WHERE event_status = 'refunded'), 0) AS units_sold,
            ROUND(COALESCE(SUM(line_gross) - SUM(line_discount) - SUM(line_refund), 0), 2) AS net_sales,
            ROW_NUMBER() OVER (
                PARTITION BY cat_key
                ORDER BY
                    (COALESCE(SUM(quantity) FILTER (WHERE event_status = 'paid'), 0)
                     - COALESCE(SUM(quantity) FILTER (WHERE event_status = 'refunded'), 0)) DESC,
                    ROUND(COALESCE(SUM(line_gross) - SUM(line_discount) - SUM(line_refund), 0), 2) DESC,
                    MAX(product_name) ASC
            ) AS rn
        FROM scoped_lines
        GROUP BY cat_key, prod_key
    ),
    cat_top_prod AS (
        SELECT
            cat_key,
            product_name AS top_product_name,
            units_sold   AS top_product_units,
            net_sales    AS top_product_revenue
        FROM cat_prod_agg
        WHERE rn = 1
    ),
    all_totals AS (
        SELECT
            ROUND(bt.gross_sales, 2)                                             AS gross_sales,
            ROUND(bt.total_discounts, 2)                                         AS total_discounts,
            ROUND(bt.total_refunds, 2)                                           AS total_refunds,
            ROUND(bt.gross_sales - bt.total_discounts - bt.total_refunds, 2)     AS net_sales,
            ROUND(bt.total_discounts + bt.total_refunds, 2)                      AS deductions,
            bt.gross_units,
            bt.returned_units,
            (bt.gross_units - bt.returned_units)                                 AS net_units,
            bt.paid_bills,
            bt.refund_bills,
            COALESCE(laa.unique_products, 0)                                     AS unique_products
        FROM bill_totals bt
        CROSS JOIN line_agg_all laa
    ),
    by_cat_json AS (
        SELECT COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'category_id',          COALESCE(ca.category_id, ''),
                    'category_name',        ca.category_name,
                    'net_sales',            ca.net_sales,
                    'gross_sales',          ca.gross_sales,
                    'units_sold',           ca.units_sold,
                    'unique_products_sold', ca.unique_products_sold,
                    'discounts_given',      ca.discounts_given,
                    'refunds_given',        ca.refunds_given,
                    'deductions',           ROUND(ca.discounts_given + ca.refunds_given, 2),
                    'top_product_name',     COALESCE(ctp.top_product_name, '—'),
                    'top_product_units',    COALESCE(ctp.top_product_units, 0),
                    'top_product_revenue',  COALESCE(ctp.top_product_revenue, 0),
                    'contribution_pct',     CASE
                                                WHEN at.net_sales > 0
                                                THEN ROUND((ca.net_sales / at.net_sales) * 100, 1)
                                                ELSE 0
                                            END,
                    'total_pos_net_sales',  at.net_sales
                )
                ORDER BY ca.category_name ASC
            ),
            '[]'::jsonb
        ) AS categories_json
        FROM cat_agg ca
        CROSS JOIN all_totals at
        LEFT JOIN cat_top_prod ctp ON ctp.cat_key = ca.cat_key
    ),
    rows_json AS (
        SELECT COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'sale_id',             sfbt.sale_id::text,
                    'refund_reference_id', COALESCE(sfbt.refund_reference_id::text, ''),
                    'date',                TO_CHAR(sfbt.created_at AT TIME ZONE 'Asia/Kolkata', 'DD Mon YYYY'),
                    'raw_date',            TO_CHAR(sfbt.created_at AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD'),
                    'time',                TO_CHAR(sfbt.created_at AT TIME ZONE 'Asia/Kolkata', 'HH12:MI AM'),
                    'customer',            sfbt.customer_name,
                    'customer_id',         COALESCE(sfbt.customer_id::text, ''),
                    'products',            to_jsonb(sfbt.product_names),
                    'categories',          to_jsonb(sfbt.category_names),
                    'category_ids',        to_jsonb(sfbt.category_ids),
                    'staff',               sfbt.staff_name,
                    'staff_id',            COALESCE(sfbt.staff_id::text, ''),
                    'qty',                 sfbt.total_quantity,
                    'amount',              sfbt.total_price,
                    'discount',            CASE
                                               WHEN sfbt.payment_status = 'paid' THEN ROUND(sfbt.calc_discount_amount, 2)
                                               ELSE ROUND(sfbt.sfbt_discount_amount, 2)
                                           END,
                    'discount_name',       sfbt.discount_name,
                    'final_amount',        sfbt.final_amount,
                    'payment_method',      sfbt.payment_method,
                    'payment_status',      sfbt.payment_status
                )
                ORDER BY sfbt.created_at DESC
            ),
            '[]'::jsonb
        ) AS rows_data
        FROM scoped_sfbt sfbt
    )
    SELECT
        at.gross_sales,
        at.total_discounts,
        at.total_refunds,
        at.net_sales,
        at.deductions,
        at.gross_units,
        at.returned_units,
        at.net_units,
        at.unique_products,
        at.paid_bills,
        at.refund_bills,
        COALESCE((SELECT category_name FROM top_cat), '—'),
        COALESCE((SELECT units_sold    FROM top_cat), 0),
        COALESCE((SELECT net_sales     FROM top_cat), 0),
        COALESCE((SELECT product_name  FROM top_prod_all), '—'),
        COALESCE((SELECT units_sold    FROM top_prod_all), 0),
        COALESCE((SELECT net_sales     FROM top_prod_all), 0),
        bcj.categories_json,
        rj.rows_data
    INTO
        v_gross_sales,
        v_total_discounts,
        v_total_refunds,
        v_net_sales,
        v_deductions,
        v_gross_units,
        v_returned_units,
        v_net_units,
        v_unique_products,
        v_paid_bills,
        v_refund_bills,
        v_top_cat_name,
        v_top_cat_units,
        v_top_cat_rev,
        v_top_prod_name,
        v_top_prod_units,
        v_top_prod_rev,
        v_by_category,
        v_rows
    FROM all_totals at
    CROSS JOIN by_cat_json bcj
    CROSS JOIN rows_json rj;

    -- =========================================================================
    -- SECTION 4: RETURN STRUCTURED PAYLOAD
    -- =========================================================================
    RETURN jsonb_build_object(
        'period', jsonb_build_object(
            'start_date', v_start_date::text,
            'end_date',   v_end_date::text
        ),
        'stat_cards', jsonb_build_object(
            'all', jsonb_build_object(
                'net_sales',              v_net_sales,
                'gross_sales',            v_gross_sales,
                'units_sold',             v_net_units,
                'gross_units',            v_gross_units,
                'returned_units',         v_returned_units,
                'unique_products',        v_unique_products,
                'discounts_and_refunds',  v_deductions,
                'discounts_given',        v_total_discounts,
                'refunds_given',          v_total_refunds,
                'top_category_name',      v_top_cat_name,
                'top_category_units',     v_top_cat_units,
                'top_category_revenue',   v_top_cat_rev,
                'top_product_name',       v_top_prod_name,
                'top_product_units',      v_top_prod_units,
                'top_product_revenue',    v_top_prod_rev,
                'paid_bills',             v_paid_bills,
                'refund_bills',           v_refund_bills
            ),
            'by_category', COALESCE(v_by_category, '[]'::jsonb)
        ),
        'rows', COALESCE(v_rows, '[]'::jsonb)
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_product_sales_report_data(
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
    RETURN app.get_product_sales_report_data(
        p_company_id := p_company_id,
        p_branch_id  := p_branch_id,
        p_start_date := p_start_date,
        p_end_date   := p_end_date
    );
END;
$function$;

REVOKE ALL ON FUNCTION app.get_product_sales_report_data(uuid, uuid, date, date) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_product_sales_report_data(uuid, uuid, date, date) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION app.get_product_sales_report_data(uuid, uuid, date, date) TO postgres, service_role;
GRANT EXECUTE ON FUNCTION public.get_product_sales_report_data(uuid, uuid, date, date) TO authenticated, postgres, service_role;
