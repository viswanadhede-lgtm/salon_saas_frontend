-- Migration: 20261207000001_create_customer_360_report_rpc
-- Purpose:   Create hardened app.get_customer_360_report + public wrapper for
--            Customer 360° Insights (Sub-Report 2).
--
-- Source Tables:
--   1. app.customers (dossier profile + crm_directory)
--   2. app.bookings_for_business_transaction (bookings metrics & ledger)
--   3. app.sales_for_business_transactions (POS metrics & ledger, grouped/bounded by sale_id)
--   4. app.membership_purchases (membership metrics & ledger; payment_status is authoritative)
--   5. app.discount_usages (discounts given from authoritative discount_amount column)
--
-- Security (8 Fail-Fast Gates):
--   1. Block 'anon' callers (42501) + REVOKE anon/PUBLIC grants on public wrapper & authenticated on app.*
--   2. Mandatory p_company_id check (P0001)
--   3. shared.verify_tenant_access(p_company_id, p_branch_id) (42501)
--   4. Branch ownership verification in shared.branches (42501)
--   5. shared.check_subscription(p_company_id)
--   6. shared.check_plan_feature(p_company_id, 'report_customers')
--   7. shared.check_permission(p_company_id, 'report_customers_view')
--   8. Non-deleted customer ownership check in app.customers when p_customer_id IS NOT NULL (42501)

