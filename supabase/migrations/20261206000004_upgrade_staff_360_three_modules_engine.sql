-- Migration: 20261206000004_upgrade_staff_360_three_modules_engine
-- Purpose:   Upgrade app.get_staff_revenue_stats_across_three_modules into the single
--            authoritative Staff 360° Insights & Multi-Module Analytics Engine while
--            preserving full backward compatibility with existing response keys and
--            public.get_staff_revenue_stats_across_three_modules wrapper (OID 45895).
--
-- Fixes & Enhancements:
--   1. Bookings (Module 1):
--      - Read immutable gross (`allocated_revenue`), `allocated_discount`, and
--        `net_allocated_revenue` from `bfbt.staff_revenue_breakdown`.
--      - Fall back safely for legacy rows with NULL/empty `staff_revenue_breakdown`
--        by unnesting `bfbt.staff_id` UUIDs equally.
--      - Fix full-refund double-subtraction bug: because full refunds update
--        `payment_status` in-place to 'refunded', refunded bookings retain ₹0 and are
--        NEVER subtracted a second time from unrelated completed+paid bookings.
--      - Filter active booking discounts cleanly to settled `completed + paid` bookings.
--   2. Retail POS (Module 2):
--      - Add `refunded_units` (`SUM(ABS(total_quantity))` on refunded rows).
--      - Keep separate `'paid'` vs `'refunded'` row netting (`paid final - refunded final`).
--   3. Memberships (Module 3):
--      - Fix refund double-subtraction bug: full refunds update `payment_status` to
--        'refunded' in-place and are NOT subtracted again from unrelated `'paid'` sales;
--        handle hypothetical partial refunds (`GREATEST(0, final_amount - refund_amount)`).
--      - Attribute membership sales, cancellations, refunds, and ledger consistently
--        to seller (`assigned_by_user_id`, fallback `refunded_by_user_id` if null).
--   4. Expenses (Module 4 — NEW):
--      - Aggregate non-deleted expenses (`COALESCE(status, 'active') <> 'deleted'`) from
--        `app.expenses` for the staff member (`total_expenses`, `expense_count`,
--        `expenses_staff_pct`) plus full `ledger.expenses`.
--   5. Leaderboard & Staff 360 Payload:
--      - Fix double discount & double refund subtraction in `staff_leaderboard.net_revenue`.
--      - Add `profile`, `services_offered`, `spend_kpis` (5 cards + salon % shares),
--        `breakdown` (gross/net reconciliation), `revenue_mix`, `ledger` (all 4 tabs),
--        and `staff_directory` (search & auto-select when `p_staff_id IS NULL`).
-- Notes:
--   - Preserves exact signature, defaults, return type (jsonb), SECURITY DEFINER,
--     owner (postgres), search_path, ACLs, and public wrapper untouched.

