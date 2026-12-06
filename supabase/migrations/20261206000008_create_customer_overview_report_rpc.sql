-- Migration: 20261206000008_create_customer_overview_report_rpc
-- Purpose:   Create app.get_customer_overview_report + public wrapper for the
--            standalone Customer Overview report (single source table: app.customers).
--
-- Metrics & Rules:
--   - Security (7 Fail-Fast Gates):
--       1. Block anonymous callers ('anon' -> 42501).
--       2. Mandatory p_company_id check (P0001).
--       3. shared.verify_tenant_access(p_company_id, p_branch_id) (42501).
--       4. Branch ownership verification in shared.branches (42501).
--       5. shared.check_subscription(p_company_id).
--       6. shared.check_plan_feature(p_company_id, 'report_customers').
--       7. shared.check_permission(p_company_id, 'report_customers_view').
--   - Scope: all rows in app.customers matching company_id (and branch_id when supplied)
--            with LOWER(TRIM(COALESCE(status, ''))) <> 'deleted'.
--   - Stat Cards:
--       1. total_customers        : non-deleted customer count
--       2. vip_customers          : customers with VIP tag (case-insensitive '%vip%')
--       3. top_spender            : customer with highest COALESCE(total_spent, 0) > 0
--       4. inactive_customers     : last_visit IS NULL OR last_visit < (IST today - 90 days)
--       5. avg_spent_per_customer : total_revenue / total_customers (0 when 0 customers)
--   - Table Rows: customer_name, customer_phone, customer_email, dob, tags,
--                 total_spent, last_visit, status ordered by total_spent DESC.

