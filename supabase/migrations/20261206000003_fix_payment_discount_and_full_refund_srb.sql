-- Migration: 20261206000003_fix_payment_discount_and_full_refund_srb
-- Purpose:   Append-only surgical fix for payment discount structure & full-refund enforcement:
--            1. app.process_booking_payment_atomic:
--               - Preserve allocated_revenue immutably as original gross attribution.
--               - Store allocated_discount and net_allocated_revenue (= allocated_revenue - allocated_discount)
--                 for ALL settled bookings (populating allocated_discount = 0 and
--                 net_allocated_revenue = allocated_revenue on zero-discount payments too).
--               - Strip deprecated gross_allocated_revenue / discount_allocated keys if present.
--               - Reconcile SUM(allocated_revenue) = total_price, SUM(allocated_discount) = v_verified_discount,
--                 and SUM(net_allocated_revenue) = v_final in integer paise/cents.
--            2. app.process_booking_refund_atomic:
--               - Do NOT clear bfbt.staff_revenue_breakdown on refund; preserve full history
--                 (allocated_revenue, allocated_discount, net_allocated_revenue).
--               - Compute authoritative captured/refundable amount from actual net payments
--                 minus prior refunds (accounting for discounts), never blindly using gross price.
--               - Strictly enforce no-partial-refund, no-excessive-refund, and duplicate-refund
--                 guards at the database level.
-- Notes:     Preserves exact signatures, defaults, return types, SECURITY DEFINER, owners,
--            search_path, ACLs, public.* wrappers, and protection locks.

-- =============================================================================
-- 0. SANCTIONED UNLOCK (re-locked cleanly at end of migration)
-- =============================================================================
SELECT protection.unlock_object(
    'process_booking_payment_atomic',
    'Fix bfbt.staff_revenue_breakdown discount fields (allocated_revenue immutable, allocated_discount, net_allocated_revenue)'
);
SELECT protection.unlock_object(
    'process_booking_refund_atomic',
    'Preserve bfbt.staff_revenue_breakdown history on refund and enforce strict full-refund validation'
);