CREATE OR REPLACE FUNCTION app.get_staff_revenue_stats_across_three_modules(
    p_company_id uuid,
    p_staff_id   uuid DEFAULT NULL::uuid,
    p_branch_id  uuid DEFAULT NULL::uuid,
    p_start_date date DEFAULT NULL::date,
    p_end_date   date DEFAULT NULL::date
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'app', 'shared', 'public', 'pg_temp'
AS $function$
DECLARE
    v_start_date                        date    := COALESCE(p_start_date, '2000-01-01'::date);
    v_end_date                          date    := COALESCE(p_end_date, CURRENT_DATE);
    v_temp_date                         date;

    -- Staff Profile (both Staff 360 `profile` and legacy `staff_profile`)
    v_staff_profile                     jsonb   := NULL;
    v_profile                           jsonb   := NULL;
    v_staff_directory                   jsonb   := '[]'::jsonb;

    -- Module 1: Bookings variables
    v_completed_bookings_count          bigint  := 0;
    v_completed_bookings_revenue        numeric := 0;
    v_completed_bookings_gross_rev      numeric := 0;
    v_cancelled_bookings_count          bigint  := 0;
    v_cancelled_bookings_missed_rev     numeric := 0;
    v_noshow_bookings_count             bigint  := 0;
    v_noshow_bookings_missed_rev        numeric := 0;
    v_refunded_bookings_count           bigint  := 0;
    v_refunded_bookings_amount          numeric := 0;
    v_discounted_bookings_count         bigint  := 0;
    v_discounted_bookings_total_amount  numeric := 0;
    v_gross_total_bookings_count        bigint  := 0;
    v_bookings_card_gross_revenue       numeric := 0;
    v_net_service_revenue               numeric := 0;

    -- Module 2: POS Product Sales variables
    v_gross_products_sold_quantity      bigint  := 0;
    v_gross_products_sales_revenue      numeric := 0;
    v_paid_pos_final_amount             numeric := 0;
    v_refunded_sales_count              bigint  := 0;
    v_refunded_products_units           bigint  := 0;
    v_total_refunded_sales_amount       numeric := 0;
    v_discounted_sales_count            bigint  := 0;
    v_discounted_sales_total_amount     numeric := 0;
    v_pos_card_gross_revenue            numeric := 0;
    v_net_products_sales_revenue        numeric := 0;

    -- Module 3: Membership Purchases variables
    v_memberships_sold_count            bigint  := 0;
    v_memberships_sold_revenue          numeric := 0;
    v_memberships_sold_gross_rev        numeric := 0;
    v_cancelled_memberships_count       bigint  := 0;
    v_cancelled_memberships_lost_rev    numeric := 0;
    v_refunded_memberships_count        bigint  := 0;
    v_refunded_memberships_amount       numeric := 0;
    v_discounted_memberships_count      bigint  := 0;
    v_discounted_memberships_total_amt  numeric := 0;
    v_memberships_card_gross_revenue    numeric := 0;
    v_net_membership_revenue            numeric := 0;

    -- Module 4: Expenses variables
    v_total_expenses                    numeric := 0;
    v_expense_count                     bigint  := 0;

    -- Salon-Wide Benchmark Totals (for Staff % share KPIs)
    v_salon_bk_net_revenue              numeric := 0;
    v_salon_ps_net_revenue              numeric := 0;
    v_salon_ms_net_revenue              numeric := 0;
    v_salon_total_net_revenue           numeric := 0;
    v_salon_total_expenses              numeric := 0;

    -- Combined Totals
    v_gross_total_revenue               numeric := 0;
    v_total_refunds_amount              numeric := 0;
    v_total_discounts_amount            numeric := 0;
    v_net_total_revenue                 numeric := 0;
    v_total_activities_count            bigint  := 0;

    -- Staff Leaderboard & 4-Tab Ledger arrays
    v_staff_leaderboard                 jsonb   := '[]'::jsonb;
    v_ledger_bookings                   jsonb   := '[]'::jsonb;
    v_ledger_products                   jsonb   := '[]'::jsonb;
    v_ledger_memberships                jsonb   := '[]'::jsonb;
    v_ledger_expenses                   jsonb   := '[]'::jsonb;
BEGIN
    -- Normalize inverted dates
    IF v_start_date > v_end_date THEN
        v_temp_date  := v_start_date;
        v_start_date := v_end_date;
        v_end_date   := v_temp_date;
    END IF;

    -- =========================================================================
    -- SECTION 1: SECURITY GATES
    -- =========================================================================
    -- Gate 1.1: Mandatory company identification
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory' USING ERRCODE = 'P0001';
    END IF;

    -- Gate 1.2: Tenant access verification
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Caller does not have permission to access company % or branch %',
            p_company_id, p_branch_id USING ERRCODE = '42501';
    END IF;

    -- Gate 1.3: Branch ownership check (if branch_id provided)
    IF p_branch_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM shared.branches WHERE branch_id = p_branch_id AND company_id = p_company_id
    ) THEN
        RAISE EXCEPTION 'Unauthorized: branch % does not belong to company %',
            p_branch_id, p_company_id USING ERRCODE = '42501';
    END IF;

    -- Gate 1.4: Active subscription check
    PERFORM shared.check_subscription(p_company_id);

    -- Gate 1.5: Staff ownership & active check (if p_staff_id provided)
    IF p_staff_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM app.staff
        WHERE staff_id = p_staff_id
          AND company_id = p_company_id
          AND LOWER(TRIM(COALESCE(status, ''))) <> 'deleted'
    ) THEN
        RAISE EXCEPTION 'Unauthorized: staff % does not belong to company %',
            p_staff_id, p_company_id USING ERRCODE = '42501';
    END IF;

    -- =========================================================================
    -- SECTION 2: STAFF PROFILE & DIRECTORY
    -- =========================================================================
    IF p_staff_id IS NOT NULL THEN
        SELECT
            jsonb_build_object(
                'staff_id',         s.staff_id,
                'staff_name',       s.staff_name,
                'role_name',        COALESCE(NULLIF(TRIM(s.role_name), ''), 'Staff'),
                'phone',            COALESCE(NULLIF(TRIM(s.phone), ''), '—'),
                'email',            COALESCE(NULLIF(TRIM(s.email), ''), '—'),
                'status',           LOWER(TRIM(COALESCE(NULLIF(s.status, ''), 'active'))),
                'joined_at',        TO_CHAR(COALESCE(s.joined_at, s.created_at), 'DD Mon YYYY'),
                'services_offered', COALESCE(NULLIF(TRIM(s.services_offered), ''), '—')
            ),
            jsonb_build_object(
                'staff_id',         s.staff_id,
                'name',             COALESCE(NULLIF(TRIM(s.staff_name), ''), '—'),
                'role',             COALESCE(NULLIF(TRIM(s.role_name), ''), 'Staff'),
                'phone',            COALESCE(NULLIF(TRIM(s.phone), ''), '—'),
                'email',            COALESCE(NULLIF(TRIM(s.email), ''), '—'),
                'joined',           TO_CHAR(COALESCE(s.joined_at, s.created_at), 'DD Mon YYYY'),
                'status',           LOWER(TRIM(COALESCE(NULLIF(s.status, ''), 'active'))),
                'services_offered', COALESCE(NULLIF(TRIM(s.services_offered), ''), '—')
            )
        INTO v_staff_profile, v_profile
        FROM app.staff s
        WHERE s.staff_id = p_staff_id
          AND s.company_id = p_company_id
          AND LOWER(TRIM(COALESCE(s.status, ''))) <> 'deleted';
    END IF;

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'staff_id', s.staff_id,
            'id',       s.staff_id,
            'name',     s.staff_name,
            'role',     COALESCE(NULLIF(TRIM(s.role_name), ''), 'Staff'),
            'status',   LOWER(TRIM(COALESCE(NULLIF(s.status, ''), 'active')))
        )
        ORDER BY s.staff_name ASC
    ), '[]'::jsonb)
    INTO v_staff_directory
    FROM app.staff s
    WHERE s.company_id = p_company_id
      AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
      AND LOWER(TRIM(COALESCE(s.status, ''))) <> 'deleted';

    -- =========================================================================
    -- SECTION 3: MODULE 1 — BOOKINGS REVENUE & LEDGER
    -- =========================================================================
    -- Uses immutable `allocated_revenue`, `allocated_discount`, and
    -- `net_allocated_revenue` from `bfbt.staff_revenue_breakdown`.
    -- Falls back cleanly for legacy bookings where `staff_revenue_breakdown` is NULL/empty.
    -- Full refunds update `payment_status` to 'refunded' in-place, so retained
    -- net revenue for refunded bookings is 0 and NEVER double-subtracted.
    WITH filtered_bookings AS (
        SELECT
            b.booking_id,
            b.booking_date,
            b.start_time,
            b.created_at,
            b.service_name,
            b.customer_name,
            b.staff_id,
            b.total_price,
            b.discount_amount,
            b.discount_name,
            b.final_amount,
            b.payment_method,
            b.refund_method,
            b.staff_revenue_breakdown,
            LOWER(TRIM(COALESCE(b.booking_status, ''))) AS booking_status_norm,
            LOWER(TRIM(COALESCE(b.payment_status, ''))) AS payment_status_norm,
            b.payment_status AS raw_payment_status,
            b.booking_status AS raw_booking_status
        FROM app.bookings_for_business_transaction b
        WHERE b.company_id = p_company_id
          AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
          AND b.booking_date BETWEEN v_start_date AND v_end_date
    ),
    booking_alloc_raw AS (
        -- Primary path: structured staff_revenue_breakdown array
        SELECT
            fb.booking_id,
            fb.booking_status_norm,
            fb.payment_status_norm,
            (elem.value->>'staff_id')::uuid AS staff_id_uuid,
            COALESCE((elem.value->>'allocated_revenue')::numeric, 0) AS alloc_gross,
            COALESCE((elem.value->>'allocated_discount')::numeric, 0) AS alloc_disc,
            COALESCE(
                (elem.value->>'net_allocated_revenue')::numeric,
                GREATEST(0, COALESCE((elem.value->>'allocated_revenue')::numeric, 0)
                          - COALESCE((elem.value->>'allocated_discount')::numeric, 0))
            ) AS alloc_net,
            NULLIF(TRIM(elem.value->>'service_name'), '') AS item_service_name
        FROM filtered_bookings fb
        CROSS JOIN LATERAL jsonb_array_elements(fb.staff_revenue_breakdown) AS elem(value)
        WHERE fb.staff_revenue_breakdown IS NOT NULL
          AND jsonb_typeof(fb.staff_revenue_breakdown) = 'array'
          AND jsonb_array_length(fb.staff_revenue_breakdown) > 0
          AND (elem.value->>'staff_id') ~ '^[0-9a-fA-F-]{36}$'

        UNION ALL

        -- Legacy fallback: evenly split across valid UUIDs in bfbt.staff_id
        SELECT
            fb.booking_id,
            fb.booking_status_norm,
            fb.payment_status_norm,
            legacy.staff_id_uuid,
            ROUND(COALESCE(fb.total_price, fb.final_amount, 0) / legacy.staff_cnt, 2) AS alloc_gross,
            ROUND(COALESCE(fb.discount_amount, 0) / legacy.staff_cnt, 2)               AS alloc_disc,
            ROUND(COALESCE(fb.final_amount, fb.total_price, 0) / legacy.staff_cnt, 2) AS alloc_net,
            NULLIF(TRIM(fb.service_name), '') AS item_service_name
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
    scoped_alloc AS (
        SELECT *
        FROM booking_alloc_raw
        WHERE (p_staff_id IS NULL OR staff_id_uuid = p_staff_id)
    ),
    scoped_agg AS (
        SELECT
            COUNT(DISTINCT booking_id) FILTER (
                WHERE booking_status_norm = 'completed' AND payment_status_norm = 'paid'
            )::bigint AS completed_cnt,
            COALESCE(SUM(alloc_net) FILTER (
                WHERE booking_status_norm = 'completed' AND payment_status_norm = 'paid'
            ), 0) AS completed_net_rev,
            COALESCE(SUM(alloc_gross) FILTER (
                WHERE booking_status_norm = 'completed' AND payment_status_norm = 'paid'
            ), 0) AS completed_gross_rev,
            COUNT(DISTINCT booking_id) FILTER (
                WHERE booking_status_norm IN ('cancelled', 'cancel')
            )::bigint AS cancelled_cnt,
            COALESCE(SUM(alloc_gross) FILTER (
                WHERE booking_status_norm IN ('cancelled', 'cancel')
            ), 0) AS cancelled_missed_rev,
            COUNT(DISTINCT booking_id) FILTER (
                WHERE booking_status_norm IN ('no-show', 'noshow', 'no_show')
            )::bigint AS noshow_cnt,
            COALESCE(SUM(alloc_gross) FILTER (
                WHERE booking_status_norm IN ('no-show', 'noshow', 'no_show')
            ), 0) AS noshow_missed_rev,
            COUNT(DISTINCT booking_id) FILTER (
                WHERE payment_status_norm = 'refunded'
            )::bigint AS refunded_cnt,
            COALESCE(SUM(alloc_net) FILTER (
                WHERE payment_status_norm = 'refunded'
            ), 0) AS refunded_amt,
            COUNT(DISTINCT booking_id) FILTER (
                WHERE booking_status_norm = 'completed'
                  AND payment_status_norm = 'paid'
                  AND alloc_disc > 0
            )::bigint AS discounted_cnt,
            COALESCE(SUM(alloc_disc) FILTER (
                WHERE booking_status_norm = 'completed'
                  AND payment_status_norm = 'paid'
                  AND alloc_disc > 0
            ), 0) AS discounted_amt,
            COUNT(DISTINCT booking_id)::bigint AS gross_total_cnt
        FROM scoped_alloc
    ),
    salon_bk AS (
        SELECT COALESCE(SUM(alloc_net) FILTER (
            WHERE booking_status_norm = 'completed' AND payment_status_norm = 'paid'
        ), 0) AS salon_net_rev
        FROM booking_alloc_raw
    )
    SELECT
        sa.completed_cnt,
        sa.completed_net_rev,
        sa.completed_gross_rev,
        sa.cancelled_cnt,
        sa.cancelled_missed_rev,
        sa.noshow_cnt,
        sa.noshow_missed_rev,
        sa.refunded_cnt,
        sa.refunded_amt,
        sa.discounted_cnt,
        sa.discounted_amt,
        sa.gross_total_cnt,
        sb.salon_net_rev
    INTO
        v_completed_bookings_count,
        v_completed_bookings_revenue,
        v_completed_bookings_gross_rev,
        v_cancelled_bookings_count,
        v_cancelled_bookings_missed_rev,
        v_noshow_bookings_count,
        v_noshow_bookings_missed_rev,
        v_refunded_bookings_count,
        v_refunded_bookings_amount,
        v_discounted_bookings_count,
        v_discounted_bookings_total_amount,
        v_gross_total_bookings_count,
        v_salon_bk_net_revenue
    FROM scoped_agg sa
    CROSS JOIN salon_bk sb;

    -- Full refunds are already excluded from completed+paid (`payment_status = 'paid'`),
    -- and discounts are already subtracted in `net_allocated_revenue`.
    v_net_service_revenue         := v_completed_bookings_revenue;
    v_bookings_card_gross_revenue := v_completed_bookings_revenue
                                   + v_discounted_bookings_total_amount
                                   + v_refunded_bookings_amount;

    -- Bookings Ledger (grouped per booking_id for clean non-duplicated rows,
    -- reconciled to this staff member's attributed share)
    WITH filtered_bookings AS (
        SELECT
            b.booking_id,
            b.booking_date,
            b.start_time,
            b.created_at,
            b.service_name,
            b.customer_name,
            b.staff_id,
            b.total_price,
            b.discount_amount,
            b.discount_name,
            b.final_amount,
            b.payment_method,
            b.refund_method,
            b.staff_revenue_breakdown,
            LOWER(TRIM(COALESCE(b.booking_status, ''))) AS booking_status_norm,
            LOWER(TRIM(COALESCE(b.payment_status, ''))) AS payment_status_norm,
            b.payment_status AS raw_payment_status,
            b.booking_status AS raw_booking_status
        FROM app.bookings_for_business_transaction b
        WHERE b.company_id = p_company_id
          AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
          AND b.booking_date BETWEEN v_start_date AND v_end_date
    ),
    booking_alloc_raw AS (
        SELECT
            fb.booking_id,
            (elem.value->>'staff_id')::uuid AS staff_id_uuid,
            COALESCE((elem.value->>'allocated_revenue')::numeric, 0) AS alloc_gross,
            COALESCE((elem.value->>'allocated_discount')::numeric, 0) AS alloc_disc,
            COALESCE(
                (elem.value->>'net_allocated_revenue')::numeric,
                GREATEST(0, COALESCE((elem.value->>'allocated_revenue')::numeric, 0)
                          - COALESCE((elem.value->>'allocated_discount')::numeric, 0))
            ) AS alloc_net,
            NULLIF(TRIM(elem.value->>'service_name'), '') AS item_service_name
        FROM filtered_bookings fb
        CROSS JOIN LATERAL jsonb_array_elements(fb.staff_revenue_breakdown) AS elem(value)
        WHERE fb.staff_revenue_breakdown IS NOT NULL
          AND jsonb_typeof(fb.staff_revenue_breakdown) = 'array'
          AND jsonb_array_length(fb.staff_revenue_breakdown) > 0
          AND (elem.value->>'staff_id') ~ '^[0-9a-fA-F-]{36}$'

        UNION ALL

        SELECT
            fb.booking_id,
            legacy.staff_id_uuid,
            ROUND(COALESCE(fb.total_price, fb.final_amount, 0) / legacy.staff_cnt, 2) AS alloc_gross,
            ROUND(COALESCE(fb.discount_amount, 0) / legacy.staff_cnt, 2)               AS alloc_disc,
            ROUND(COALESCE(fb.final_amount, fb.total_price, 0) / legacy.staff_cnt, 2) AS alloc_net,
            NULLIF(TRIM(fb.service_name), '') AS item_service_name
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
    booking_per_row AS (
        SELECT
            fb.booking_id,
            fb.booking_date,
            fb.start_time,
            fb.created_at,
            fb.customer_name,
            fb.discount_name,
            fb.booking_status_norm,
            fb.payment_status_norm,
            fb.raw_booking_status,
            fb.payment_method AS bfbt_payment_method,
            fb.refund_method  AS bfbt_refund_method,
            fb.raw_payment_status,
            COALESCE(NULLIF(STRING_AGG(bar.item_service_name, ', '), ''), NULLIF(TRIM(fb.service_name), ''), '—') AS staff_services,
            SUM(bar.alloc_gross) AS staff_gross,
            SUM(bar.alloc_disc)  AS staff_disc,
            SUM(bar.alloc_net)   AS staff_final
        FROM filtered_bookings fb
        JOIN booking_alloc_raw bar ON bar.booking_id = fb.booking_id
        WHERE (p_staff_id IS NULL OR bar.staff_id_uuid = p_staff_id)
        GROUP BY
            fb.booking_id, fb.booking_date, fb.start_time, fb.created_at,
            fb.customer_name, fb.service_name, fb.discount_name,
            fb.booking_status_norm, fb.payment_status_norm, fb.raw_booking_status,
            fb.payment_method, fb.refund_method, fb.raw_payment_status
    )
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'booking_id',   bpr.booking_id,
            'col_datetime', TO_CHAR(bpr.booking_date, 'DD Mon YYYY')
                            || COALESCE(', ' || TO_CHAR(bpr.start_time, 'HH12:MI AM'), ''),
            'col_service',  bpr.staff_services,
            'col_customer', COALESCE(NULLIF(TRIM(bpr.customer_name), ''), '—'),
            'col_gross',    COALESCE(bpr.staff_gross, 0),
            'col_discount', CASE
                                WHEN COALESCE(bpr.staff_disc, 0) > 0
                                THEN '-₹' || ROUND(bpr.staff_disc)::text ||
                                     CASE WHEN NULLIF(TRIM(bpr.discount_name), '') IS NOT NULL
                                          THEN ' (' || TRIM(bpr.discount_name) || ')'
                                          ELSE '' END
                                ELSE '—'
                            END,
            'col_final',    COALESCE(bpr.staff_final, 0),
            'col_payment',  INITCAP(COALESCE(
                                NULLIF(TRIM(
                                    CASE
                                        WHEN bpr.payment_status_norm = 'refunded'
                                        THEN COALESCE(NULLIF(TRIM(bpr.bfbt_refund_method), ''), bpr.bfbt_payment_method)
                                        ELSE bpr.bfbt_payment_method
                                    END
                                ), ''),
                                bt_fallback.payment_method,
                                'Cash'
                            )),
            'col_status',   CASE
                                WHEN bpr.payment_status_norm = 'refunded' THEN 'Refunded'
                                WHEN bpr.booking_status_norm IN ('no-show', 'noshow', 'no_show') THEN 'No-Show'
                                WHEN bpr.booking_status_norm IN ('cancelled', 'cancel') THEN 'Cancelled'
                                ELSE INITCAP(COALESCE(NULLIF(TRIM(bpr.raw_booking_status), ''), 'Completed'))
                            END
        )
        ORDER BY bpr.booking_date DESC, bpr.start_time DESC NULLS LAST, bpr.created_at DESC
    ), '[]'::jsonb)
    INTO v_ledger_bookings
    FROM booking_per_row bpr
    LEFT JOIN LATERAL (
        SELECT bt.payment_method
        FROM app.business_transactions bt
        WHERE bt.reference_id = bpr.booking_id
          AND bt.reference_type = 'booking'
          AND LOWER(TRIM(COALESCE(bt.status, ''))) = bpr.payment_status_norm
        ORDER BY bt.paid_at DESC NULLS LAST, bt.created_at DESC
        LIMIT 1
    ) bt_fallback ON TRUE;

    -- =========================================================================
    -- SECTION 4: MODULE 2 — RETAIL POS SALES & LEDGER
    -- =========================================================================
    -- POS refunds insert separate `'refunded'` rows while keeping the original `'paid'` row.
    -- Therefore paid final minus separate refunded final is exact.
    SELECT
        COALESCE(SUM(s.total_quantity), 0)::bigint,
        COALESCE(SUM(COALESCE(s.total_price, s.final_amount, 0)), 0),
        COALESCE(SUM(COALESCE(s.final_amount, 0)), 0)
    INTO v_gross_products_sold_quantity, v_gross_products_sales_revenue, v_paid_pos_final_amount
    FROM app.sales_for_business_transactions s
    WHERE s.company_id = p_company_id
      AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
      AND s.created_at::date BETWEEN v_start_date AND v_end_date
      AND LOWER(TRIM(COALESCE(s.payment_status, ''))) = 'paid'
      AND (p_staff_id IS NULL OR s.staff_id = p_staff_id);

    SELECT
        COUNT(DISTINCT r.sale_id)::bigint,
        COALESCE(SUM(ABS(COALESCE(r.total_quantity, 0))), 0)::bigint,
        COALESCE(SUM(ABS(COALESCE(r.final_amount, 0))), 0)
    INTO v_refunded_sales_count, v_refunded_products_units, v_total_refunded_sales_amount
    FROM app.sales_for_business_transactions r
    WHERE r.company_id = p_company_id
      AND (p_branch_id IS NULL OR r.branch_id = p_branch_id)
      AND r.created_at::date BETWEEN v_start_date AND v_end_date
      AND LOWER(TRIM(COALESCE(r.payment_status, ''))) = 'refunded'
      AND (p_staff_id IS NULL OR r.staff_id = p_staff_id);

    WITH paid_sales AS (
        SELECT DISTINCT ON (s.sale_id)
               s.sale_id,
               COALESCE(s.discount_amount, 0) AS discount_amount
        FROM app.sales_for_business_transactions s
        WHERE s.company_id = p_company_id
          AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
          AND s.created_at::date BETWEEN v_start_date AND v_end_date
          AND LOWER(TRIM(COALESCE(s.payment_status, ''))) = 'paid'
          AND COALESCE(s.discount_amount, 0) > 0
          AND (p_staff_id IS NULL OR s.staff_id = p_staff_id)
        ORDER BY s.sale_id, s.created_at
    ),
    discount_by_sale AS (
        SELECT du.reference_id,
               GREATEST(0, SUM(du.discount_amount - COALESCE(du.reversal_amount, 0))) AS net_discount
        FROM app.discount_usages du
        WHERE du.company_id = p_company_id
          AND (p_branch_id IS NULL OR du.branch_id = p_branch_id)
          AND COALESCE(du.status, '') <> 'reversed'
        GROUP BY du.reference_id
    )
    SELECT COUNT(*)::bigint,
           COALESCE(SUM(COALESCE(d.net_discount, ps.discount_amount)), 0)
    INTO v_discounted_sales_count, v_discounted_sales_total_amount
    FROM paid_sales ps
    LEFT JOIN discount_by_sale d ON d.reference_id = ps.sale_id;

    v_net_products_sales_revenue := GREATEST(0, v_paid_pos_final_amount - v_total_refunded_sales_amount);
    v_pos_card_gross_revenue     := v_paid_pos_final_amount + v_discounted_sales_total_amount;

    -- Salon-wide POS net revenue for % share
    SELECT GREATEST(0,
        COALESCE(SUM(COALESCE(s.final_amount, 0)) FILTER (WHERE LOWER(TRIM(COALESCE(s.payment_status, ''))) = 'paid'), 0)
        - COALESCE(SUM(ABS(COALESCE(s.final_amount, 0))) FILTER (WHERE LOWER(TRIM(COALESCE(s.payment_status, ''))) = 'refunded'), 0)
    )
    INTO v_salon_ps_net_revenue
    FROM app.sales_for_business_transactions s
    WHERE s.company_id = p_company_id
      AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
      AND s.created_at::date BETWEEN v_start_date AND v_end_date;

    -- POS Ledger
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'sale_id',      sale.sale_id,
            'col_date',     TO_CHAR(sale.created_at::date, 'DD Mon YYYY'),
            'col_customer', COALESCE(NULLIF(TRIM(sale.customer_name), ''), '—'),
            'col_products', COALESCE(NULLIF(array_to_string(sale.product_names, ', '), ''), '—'),
            'col_qty',      COALESCE(sale.total_quantity, 0),
            'col_gross',    COALESCE(sale.total_price, sale.final_amount, 0),
            'col_discount', CASE
                                WHEN COALESCE(sale.discount_amount, 0) > 0
                                THEN '-₹' || ROUND(sale.discount_amount)::text ||
                                     CASE WHEN NULLIF(TRIM(sale.discount_name), '') IS NOT NULL
                                          THEN ' (' || TRIM(sale.discount_name) || ')'
                                          ELSE '' END
                                ELSE '—'
                            END,
            'col_final',    COALESCE(sale.final_amount, 0),
            'col_payment',  INITCAP(COALESCE(NULLIF(TRIM(sale.payment_method), ''), 'Cash')),
            'col_status',   CASE
                                WHEN LOWER(TRIM(COALESCE(sale.payment_status, ''))) = 'refunded' THEN 'Refunded'
                                ELSE 'Paid'
                            END
        )
        ORDER BY sale.created_at DESC
    ), '[]'::jsonb)
    INTO v_ledger_products
    FROM app.sales_for_business_transactions sale
    WHERE sale.company_id = p_company_id
      AND (p_branch_id IS NULL OR sale.branch_id = p_branch_id)
      AND sale.created_at::date BETWEEN v_start_date AND v_end_date
      AND (p_staff_id IS NULL OR sale.staff_id = p_staff_id);

    -- =========================================================================
    -- SECTION 5: MODULE 3 — MEMBERSHIP SALES & LEDGER
    -- =========================================================================
    -- Membership refunds update `payment_status` to 'refunded' in-place.
    -- Full refunds are therefore already excluded from `'paid'` rows and MUST NOT
    -- be subtracted a second time from unrelated paid memberships.
    -- Hypothetical partial refunds on `'paid'`/`'partially_refunded'` rows are safely
    -- deducted per-row via `GREATEST(0, COALESCE(final_amount, 0) - COALESCE(refund_amount, 0))`.
    SELECT
        COUNT(*) FILTER (
            WHERE LOWER(TRIM(COALESCE(mp.payment_status, ''))) IN ('paid', 'partially_refunded')
        )::bigint,
        COALESCE(SUM(GREATEST(0, COALESCE(mp.final_amount, 0) - COALESCE(mp.refund_amount, 0))) FILTER (
            WHERE LOWER(TRIM(COALESCE(mp.payment_status, ''))) IN ('paid', 'partially_refunded')
        ), 0),
        COALESCE(SUM(COALESCE(mp.price, mp.final_amount, 0)) FILTER (
            WHERE LOWER(TRIM(COALESCE(mp.payment_status, ''))) IN ('paid', 'partially_refunded')
        ), 0),

        COUNT(*) FILTER (
            WHERE LOWER(TRIM(COALESCE(mp.status, ''))) IN ('cancelled', 'canceled')
        )::bigint,
        COALESCE(SUM(COALESCE(mp.final_amount, mp.price, 0)) FILTER (
            WHERE LOWER(TRIM(COALESCE(mp.status, ''))) IN ('cancelled', 'canceled')
        ), 0),

        COUNT(*) FILTER (
            WHERE LOWER(TRIM(COALESCE(mp.payment_status, ''))) = 'refunded'
               OR COALESCE(mp.refund_amount, 0) > 0
        )::bigint,
        COALESCE(SUM(COALESCE(mp.refund_amount, ABS(COALESCE(mp.final_amount, 0)))) FILTER (
            WHERE LOWER(TRIM(COALESCE(mp.payment_status, ''))) = 'refunded'
               OR COALESCE(mp.refund_amount, 0) > 0
        ), 0),

        COUNT(*) FILTER (
            WHERE LOWER(TRIM(COALESCE(mp.payment_status, ''))) IN ('paid', 'partially_refunded')
              AND COALESCE(mp.discount_amount, 0) > 0
        )::bigint,
        COALESCE(SUM(mp.discount_amount) FILTER (
            WHERE LOWER(TRIM(COALESCE(mp.payment_status, ''))) IN ('paid', 'partially_refunded')
              AND COALESCE(mp.discount_amount, 0) > 0
        ), 0)
    INTO
        v_memberships_sold_count,
        v_memberships_sold_revenue,
        v_memberships_sold_gross_rev,
        v_cancelled_memberships_count,
        v_cancelled_memberships_lost_rev,
        v_refunded_memberships_count,
        v_refunded_memberships_amount,
        v_discounted_memberships_count,
        v_discounted_memberships_total_amt
    FROM app.membership_purchases mp
    WHERE mp.company_id = p_company_id
      AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
      AND mp.purchase_date BETWEEN v_start_date AND v_end_date
      AND (p_staff_id IS NULL OR COALESCE(mp.assigned_by_user_id, mp.refunded_by_user_id) = p_staff_id);

    v_net_membership_revenue         := v_memberships_sold_revenue;
    v_memberships_card_gross_revenue := v_memberships_sold_revenue
                                      + v_discounted_memberships_total_amt
                                      + v_refunded_memberships_amount;

    -- Salon-wide Membership net revenue for % share
    SELECT COALESCE(SUM(GREATEST(0, COALESCE(mp.final_amount, 0) - COALESCE(mp.refund_amount, 0))) FILTER (
        WHERE LOWER(TRIM(COALESCE(mp.payment_status, ''))) IN ('paid', 'partially_refunded')
    ), 0)
    INTO v_salon_ms_net_revenue
    FROM app.membership_purchases mp
    WHERE mp.company_id = p_company_id
      AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
      AND mp.purchase_date BETWEEN v_start_date AND v_end_date;

    -- Memberships Ledger
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'purchase_id',       mp.purchase_id,
            'col_purchase_date', TO_CHAR(mp.purchase_date, 'DD Mon YYYY'),
            'col_plan',          COALESCE(NULLIF(TRIM(mp.plan_name), ''), '—'),
            'col_customer',      COALESCE(NULLIF(TRIM(mp.customer_name), ''), '—'),
            'col_duration',      CASE
                                     WHEN COALESCE(mp.duration, 0) > 0
                                     THEN mp.duration::text || ' Months'
                                     ELSE '12 Months'
                                 END,
            'col_expiry_date',   COALESCE(TO_CHAR(mp.expiry_date, 'DD Mon YYYY'), '—'),
            'col_plan_price',    COALESCE(mp.price, mp.final_amount, 0),
            'col_discount',      CASE
                                     WHEN COALESCE(mp.discount_amount, 0) > 0
                                     THEN '-₹' || ROUND(mp.discount_amount)::text ||
                                          CASE WHEN NULLIF(TRIM(mp.discount_name), '') IS NOT NULL
                                               THEN ' (' || TRIM(mp.discount_name) || ')'
                                               ELSE '' END
                                     ELSE '—'
                                 END,
            'col_final',         COALESCE(mp.final_amount, 0),
            'col_payment',       INITCAP(COALESCE(NULLIF(TRIM(mp.payment_method), ''), 'Cash')),
            'col_status',        CASE
                                     WHEN LOWER(TRIM(COALESCE(mp.payment_status, ''))) = 'refunded' THEN 'Refunded'
                                     WHEN LOWER(TRIM(COALESCE(mp.status, ''))) = 'active' THEN 'Active'
                                     WHEN LOWER(TRIM(COALESCE(mp.status, ''))) IN ('expired', 'cancelled', 'canceled') THEN INITCAP(TRIM(mp.status))
                                     ELSE INITCAP(COALESCE(NULLIF(TRIM(mp.status), ''), 'Active'))
                                 END
        )
        ORDER BY mp.purchase_date DESC, mp.created_at DESC
    ), '[]'::jsonb)
    INTO v_ledger_memberships
    FROM app.membership_purchases mp
    WHERE mp.company_id = p_company_id
      AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
      AND mp.purchase_date BETWEEN v_start_date AND v_end_date
      AND (p_staff_id IS NULL OR COALESCE(mp.assigned_by_user_id, mp.refunded_by_user_id) = p_staff_id);

    -- =========================================================================
    -- SECTION 6: MODULE 4 — EXPENSES & LEDGER
    -- =========================================================================
    SELECT
        COALESCE(SUM(COALESCE(e.amount, 0)) FILTER (WHERE p_staff_id IS NULL OR e.staff_id = p_staff_id), 0),
        COUNT(*) FILTER (WHERE p_staff_id IS NULL OR e.staff_id = p_staff_id)::bigint,
        COALESCE(SUM(COALESCE(e.amount, 0)), 0)
    INTO v_total_expenses, v_expense_count, v_salon_total_expenses
    FROM app.expenses e
    WHERE e.company_id = p_company_id
      AND (p_branch_id IS NULL OR e.branch_id = p_branch_id)
      AND e.date BETWEEN v_start_date AND v_end_date
      AND COALESCE(LOWER(TRIM(e.status)), 'active') <> 'deleted';

    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'expense_id',   e.expense_id,
            'date',         TO_CHAR(e.date, 'YYYY-MM-DD'),
            'col_date',     TO_CHAR(e.date, 'DD Mon YYYY'),
            'category',     COALESCE(NULLIF(TRIM(e.category), ''), 'Other'),
            'col_category', COALESCE(NULLIF(TRIM(e.category), ''), 'Other'),
            'notes',        NULLIF(TRIM(COALESCE(e.notes, '')), ''),
            'col_notes',    COALESCE(NULLIF(TRIM(e.notes), ''), '—'),
            'amount',       COALESCE(e.amount, 0),
            'col_amount',   COALESCE(e.amount, 0),
            'col_payment',  '—',
            'status',       LOWER(TRIM(COALESCE(NULLIF(e.status, ''), 'active'))),
            'col_status',   INITCAP(COALESCE(NULLIF(TRIM(e.status), ''), 'active'))
        )
        ORDER BY e.date DESC, e.created_at DESC
    ), '[]'::jsonb)
    INTO v_ledger_expenses
    FROM app.expenses e
    WHERE e.company_id = p_company_id
      AND (p_branch_id IS NULL OR e.branch_id = p_branch_id)
      AND e.date BETWEEN v_start_date AND v_end_date
      AND COALESCE(LOWER(TRIM(e.status)), 'active') <> 'deleted'
      AND (p_staff_id IS NULL OR e.staff_id = p_staff_id);

    -- =========================================================================
    -- SECTION 7: COMBINED TOTALS ACROSS ALL MODULES
    -- =========================================================================
    v_salon_total_net_revenue := v_salon_bk_net_revenue + v_salon_ps_net_revenue + v_salon_ms_net_revenue;

    v_gross_total_revenue    := v_bookings_card_gross_revenue + v_pos_card_gross_revenue + v_memberships_card_gross_revenue;
    v_total_refunds_amount   := v_refunded_bookings_amount + v_total_refunded_sales_amount + v_refunded_memberships_amount;
    v_total_discounts_amount := v_discounted_bookings_total_amount + v_discounted_sales_total_amount + v_discounted_memberships_total_amt;
    v_net_total_revenue      := GREATEST(0, v_net_service_revenue + v_net_products_sales_revenue + v_net_membership_revenue);
    v_total_activities_count := v_completed_bookings_count + v_gross_products_sold_quantity + v_memberships_sold_count;

    -- =========================================================================
    -- SECTION 8: STAFF PERFORMANCE LEADERBOARD (FLEET-WIDE SUMMARY)
    -- =========================================================================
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
            COALESCE(SUM(COALESCE(sale.final_amount, 0)) FILTER (
                WHERE LOWER(TRIM(COALESCE(sale.payment_status, ''))) = 'paid'
            ), 0) AS retail_paid_rev,
            COALESCE(SUM(COALESCE(sale.discount_amount, 0)) FILTER (
                WHERE LOWER(TRIM(COALESCE(sale.payment_status, ''))) = 'paid'
            ), 0) AS disc_amt,
            COALESCE(SUM(ABS(COALESCE(sale.final_amount, 0))) FILTER (
                WHERE LOWER(TRIM(COALESCE(sale.payment_status, ''))) = 'refunded'
            ), 0) AS refund_amt
        FROM app.sales_for_business_transactions sale
        WHERE sale.company_id = p_company_id
          AND (p_branch_id IS NULL OR sale.branch_id = p_branch_id)
          AND sale.created_at::date BETWEEN v_start_date AND v_end_date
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
            'id',                  st.staff_id,
            'name',                st.staff_name,
            'role',                COALESCE(NULLIF(TRIM(st.role_name), ''), 'Staff'),
            'phone',               COALESCE(NULLIF(TRIM(st.phone), ''), '—'),
            'email',               COALESCE(NULLIF(TRIM(st.email), ''), '—'),
            'status',              LOWER(TRIM(COALESCE(NULLIF(st.status, ''), 'active'))),
            'completed_bookings',  st.completed_bookings,
            'service_revenue',     st.service_revenue,
            'retail_sales',        st.retail_sales,
            'retail_units',        st.retail_units,
            'membership_sales',    st.membership_sales,
            'memberships_count',   st.memberships_count,
            'total_revenue',       st.total_revenue,
            'total_discounts',     st.total_discounts,
            'total_refunds',       st.total_refunds,
            'net_revenue',         st.net_revenue,
            'total_expenses',      st.total_expenses,
            'expense_count',       st.expense_count,
            'avg_ticket',          CASE WHEN st.completed_bookings > 0
                                        THEN ROUND(st.service_revenue / st.completed_bookings)
                                        ELSE 0 END
        )
        ORDER BY st.net_revenue DESC, st.staff_name ASC
    ), '[]'::jsonb)
    INTO v_staff_leaderboard
    FROM (
        SELECT
            s.staff_id,
            s.staff_name,
            s.role_name,
            s.phone,
            s.email,
            s.status,
            COALESCE(bk.completed_cnt, 0)::bigint AS completed_bookings,
            COALESCE(bk.serv_rev, 0)              AS service_revenue,
            COALESCE(ps.retail_units, 0)::bigint  AS retail_units,
            GREATEST(0, COALESCE(ps.retail_paid_rev, 0) - COALESCE(ps.refund_amt, 0)) AS retail_sales,
            COALESCE(ms.mem_cnt, 0)::bigint       AS memberships_count,
            COALESCE(ms.mem_rev, 0)               AS membership_sales,
            -- Collected revenue across modules (net of discounts & refunds)
            (
                COALESCE(bk.serv_rev, 0)
                + GREATEST(0, COALESCE(ps.retail_paid_rev, 0) - COALESCE(ps.refund_amt, 0))
                + COALESCE(ms.mem_rev, 0)
            ) AS total_revenue,
            (COALESCE(bk.disc_amt, 0) + COALESCE(ps.disc_amt, 0) + COALESCE(ms.disc_amt, 0)) AS total_discounts,
            (COALESCE(bk.refund_amt, 0) + COALESCE(ps.refund_amt, 0) + COALESCE(ms.refund_amt, 0)) AS total_refunds,
            (
                COALESCE(bk.serv_rev, 0)
                + GREATEST(0, COALESCE(ps.retail_paid_rev, 0) - COALESCE(ps.refund_amt, 0))
                + COALESCE(ms.mem_rev, 0)
            ) AS net_revenue,
            COALESCE(ex.total_expenses, 0)        AS total_expenses,
            COALESCE(ex.expense_count, 0)::bigint AS expense_count
        FROM app.staff s
        LEFT JOIN bk_agg bk ON bk.staff_id = s.staff_id
        LEFT JOIN ps_agg ps ON ps.staff_id = s.staff_id
        LEFT JOIN ms_agg ms ON ms.staff_id = s.staff_id
        LEFT JOIN ex_agg ex ON ex.staff_id = s.staff_id
        WHERE s.company_id = p_company_id
          AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
          AND LOWER(TRIM(COALESCE(s.status, ''))) <> 'deleted'
    ) st;

    -- =========================================================================
    -- SECTION 9: RETURN COMPLETE UNIFIED PAYLOAD
    -- =========================================================================
    RETURN jsonb_build_object(
        -- Scope marker
        'section', CASE WHEN p_staff_id IS NOT NULL THEN 'staff_360' ELSE 'staff_overview' END,

        -- Profile (both Staff 360 and legacy keys)
        'profile',       v_profile,
        'staff_profile', v_staff_profile,

        -- 5 Top Stat Cards (with salon benchmark percentages)
        'spend_kpis', jsonb_build_object(
            'total_revenue',           v_net_total_revenue,
            'total_revenue_share_pct', CASE WHEN v_salon_total_net_revenue > 0
                                            THEN LEAST(100, ROUND((v_net_total_revenue / v_salon_total_net_revenue) * 100, 1))
                                            ELSE 0 END,
            'bookings_revenue',        v_net_service_revenue,
            'bookings_staff_pct',      CASE WHEN v_salon_bk_net_revenue > 0
                                            THEN LEAST(100, ROUND((v_net_service_revenue / v_salon_bk_net_revenue) * 100, 1))
                                            ELSE 0 END,
            'products_revenue',        v_net_products_sales_revenue,
            'products_staff_pct',      CASE WHEN v_salon_ps_net_revenue > 0
                                            THEN LEAST(100, ROUND((v_net_products_sales_revenue / v_salon_ps_net_revenue) * 100, 1))
                                            ELSE 0 END,
            'memberships_revenue',     v_net_membership_revenue,
            'memberships_staff_pct',   CASE WHEN v_salon_ms_net_revenue > 0
                                            THEN LEAST(100, ROUND((v_net_membership_revenue / v_salon_ms_net_revenue) * 100, 1))
                                            ELSE 0 END,
            'total_expenses',          v_total_expenses,
            'expense_count',           v_expense_count,
            'salon_total_expenses',    v_salon_total_expenses,
            'expenses_staff_pct',      CASE WHEN v_salon_total_expenses > 0
                                            THEN LEAST(100, ROUND((v_total_expenses / v_salon_total_expenses) * 100, 1))
                                            ELSE 0 END
        ),

        -- Staff 360 Revenue Breakdown Cards
        'breakdown', jsonb_build_object(
            'bookings', jsonb_build_object(
                'completed_count',          v_completed_bookings_count,
                'completed_revenue',        v_completed_bookings_revenue,
                'completed_gross_revenue',  v_completed_bookings_gross_rev,
                'cancelled_count',          v_cancelled_bookings_count,
                'cancelled_missed_revenue', v_cancelled_bookings_missed_rev,
                'noshow_count',             v_noshow_bookings_count,
                'noshow_missed_revenue',    v_noshow_bookings_missed_rev,
                'refunded_count',           v_refunded_bookings_count,
                'refunded_amount',          v_refunded_bookings_amount,
                'discounted_count',         v_discounted_bookings_count,
                'discounted_amount',        v_discounted_bookings_total_amount,
                'gross_bookings_count',     v_gross_total_bookings_count,
                'gross',                    v_bookings_card_gross_revenue,
                'net',                      v_net_service_revenue
            ),
            'products', jsonb_build_object(
                'sold_units',        v_gross_products_sold_quantity,
                'sold_revenue',      v_paid_pos_final_amount,
                'sold_gross',        v_gross_products_sales_revenue,
                'refunded_count',    v_refunded_sales_count,
                'refunded_units',    v_refunded_products_units,
                'refunded_amount',   v_total_refunded_sales_amount,
                'discounted_sales',  v_discounted_sales_count,
                'discounted_amount', v_discounted_sales_total_amount,
                'gross',             v_pos_card_gross_revenue,
                'net',               v_net_products_sales_revenue
            ),
            'memberships', jsonb_build_object(
                'sold_count',        v_memberships_sold_count,
                'sold_revenue',      v_memberships_sold_revenue,
                'sold_gross',        v_memberships_sold_gross_rev,
                'cancelled_count',   v_cancelled_memberships_count,
                'cancelled_lost',    v_cancelled_memberships_lost_rev,
                'refunded_count',    v_refunded_memberships_count,
                'refunded_amount',   v_refunded_memberships_amount,
                'discounted_count',  v_discounted_memberships_count,
                'discounted_amount', v_discounted_memberships_total_amt,
                'gross',             v_memberships_card_gross_revenue,
                'net',               v_net_membership_revenue
            ),
            'expenses', jsonb_build_object(
                'total_expenses', v_total_expenses,
                'expense_count',  v_expense_count
            )
        ),

        -- Revenue Mix Summary
        'revenue_mix', jsonb_build_object(
            'total',           v_net_total_revenue,
            'bookings_val',    v_net_service_revenue,
            'bookings_pct',    CASE WHEN v_net_total_revenue > 0
                                    THEN ROUND((v_net_service_revenue / v_net_total_revenue) * 100, 1)
                                    ELSE 0 END,
            'products_val',    v_net_products_sales_revenue,
            'products_pct',    CASE WHEN v_net_total_revenue > 0
                                    THEN ROUND((v_net_products_sales_revenue / v_net_total_revenue) * 100, 1)
                                    ELSE 0 END,
            'memberships_val', v_net_membership_revenue,
            'memberships_pct', CASE WHEN v_net_total_revenue > 0
                                    THEN ROUND((v_net_membership_revenue / v_net_total_revenue) * 100, 1)
                                    ELSE 0 END
        ),

        -- 4-Tab Staff Activity Ledger
        'ledger', jsonb_build_object(
            'bookings',    v_ledger_bookings,
            'products',    v_ledger_products,
            'memberships', v_ledger_memberships,
            'expenses',    v_ledger_expenses
        ),

        -- Staff Search Directory
        'staff_directory', v_staff_directory,

        -- Backward-Compatible Multi-Module Contract Keys
        'bookings_module', jsonb_build_object(
            'case_1_completed', jsonb_build_object(
                'completed_bookings_count',         v_completed_bookings_count,
                'completed_bookings_revenue',       v_completed_bookings_revenue,
                'completed_bookings_gross_revenue', v_completed_bookings_gross_rev
            ),
            'case_2_cancelled', jsonb_build_object(
                'cancelled_bookings_count',          v_cancelled_bookings_count,
                'cancelled_bookings_missed_revenue', v_cancelled_bookings_missed_rev
            ),
            'case_3_noshow', jsonb_build_object(
                'noshow_bookings_count',          v_noshow_bookings_count,
                'noshow_bookings_missed_revenue', v_noshow_bookings_missed_rev
            ),
            'case_4_refunded', jsonb_build_object(
                'refunded_bookings_count',  v_refunded_bookings_count,
                'refunded_bookings_amount', v_refunded_bookings_amount
            ),
            'case_5_discounts', jsonb_build_object(
                'discounted_bookings_count',        v_discounted_bookings_count,
                'discounted_bookings_total_amount', v_discounted_bookings_total_amount
            ),
            'case_6_gross', jsonb_build_object(
                'gross_total_bookings_count',   v_gross_total_bookings_count,
                'gross_bookings_revenue',       v_bookings_card_gross_revenue
            ),
            'net_service_revenue', v_net_service_revenue
        ),
        'pos_module', jsonb_build_object(
            'case_1_gross_sales', jsonb_build_object(
                'gross_products_sold_quantity', v_gross_products_sold_quantity,
                'gross_products_sales_revenue', v_gross_products_sales_revenue,
                'paid_products_final_revenue',  v_paid_pos_final_amount
            ),
            'case_2_refunds', jsonb_build_object(
                'refunded_sales_count',         v_refunded_sales_count,
                'refunded_products_quantity',   v_refunded_products_units,
                'total_refunded_sales_amount',  v_total_refunded_sales_amount
            ),
            'case_3_discounts', jsonb_build_object(
                'discounted_sales_count',        v_discounted_sales_count,
                'discounted_sales_total_amount', v_discounted_sales_total_amount
            ),
            'case_4_net_revenue', jsonb_build_object(
                'net_products_sales_revenue', v_net_products_sales_revenue
            )
        ),
        'memberships_module', jsonb_build_object(
            'case_1_assigned', jsonb_build_object(
                'memberships_sold_count',         v_memberships_sold_count,
                'memberships_sold_revenue',       v_memberships_sold_revenue,
                'memberships_sold_gross_revenue', v_memberships_sold_gross_rev
            ),
            'case_2_cancelled', jsonb_build_object(
                'cancelled_memberships_count',        v_cancelled_memberships_count,
                'cancelled_memberships_lost_revenue', v_cancelled_memberships_lost_rev
            ),
            'case_3_refunded', jsonb_build_object(
                'refunded_memberships_count',  v_refunded_memberships_count,
                'refunded_memberships_amount', v_refunded_memberships_amount
            ),
            'case_4_discounts', jsonb_build_object(
                'discounted_memberships_count',        v_discounted_memberships_count,
                'discounted_memberships_total_amount', v_discounted_memberships_total_amt
            ),
            'net_membership_revenue', v_net_membership_revenue
        ),
        'expenses_module', jsonb_build_object(
            'total_expenses', v_total_expenses,
            'expense_count',  v_expense_count
        ),
        'totals_across_modules', jsonb_build_object(
            'gross_total_revenue',    v_gross_total_revenue,
            'total_refunds_amount',   v_total_refunds_amount,
            'total_discounts_amount', v_total_discounts_amount,
            'net_total_revenue',      v_net_total_revenue,
            'total_activities_count', v_total_activities_count,
            'total_expenses',         v_total_expenses,
            'net_after_expenses',     (v_net_total_revenue - v_total_expenses)
        ),
        'ratios', jsonb_build_object(
            'appointment_fulfillment_rate', CASE WHEN v_gross_total_bookings_count > 0
                                                 THEN ROUND((v_completed_bookings_count::numeric / v_gross_total_bookings_count) * 100, 1)::text || '%'
                                                 ELSE '0%' END,
            'retail_multiplier',            CASE WHEN v_completed_bookings_count > 0
                                                 THEN ROUND(v_gross_products_sold_quantity::numeric / v_completed_bookings_count, 2)
                                                 ELSE 0 END,
            'membership_conversion_rate',   CASE WHEN v_completed_bookings_count > 0
                                                 THEN ROUND((v_memberships_sold_count::numeric / v_completed_bookings_count) * 100, 1)::text || '%'
                                                 ELSE '0%' END,
            'avg_service_ticket',           CASE WHEN v_completed_bookings_count > 0
                                                 THEN ROUND(v_completed_bookings_revenue / v_completed_bookings_count)
                                                 ELSE 0 END,
            'discount_margin_erosion_pct',  CASE WHEN v_gross_total_revenue > 0
                                                 THEN ROUND((v_total_discounts_amount / v_gross_total_revenue) * 100, 1)::text || '%'
                                                 ELSE '0%' END
        ),
        'staff_leaderboard', v_staff_leaderboard
    );
END;
$function$;