CREATE OR REPLACE FUNCTION app.get_customer_overview_report(
    p_company_id uuid,
    p_branch_id  uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'app', 'shared', 'public', 'pg_temp'
AS $function$
DECLARE
    v_ist_today               date    := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
    v_inactive_cutoff         date    := ((NOW() AT TIME ZONE 'Asia/Kolkata')::date - INTERVAL '90 days')::date;
    v_caller_role             text    := COALESCE(
                                             NULLIF(current_setting('request.jwt.claim.role', true), ''),
                                             NULLIF(auth.role(), ''),
                                             ''
                                         );

    -- Overview Stat Cards
    v_total_customers         bigint  := 0;
    v_vip_customers           bigint  := 0;
    v_vip_pct                 numeric := 0;
    v_inactive_customers      bigint  := 0;
    v_inactive_pct            numeric := 0;
    v_total_revenue           numeric := 0;
    v_avg_spent_per_customer  numeric := 0;

    v_top_spender_id          uuid    := NULL;
    v_top_spender_name        text    := '—';
    v_top_spender_amount      numeric := 0;

    -- Table Rows
    v_rows                    jsonb   := '[]'::jsonb;
BEGIN
    -- =========================================================================
    -- SECTION 1: FAIL-FAST SECURITY & TENANT ISOLATION GATES (7 CHECKS)
    -- =========================================================================

    -- Gate 1.1: Explicitly block anonymous callers
    IF v_caller_role = 'anon' THEN
        RAISE EXCEPTION 'UNAUTHENTICATED: Authentication is required to access customer reports'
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

    -- Gate 1.4: Branch ownership check when branch filter is provided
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

    -- =========================================================================
    -- SECTION 2: CORE CUSTOMER OVERVIEW ENGINE (SOURCE: app.customers)
    -- =========================================================================

    -- 2.1 Aggregate KPI totals
    WITH scoped_customers AS (
        SELECT
            c.customer_id,
            c.customer_name,
            COALESCE(c.total_spent, 0) AS total_spent_val,
            c.last_visit,
            c.created_at,
            (LOWER(TRIM(COALESCE(c.tags, ''))) LIKE '%vip%') AS is_vip,
            (c.last_visit IS NULL OR c.last_visit < v_inactive_cutoff) AS is_inactive
        FROM app.customers c
        WHERE c.company_id = p_company_id
          AND (p_branch_id IS NULL OR c.branch_id = p_branch_id)
          AND LOWER(TRIM(COALESCE(c.status, ''))) <> 'deleted'
    )
    SELECT
        COUNT(*)::bigint,
        COUNT(*) FILTER (WHERE sc.is_vip)::bigint,
        COUNT(*) FILTER (WHERE sc.is_inactive)::bigint,
        COALESCE(SUM(sc.total_spent_val), 0)
    INTO
        v_total_customers,
        v_vip_customers,
        v_inactive_customers,
        v_total_revenue
    FROM scoped_customers sc;

    IF v_total_customers > 0 THEN
        v_vip_pct                := ROUND((v_vip_customers::numeric / v_total_customers::numeric) * 100, 1);
        v_inactive_pct           := ROUND((v_inactive_customers::numeric / v_total_customers::numeric) * 100, 1);
        v_avg_spent_per_customer := ROUND(v_total_revenue / v_total_customers::numeric, 2);
    END IF;

    -- 2.2 Top Spender (strictly > 0 spent; deterministic tie-breaker)
    SELECT
        c.customer_id,
        COALESCE(NULLIF(TRIM(c.customer_name), ''), '—'),
        ROUND(COALESCE(c.total_spent, 0), 2)
    INTO
        v_top_spender_id,
        v_top_spender_name,
        v_top_spender_amount
    FROM app.customers c
    WHERE c.company_id = p_company_id
      AND (p_branch_id IS NULL OR c.branch_id = p_branch_id)
      AND LOWER(TRIM(COALESCE(c.status, ''))) <> 'deleted'
      AND COALESCE(c.total_spent, 0) > 0
    ORDER BY COALESCE(c.total_spent, 0) DESC,
             c.last_visit DESC NULLS LAST,
             c.created_at ASC,
             c.customer_id ASC
    LIMIT 1;

    IF v_top_spender_name IS NULL THEN
        v_top_spender_name   := '—';
        v_top_spender_amount := 0;
    END IF;

    -- 2.3 Full Customer Registry Rows
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'customer_id',          c.customer_id,
            'customer_name',        COALESCE(NULLIF(TRIM(c.customer_name), ''), '—'),
            'customer_phone',       COALESCE(NULLIF(TRIM(c.customer_phone), ''), '—'),
            'customer_email',       COALESCE(NULLIF(TRIM(c.customer_email), ''), '—'),
            'dob',                  CASE WHEN c.dob IS NOT NULL THEN TO_CHAR(c.dob, 'YYYY-MM-DD') ELSE NULL END,
            'dob_formatted',        CASE WHEN c.dob IS NOT NULL THEN TO_CHAR(c.dob, 'DD Mon YYYY') ELSE '—' END,
            'tags',                 NULLIF(TRIM(COALESCE(c.tags, '')), ''),
            'is_vip',               (LOWER(TRIM(COALESCE(c.tags, ''))) LIKE '%vip%'),
            'total_spent',          ROUND(COALESCE(c.total_spent, 0), 2),
            'last_visit',           CASE WHEN c.last_visit IS NOT NULL THEN TO_CHAR(c.last_visit, 'YYYY-MM-DD') ELSE NULL END,
            'last_visit_formatted', CASE WHEN c.last_visit IS NOT NULL THEN TO_CHAR(c.last_visit, 'DD Mon YYYY') ELSE 'Never' END,
            'days_since_visit',     CASE WHEN c.last_visit IS NOT NULL THEN (v_ist_today - c.last_visit) ELSE NULL END,
            'is_inactive',          (c.last_visit IS NULL OR c.last_visit < v_inactive_cutoff),
            'status',               LOWER(TRIM(COALESCE(NULLIF(c.status, ''), 'active')))
        )
        ORDER BY COALESCE(c.total_spent, 0) DESC,
                 c.last_visit DESC NULLS LAST,
                 LOWER(COALESCE(c.customer_name, '')) ASC,
                 c.customer_id ASC
    ), '[]'::jsonb)
    INTO v_rows
    FROM app.customers c
    WHERE c.company_id = p_company_id
      AND (p_branch_id IS NULL OR c.branch_id = p_branch_id)
      AND LOWER(TRIM(COALESCE(c.status, ''))) <> 'deleted';

    -- =========================================================================
    -- SECTION 3: RETURN PAYLOAD
    -- =========================================================================
    RETURN jsonb_build_object(
        'section',       'customer_overview',
        'as_of_date',    TO_CHAR(v_ist_today, 'YYYY-MM-DD'),
        'inactive_days', 90,
        'overview_kpis', jsonb_build_object(
            'total_customers',        v_total_customers,
            'vip_customers',          v_vip_customers,
            'vip_pct',                v_vip_pct,
            'top_spender_id',         v_top_spender_id,
            'top_spender_name',       v_top_spender_name,
            'top_spender_amount',     v_top_spender_amount,
            'inactive_customers',     v_inactive_customers,
            'inactive_pct',           v_inactive_pct,
            'total_revenue',          ROUND(v_total_revenue, 2),
            'avg_spent_per_customer', v_avg_spent_per_customer
        ),
        'rows', v_rows
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_customer_overview_report(
    p_company_id uuid,
    p_branch_id  uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'app', 'public', 'pg_temp'
AS $function$
BEGIN
    RETURN app.get_customer_overview_report(
        p_company_id := p_company_id,
        p_branch_id  := p_branch_id
    );
END;
$function$;

REVOKE ALL ON FUNCTION app.get_customer_overview_report(uuid, uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_customer_overview_report(uuid, uuid) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION app.get_customer_overview_report(uuid, uuid) TO postgres, service_role;
GRANT EXECUTE ON FUNCTION public.get_customer_overview_report(uuid, uuid) TO authenticated, postgres, service_role;

COMMENT ON FUNCTION app.get_customer_overview_report(uuid, uuid)
IS 'Customer Overview Report engine (source: app.customers). Enforces 7 fail-fast security gates and computes 5 stat cards + non-deleted customer table rows.';

COMMENT ON FUNCTION public.get_customer_overview_report(uuid, uuid)
IS 'PostgREST wrapper for app.get_customer_overview_report.';

NOTIFY pgrst, 'reload schema';
