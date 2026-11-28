-- =============================================================================
-- Migration: 20261128000009_get_bookings_report_data.sql
-- Module   : Module 15 - Reports & Analytics (Bookings Report)
-- Standards: Two-Tier Architecture Standard
--            - Tier 1: app.get_bookings_report_data (Core Engine)
--            - Tier 2: public.get_bookings_report_data (Public Wrapper)
--            - Section 1: Security & Tenant Isolation Gates (Fail-Fast)
--            - Section 2: Core Logic Implementation (5 Status Contexts + Table)
--            - Strict ACLs: Revoke PUBLIC & anon; Grant authenticated + service_role
-- Notes    : Status, Payment & Staff dropdown filters are handled client-side.
--            Stat cards are pre-aggregated per Booking Status context:
--              1. all       (All Statuses)
--              2. booked    (Booked)
--              3. completed (Completed & Paid)
--              4. cancelled (Cancelled)
--              5. no_show   (No-Show)
-- =============================================================================

-- Supporting composite index for fast tenant + branch + date-range scans
CREATE INDEX IF NOT EXISTS idx_bfbt_company_booking_date
    ON app.bookings_for_business_transaction (company_id, booking_date DESC, branch_id);

-- Cleanly drop any prior definitions
DROP FUNCTION IF EXISTS public.get_bookings_report_data(uuid, uuid, date, date);
DROP FUNCTION IF EXISTS app.get_bookings_report_data(uuid, uuid, date, date);