-- =============================================================================
-- 1. UPDATE app.process_booking_payment_atomic
-- =============================================================================
CREATE OR REPLACE FUNCTION app.process_booking_payment_atomic(
    p_booking_id      uuid,
    p_payment_method  text,
    p_discount_type   text    DEFAULT NULL::text,
    p_discount_name   text    DEFAULT NULL::text,
    p_discount_amount numeric DEFAULT NULL::numeric,
    p_final_amount    numeric DEFAULT NULL::numeric,
    p_notes           text    DEFAULT NULL::text,
    p_discount_id     uuid    DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_total_price             numeric;
    v_final                   numeric;
    v_customer_id             uuid;
    v_company_id              uuid;
    v_branch_id               uuid;
    v_payment_id              uuid;
    v_discount_id             uuid    := p_discount_id;
    v_discount_name           text    := p_discount_name;
    v_verified_discount       numeric := 0;
    v_staff_id_text           text;
    v_staff_id_uuid           uuid;
    v_staff_name              text;
    v_booking_status          text;
    v_payment_status          text;
    v_staff_revenue_breakdown jsonb;
    v_updated_srb             jsonb;
    v_discount_cents          bigint;
    v_total_alloc_cents       bigint;
    v_check_gross_cents       bigint;
    v_check_disc_cents        bigint;
    v_check_net_cents         bigint;
    v_clean_method            text;
    v_disc_result             jsonb;
    v_rows_updated            integer;
BEGIN
    -- =========================================================================
    -- SECTION 1: SECURITY & AUTH GATES (The Vault Door)
    -- =========================================================================
    IF p_booking_id IS NULL THEN
        RAISE EXCEPTION 'booking_id is required.';
    END IF;

    -- Fetch summary record to resolve tenant context & lock row
    SELECT total_price, customer_id, company_id, branch_id, staff_id::text, staff_name, booking_status, payment_status, staff_revenue_breakdown
    INTO   v_total_price, v_customer_id, v_company_id, v_branch_id, v_staff_id_text, v_staff_name, v_booking_status, v_payment_status, v_staff_revenue_breakdown
    FROM   app.bookings_for_business_transaction
    WHERE  booking_id = p_booking_id
    FOR UPDATE;

    IF v_total_price IS NULL THEN
        RAISE EXCEPTION 'Booking % not found.', p_booking_id;
    END IF;

    -- Gate 1: Tenant check
    IF NOT shared.verify_tenant_access(v_company_id, v_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Access to company % / branch % denied.', v_company_id, v_branch_id;
    END IF;

    -- Gate 2: Subscription, Permission & Plan Feature
    PERFORM shared.check_subscription(v_company_id);
    PERFORM shared.check_permission(v_company_id, 'collect_payment');
    PERFORM shared.check_plan_feature(v_company_id, 'bookings_management');

    -- Lifecycle guards
    IF LOWER(COALESCE(v_payment_status, '')) = 'paid' THEN
        RAISE EXCEPTION 'Booking % has already been paid.', p_booking_id;
    END IF;

    IF LOWER(COALESCE(v_payment_status, '')) = 'refunded' THEN
        RAISE EXCEPTION 'Booking % has already been refunded.', p_booking_id;
    END IF;

    IF LOWER(COALESCE(v_booking_status, '')) = 'cancelled' THEN
        RAISE EXCEPTION 'Cannot process payment for a cancelled booking.';
    END IF;

    -- Normalize and validate payment method (cash, upi, card only)
    v_clean_method := LOWER(COALESCE(NULLIF(TRIM(p_payment_method), ''), 'cash'));
    IF v_clean_method NOT IN ('cash', 'upi', 'card') THEN
        RAISE EXCEPTION 'Invalid payment method: "%". Accepted methods are cash, upi, card.', v_clean_method;
    END IF;

    -- Resolve primary staff UUID for audit log
    BEGIN
        v_staff_id_uuid := TRIM(SPLIT_PART(v_staff_id_text, ',', 1))::uuid;
    EXCEPTION WHEN OTHERS THEN
        v_staff_id_uuid := NULL;
    END;

    -- =========================================================================
    -- SECTION 2: CORE PAYMENT SETTLEMENT (The 4 Steps)
    -- =========================================================================

    -- Centralized Discount Delegation to app.validate_discount
    IF p_discount_type IS NOT NULL AND LOWER(TRIM(p_discount_type)) NOT IN ('', 'none') THEN
        IF LOWER(TRIM(p_discount_type)) IN ('coupon', 'membership', 'offer') THEN
            -- Call Centralized Validator:
            -- For membership, pass v_discount_id UUID so validation matches app.membership_purchases by ID.
            v_disc_result := app.validate_discount(
                p_company_id      => v_company_id,
                p_branch_id       => v_branch_id,
                p_discount_type   => LOWER(TRIM(p_discount_type)),
                p_code_or_id      => CASE
                                         WHEN LOWER(TRIM(p_discount_type)) = 'membership' THEN COALESCE(v_discount_id::text, '')
                                         WHEN LOWER(TRIM(p_discount_type)) = 'offer' THEN COALESCE(v_discount_id::text, v_discount_name)
                                         ELSE COALESCE(v_discount_name, v_discount_id::text)
                                     END,
                p_bill_amount     => v_total_price,
                p_customer_id     => v_customer_id,
                p_applicable_type => 'service'
            );

            IF NOT (v_disc_result->>'valid')::boolean THEN
                RAISE EXCEPTION 'Discount rejected: %', v_disc_result->>'reason';
            END IF;

            v_verified_discount := COALESCE((v_disc_result->>'discount_amount')::numeric, 0);
            v_discount_id       := NULLIF(v_disc_result->>'discount_id', '')::uuid;
            v_discount_name     := COALESCE(v_disc_result->>'discount_name', v_discount_name);

        ELSIF LOWER(TRIM(p_discount_type)) IN ('manual', 'custom') THEN
            -- Staff manual override (capped to total price)
            v_verified_discount := COALESCE(p_discount_amount, 0);
        ELSE
            RAISE EXCEPTION 'Unknown or unsupported discount type: "%".', p_discount_type;
        END IF;
    END IF;

    -- Clamp discount between 0 and bill total
    v_verified_discount := LEAST(v_total_price, GREATEST(0, v_verified_discount));
    -- Round to nearest integer so server always produces a round figure,
    -- matching the client's Math.round() and preventing amount mismatch errors.
    v_verified_discount := ROUND(v_verified_discount, 0);
    v_final := v_total_price - v_verified_discount;

    -- Validate client final amount matches server calculation
    IF p_final_amount IS NOT NULL AND ABS(p_final_amount - v_final) > 0.01 THEN
        RAISE EXCEPTION 'Payment amount mismatch: server calculated ₹%, client received ₹%.', v_final, p_final_amount;
    END IF;

    -- Populate immutable gross allocated_revenue + allocated_discount + net_allocated_revenue
    -- consistently for both zero-discount and discounted payments.
    v_updated_srb := v_staff_revenue_breakdown;
    IF v_staff_revenue_breakdown IS NOT NULL
       AND jsonb_typeof(v_staff_revenue_breakdown) = 'array'
       AND jsonb_array_length(v_staff_revenue_breakdown) > 0 THEN

        SELECT COALESCE(SUM(ROUND(GREATEST(0::numeric, COALESCE((el->>'allocated_revenue')::numeric, 0)) * 100)::bigint), 0)::bigint
        INTO v_total_alloc_cents
        FROM jsonb_array_elements(v_staff_revenue_breakdown) AS el;

        v_discount_cents := LEAST(v_total_alloc_cents, ROUND(v_verified_discount * 100)::bigint);

        WITH srb_rows AS (
            SELECT
                t.ord::integer AS idx,
                (t.el - 'gross_allocated_revenue' - 'discount_allocated') AS clean_el,
                ROUND(GREATEST(0::numeric, COALESCE((t.el->>'allocated_revenue')::numeric, 0)) * 100)::bigint AS gross_cents
            FROM jsonb_array_elements(v_staff_revenue_breakdown) WITH ORDINALITY AS t(el, ord)
        ),
        srb_calc AS (
            SELECT
                r.idx,
                r.clean_el,
                r.gross_cents,
                CASE
                    WHEN v_discount_cents > 0 AND v_total_alloc_cents > 0 THEN
                        TRUNC((v_discount_cents::numeric * r.gross_cents::numeric) / v_total_alloc_cents::numeric)::bigint
                    ELSE 0::bigint
                END AS base_disc_cents,
                ROW_NUMBER() OVER (
                    ORDER BY
                        CASE
                            WHEN v_discount_cents > 0 AND v_total_alloc_cents > 0 THEN
                                MOD((v_discount_cents::numeric * r.gross_cents::numeric), v_total_alloc_cents::numeric)
                            ELSE 0::numeric
                        END DESC,
                        r.idx ASC
                ) AS rem_rank
            FROM srb_rows r
        ),
        srb_final AS (
            SELECT
                c.idx,
                c.clean_el,
                c.gross_cents,
                CASE
                    WHEN v_discount_cents > 0 AND v_total_alloc_cents > 0 THEN
                        (
                            c.base_disc_cents + CASE
                                WHEN c.rem_rank <= (v_discount_cents - SUM(c.base_disc_cents) OVER ()) THEN 1
                                ELSE 0
                            END
                        )::bigint
                    ELSE 0::bigint
                END AS disc_cents
            FROM srb_calc c
        )
        SELECT jsonb_agg(
            f.clean_el || jsonb_build_object(
                'allocated_discount',    ROUND(f.disc_cents / 100.0, 2),
                'net_allocated_revenue', ROUND((f.gross_cents - f.disc_cents) / 100.0, 2)
            )
            ORDER BY f.idx
        )
        INTO v_updated_srb
        FROM srb_final f;

        -- Explicit reconciliation verification against authoritative payment totals
        SELECT
            COALESCE(SUM(ROUND(COALESCE((el->>'allocated_revenue')::numeric, 0) * 100)::bigint), 0)::bigint,
            COALESCE(SUM(ROUND(COALESCE((el->>'allocated_discount')::numeric, 0) * 100)::bigint), 0)::bigint,
            COALESCE(SUM(ROUND(COALESCE((el->>'net_allocated_revenue')::numeric, 0) * 100)::bigint), 0)::bigint
        INTO v_check_gross_cents, v_check_disc_cents, v_check_net_cents
        FROM jsonb_array_elements(v_updated_srb) AS el;

        IF v_check_gross_cents <> ROUND(v_total_price * 100)::bigint
           OR v_check_disc_cents <> ROUND(v_verified_discount * 100)::bigint
           OR v_check_net_cents <> ROUND(v_final * 100)::bigint THEN
            RAISE EXCEPTION 'Staff revenue breakdown reconciliation failed (gross=% vs %, discount=% vs %, net=% vs %).',
                ROUND(v_check_gross_cents / 100.0, 2), v_total_price,
                ROUND(v_check_disc_cents / 100.0, 2), v_verified_discount,
                ROUND(v_check_net_cents / 100.0, 2), v_final;
        END IF;
    END IF;

    -- Step 1: Update app.bookings with row count check
    UPDATE app.bookings
    SET payment_status = 'paid',
        updated_at     = NOW()
    WHERE booking_id = p_booking_id;

    GET DIAGNOSTICS v_rows_updated = ROW_COUNT;
    IF v_rows_updated = 0 THEN
        RAISE EXCEPTION 'Failed to update booking line items for booking %.', p_booking_id;
    END IF;

    -- Step 2: Update app.bookings_for_business_transaction with payment_method, totals & breakdown
    UPDATE app.bookings_for_business_transaction
    SET payment_status          = 'paid',
        payment_method          = v_clean_method,
        discount_type           = CASE WHEN v_verified_discount > 0 THEN p_discount_type ELSE NULL END,
        discount_name           = CASE WHEN v_verified_discount > 0 THEN v_discount_name ELSE NULL END,
        discount_amount         = CASE WHEN v_verified_discount > 0 THEN v_verified_discount ELSE 0 END,
        final_amount            = v_final,
        staff_revenue_breakdown = v_updated_srb,
        updated_at              = NOW()
    WHERE booking_id = p_booking_id;

    GET DIAGNOSTICS v_rows_updated = ROW_COUNT;
    IF v_rows_updated = 0 THEN
        RAISE EXCEPTION 'Failed to update booking summary for booking %.', p_booking_id;
    END IF;

    -- Step 3: Transition app.business_transactions from 'created' to 'paid'
    UPDATE app.business_transactions
    SET status          = 'paid',
        payment_method  = v_clean_method,
        paid_at         = NOW(),
        amount          = v_total_price,
        discount_type   = CASE WHEN v_verified_discount > 0 THEN p_discount_type ELSE NULL END,
        discount_name   = CASE WHEN v_verified_discount > 0 THEN v_discount_name ELSE NULL END,
        discount_amount = CASE WHEN v_verified_discount > 0 THEN v_verified_discount ELSE 0 END,
        final_amount    = v_final,
        notes           = COALESCE(p_notes, notes),
        updated_at      = NOW()
    WHERE reference_id   = p_booking_id
      AND reference_type = 'booking'
      AND status         = 'created'
    RETURNING payment_id INTO v_payment_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No open transaction found for booking: %. It may already be paid or cancelled.', p_booking_id;
    END IF;

    -- Step 4: Record discount usage in app.discount_usages (ONLY if discount was applied)
    IF v_verified_discount > 0 THEN
        INSERT INTO app.discount_usages (
            id, company_id, branch_id, customer_id, staff_id, staff_name,
            reference_type, reference_id, payment_id,
            discount_type, discount_id, membership_plan_id, discount_name, discount_amount,
            status, used_at, created_at, updated_at
        ) VALUES (
            gen_random_uuid(), v_company_id, v_branch_id, v_customer_id, v_staff_id_uuid, v_staff_name,
            'booking', p_booking_id, v_payment_id,
            p_discount_type, v_discount_id,
            CASE WHEN LOWER(p_discount_type) = 'membership' THEN v_discount_id ELSE NULL END,
            v_discount_name, v_verified_discount,
            'applied', NOW(), NOW(), NOW()
        );
    END IF;

    RETURN jsonb_build_object(
        'success',        true,
        'booking_id',     p_booking_id,
        'payment_id',     v_payment_id,
        'total_price',    v_total_price,
        'discount',       v_verified_discount,
        'final_amount',   v_final,
        'payment_method', v_clean_method
    );
END;
$function$;


-- =============================================================================
-- 2. UPDATE app.process_booking_refund_atomic
--    - Enforce strict full-refund-only & duplicate-refund DB validation
--    - Derive authoritative refundable amount from net captured payments minus
--      prior refunds (accounting for discounts)
--    - Preserve staff_revenue_breakdown history on bfbt (do NOT clear to NULL)
-- =============================================================================
CREATE OR REPLACE FUNCTION app.process_booking_refund_atomic(
    p_booking_id    uuid,
    p_refund_reason text    DEFAULT NULL::text,
    p_refund_notes  text    DEFAULT NULL::text,
    p_refund_method text    DEFAULT 'cash'::text,
    p_company_id    uuid    DEFAULT NULL::uuid,
    p_branch_id     uuid    DEFAULT NULL::uuid,
    p_refund_amount numeric DEFAULT NULL::numeric
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_booking             record;
    v_paid_record         record;
    v_refund_id           uuid := gen_random_uuid();
    v_company_id          uuid;
    v_branch_id           uuid;
    v_paid_tx_count       integer := 0;
    v_total_paid_tx       numeric := 0;
    v_refunded_tx_count   integer := 0;
    v_total_refunded_tx   numeric := 0;
    v_captured_amount     numeric := 0;
    v_refundable_amount   numeric := 0;
    v_refundable_cents    bigint  := 0;
    v_req_refund_cents    bigint  := 0;
    v_refund_amount       numeric;
    v_orig_method         text;
    v_clean_method        text;
    v_rows_updated        integer;
BEGIN
    -- =========================================================================
    -- SECTION 1: SECURITY & AUTH GATES (The Vault Door)
    -- =========================================================================
    IF p_booking_id IS NULL THEN
        RAISE EXCEPTION 'booking_id is required.';
    END IF;

    -- Fetch booking summary to resolve tenant context & lock row
    SELECT * INTO v_booking
    FROM app.bookings_for_business_transaction
    WHERE booking_id = p_booking_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Booking % not found.', p_booking_id;
    END IF;

    v_company_id := COALESCE(p_company_id, v_booking.company_id);
    v_branch_id  := COALESCE(p_branch_id, v_booking.branch_id);

    IF p_company_id IS NOT NULL AND p_company_id <> v_booking.company_id THEN
        RAISE EXCEPTION 'Company ID mismatch for booking %.', p_booking_id;
    END IF;

    -- Gate 1: Tenant Isolation
    IF NOT shared.verify_tenant_access(v_company_id, v_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Access to company % / branch % denied.', v_company_id, v_branch_id;
    END IF;

    -- Gate 2: Subscription Check
    PERFORM shared.check_subscription(v_company_id);

    -- Gate 3: Permission Check (booking_refund)
    PERFORM shared.check_permission(v_company_id, 'booking_refund');

    -- Gate 4: Plan Feature Check (bookings_management)
    PERFORM shared.check_plan_feature(v_company_id, 'bookings_management');

    -- =========================================================================
    -- SECTION 2: CORE LOGIC (Guards + 4 Atomic Steps)
    -- =========================================================================

    -- Guard 1: Check if booking summary is already refunded
    IF LOWER(COALESCE(v_booking.payment_status, '')) = 'refunded' THEN
        RAISE EXCEPTION 'Booking % has already been refunded.', p_booking_id;
    END IF;

    -- Aggregate captured paid vs prior refunded ledger rows (accounting for discounts)
    SELECT
        COUNT(*) FILTER (WHERE LOWER(COALESCE(bt.status, '')) = 'paid')::integer,
        COALESCE(SUM(
            COALESCE(
                bt.final_amount,
                CASE WHEN bt.amount IS NOT NULL THEN GREATEST(0, bt.amount - COALESCE(bt.discount_amount, 0)) ELSE NULL END,
                0
            )
        ) FILTER (WHERE LOWER(COALESCE(bt.status, '')) = 'paid'), 0),
        COUNT(*) FILTER (WHERE LOWER(COALESCE(bt.status, '')) = 'refunded')::integer,
        COALESCE(SUM(
            COALESCE(bt.final_amount, bt.amount, 0)
        ) FILTER (WHERE LOWER(COALESCE(bt.status, '')) = 'refunded'), 0)
    INTO v_paid_tx_count, v_total_paid_tx, v_refunded_tx_count, v_total_refunded_tx
    FROM app.business_transactions bt
    WHERE bt.reference_id   = p_booking_id
      AND bt.reference_type = 'booking';

    -- Guard 2: Reject duplicate refund if a refund row already exists in business_transactions
    IF v_refunded_tx_count > 0 OR v_total_refunded_tx > 0 THEN
        RAISE EXCEPTION 'Booking % has already been refunded.', p_booking_id;
    END IF;

    -- Locate latest paid transaction record for metadata inheritance
    SELECT * INTO v_paid_record
    FROM app.business_transactions
    WHERE reference_id   = p_booking_id
      AND reference_type = 'booking'
      AND status         = 'paid'
    ORDER BY created_at DESC
    LIMIT 1;

    -- Guard 3: Enforce paid state across ledger & booking summary
    IF v_paid_tx_count = 0 AND LOWER(COALESCE(v_booking.payment_status, '')) <> 'paid' THEN
        RAISE EXCEPTION 'No paid transaction found for booking: %. Only paid bookings can be refunded.', p_booking_id;
    END IF;

    IF LOWER(COALESCE(v_booking.payment_status, '')) <> 'paid' THEN
        RAISE EXCEPTION 'Booking % is not in paid status (current status: %). Only paid bookings can be refunded.',
            p_booking_id, COALESCE(v_booking.payment_status, 'unknown');
    END IF;

    -- Authoritative captured/refundable amount: actual captured net payment minus prior refunds,
    -- falling back safely to discounted bfbt.final_amount (or total_price - discount_amount) only if no bt paid row exists.
    v_captured_amount := CASE
        WHEN v_paid_tx_count > 0 THEN v_total_paid_tx
        ELSE COALESCE(
            v_booking.final_amount,
            CASE WHEN v_booking.total_price IS NOT NULL THEN GREATEST(0, v_booking.total_price - COALESCE(v_booking.discount_amount, 0)) ELSE NULL END,
            0
        )
    END;

    v_refundable_amount := GREATEST(0, v_captured_amount - v_total_refunded_tx);
    v_refundable_cents  := ROUND(v_refundable_amount * 100)::bigint;

    IF v_refundable_cents <= 0 THEN
        RAISE EXCEPTION 'No refundable payment balance remains for booking %.', p_booking_id;
    END IF;

    -- Strict full-refund enforcement: reject non-positive, partial, and excessive refund requests
    IF p_refund_amount IS NOT NULL THEN
        v_req_refund_cents := ROUND(p_refund_amount * 100)::bigint;

        IF p_refund_amount <= 0 OR v_req_refund_cents <= 0 THEN
            RAISE EXCEPTION 'Refund amount must be greater than zero.';
        END IF;
        IF v_req_refund_cents < v_refundable_cents THEN
            RAISE EXCEPTION 'Partial refunds are not allowed: requested amount (%) is less than full refundable amount (%).',
                p_refund_amount, v_refundable_amount;
        END IF;
        IF v_req_refund_cents > v_refundable_cents THEN
            RAISE EXCEPTION 'Refund amount (%) exceeds full refundable amount (%).',
                p_refund_amount, v_refundable_amount;
        END IF;
    END IF;

    v_refund_amount := v_refundable_amount;

    -- Preserve original payment method on summary row & sanitize refund method
    v_orig_method := LOWER(COALESCE(NULLIF(TRIM(v_booking.payment_method), ''), NULLIF(TRIM(v_paid_record.payment_method), ''), 'cash'));
    IF v_orig_method NOT IN ('cash', 'card', 'upi', 'other') THEN
        v_orig_method := 'other';
    END IF;

    v_clean_method := LOWER(COALESCE(NULLIF(TRIM(p_refund_method), ''), v_orig_method, 'cash'));
    IF v_clean_method NOT IN ('cash', 'card', 'upi', 'other') THEN
        v_clean_method := 'cash';
    END IF;

    -- 1. Insert refund record into app.business_transactions (audit compatibility)
    INSERT INTO app.business_transactions (
        payment_id, company_id, branch_id,
        reference_id, reference_type,
        amount, currency, payment_method, status, notes,
        created_by,
        discount_type, discount_name, discount_amount,
        final_amount, paid_at, created_at, updated_at
    ) VALUES (
        v_refund_id,
        COALESCE(v_paid_record.company_id, v_company_id), COALESCE(v_paid_record.branch_id, v_branch_id),
        p_booking_id, 'booking',
        v_refund_amount, COALESCE(v_paid_record.currency, 'INR'),
        v_clean_method,
        'refunded',
        COALESCE(p_refund_notes, p_refund_reason, 'Booking refund processed'),
        auth.uid(),
        COALESCE(v_paid_record.discount_type, v_booking.discount_type),
        COALESCE(v_paid_record.discount_name, v_booking.discount_name),
        COALESCE(v_paid_record.discount_amount, v_booking.discount_amount),
        v_refund_amount, NOW(), NOW(), NOW()
    );

    -- 2. Update summary row in app.bookings_for_business_transaction
    --    Preserves booking_status, original payment_method, and original staff_revenue_breakdown history.
    UPDATE app.bookings_for_business_transaction
    SET
        payment_status = 'refunded',
        payment_method = v_orig_method,
        refund_method  = v_clean_method,
        updated_at     = NOW()
    WHERE booking_id = p_booking_id;

    GET DIAGNOSTICS v_rows_updated = ROW_COUNT;
    IF v_rows_updated = 0 THEN
        RAISE EXCEPTION 'Failed to update booking summary for booking %.', p_booking_id;
    END IF;

    -- 3. Update all service line items in app.bookings (preserves booking_status)
    UPDATE app.bookings
    SET
        payment_status = 'refunded',
        updated_at     = NOW()
    WHERE booking_id = p_booking_id;

    GET DIAGNOSTICS v_rows_updated = ROW_COUNT;
    IF v_rows_updated = 0 THEN
        RAISE EXCEPTION 'Failed to update booking service items for booking %.', p_booking_id;
    END IF;

    -- 4. Reverse discount usage (if any)
    UPDATE app.discount_usages
    SET
        status          = 'reversed',
        reversal_amount = discount_amount,
        reversed_at     = NOW(),
        reversal_reason = COALESCE(p_refund_notes, p_refund_reason, 'Booking refunded'),
        updated_at      = NOW()
    WHERE reference_id   = p_booking_id
      AND reference_type = 'booking'
      AND status         = 'applied';

    RETURN jsonb_build_object(
        'success',        true,
        'booking_id',     p_booking_id,
        'refund_id',      v_refund_id,
        'refund_amount',  v_refund_amount,
        'payment_status', 'refunded',
        'payment_method', v_orig_method,
        'refund_method',  v_clean_method,
        'booking_status', v_booking.booking_status,
        'message',        format('Refund of %s successfully processed for booking %s', v_refund_amount, p_booking_id)
    );
END;
$function$;

-- =============================================================================
-- 3. RE-LOCK PROTECTED FUNCTIONS
-- =============================================================================
SELECT protection.lock_object('process_booking_payment_atomic');
SELECT protection.lock_object('process_booking_refund_atomic');
