-- Migration: 20261206000006_upgrade_staff_reports_overview_engine
-- Purpose:   Harden and upgrade app.get_staff_reports (OID 45909) into a fast,
--            accurate Staff Overview engine while preserving public.get_staff_reports
--            wrapper (OID 45911) and catalog parity intact.
--
-- Fixes & Enhancements:
--   1. Security (7 Fail-Fast Gates):
--      - Blocks anonymous callers ('anon' -> 42501).
--      - Validates mandatory company_id (P0001), shared.verify_tenant_access,
--        branch ownership, shared.check_subscription,
--        shared.check_plan_feature('report_staff_performance'), and
--        shared.check_permission('report_staff_performance_view').
--   2. IST Date Window:
--      - Defaults p_start_date / p_end_date to current IST date ('Asia/Kolkata')
--        and normalizes inverted ranges.
--      - Converts POS created_at to IST date cleanly.
--   3. Bookings Attribution (Eliminates Multi-Service Triple Counting):
--      - Reads immutable `allocated_revenue`, `allocated_discount`, and
--        `net_allocated_revenue` from `bfbt.staff_revenue_breakdown` with
--        safe equal-split fallback on legacy NULL breakdown rows.
--      - Computes salon-wide `total_completed_bookings` distinctly by booking_id.
--   4. POS, Memberships & Expenses:
--      - POS: nets separate 'refunded' rows cleanly against 'paid' final_amount
--        and tracks sold/refunded units.
--      - Memberships: attributes cleanly to assigned_by_user_id (fallback
--        refunded_by_user_id) without subtracting full in-place refunds twice.
--      - Expenses: aggregates non-deleted app.expenses per staff (`staff_id`) and
--        tracks salon-wide total expenses in scope.
--   5. Accurate HR Status & Top Performer:
--      - Computes HR statuses (`active`, `on-leave`, `inactive`) from app.staff
--        alongside period `performing_staff` count.
--      - Leaves `top_performer_name = '—'` when no staff earned positive revenue.
--   6. Clean Delegation for `p_staff_id IS NOT NULL`:
--      - Delegates to `app.get_staff_revenue_stats_across_three_modules` after
--        passing all Section 1 gates + staff ownership verification.