-- =============================================================================
-- TIER 1: Core Engine in `app` Schema
-- =============================================================================
CREATE OR REPLACE FUNCTION app.get_bookings_report_data(
    p_company_id  uuid,
    p_branch_id   uuid DEFAULT NULL::uuid,
    p_start_date  date DEFAULT NULL::date,
    p_end_date    date DEFAULT NULL::date
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = platform, shared, app, public, pg_temp
AS $$
DECLARE
    -- Normalized date range
    v_start_date               date := COALESCE(p_start_date, (DATE_TRUNC('month', CURRENT_DATE))::date);
    v_end_date                 date := COALESCE(p_end_date, CURRENT_DATE);
    v_temp_date                date;
    v_caller_role              text := COALESCE(
                                       NULLIF(current_setting('request.jwt.claim.role', true), ''),
                                       NULLIF(auth.role(), ''),
                                       ''
                                   );

    -- Base counts (across selected period)
    v_total_bookings           bigint := 0;
    v_booked_count             bigint := 0;
    v_completed_count          bigint := 0;
    v_cancelled_count          bigint := 0;
    v_noshow_count             bigint := 0;
    v_pending_payments_count   bigint := 0;

    -- Base final_amount sums
    v_booked_est_value         numeric := 0;
    v_revenue_collected        numeric := 0;
    v_cancelled_est_loss       numeric := 0;
    v_noshow_missed_rev        numeric := 0;
    v_pending_payments_amount  numeric := 0;

    -- Computed averages & rates
    v_booked_avg_value         numeric := 0;
    v_booking_rate             numeric := 0;
    v_completed_avg_value      numeric := 0;
    v_completion_rate          numeric := 0;
    v_cancelled_avg_loss       numeric := 0;
    v_cancellation_rate        numeric := 0;
    v_noshow_avg_missed        numeric := 0;
    v_noshow_rate              numeric := 0;

    -- Table rowset
    v_rows                     jsonb := '[]'::jsonb;
BEGIN
    -- =========================================================================
    -- SECTION 1: SECURITY & TENANT ISOLATION GATES (FAIL-FAST)
    -- =========================================================================

    -- Gate 1.1: Block anonymous callers explicitly
    IF v_caller_role = 'anon' THEN
        RAISE EXCEPTION 'UNAUTHENTICATED: Authentication is required to access booking reports'
            USING ERRCODE = '42501';
    END IF;

    -- Gate 1.2: Mandatory company identifier
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory'
            USING ERRCODE = 'P0001';
    END IF;

    -- Gate 1.3: Tenant & branch access verification
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Caller does not have permission to access company % or branch %',
            p_company_id, p_branch_id
            USING ERRCODE = '42501';
    END IF;

    -- Gate 1.4: Branch-company ownership check (when a specific branch is selected)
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
    -- SECTION 2: CORE LOGIC IMPLEMENTATION
    -- =========================================================================

    -- Step 2.1: Normalize inverted date bounds
    IF v_start_date > v_end_date THEN
        v_temp_date  := v_start_date;
        v_start_date := v_end_date;
        v_end_date   := v_temp_date;
    END IF;

    -- Step 2.2: Single-pass base counts & final_amount sums from app.bookings_for_business_transaction
    SELECT
        -- Total bookings irrespective of booking_status
        COUNT(DISTINCT b.booking_id),

        -- (a) Booked context
        COUNT(DISTINCT b.booking_id) FILTER (
            WHERE LOWER(TRIM(COALESCE(b.booking_status, ''))) = 'booked'
        ),
        COALESCE(SUM(COALESCE(b.final_amount, 0)) FILTER (
            WHERE LOWER(TRIM(COALESCE(b.booking_status, ''))) = 'booked'
        ), 0),

        -- (b) Completed context (booking_status = 'completed' AND payment_status = 'paid')
        COUNT(DISTINCT b.booking_id) FILTER (
            WHERE LOWER(TRIM(COALESCE(b.booking_status, ''))) = 'completed'
              AND LOWER(TRIM(COALESCE(b.payment_status, ''))) = 'paid'
        ),
        COALESCE(SUM(COALESCE(b.final_amount, 0)) FILTER (
            WHERE LOWER(TRIM(COALESCE(b.booking_status, ''))) = 'completed'
              AND LOWER(TRIM(COALESCE(b.payment_status, ''))) = 'paid'
        ), 0),

        -- Pending payments card in Completed view: booked appointments awaiting payment
        COUNT(DISTINCT b.booking_id) FILTER (
            WHERE LOWER(TRIM(COALESCE(b.booking_status, ''))) = 'booked'
              AND LOWER(TRIM(COALESCE(b.payment_status, ''))) IN ('pending', 'pend', 'unpaid')
        ),
        COALESCE(SUM(COALESCE(b.final_amount, 0)) FILTER (
            WHERE LOWER(TRIM(COALESCE(b.booking_status, ''))) = 'booked'
              AND LOWER(TRIM(COALESCE(b.payment_status, ''))) IN ('pending', 'pend', 'unpaid')
        ), 0),

        -- (c) Cancelled context
        COUNT(DISTINCT b.booking_id) FILTER (
            WHERE LOWER(TRIM(COALESCE(b.booking_status, ''))) = 'cancelled'
        ),
        COALESCE(SUM(COALESCE(b.final_amount, 0)) FILTER (
            WHERE LOWER(TRIM(COALESCE(b.booking_status, ''))) = 'cancelled'
        ), 0),

        -- (d) No-Show context
        COUNT(DISTINCT b.booking_id) FILTER (
            WHERE LOWER(TRIM(COALESCE(b.booking_status, ''))) IN ('no-show', 'noshow', 'no_show')
        ),
        COALESCE(SUM(COALESCE(b.final_amount, 0)) FILTER (
            WHERE LOWER(TRIM(COALESCE(b.booking_status, ''))) IN ('no-show', 'noshow', 'no_show')
        ), 0)
    INTO
        v_total_bookings,
        v_booked_count,
        v_booked_est_value,
        v_completed_count,
        v_revenue_collected,
        v_pending_payments_count,
        v_pending_payments_amount,
        v_cancelled_count,
        v_cancelled_est_loss,
        v_noshow_count,
        v_noshow_missed_rev
    FROM app.bookings_for_business_transaction b
    WHERE b.company_id = p_company_id
      AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
      AND b.booking_date BETWEEN v_start_date AND v_end_date;

    -- Step 2.3: Compute derived averages & percentage rates (zero-division safe)
    v_booked_avg_value := CASE
        WHEN v_booked_count > 0 THEN ROUND(v_booked_est_value / v_booked_count, 2)
        ELSE 0
    END;
    v_booking_rate := CASE
        WHEN v_total_bookings > 0 THEN ROUND((v_booked_count::numeric / v_total_bookings) * 100, 1)
        ELSE 0
    END;

    v_completed_avg_value := CASE
        WHEN v_completed_count > 0 THEN ROUND(v_revenue_collected / v_completed_count, 2)
        ELSE 0
    END;
    v_completion_rate := CASE
        WHEN v_total_bookings > 0 THEN ROUND((v_completed_count::numeric / v_total_bookings) * 100, 1)
        ELSE 0
    END;

    v_cancelled_avg_loss := CASE
        WHEN v_cancelled_count > 0 THEN ROUND(v_cancelled_est_loss / v_cancelled_count, 2)
        ELSE 0
    END;
    v_cancellation_rate := CASE
        WHEN v_total_bookings > 0 THEN ROUND((v_cancelled_count::numeric / v_total_bookings) * 100, 1)
        ELSE 0
    END;

    v_noshow_avg_missed := CASE
        WHEN v_noshow_count > 0 THEN ROUND(v_noshow_missed_rev / v_noshow_count, 2)
        ELSE 0
    END;
    v_noshow_rate := CASE
        WHEN v_total_bookings > 0 THEN ROUND((v_noshow_count::numeric / v_total_bookings) * 100, 1)
        ELSE 0
    END;

    -- Step 2.4: Fetch table rows (maps total_price -> amount, discount_amount -> discount, final_amount -> final_amount)
    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'booking_id',     b.booking_id::text,
                'date',           TO_CHAR(b.booking_date, 'DD Mon YYYY'),
                'raw_date',       b.booking_date::text,
                'time',           COALESCE(TO_CHAR(b.start_time, 'HH12:MI AM'), '—'),
                'customer',       COALESCE(NULLIF(TRIM(b.customer_name), ''), 'Walk-in'),
                'customer_id',    COALESCE(b.customer_id::text, ''),
                'service',        COALESCE(NULLIF(TRIM(b.service_name), ''), '-'),
                'staff',          COALESCE(NULLIF(TRIM(b.staff_name), ''), '-'),
                'amount',         COALESCE(b.total_price, 0),
                'discount',       COALESCE(b.discount_amount, 0),
                'final_amount',   COALESCE(b.final_amount, 0),
                'payment_status', LOWER(TRIM(COALESCE(b.payment_status, ''))),
                'status',         LOWER(TRIM(COALESCE(b.booking_status, '')))
            )
            ORDER BY b.booking_date DESC, b.start_time DESC, b.created_at DESC
        ),
        '[]'::jsonb
    )
    INTO v_rows
    FROM (
        SELECT DISTINCT ON (booking_id)
            booking_id,
            booking_date,
            start_time,
            created_at,
            customer_id,
            customer_name,
            service_name,
            staff_name,
            total_price,
            discount_amount,
            final_amount,
            payment_status,
            booking_status
        FROM app.bookings_for_business_transaction
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND booking_date BETWEEN v_start_date AND v_end_date
        ORDER BY booking_id, booking_date DESC, start_time DESC, updated_at DESC
    ) b;

    -- Step 2.5: Compile and return structured JSONB payload (5 stat card contexts + table rows)
    RETURN jsonb_build_object(
        'period', jsonb_build_object(
            'start_date', v_start_date::text,
            'end_date',   v_end_date::text
        ),
        'stat_cards', jsonb_build_object(
            'all', jsonb_build_object(
                'total_bookings',     v_total_bookings,
                'completed_bookings', v_completed_count,
                'completion_rate',    v_completion_rate,
                'cancelled_bookings', v_cancelled_count,
                'cancellation_rate',  v_cancellation_rate,
                'noshow_bookings',    v_noshow_count,
                'noshow_rate',        v_noshow_rate,
                'revenue_collected',  v_revenue_collected
            ),
            'booked', jsonb_build_object(
                'booked_appointments',   v_booked_count,
                'estimated_total_value', v_booked_est_value,
                'average_booking_value', v_booked_avg_value,
                'booking_rate',          v_booking_rate,
                'action_needed',         v_booked_count
            ),
            'completed', jsonb_build_object(
                'completed_bookings',      v_completed_count,
                'revenue_collected',       v_revenue_collected,
                'avg_per_booking',         v_completed_avg_value,
                'completion_rate',         v_completion_rate,
                'pending_payments',        v_pending_payments_count,
                'pending_payments_amount', v_pending_payments_amount
            ),
            'cancelled', jsonb_build_object(
                'cancelled_bookings',   v_cancelled_count,
                'estimated_value_lost', v_cancelled_est_loss,
                'avg_lost_per_booking', v_cancelled_avg_loss,
                'cancellation_rate',    v_cancellation_rate,
                'recoverable',          v_cancelled_count
            ),
            'no_show', jsonb_build_object(
                'noshow_bookings',    v_noshow_count,
                'est_missed_revenue', v_noshow_missed_rev,
                'avg_missed_value',   v_noshow_avg_missed,
                'noshow_rate',        v_noshow_rate,
                'follow_up_needed',   v_noshow_count
            )
        ),
        'rows', COALESCE(v_rows, '[]'::jsonb)
    );
END;
$$;


-- =============================================================================
-- TIER 2: Public Thin Wrapper in `public` Schema
-- =============================================================================
CREATE OR REPLACE FUNCTION public.get_bookings_report_data(
    p_company_id  uuid,
    p_branch_id   uuid DEFAULT NULL::uuid,
    p_start_date  date DEFAULT NULL::date,
    p_end_date    date DEFAULT NULL::date
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = app, public, pg_temp
AS $$
BEGIN
    RETURN app.get_bookings_report_data(
        p_company_id := p_company_id,
        p_branch_id  := p_branch_id,
        p_start_date := p_start_date,
        p_end_date   := p_end_date
    );
END;
$$;


-- =============================================================================
-- ACL LOCKDOWN & SCHEMA RELOAD
-- =============================================================================
REVOKE ALL ON FUNCTION app.get_bookings_report_data(uuid, uuid, date, date) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION app.get_bookings_report_data(uuid, uuid, date, date) TO service_role;

REVOKE ALL ON FUNCTION public.get_bookings_report_data(uuid, uuid, date, date) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION public.get_bookings_report_data(uuid, uuid, date, date) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
