-- Migration: 20261129000003_get_membership_report_data
-- Purpose:   Create hardened Membership Report RPC (app.get_membership_report_data
--            + public.get_membership_report_data wrapper) with Section 1 security
--            gates and Section 2 Group A (All Plans) + Group B (Selected Plan) metrics.
-- Scope:     Non-destructive addition only. Existing tables (app.membership_purchases,
--            app.memberships, app.staff) and existing assignment/cancel/refund RPCs
--            remain completely untouched.

DROP FUNCTION IF EXISTS public.get_membership_report_data(uuid, uuid, date, date);
DROP FUNCTION IF EXISTS app.get_membership_report_data(uuid, uuid, date, date);

CREATE OR REPLACE FUNCTION app.get_membership_report_data(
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
CALCULATION LOGIC & AUDIT NOTES (MEMBERSHIP REPORT)
================================================================================
Single Source Table:
  app.membership_purchases (mp)

Date Attribution Policy:
  - Filters strictly by mp.purchase_date BETWEEN v_start_date AND v_end_date.
  - Defaults NULL dates to current IST ('Asia/Kolkata') date; auto-swaps if
    v_start_date > v_end_date.

Group A (Plan = All Plans):
  1. Net Membership Revenue  = Gross Revenue - Total Discounts - Total Refunds
     - Gross Revenue         = SUM(mp.price) across all rows in period
     - Negative net amounts are preserved (NOT clamped to 0).
  2. Active / Expired / Cancelled = COUNT(*) per literal stored mp.status
  3. Discounts & Refunds     = Total Discounts + Total Refunds
     - Total Discounts       = SUM(mp.discount_amount) WHERE payment_status IN ('paid', 'refunded')
                               (retains original discount on refunded rows so
                                price - discount_amount - final_amount = 0)
     - Total Refunds         = SUM(mp.final_amount) WHERE payment_status = 'refunded'
  4. Top Selling Plan        = Top membership_id by COUNT(*) WHERE status IN ('active', 'expired')
                               (tie-break by SUM(final_amount) DESC, plan_name ASC)
     - Top Plan Purchases    = COUNT(*) WHERE status IN ('active', 'expired') for that plan
     - Top Plan Revenue      = SUM(mp.final_amount) WHERE status IN ('active', 'expired') for that plan
  5. Avg Plan Value          = Net Membership Revenue / Total Purchases (all plans with
                               status IN ('active', 'expired')), or 0 if none.

Group B (Plan = Selected Plan -> stat_cards.by_plan):
  1. Plan Net Revenue        = Plan Gross Revenue - Plan Discounts - Plan Refunds
     Plan Gross Revenue      = SUM(mp.price) for that plan
  2. Active / Expired / Cancelled = COUNT(*) per literal stored mp.status for that plan
  3. Discounts & Refunds     = Plan Discounts + Plan Refunds (same rules scoped to plan)
  4. Plan Duration           = MAX(mp.duration) months
     Effective / Month       = ROUND(MAX(mp.price) / MAX(mp.duration), 2)
  5. Sales Contribution (%)  = ROUND((Plan Net Revenue / Total Net Revenue) * 100, 1)
                               (0 when Total Net Revenue <= 0 or Plan Net Revenue <= 0)
================================================================================
*/
DECLARE
    v_ist_today            date := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
    v_start_date           date := COALESCE(p_start_date, v_ist_today);
    v_end_date             date := COALESCE(p_end_date,   v_ist_today);
    v_temp_date            date;

    v_caller_role          text := COALESCE(
                                       NULLIF(current_setting('request.jwt.claim.role', true), ''),
                                       NULLIF(auth.role(), ''),
                                       ''
                                   );

    -- GROUP A (Plan = All Plans) KPI Totals
    v_gross_revenue        numeric := 0;
    v_total_discounts      numeric := 0;
    v_total_refunds        numeric := 0;
    v_discounts_refunds    numeric := 0;
    v_net_revenue          numeric := 0;

    v_active_members       bigint  := 0;
    v_expired_members      bigint  := 0;
    v_cancelled_members    bigint  := 0;

    v_top_plan_id          text    := '';
    v_top_plan_name        text    := '—';
    v_top_plan_purchases   bigint  := 0;
    v_top_plan_revenue     numeric := 0;

    v_valid_purchases      bigint  := 0;
    v_avg_plan_value       numeric := 0;
    v_total_rows           bigint  := 0;

    -- GROUP B (Plan = Selected Plan) & Table Rows
    v_by_plan              jsonb   := '[]'::jsonb;
    v_rows                 jsonb   := '[]'::jsonb;
BEGIN
    -- =========================================================================
    -- SECTION 1: SECURITY CHECKS & TENANT ISOLATION GATES (FAIL-FAST)
    -- =========================================================================

    -- Gate 1.1: Explicitly block anonymous callers
    IF v_caller_role = 'anon' THEN
        RAISE EXCEPTION 'UNAUTHENTICATED: Authentication is required to access membership reports'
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
    -- SECTION 2: CORE LOGIC IMPLEMENTATION (app.membership_purchases)
    -- =========================================================================

    -- Date normalization
    IF v_start_date > v_end_date THEN
        v_temp_date  := v_start_date;
        v_start_date := v_end_date;
        v_end_date   := v_temp_date;
    END IF;

    WITH scoped_mp AS (
        SELECT
            mp.purchase_id,
            mp.customer_id,
            COALESCE(NULLIF(TRIM(mp.customer_name), ''), 'Walk-in')       AS customer_name,
            mp.membership_id,
            COALESCE(mp.membership_id::text, LOWER(COALESCE(NULLIF(TRIM(mp.plan_name), ''), 'unknown'))) AS plan_key,
            COALESCE(NULLIF(TRIM(mp.plan_name), ''), '—')                 AS plan_name,
            COALESCE(mp.duration, 0)                                      AS duration,
            mp.purchase_date,
            mp.expiry_date,
            COALESCE(mp.price, 0)                                         AS price,
            COALESCE(mp.discount_amount, 0)                               AS discount_amount,
            COALESCE(mp.discount_name, '')                                AS discount_name,
            COALESCE(mp.final_amount, 0)                                  AS final_amount,
            mp.assigned_by_user_id                                        AS staff_id,
            COALESCE(NULLIF(TRIM(mp.assigned_by_user_name), ''), '—')     AS staff_name,
            LOWER(TRIM(COALESCE(mp.payment_method, '')))                  AS payment_method,
            LOWER(TRIM(COALESCE(mp.payment_status, '')))                  AS payment_status,
            LOWER(TRIM(COALESCE(mp.status, '')))                          AS status,
            mp.created_at
        FROM app.membership_purchases mp
        WHERE mp.company_id = p_company_id
          AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
          AND mp.purchase_date BETWEEN v_start_date AND v_end_date
    ),

    -- -------------------------------------------------------------------------
    -- GROUP A: WHEN PLAN FILTER = ALL PLANS
    -- -------------------------------------------------------------------------
    group_a_base AS (
        SELECT
            COUNT(*)                                                                                        AS total_rows,
            ROUND(COALESCE(SUM(price), 0), 2)                                                               AS gross_revenue,
            ROUND(COALESCE(SUM(discount_amount) FILTER (WHERE payment_status IN ('paid', 'refunded')), 0), 2) AS total_discounts,
            ROUND(COALESCE(SUM(final_amount)    FILTER (WHERE payment_status = 'refunded'), 0), 2)            AS total_refunds,
            COUNT(*) FILTER (WHERE status = 'active')                                                       AS active_members,
            COUNT(*) FILTER (WHERE status = 'expired')                                                      AS expired_members,
            COUNT(*) FILTER (WHERE status = 'cancelled')                                                    AS cancelled_members,
            COUNT(*) FILTER (WHERE status IN ('active', 'expired'))                                         AS valid_purchases
        FROM scoped_mp
    ),
    group_a_totals AS (
        SELECT
            total_rows,
            gross_revenue,
            total_discounts,
            total_refunds,
            ROUND(total_discounts + total_refunds, 2)                         AS discounts_and_refunds,
            ROUND(gross_revenue - total_discounts - total_refunds, 2)         AS net_revenue,
            active_members,
            expired_members,
            cancelled_members,
            valid_purchases,
            CASE
                WHEN valid_purchases > 0
                THEN ROUND((gross_revenue - total_discounts - total_refunds) / valid_purchases, 2)
                ELSE 0::numeric
            END                                                               AS avg_plan_value
        FROM group_a_base
    ),
    top_plan_agg AS (
        SELECT
            COALESCE(MAX(membership_id::text), '')                            AS plan_id,
            MAX(plan_name)                                                    AS plan_name,
            COUNT(*)                                                          AS purchase_count,
            ROUND(COALESCE(SUM(final_amount), 0), 2)                          AS revenue_generated
        FROM scoped_mp
        WHERE status IN ('active', 'expired')
        GROUP BY plan_key
        ORDER BY purchase_count DESC, revenue_generated DESC, MAX(plan_name) ASC
        LIMIT 1
    ),

    -- -------------------------------------------------------------------------
    -- GROUP B: WHEN PLAN FILTER = SELECTED PLAN (by_plan)
    -- -------------------------------------------------------------------------
    plan_base AS (
        SELECT
            plan_key,
            COALESCE(MAX(membership_id::text), '')                            AS membership_id,
            MAX(plan_name)                                                    AS plan_name,
            MAX(duration)                                                     AS duration,
            ROUND(COALESCE(MAX(price), 0), 2)                                 AS catalog_price,
            COUNT(*)                                                          AS total_rows,
            ROUND(COALESCE(SUM(price), 0), 2)                                 AS plan_gross_revenue,
            ROUND(COALESCE(SUM(discount_amount) FILTER (WHERE payment_status IN ('paid', 'refunded')), 0), 2) AS discounts_given,
            ROUND(COALESCE(SUM(final_amount)    FILTER (WHERE payment_status = 'refunded'), 0), 2)            AS refunds_given,
            COUNT(*) FILTER (WHERE status = 'active')                         AS active_members,
            COUNT(*) FILTER (WHERE status = 'expired')                        AS expired_members,
            COUNT(*) FILTER (WHERE status = 'cancelled')                      AS cancelled_members
        FROM scoped_mp
        GROUP BY plan_key
    ),
    by_plan_json AS (
        SELECT COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'membership_id',           pb.membership_id,
                    'plan_name',               pb.plan_name,
                    'plan_net_revenue',        ROUND(pb.plan_gross_revenue - pb.discounts_given - pb.refunds_given, 2),
                    'plan_gross_revenue',      pb.plan_gross_revenue,
                    'active_members',          pb.active_members,
                    'expired_members',         pb.expired_members,
                    'cancelled_members',       pb.cancelled_members,
                    'discounts_and_refunds',   ROUND(pb.discounts_given + pb.refunds_given, 2),
                    'discounts_given',         pb.discounts_given,
                    'refunds_given',           pb.refunds_given,
                    'duration',                pb.duration,
                    'catalog_price',           pb.catalog_price,
                    'effective_per_month',     CASE
                                                   WHEN pb.duration > 0
                                                   THEN ROUND(pb.catalog_price / pb.duration, 2)
                                                   ELSE 0::numeric
                                               END,
                    'sales_contribution_pct',  CASE
                                                   WHEN ga.net_revenue > 0
                                                    AND (pb.plan_gross_revenue - pb.discounts_given - pb.refunds_given) > 0
                                                   THEN ROUND(
                                                       ((pb.plan_gross_revenue - pb.discounts_given - pb.refunds_given) / ga.net_revenue) * 100,
                                                       1
                                                   )
                                                   ELSE 0::numeric
                                               END,
                    'total_membership_sales',  ga.net_revenue,
                    'total_rows',              pb.total_rows
                )
                ORDER BY pb.plan_name ASC
            ),
            '[]'::jsonb
        ) AS plans_data
        FROM plan_base pb
        CROSS JOIN group_a_totals ga
    ),

    -- -------------------------------------------------------------------------
    -- TABLE ROWS PAYLOAD (matches 11-column UI table + client filters)
    -- -------------------------------------------------------------------------
    rows_json AS (
        SELECT COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'purchase_id',     mp.purchase_id::text,
                    'purchase_date',   TO_CHAR(mp.purchase_date, 'DD Mon YYYY'),
                    'raw_date',        mp.purchase_date::text,
                    'customer_id',     COALESCE(mp.customer_id::text, ''),
                    'customer',        mp.customer_name,
                    'membership_id',   COALESCE(mp.membership_id::text, ''),
                    'plan_name',       mp.plan_name,
                    'duration',        mp.duration,
                    'expiry_date',     COALESCE(TO_CHAR(mp.expiry_date, 'DD Mon YYYY'), '—'),
                    'raw_expiry_date', COALESCE(mp.expiry_date::text, ''),
                    'price',           ROUND(mp.price, 2),
                    'discount',        ROUND(mp.discount_amount, 2),
                    'discount_name',   mp.discount_name,
                    'final_amount',    ROUND(mp.final_amount, 2),
                    'staff_id',        COALESCE(mp.staff_id::text, ''),
                    'staff',           mp.staff_name,
                    'payment_method',  mp.payment_method,
                    'payment_status',  mp.payment_status,
                    'status',          mp.status
                )
                ORDER BY mp.purchase_date DESC, mp.created_at DESC
            ),
            '[]'::jsonb
        ) AS rows_data
        FROM scoped_mp mp
    )
    SELECT
        ga.gross_revenue,
        ga.total_discounts,
        ga.total_refunds,
        ga.discounts_and_refunds,
        ga.net_revenue,
        ga.active_members,
        ga.expired_members,
        ga.cancelled_members,
        ga.valid_purchases,
        ga.avg_plan_value,
        ga.total_rows,
        COALESCE((SELECT plan_id           FROM top_plan_agg), ''),
        COALESCE((SELECT plan_name         FROM top_plan_agg), '—'),
        COALESCE((SELECT purchase_count    FROM top_plan_agg), 0),
        COALESCE((SELECT revenue_generated FROM top_plan_agg), 0),
        bpj.plans_data,
        rj.rows_data
    INTO
        v_gross_revenue,
        v_total_discounts,
        v_total_refunds,
        v_discounts_refunds,
        v_net_revenue,
        v_active_members,
        v_expired_members,
        v_cancelled_members,
        v_valid_purchases,
        v_avg_plan_value,
        v_total_rows,
        v_top_plan_id,
        v_top_plan_name,
        v_top_plan_purchases,
        v_top_plan_revenue,
        v_by_plan,
        v_rows
    FROM group_a_totals ga
    CROSS JOIN by_plan_json bpj
    CROSS JOIN rows_json rj;

    -- =========================================================================
    -- RETURN STRUCTURED PAYLOAD
    -- =========================================================================
    RETURN jsonb_build_object(
        'period', jsonb_build_object(
            'start_date', v_start_date::text,
            'end_date',   v_end_date::text
        ),
        'stat_cards', jsonb_build_object(
            'all', jsonb_build_object(
                'net_membership_revenue', v_net_revenue,
                'gross_revenue',          v_gross_revenue,
                'active_members',         v_active_members,
                'expired_members',        v_expired_members,
                'cancelled_members',      v_cancelled_members,
                'discounts_and_refunds',  v_discounts_refunds,
                'discounts_given',        v_total_discounts,
                'refunds_given',          v_total_refunds,
                'top_plan_id',            v_top_plan_id,
                'top_plan_name',          v_top_plan_name,
                'top_plan_purchases',     v_top_plan_purchases,
                'top_plan_revenue',       v_top_plan_revenue,
                'avg_plan_value',         v_avg_plan_value,
                'total_purchases',        v_valid_purchases,
                'total_rows',             v_total_rows
            ),
            'by_plan', COALESCE(v_by_plan, '[]'::jsonb)
        ),
        'rows', COALESCE(v_rows, '[]'::jsonb)
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_membership_report_data(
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
    RETURN app.get_membership_report_data(
        p_company_id := p_company_id,
        p_branch_id  := p_branch_id,
        p_start_date := p_start_date,
        p_end_date   := p_end_date
    );
END;
$function$;

REVOKE ALL ON FUNCTION app.get_membership_report_data(uuid, uuid, date, date) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_membership_report_data(uuid, uuid, date, date) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION app.get_membership_report_data(uuid, uuid, date, date) TO postgres, service_role;
GRANT EXECUTE ON FUNCTION public.get_membership_report_data(uuid, uuid, date, date) TO authenticated, postgres, service_role;