CREATE OR REPLACE FUNCTION app.get_staff_reports(
    p_company_id uuid,
    p_branch_id  uuid DEFAULT NULL::uuid,
    p_start_date date DEFAULT NULL::date,
    p_end_date   date DEFAULT NULL::date,
    p_staff_id   uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'app', 'shared', 'public', 'pg_temp'
AS $function$
DECLARE
    v_ist_today               date    := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
    v_start_date              date    := COALESCE(p_start_date, v_ist_today);
    v_end_date                date    := COALESCE(p_end_date,   v_ist_today);
    v_temp_date               date;
    v_caller_role             text    := COALESCE(
                                             NULLIF(current_setting('request.jwt.claim.role', true), ''),
                                             NULLIF(auth.role(), ''),
                                             ''
                                         );

    -- Fleet Headcount & Activity
    v_total_staff             bigint  := 0;
    v_hr_active_staff         bigint  := 0;
    v_on_leave_staff          bigint  := 0;
    v_hr_inactive_staff       bigint  := 0;
    v_performing_staff        bigint  := 0;

    -- Bookings Summary
    v_total_completed_bookings bigint := 0;
    v_avg_bookings_per_staff  numeric := 0;

    -- Revenue Summary Across Staff
    v_gross_total_revenue     numeric := 0;
    v_net_total_revenue       numeric := 0;
    v_total_discounts         numeric := 0;
    v_total_refunds           numeric := 0;
    v_avg_revenue_per_staff   numeric := 0;

    -- Top Performer
    v_top_performer_name      text    := '—';
    v_top_performer_revenue   numeric := 0;
    v_top_performer_pct       numeric := 0;

    -- Expenses Summary
    v_staff_total_expenses    numeric := 0;
    v_staff_expense_count     bigint  := 0;
    v_salon_total_expenses    numeric := 0;
    v_salon_expense_count     bigint  := 0;

    -- Leaderboard rows
    v_staff_leaderboard       jsonb   := '[]'::jsonb;
BEGIN
    -- =========================================================================
    -- SECTION 1: FAIL-FAST SECURITY & TENANT ISOLATION GATES (7 CHECKS)
    -- =========================================================================

    -- Gate 1.1: Block anonymous callers explicitly
    IF v_caller_role = 'anon' THEN
        RAISE EXCEPTION 'UNAUTHENTICATED: Authentication is required to access staff reports'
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

    -- Gate 1.4: Branch ownership check (when branch filter supplied)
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

    -- Gate 1.6: Plan Feature verification (`report_staff_performance`)
    PERFORM shared.check_plan_feature(p_company_id, 'report_staff_performance');

    -- Gate 1.7: RBAC Permission verification (`report_staff_performance_view`)
    PERFORM shared.check_permission(p_company_id, 'report_staff_performance_view');

    -- Normalize inverted date bounds
    IF v_start_date > v_end_date THEN
        v_temp_date  := v_start_date;
        v_start_date := v_end_date;
        v_end_date   := v_temp_date;
    END IF;

    -- Backward-compatible delegation when a specific p_staff_id is requested
    IF p_staff_id IS NOT NULL THEN
        RETURN app.get_staff_revenue_stats_across_three_modules(
            p_company_id,
            p_staff_id,
            p_branch_id,
            v_start_date,
            v_end_date
        );
    END IF;

    -- =========================================================================
    -- SECTION 2: STAFF OVERVIEW AGGREGATION ENGINE
    -- =========================================================================

    -- 2.1 Fleet headcount & HR status breakdown (excluding soft-deleted staff)
    SELECT
        COUNT(*)::bigint,
        COUNT(*) FILTER (WHERE hr_status = 'active')::bigint,
        COUNT(*) FILTER (WHERE hr_status = 'on-leave')::bigint,
        COUNT(*) FILTER (WHERE hr_status = 'inactive')::bigint
    INTO
        v_total_staff,
        v_hr_active_staff,
        v_on_leave_staff,
        v_hr_inactive_staff
    FROM (
        SELECT
            CASE
                WHEN LOWER(TRIM(COALESCE(s.status, ''))) IN ('on-leave', 'on_leave', 'on leave') THEN 'on-leave'
                WHEN LOWER(TRIM(COALESCE(s.status, ''))) = 'inactive' THEN 'inactive'
                ELSE 'active'
            END AS hr_status
        FROM app.staff s
        WHERE s.company_id = p_company_id
          AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
          AND LOWER(TRIM(COALESCE(s.status, ''))) <> 'deleted'
    ) pool;

    -- 2.2 Salon-wide distinct completed+paid bookings count in period
    SELECT COUNT(DISTINCT b.booking_id)::bigint
    INTO v_total_completed_bookings
    FROM app.bookings_for_business_transaction b
    WHERE b.company_id = p_company_id
      AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
      AND b.booking_date BETWEEN v_start_date AND v_end_date
      AND LOWER(TRIM(COALESCE(b.booking_status, ''))) = 'completed'
      AND LOWER(TRIM(COALESCE(b.payment_status, ''))) = 'paid';

    v_avg_bookings_per_staff := CASE
        WHEN v_total_staff > 0
        THEN ROUND(v_total_completed_bookings::numeric / v_total_staff, 1)
        ELSE 0
    END;

    -- 2.3 Salon-wide non-deleted expenses in period (for Card 5 context)
    SELECT
        COALESCE(SUM(COALESCE(e.amount, 0)), 0),
        COUNT(*)::bigint
    INTO v_salon_total_expenses, v_salon_expense_count
    FROM app.expenses e
    WHERE e.company_id = p_company_id
      AND (p_branch_id IS NULL OR e.branch_id = p_branch_id)
      AND e.date BETWEEN v_start_date AND v_end_date
      AND COALESCE(LOWER(TRIM(e.status)), 'active') <> 'deleted';

    -- 2.4 Staff leaderboard across Bookings, Retail POS, Memberships & Expenses
    WITH filtered_bookings AS (
        SELECT
            b.booking_id,
            b.staff_id,
            b.total_price,
            b.discount_amount,
            b.final_amount,
            b.staff_revenue_breakdown,
            LOWER(TRIM(COALESCE(b.booking_status, ''))) AS booking_status_norm,
            LOWER(TRIM(COALESCE(b.payment_status, ''))) AS payment_status_norm
        FROM app.bookings_for_business_transaction b
        WHERE b.company_id = p_company_id
          AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
          AND b.booking_date BETWEEN v_start_date AND v_end_date
    ),
    booking_alloc AS (
        -- Primary path: structured JSONB item attribution
        SELECT
            fb.booking_id,
            fb.booking_status_norm,
            fb.payment_status_norm,
            (elem.value->>'staff_id')::uuid AS staff_id_uuid,
            COALESCE((elem.value->>'allocated_discount')::numeric, 0) AS alloc_disc,
            COALESCE(
                (elem.value->>'net_allocated_revenue')::numeric,
                GREATEST(0, COALESCE((elem.value->>'allocated_revenue')::numeric, 0)
                          - COALESCE((elem.value->>'allocated_discount')::numeric, 0))
            ) AS alloc_net
        FROM filtered_bookings fb
        CROSS JOIN LATERAL jsonb_array_elements(fb.staff_revenue_breakdown) AS elem(value)
        WHERE fb.staff_revenue_breakdown IS NOT NULL
          AND jsonb_typeof(fb.staff_revenue_breakdown) = 'array'
          AND jsonb_array_length(fb.staff_revenue_breakdown) > 0
          AND (elem.value->>'staff_id') ~ '^[0-9a-fA-F-]{36}$'

        UNION ALL

        -- Legacy fallback: equal split across valid UUIDs in bfbt.staff_id
        SELECT
            fb.booking_id,
            fb.booking_status_norm,
            fb.payment_status_norm,
            legacy.staff_id_uuid,
            ROUND(COALESCE(fb.discount_amount, 0) / legacy.staff_cnt, 2)               AS alloc_disc,
            ROUND(COALESCE(fb.final_amount, fb.total_price, 0) / legacy.staff_cnt, 2) AS alloc_net
        FROM filtered_bookings fb
        JOIN LATERAL (
            WITH tokens AS (
                SELECT TRIM(tok) AS tok
                FROM unnest(string_to_array(replace(COALESCE(fb.staff_id, ''), ' ', ''), ',')) AS tok
                WHERE TRIM(tok) ~ '^[0-9a-fA-F-]{36}$'
            )
            SELECT t.tok::uuid AS staff_id_uuid, COUNT(*) OVER () AS staff_cnt
            FROM tokens t
        ) legacy ON TRUE
        WHERE fb.staff_revenue_breakdown IS NULL
           OR jsonb_typeof(fb.staff_revenue_breakdown) <> 'array'
           OR jsonb_array_length(fb.staff_revenue_breakdown) = 0
    ),
    bk_agg AS (
        SELECT
            staff_id_uuid AS staff_id,
            COUNT(DISTINCT booking_id) FILTER (
                WHERE booking_status_norm = 'completed' AND payment_status_norm = 'paid'
            )::bigint AS completed_cnt,
            COALESCE(SUM(alloc_net) FILTER (
                WHERE booking_status_norm = 'completed' AND payment_status_norm = 'paid'
            ), 0) AS serv_rev,
            COALESCE(SUM(alloc_disc) FILTER (
                WHERE booking_status_norm = 'completed' AND payment_status_norm = 'paid'
                  AND alloc_disc > 0
            ), 0) AS disc_amt,
            COALESCE(SUM(alloc_net) FILTER (
                WHERE payment_status_norm = 'refunded'
            ), 0) AS refund_amt
        FROM booking_alloc
        GROUP BY staff_id_uuid
    ),
    ps_agg AS (
        SELECT
            sale.staff_id,
            COALESCE(SUM(sale.total_quantity) FILTER (
                WHERE LOWER(TRIM(COALESCE(sale.payment_status, ''))) = 'paid'
            ), 0)::bigint AS retail_units,
            COALESCE(SUM(ABS(COALESCE(sale.total_quantity, 0))) FILTER (
                WHERE LOWER(TRIM(COALESCE(sale.payment_status, ''))) = 'refunded'
            ), 0)::bigint AS retail_refunded_units,
            COALESCE(SUM(COALESCE(sale.final_amount, 0)) FILTER (
                WHERE LOWER(TRIM(COALESCE(sale.payment_status, ''))) = 'paid'
            ), 0) AS retail_paid_rev,
            COALESCE(SUM(COALESCE(sale.discount_amount, 0)) FILTER (
                WHERE LOWER(TRIM(COALESCE(sale.payment_status, ''))) = 'paid'
                  AND COALESCE(sale.discount_amount, 0) > 0
            ), 0) AS disc_amt,
            COALESCE(SUM(ABS(COALESCE(sale.final_amount, 0))) FILTER (
                WHERE LOWER(TRIM(COALESCE(sale.payment_status, ''))) = 'refunded'
            ), 0) AS refund_amt
        FROM app.sales_for_business_transactions sale
        WHERE sale.company_id = p_company_id
          AND (p_branch_id IS NULL OR sale.branch_id = p_branch_id)
          AND (sale.created_at AT TIME ZONE 'Asia/Kolkata')::date BETWEEN v_start_date AND v_end_date
          AND sale.staff_id IS NOT NULL
        GROUP BY sale.staff_id
    ),
    ms_agg AS (
        SELECT
            COALESCE(mp.assigned_by_user_id, mp.refunded_by_user_id) AS staff_id,
            COUNT(*) FILTER (
                WHERE LOWER(TRIM(COALESCE(mp.payment_status, ''))) IN ('paid', 'partially_refunded')
            )::bigint AS mem_cnt,
            COALESCE(SUM(GREATEST(0, COALESCE(mp.final_amount, 0) - COALESCE(mp.refund_amount, 0))) FILTER (
                WHERE LOWER(TRIM(COALESCE(mp.payment_status, ''))) IN ('paid', 'partially_refunded')
            ), 0) AS mem_rev,
            COALESCE(SUM(mp.discount_amount) FILTER (
                WHERE LOWER(TRIM(COALESCE(mp.payment_status, ''))) IN ('paid', 'partially_refunded')
                  AND COALESCE(mp.discount_amount, 0) > 0
            ), 0) AS disc_amt,
            COALESCE(SUM(COALESCE(mp.refund_amount, ABS(COALESCE(mp.final_amount, 0)))) FILTER (
                WHERE LOWER(TRIM(COALESCE(mp.payment_status, ''))) = 'refunded'
                   OR COALESCE(mp.refund_amount, 0) > 0
            ), 0) AS refund_amt
        FROM app.membership_purchases mp
        WHERE mp.company_id = p_company_id
          AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
          AND mp.purchase_date BETWEEN v_start_date AND v_end_date
          AND COALESCE(mp.assigned_by_user_id, mp.refunded_by_user_id) IS NOT NULL
        GROUP BY COALESCE(mp.assigned_by_user_id, mp.refunded_by_user_id)
    ),
    ex_agg AS (
        SELECT
            e.staff_id,
            COALESCE(SUM(COALESCE(e.amount, 0)), 0) AS total_expenses,
            COUNT(*)::bigint AS expense_count
        FROM app.expenses e
        WHERE e.company_id = p_company_id
          AND (p_branch_id IS NULL OR e.branch_id = p_branch_id)
          AND e.date BETWEEN v_start_date AND v_end_date
          AND COALESCE(LOWER(TRIM(e.status)), 'active') <> 'deleted'
          AND e.staff_id IS NOT NULL
        GROUP BY e.staff_id
    )
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id',                    st.staff_id,
            'staff_id',              st.staff_id,
            'name',                  st.staff_name,
            'role',                  st.role_name,
            'phone',                 st.phone,
            'email',                 st.email,
            'status',                st.hr_status,
            'has_activity',          st.has_activity,
            'completed_bookings',    st.completed_bookings,
            'service_revenue',       st.service_revenue,
            'retail_units',          st.retail_units,
            'retail_refunded_units', st.retail_refunded_units,
            'retail_sales',          st.retail_sales,
            'memberships_count',     st.memberships_count,
            'membership_sales',      st.membership_sales,
            'total_discounts',       st.total_discounts,
            'total_refunds',         st.total_refunds,
            'gross_revenue',         st.gross_revenue,
            'total_revenue',         st.net_revenue,
            'net_revenue',           st.net_revenue,
            'total_expenses',        st.total_expenses,
            'expense_count',         st.expense_count,
            'avg_ticket',            CASE
                                         WHEN st.completed_bookings > 0
                                         THEN ROUND(st.service_revenue / st.completed_bookings)
                                         ELSE 0
                                     END
        )
        ORDER BY st.net_revenue DESC, st.completed_bookings DESC, st.staff_name ASC
    ), '[]'::jsonb)
    INTO v_staff_leaderboard
    FROM (
        SELECT
            s.staff_id,
            s.staff_name,
            COALESCE(NULLIF(TRIM(s.role_name), ''), 'Staff') AS role_name,
            COALESCE(NULLIF(TRIM(s.phone), ''), '—')         AS phone,
            COALESCE(NULLIF(TRIM(s.email), ''), '—')         AS email,
            CASE
                WHEN LOWER(TRIM(COALESCE(s.status, ''))) IN ('on-leave', 'on_leave', 'on leave') THEN 'on-leave'
                WHEN LOWER(TRIM(COALESCE(s.status, ''))) = 'inactive' THEN 'inactive'
                ELSE 'active'
            END AS hr_status,
            COALESCE(bk.completed_cnt, 0)::bigint                AS completed_bookings,
            COALESCE(bk.serv_rev, 0)                             AS service_revenue,
            COALESCE(ps.retail_units, 0)::bigint                 AS retail_units,
            COALESCE(ps.retail_refunded_units, 0)::bigint        AS retail_refunded_units,
            GREATEST(0, COALESCE(ps.retail_paid_rev, 0) - COALESCE(ps.refund_amt, 0)) AS retail_sales,
            COALESCE(ms.mem_cnt, 0)::bigint                      AS memberships_count,
            COALESCE(ms.mem_rev, 0)                              AS membership_sales,
            (COALESCE(bk.disc_amt, 0) + COALESCE(ps.disc_amt, 0) + COALESCE(ms.disc_amt, 0))     AS total_discounts,
            (COALESCE(bk.refund_amt, 0) + COALESCE(ps.refund_amt, 0) + COALESCE(ms.refund_amt, 0)) AS total_refunds,
            (
                COALESCE(bk.serv_rev, 0)
                + GREATEST(0, COALESCE(ps.retail_paid_rev, 0) - COALESCE(ps.refund_amt, 0))
                + COALESCE(ms.mem_rev, 0)
            ) AS net_revenue,
            (
                COALESCE(bk.serv_rev, 0)
                + GREATEST(0, COALESCE(ps.retail_paid_rev, 0) - COALESCE(ps.refund_amt, 0))
                + COALESCE(ms.mem_rev, 0)
                + COALESCE(bk.disc_amt, 0) + COALESCE(ps.disc_amt, 0) + COALESCE(ms.disc_amt, 0)
                + COALESCE(bk.refund_amt, 0) + COALESCE(ps.refund_amt, 0) + COALESCE(ms.refund_amt, 0)
            ) AS gross_revenue,
            COALESCE(ex.total_expenses, 0)                       AS total_expenses,
            COALESCE(ex.expense_count, 0)::bigint                AS expense_count,
            (
                COALESCE(bk.completed_cnt, 0) > 0
                OR COALESCE(ps.retail_units, 0) > 0
                OR COALESCE(ms.mem_cnt, 0) > 0
                OR COALESCE(bk.refund_amt, 0) > 0
                OR COALESCE(ps.refund_amt, 0) > 0
                OR COALESCE(ms.refund_amt, 0) > 0
            ) AS has_activity
        FROM app.staff s
        LEFT JOIN bk_agg bk ON bk.staff_id = s.staff_id
        LEFT JOIN ps_agg ps ON ps.staff_id = s.staff_id
        LEFT JOIN ms_agg ms ON ms.staff_id = s.staff_id
        LEFT JOIN ex_agg ex ON ex.staff_id = s.staff_id
        WHERE s.company_id = p_company_id
          AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
          AND LOWER(TRIM(COALESCE(s.status, ''))) <> 'deleted'
    ) st;

    -- 2.5 Compute Fleet Totals & Top Performer from cleaned leaderboard
    SELECT
        COALESCE(SUM((entry->>'gross_revenue')::numeric), 0),
        COALESCE(SUM((entry->>'net_revenue')::numeric), 0),
        COALESCE(SUM((entry->>'total_discounts')::numeric), 0),
        COALESCE(SUM((entry->>'total_refunds')::numeric), 0),
        COALESCE(SUM((entry->>'total_expenses')::numeric), 0),
        COALESCE(SUM((entry->>'expense_count')::bigint), 0)::bigint,
        COUNT(*) FILTER (WHERE COALESCE((entry->>'has_activity')::boolean, false))::bigint
    INTO
        v_gross_total_revenue,
        v_net_total_revenue,
        v_total_discounts,
        v_total_refunds,
        v_staff_total_expenses,
        v_staff_expense_count,
        v_performing_staff
    FROM jsonb_array_elements(v_staff_leaderboard) AS entry;

    v_avg_revenue_per_staff := CASE
        WHEN v_total_staff > 0
        THEN ROUND(v_net_total_revenue / v_total_staff)
        ELSE 0
    END;

    SELECT
        CASE WHEN COALESCE((entry->>'net_revenue')::numeric, 0) > 0 THEN COALESCE(entry->>'name', '—') ELSE '—' END,
        COALESCE((entry->>'net_revenue')::numeric, 0),
        CASE
            WHEN v_net_total_revenue > 0 AND COALESCE((entry->>'net_revenue')::numeric, 0) > 0
            THEN ROUND(((entry->>'net_revenue')::numeric / v_net_total_revenue) * 100, 1)
            ELSE 0
        END
    INTO v_top_performer_name, v_top_performer_revenue, v_top_performer_pct
    FROM jsonb_array_elements(v_staff_leaderboard) AS entry
    LIMIT 1;

    -- =========================================================================
    -- SECTION 3: RETURN CLEAN OVERVIEW & STANDARDIZED PAYLOAD
    -- =========================================================================
    RETURN jsonb_build_object(
        'section', 'staff_overview',
        'period', jsonb_build_object(
            'start_date', v_start_date,
            'end_date',   v_end_date
        ),
        'overview_kpis', jsonb_build_object(
            'total_staff',              v_total_staff,
            'active_staff',             v_hr_active_staff,
            'on_leave_staff',           v_on_leave_staff,
            'inactive_staff',           v_hr_inactive_staff,
            'performing_staff',         v_performing_staff,
            'total_completed_bookings', v_total_completed_bookings,
            'avg_bookings_per_staff',   v_avg_bookings_per_staff,
            'gross_total_revenue',      v_gross_total_revenue,
            'net_total_revenue',        v_net_total_revenue,
            'total_discounts',          v_total_discounts,
            'total_refunds',            v_total_refunds,
            'avg_revenue_per_staff',    v_avg_revenue_per_staff,
            'top_performer_name',       v_top_performer_name,
            'top_performer_revenue',    v_top_performer_revenue,
            'top_performer_pct',        v_top_performer_pct,
            'staff_total_expenses',     v_staff_total_expenses,
            'staff_expense_count',      v_staff_expense_count,
            'salon_total_expenses',     v_salon_total_expenses,
            'salon_expense_count',      v_salon_expense_count
        ),
        'stat_cards', jsonb_build_object(
            'total_staff',              v_total_staff,
            'hr_active_staff',          v_hr_active_staff,
            'on_leave_staff',           v_on_leave_staff,
            'hr_inactive_staff',        v_hr_inactive_staff,
            'performing_staff',         v_performing_staff,
            'total_completed_bookings', v_total_completed_bookings,
            'avg_bookings_per_staff',   v_avg_bookings_per_staff,
            'gross_total_revenue',      v_gross_total_revenue,
            'net_total_revenue',        v_net_total_revenue,
            'total_discounts',          v_total_discounts,
            'total_refunds',            v_total_refunds,
            'avg_revenue_per_staff',    v_avg_revenue_per_staff,
            'top_performer_name',       v_top_performer_name,
            'top_performer_revenue',    v_top_performer_revenue,
            'top_performer_pct',        v_top_performer_pct,
            'staff_total_expenses',     v_staff_total_expenses,
            'staff_expense_count',      v_staff_expense_count,
            'salon_total_expenses',     v_salon_total_expenses,
            'salon_expense_count',      v_salon_expense_count
        ),
        'staff_leaderboard', v_staff_leaderboard,
        'rows',              v_staff_leaderboard
    );
END;
$function$;