CREATE OR REPLACE FUNCTION app.get_customer_360_report(
    p_company_id  uuid,
    p_customer_id uuid DEFAULT NULL::uuid,
    p_branch_id   uuid DEFAULT NULL::uuid,
    p_start_date  date DEFAULT NULL::date,
    p_end_date    date DEFAULT NULL::date
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'app', 'shared', 'public', 'pg_temp'
AS $function$
DECLARE
    v_ist_today               date    := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
    v_start_date              date    := COALESCE(p_start_date, (v_ist_today - INTERVAL '29 days')::date);
    v_end_date                date    := COALESCE(p_end_date,   v_ist_today);
    v_temp_date               date;
    v_caller_role             text    := COALESCE(
                                             NULLIF(current_setting('request.jwt.claim.role', true), ''),
                                             NULLIF(auth.role(), ''),
                                             ''
                                         );

    v_cust_name               text    := 'Customer';
    v_profile                 jsonb   := NULL;
    v_crm_directory           jsonb   := '[]'::jsonb;

    -- Bookings metrics
    v_net_bookings_revenue    numeric := 0;
    v_bookings_refunds        numeric := 0;
    v_completed_bookings      bigint  := 0;
    v_cancelled_bookings      bigint  := 0;
    v_noshow_bookings         bigint  := 0;

    -- POS metrics
    v_net_pos_revenue         numeric := 0;
    v_pos_refunds             numeric := 0;
    v_units_bought            bigint  := 0;
    v_units_returned          bigint  := 0;

    -- Membership metrics
    v_net_membership_revenue  numeric := 0;
    v_membership_refunds      numeric := 0;
    v_memberships_purchases   bigint  := 0;
    v_memberships_cancelled   bigint  := 0;

    -- Consolidated metrics
    v_total_spent             numeric := 0;
    v_discounts_given         numeric := 0;
    v_refunds_given           numeric := 0;
    v_discounts_and_refunds   numeric := 0;

    -- Ledger rows
    v_bookings_rows           jsonb   := '[]'::jsonb;
    v_products_rows           jsonb   := '[]'::jsonb;
    v_memberships_rows        jsonb   := '[]'::jsonb;
BEGIN
    -- =========================================================================
    -- SECTION 1: FAIL-FAST SECURITY & TENANT ISOLATION GATES (8 CHECKS)
    -- =========================================================================

    -- Gate 1.1: Explicitly block anonymous callers
    IF v_caller_role = 'anon' THEN
        RAISE EXCEPTION 'UNAUTHENTICATED: Authentication is required to access customer 360 reports'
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

    -- Gate 1.4: Branch ownership verification when branch filter is provided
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

    -- Gate 1.5: Active subscription verification
    PERFORM shared.check_subscription(p_company_id);

    -- Gate 1.6: Plan Feature verification ('report_customers')
    PERFORM shared.check_plan_feature(p_company_id, 'report_customers');

    -- Gate 1.7: RBAC Permission verification ('report_customers_view')
    PERFORM shared.check_permission(p_company_id, 'report_customers_view');

    -- Gate 1.8: Non-deleted customer ownership check when p_customer_id IS NOT NULL
    IF p_customer_id IS NOT NULL AND NOT EXISTS (
        SELECT 1
        FROM app.customers c
        WHERE c.customer_id = p_customer_id
          AND c.company_id  = p_company_id
          AND LOWER(TRIM(COALESCE(c.status, ''))) <> 'deleted'
    ) THEN
        RAISE EXCEPTION 'Unauthorized: customer % does not belong to company % or was deleted',
            p_customer_id, p_company_id
            USING ERRCODE = '42501';
    END IF;

    -- =========================================================================
    -- SECTION 2: DATE WINDOW NORMALIZATION ('Asia/Kolkata')
    -- =========================================================================
    IF v_start_date > v_end_date THEN
        v_temp_date  := v_start_date;
        v_start_date := v_end_date;
        v_end_date   := v_temp_date;
    END IF;

    -- =========================================================================
    -- SECTION 3: CRM DIRECTORY FOR CUSTOMER SEARCH & AUTO-SELECTION
    -- =========================================================================
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'customer_id',    c.customer_id,
            'customer_name',  COALESCE(NULLIF(TRIM(c.customer_name), ''), '—'),
            'customer_phone', COALESCE(NULLIF(TRIM(c.customer_phone), ''), '—'),
            'customer_email', COALESCE(NULLIF(TRIM(c.customer_email), ''), '—'),
            'tags',           NULLIF(TRIM(COALESCE(c.tags, '')), ''),
            'status',         LOWER(TRIM(COALESCE(NULLIF(c.status, ''), 'active')))
        )
        ORDER BY LOWER(COALESCE(c.customer_name, '')) ASC, c.customer_id ASC
    ), '[]'::jsonb)
    INTO v_crm_directory
    FROM app.customers c
    WHERE c.company_id = p_company_id
      AND (p_branch_id IS NULL OR c.branch_id = p_branch_id)
      AND LOWER(TRIM(COALESCE(c.status, ''))) <> 'deleted';

    -- When p_customer_id IS NULL, return directory so UI can auto-select a customer
    IF p_customer_id IS NULL THEN
        RETURN jsonb_build_object(
            'section',       'customer_360',
            'period',        jsonb_build_object(
                'start_date', v_start_date::text,
                'end_date',   v_end_date::text
            ),
            'profile',       NULL,
            'spend_kpis',    jsonb_build_object(
                'total_spent',             0,
                'net_bookings_revenue',    0,
                'net_pos_revenue',         0,
                'net_membership_revenue',  0,
                'discounts_given',         0,
                'refunds_given',           0,
                'discounts_and_refunds',   0,
                'completed_bookings',      0,
                'cancelled_bookings',      0,
                'noshow_bookings',         0,
                'units_bought',            0,
                'units_returned',          0,
                'memberships_purchases',   0,
                'memberships_cancelled',   0
            ),
            'ledger',        jsonb_build_object(
                'bookings',    '[]'::jsonb,
                'products',    '[]'::jsonb,
                'memberships', '[]'::jsonb
            ),
            'crm_directory', v_crm_directory
        );
    END IF;

    -- =========================================================================
    -- SECTION 4: CUSTOMER PROFILE DOSSIER (app.customers)
    -- =========================================================================
    SELECT
        COALESCE(NULLIF(TRIM(c.customer_name), ''), 'Customer'),
        jsonb_build_object(
            'customer_id',    c.customer_id,
            'customer_name',  COALESCE(NULLIF(TRIM(c.customer_name), ''), '—'),
            'customer_phone', COALESCE(NULLIF(TRIM(c.customer_phone), ''), '—'),
            'customer_email', COALESCE(NULLIF(TRIM(c.customer_email), ''), '—'),
            'dob',            CASE WHEN c.dob IS NOT NULL THEN TO_CHAR(c.dob, 'YYYY-MM-DD') ELSE NULL END,
            'dob_formatted',  CASE WHEN c.dob IS NOT NULL THEN TO_CHAR(c.dob, 'DD Mon YYYY') ELSE 'Not Specified' END,
            'joined',         CASE WHEN c.created_at IS NOT NULL THEN TO_CHAR(c.created_at AT TIME ZONE 'Asia/Kolkata', 'DD Mon YYYY') ELSE '—' END,
            'tags',           NULLIF(TRIM(COALESCE(c.tags, '')), ''),
            'notes',          COALESCE(c.notes, ''),
            'status',         LOWER(TRIM(COALESCE(NULLIF(c.status, ''), 'active')))
        )
    INTO v_cust_name, v_profile
    FROM app.customers c
    WHERE c.customer_id = p_customer_id
      AND c.company_id  = p_company_id
      AND LOWER(TRIM(COALESCE(c.status, ''))) <> 'deleted';

    -- =========================================================================
    -- SECTION 5: MODULE 1 — BOOKINGS METRICS & LEDGER
    --   Source: app.bookings_for_business_transaction (deduplicated per booking_id)
    -- =========================================================================
    WITH scoped_bookings AS (
        SELECT DISTINCT ON (b.booking_id)
            b.booking_id,
            b.booking_date,
            b.start_time,
            b.created_at,
            COALESCE(NULLIF(TRIM(b.customer_name), ''), v_cust_name) AS customer_name,
            COALESCE(NULLIF(TRIM(b.service_name), ''), '—')          AS service_name,
            COALESCE(NULLIF(TRIM(b.staff_name), ''), '—')            AS staff_name,
            ROUND(COALESCE(b.total_price, 0), 2)                     AS price,
            ROUND(COALESCE(b.discount_amount, 0), 2)                 AS discount,
            NULLIF(TRIM(COALESCE(b.discount_name, '')), '')          AS discount_name,
            ROUND(COALESCE(b.final_amount, b.total_price, 0), 2)     AS final_amount_calc,
            ROUND(COALESCE(b.final_amount, 0), 2)                    AS final_amount_row,
            LOWER(TRIM(COALESCE(b.booking_status, '')))              AS booking_status_norm,
            LOWER(TRIM(COALESCE(b.payment_status, '')))              AS payment_status_norm
        FROM app.bookings_for_business_transaction b
        WHERE b.company_id  = p_company_id
          AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
          AND b.customer_id = p_customer_id
          AND b.booking_date BETWEEN v_start_date AND v_end_date
        ORDER BY b.booking_id, b.updated_at DESC NULLS LAST, b.created_at DESC NULLS LAST
    ),
    bk_agg AS (
        SELECT
            ROUND(COALESCE(SUM(sb.final_amount_calc) FILTER (
                WHERE sb.booking_status_norm = 'completed'
                  AND sb.payment_status_norm = 'paid'
            ), 0), 2) AS net_bookings_revenue,
            ROUND(COALESCE(SUM(ABS(sb.final_amount_calc)) FILTER (
                WHERE sb.payment_status_norm = 'refunded'
            ), 0), 2) AS bookings_refunds,
            COUNT(*) FILTER (
                WHERE sb.booking_status_norm = 'completed'
                  AND sb.payment_status_norm = 'paid'
            )::bigint AS completed_bookings,
            COUNT(*) FILTER (
                WHERE sb.booking_status_norm = 'cancelled'
            )::bigint AS cancelled_bookings,
            COUNT(*) FILTER (
                WHERE sb.booking_status_norm IN ('no-show', 'noshow', 'no_show')
            )::bigint AS noshow_bookings
        FROM scoped_bookings sb
    ),
    bk_rows AS (
        SELECT COALESCE(jsonb_agg(
            jsonb_build_object(
                'booking_id',     sb.booking_id,
                'customer_name',  sb.customer_name,
                'datetime',       TO_CHAR(sb.booking_date, 'DD Mon YYYY') ||
                                  CASE WHEN sb.start_time IS NOT NULL
                                       THEN ', ' || TO_CHAR(sb.start_time, 'HH12:MI AM')
                                       ELSE '' END,
                'services',       sb.service_name,
                'staff',          sb.staff_name,
                'price',          sb.price,
                'discount',       sb.discount,
                'discount_name',  sb.discount_name,
                'final_amount',   sb.final_amount_row,
                'booking_status', CASE
                                      WHEN sb.booking_status_norm IN ('no-show', 'noshow', 'no_show') THEN 'No-Show'
                                      WHEN sb.booking_status_norm = '' THEN '—'
                                      ELSE INITCAP(sb.booking_status_norm)
                                  END,
                'payment_status', CASE
                                      WHEN sb.payment_status_norm = '' THEN 'Pending'
                                      ELSE INITCAP(sb.payment_status_norm)
                                  END
            )
            ORDER BY sb.booking_date DESC, sb.start_time DESC NULLS LAST, sb.created_at DESC
        ), '[]'::jsonb) AS rows_json
        FROM scoped_bookings sb
    )
    SELECT
        ba.net_bookings_revenue,
        ba.bookings_refunds,
        ba.completed_bookings,
        ba.cancelled_bookings,
        ba.noshow_bookings,
        br.rows_json
    INTO
        v_net_bookings_revenue,
        v_bookings_refunds,
        v_completed_bookings,
        v_cancelled_bookings,
        v_noshow_bookings,
        v_bookings_rows
    FROM bk_agg ba
    CROSS JOIN bk_rows br;

    -- =========================================================================
    -- SECTION 6: MODULE 2 — POS PRODUCT SALES METRICS & LEDGER
    --   Source: app.sales_for_business_transactions (IST created_at; bounded by sale_id)
    -- =========================================================================
    WITH scoped_pos AS (
        SELECT
            s.id,
            s.sale_id,
            s.created_at,
            COALESCE(NULLIF(TRIM(s.customer_name), ''), v_cust_name)        AS customer_name,
            COALESCE(NULLIF(array_to_string(s.product_names, ', '), ''), '—') AS products,
            COALESCE(s.total_quantity, 0)::bigint                           AS total_quantity,
            COALESCE(NULLIF(TRIM(s.staff_name), ''), '—')                   AS staff_name,
            ROUND(COALESCE(s.total_price, 0), 2)                            AS price,
            ROUND(COALESCE(s.discount_amount, 0), 2)                        AS discount,
            NULLIF(TRIM(COALESCE(s.discount_name, '')), '')                 AS discount_name,
            ROUND(COALESCE(s.final_amount, 0), 2)                           AS final_amount,
            LOWER(TRIM(COALESCE(s.payment_status, '')))                     AS payment_status_norm
        FROM app.sales_for_business_transactions s
        WHERE s.company_id  = p_company_id
          AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
          AND s.customer_id = p_customer_id
          AND (s.created_at AT TIME ZONE 'Asia/Kolkata')::date BETWEEN v_start_date AND v_end_date
    ),
    pos_by_sale AS (
        SELECT
            sp.sale_id,
            COALESCE(SUM(sp.total_quantity) FILTER (
                WHERE sp.payment_status_norm = 'paid'
            ), 0)::bigint AS sale_units_bought,
            COALESCE(SUM(ABS(sp.total_quantity)) FILTER (
                WHERE sp.payment_status_norm = 'refunded'
            ), 0)::bigint AS sale_units_returned,
            COALESCE(SUM(sp.final_amount) FILTER (
                WHERE sp.payment_status_norm = 'paid'
            ), 0) AS sale_paid_amount,
            COALESCE(SUM(ABS(sp.final_amount)) FILTER (
                WHERE sp.payment_status_norm = 'refunded'
            ), 0) AS sale_refund_amount
        FROM scoped_pos sp
        GROUP BY sp.sale_id
    ),
    pos_agg AS (
        SELECT
            COALESCE(SUM(pbs.sale_units_bought), 0)::bigint                            AS units_bought,
            COALESCE(SUM(pbs.sale_units_returned), 0)::bigint                          AS units_returned,
            ROUND(COALESCE(SUM(pbs.sale_refund_amount), 0), 2)                         AS pos_refunds,
            ROUND(COALESCE(SUM(pbs.sale_paid_amount - pbs.sale_refund_amount), 0), 2)  AS net_pos_revenue
        FROM pos_by_sale pbs
    ),
    pos_rows AS (
        SELECT COALESCE(jsonb_agg(
            jsonb_build_object(
                'id',             sp.id,
                'sale_id',        sp.sale_id,
                'customer_name',  sp.customer_name,
                'datetime',       TO_CHAR(sp.created_at AT TIME ZONE 'Asia/Kolkata', 'DD Mon YYYY, HH12:MI AM'),
                'products',       sp.products,
                'qty',            sp.total_quantity,
                'staff',          sp.staff_name,
                'price',          sp.price,
                'discount',       sp.discount,
                'discount_name',  sp.discount_name,
                'final_amount',   sp.final_amount,
                'payment_status', CASE
                                      WHEN sp.payment_status_norm = '' THEN 'Paid'
                                      ELSE INITCAP(sp.payment_status_norm)
                                  END
            )
            ORDER BY sp.created_at DESC, sp.id ASC
        ), '[]'::jsonb) AS rows_json
        FROM scoped_pos sp
    )
    SELECT
        pa.net_pos_revenue,
        pa.pos_refunds,
        pa.units_bought,
        pa.units_returned,
        pr.rows_json
    INTO
        v_net_pos_revenue,
        v_pos_refunds,
        v_units_bought,
        v_units_returned,
        v_products_rows
    FROM pos_agg pa
    CROSS JOIN pos_rows pr;

    -- =========================================================================
    -- SECTION 7: MODULE 3 — MEMBERSHIPS METRICS & LEDGER
    --   Source: app.membership_purchases (payment_status is final authority)
    -- =========================================================================
    WITH scoped_memberships AS (
        SELECT
            mp.purchase_id,
            mp.purchase_date,
            mp.created_at,
            COALESCE(NULLIF(TRIM(mp.customer_name), ''), v_cust_name)         AS customer_name,
            COALESCE(NULLIF(TRIM(mp.plan_name), ''), '—')                     AS membership_name,
            COALESCE(mp.duration, 0)                                          AS duration_months,
            COALESCE(NULLIF(TRIM(mp.assigned_by_user_name), ''), '—')         AS staff_name,
            ROUND(COALESCE(mp.price, 0), 2)                                   AS price,
            ROUND(COALESCE(mp.discount_amount, 0), 2)                         AS discount,
            NULLIF(TRIM(COALESCE(mp.discount_name, '')), '')                  AS discount_name,
            ROUND(COALESCE(mp.final_amount, 0), 2)                            AS final_amount,
            COALESCE(mp.refund_amount, 0)                                     AS refund_amount,
            LOWER(TRIM(COALESCE(mp.payment_status, '')))                      AS payment_status_norm,
            LOWER(TRIM(COALESCE(mp.status, '')))                              AS status_norm
        FROM app.membership_purchases mp
        WHERE mp.company_id  = p_company_id
          AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
          AND mp.customer_id = p_customer_id
          AND mp.purchase_date BETWEEN v_start_date AND v_end_date
    ),
    mem_agg AS (
        SELECT
            COUNT(*) FILTER (
                WHERE sm.payment_status_norm IN ('paid', 'partially_refunded')
            )::bigint AS memberships_purchases,
            COUNT(*) FILTER (
                WHERE sm.status_norm = 'cancelled'
            )::bigint AS memberships_cancelled,
            ROUND(COALESCE(SUM(
                CASE
                    WHEN sm.payment_status_norm = 'paid'
                        THEN sm.final_amount
                    WHEN sm.payment_status_norm = 'partially_refunded'
                        THEN GREATEST(0, sm.final_amount - sm.refund_amount)
                    ELSE 0
                END
            ), 0), 2) AS net_membership_revenue,
            ROUND(COALESCE(SUM(
                CASE
                    WHEN sm.payment_status_norm = 'refunded'
                        THEN COALESCE(NULLIF(sm.refund_amount, 0), ABS(sm.final_amount), 0)
                    WHEN sm.payment_status_norm = 'partially_refunded'
                        THEN sm.refund_amount
                    ELSE 0
                END
            ), 0), 2) AS membership_refunds
        FROM scoped_memberships sm
    ),
    mem_rows AS (
        SELECT COALESCE(jsonb_agg(
            jsonb_build_object(
                'purchase_id',     sm.purchase_id,
                'customer_name',   sm.customer_name,
                'datetime',        TO_CHAR(sm.purchase_date, 'DD Mon YYYY') ||
                                   CASE WHEN sm.created_at IS NOT NULL
                                        THEN ', ' || TO_CHAR(sm.created_at AT TIME ZONE 'Asia/Kolkata', 'HH12:MI AM')
                                        ELSE '' END,
                'membership_name', sm.membership_name,
                'duration',        CASE WHEN sm.duration_months > 0
                                        THEN sm.duration_months::text || ' Months'
                                        ELSE '—' END,
                'staff',           sm.staff_name,
                'price',           sm.price,
                'discount',        sm.discount,
                'discount_name',   sm.discount_name,
                'final_amount',    sm.final_amount,
                'payment_status',  CASE
                                       WHEN sm.payment_status_norm = '' THEN 'Paid'
                                       WHEN sm.payment_status_norm = 'partially_refunded' THEN 'Partially Refunded'
                                       ELSE INITCAP(sm.payment_status_norm)
                                   END,
                'status',          CASE
                                       WHEN sm.status_norm = '' THEN 'Active'
                                       ELSE INITCAP(sm.status_norm)
                                   END
            )
            ORDER BY sm.purchase_date DESC, sm.created_at DESC
        ), '[]'::jsonb) AS rows_json
        FROM scoped_memberships sm
    )
    SELECT
        ma.net_membership_revenue,
        ma.membership_refunds,
        ma.memberships_purchases,
        ma.memberships_cancelled,
        mr.rows_json
    INTO
        v_net_membership_revenue,
        v_membership_refunds,
        v_memberships_purchases,
        v_memberships_cancelled,
        v_memberships_rows
    FROM mem_agg ma
    CROSS JOIN mem_rows mr;

    -- =========================================================================
    -- SECTION 8: DISCOUNTS GIVEN (app.discount_usages) & CONSOLIDATED TOTALS
    -- =========================================================================
    SELECT ROUND(COALESCE(SUM(COALESCE(du.discount_amount, 0)), 0), 2)
    INTO v_discounts_given
    FROM app.discount_usages du
    WHERE du.company_id  = p_company_id
      AND (p_branch_id IS NULL OR du.branch_id = p_branch_id)
      AND du.customer_id = p_customer_id
      AND (du.created_at AT TIME ZONE 'Asia/Kolkata')::date BETWEEN v_start_date AND v_end_date;

    v_refunds_given         := ROUND(v_bookings_refunds + v_pos_refunds + v_membership_refunds, 2);
    v_discounts_and_refunds := ROUND(v_discounts_given + v_refunds_given, 2);
    v_total_spent           := ROUND(v_net_bookings_revenue + v_net_pos_revenue + v_net_membership_revenue, 2);

    -- =========================================================================
    -- SECTION 9: RETURN COMPLETE PAYLOAD
    -- =========================================================================
    RETURN jsonb_build_object(
        'section', 'customer_360',
        'period',  jsonb_build_object(
            'start_date', v_start_date::text,
            'end_date',   v_end_date::text
        ),
        'profile', v_profile,
        'spend_kpis', jsonb_build_object(
            'total_spent',             v_total_spent,
            'net_bookings_revenue',    v_net_bookings_revenue,
            'net_pos_revenue',         v_net_pos_revenue,
            'net_membership_revenue',  v_net_membership_revenue,
            'discounts_given',         v_discounts_given,
            'refunds_given',           v_refunds_given,
            'discounts_and_refunds',   v_discounts_and_refunds,
            'bookings_refunds',        v_bookings_refunds,
            'pos_refunds',             v_pos_refunds,
            'membership_refunds',      v_membership_refunds,
            'completed_bookings',      v_completed_bookings,
            'cancelled_bookings',      v_cancelled_bookings,
            'noshow_bookings',         v_noshow_bookings,
            'units_bought',            v_units_bought,
            'units_returned',          v_units_returned,
            'memberships_purchases',   v_memberships_purchases,
            'memberships_cancelled',   v_memberships_cancelled
        ),
        'ledger', jsonb_build_object(
            'bookings',    v_bookings_rows,
            'products',    v_products_rows,
            'memberships', v_memberships_rows
        ),
        'crm_directory', v_crm_directory
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_customer_360_report(
    p_company_id  uuid,
    p_customer_id uuid DEFAULT NULL::uuid,
    p_branch_id   uuid DEFAULT NULL::uuid,
    p_start_date  date DEFAULT NULL::date,
    p_end_date    date DEFAULT NULL::date
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'app', 'public', 'pg_temp'
AS $function$
BEGIN
    RETURN app.get_customer_360_report(
        p_company_id  := p_company_id,
        p_customer_id := p_customer_id,
        p_branch_id   := p_branch_id,
        p_start_date  := p_start_date,
        p_end_date    := p_end_date
    );
END;
$function$;

REVOKE ALL ON FUNCTION app.get_customer_360_report(uuid, uuid, uuid, date, date) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_customer_360_report(uuid, uuid, uuid, date, date) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION app.get_customer_360_report(uuid, uuid, uuid, date, date) TO postgres, service_role;
GRANT EXECUTE ON FUNCTION public.get_customer_360_report(uuid, uuid, uuid, date, date) TO authenticated, postgres, service_role;

COMMENT ON FUNCTION app.get_customer_360_report(uuid, uuid, uuid, date, date)
IS 'Customer 360 Insights Report engine across Bookings, POS Product Sales, Membership Purchases, and Discount Usages. Enforces 8 fail-fast security gates and Asia/Kolkata timezone handling.';

COMMENT ON FUNCTION public.get_customer_360_report(uuid, uuid, uuid, date, date)
IS 'PostgREST wrapper for app.get_customer_360_report.';

NOTIFY pgrst, 'reload schema';
