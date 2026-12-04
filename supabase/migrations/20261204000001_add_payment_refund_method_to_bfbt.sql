-- Migration: 20261204000001_add_payment_refund_method_to_bfbt
-- Purpose:   1. Add `payment_method` and `refund_method` columns (plus CHECK constraints)
--               to `app.bookings_for_business_transaction`.
--            2. Backfill historical rows cleanly from `app.business_transactions`
--               without triggering `payment_status` update triggers.
--            3. Add composite date-range indexes on `sales_for_business_transactions`
--               and `membership_purchases` to keep reporting queries fast.
--            4. Update `app.process_booking_payment_atomic`,
--               `app.process_booking_refund_atomic`, and `app.get_bookings_report_data`
--               so bookings now persist & expose payment_method and refund_method natively
--               (allowing Financial & Bookings reports to bypass `app.business_transactions`).

-- =============================================================================
-- 1. SCHEMA CHANGES ON app.bookings_for_business_transaction
-- =============================================================================
ALTER TABLE app.bookings_for_business_transaction
    ADD COLUMN IF NOT EXISTS payment_method text DEFAULT NULL,
    ADD COLUMN IF NOT EXISTS refund_method  text DEFAULT NULL;

-- Backfill historical paid/refunded rows from app.business_transactions.
-- NOTE: Only touches payment_method & refund_method (does NOT modify payment_status,
-- so customer total_spent AFTER UPDATE OF payment_status triggers do not misfire).
UPDATE app.bookings_for_business_transaction b
SET
    payment_method = COALESCE(
        b.payment_method,
        (
            SELECT CASE
                       WHEN LOWER(TRIM(bt.payment_method)) IN ('cash', 'upi', 'card', 'other')
                       THEN LOWER(TRIM(bt.payment_method))
                       WHEN NULLIF(TRIM(bt.payment_method), '') IS NOT NULL
                       THEN 'other'
                       ELSE NULL
                   END
            FROM app.business_transactions bt
            WHERE bt.reference_type = 'booking'
              AND bt.reference_id   = b.booking_id
              AND LOWER(TRIM(COALESCE(bt.status, ''))) = 'paid'
            ORDER BY bt.created_at DESC NULLS LAST
            LIMIT 1
        )
    ),
    refund_method = CASE
        WHEN LOWER(TRIM(COALESCE(b.payment_status, ''))) = 'refunded' THEN COALESCE(
            b.refund_method,
            (
                SELECT CASE
                           WHEN LOWER(TRIM(bt.payment_method)) IN ('cash', 'upi', 'card', 'other')
                           THEN LOWER(TRIM(bt.payment_method))
                           WHEN NULLIF(TRIM(bt.payment_method), '') IS NOT NULL
                           THEN 'other'
                           ELSE NULL
                       END
                FROM app.business_transactions bt
                WHERE bt.reference_type = 'booking'
                  AND bt.reference_id   = b.booking_id
                  AND LOWER(TRIM(COALESCE(bt.status, ''))) = 'refunded'
                ORDER BY bt.created_at DESC NULLS LAST
                LIMIT 1
            )
        )
        ELSE b.refund_method
    END
WHERE LOWER(TRIM(COALESCE(b.payment_status, ''))) IN ('paid', 'refunded');

-- Idempotent CHECK constraints (PostgreSQL does not support ADD CONSTRAINT IF NOT EXISTS)
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint
        WHERE conname  = 'chk_bfbt_payment_method'
          AND conrelid = 'app.bookings_for_business_transaction'::regclass
    ) THEN
        ALTER TABLE app.bookings_for_business_transaction
            ADD CONSTRAINT chk_bfbt_payment_method
            CHECK (payment_method IS NULL OR payment_method IN ('cash', 'upi', 'card', 'other'));
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint
        WHERE conname  = 'chk_bfbt_refund_method'
          AND conrelid = 'app.bookings_for_business_transaction'::regclass
    ) THEN
        ALTER TABLE app.bookings_for_business_transaction
            ADD CONSTRAINT chk_bfbt_refund_method
            CHECK (refund_method IS NULL OR refund_method IN ('cash', 'upi', 'card', 'other'));
    END IF;
END $$;

-- =============================================================================
-- 2. SUPPORTING COMPOSITE INDEXES FOR FINANCIAL REPORTING QUERIES
-- =============================================================================
CREATE INDEX IF NOT EXISTS idx_sfbt_company_created
    ON app.sales_for_business_transactions USING btree (company_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_mp_company_purchase_date
    ON app.membership_purchases USING btree (company_id, purchase_date DESC, branch_id);


-- =============================================================================
-- 3. UPDATE app.process_booking_payment_atomic (persists payment_method on bfbt)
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
    v_total_price       numeric;
    v_final             numeric;
    v_customer_id       uuid;
    v_company_id        uuid;
    v_branch_id         uuid;
    v_payment_id        uuid;
    v_discount_id       uuid    := p_discount_id;
    v_discount_name     text    := p_discount_name;
    v_verified_discount numeric := 0;
    v_staff_id_text     text;
    v_staff_id_uuid     uuid;
    v_staff_name        text;
    v_booking_status    text;
    v_payment_status    text;
    v_clean_method      text;
    v_disc_result       jsonb;
    v_rows_updated      integer;
BEGIN
    -- =========================================================================
    -- SECTION 1: SECURITY & AUTH GATES (The Vault Door)
    -- =========================================================================
    IF p_booking_id IS NULL THEN
        RAISE EXCEPTION 'booking_id is required.';
    END IF;

    -- Fetch summary record to resolve tenant context
    SELECT total_price, customer_id, company_id, branch_id, staff_id::text, staff_name, booking_status, payment_status
    INTO   v_total_price, v_customer_id, v_company_id, v_branch_id, v_staff_id_text, v_staff_name, v_booking_status, v_payment_status
    FROM   app.bookings_for_business_transaction
    WHERE  booking_id = p_booking_id;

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

    -- Step 1: Update app.bookings with row count check
    UPDATE app.bookings
    SET payment_status = 'paid',
        updated_at     = NOW()
    WHERE booking_id = p_booking_id;

    GET DIAGNOSTICS v_rows_updated = ROW_COUNT;
    IF v_rows_updated = 0 THEN
        RAISE EXCEPTION 'Failed to update booking line items for booking %.', p_booking_id;
    END IF;

    -- Step 2: Update app.bookings_for_business_transaction with payment_method & totals
    UPDATE app.bookings_for_business_transaction
    SET payment_status  = 'paid',
        payment_method  = v_clean_method,
        discount_type   = CASE WHEN v_verified_discount > 0 THEN p_discount_type ELSE NULL END,
        discount_name   = CASE WHEN v_verified_discount > 0 THEN v_discount_name ELSE NULL END,
        discount_amount = CASE WHEN v_verified_discount > 0 THEN v_verified_discount ELSE 0 END,
        final_amount    = v_final,
        updated_at      = NOW()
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
-- 4. UPDATE app.process_booking_refund_atomic (persists refund_method on bfbt)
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
    v_booking           record;
    v_paid_record       record;
    v_refund_id         uuid := gen_random_uuid();
    v_company_id        uuid;
    v_branch_id         uuid;
    v_refund_amount     numeric;
    v_orig_method       text;
    v_clean_method      text;
    v_rows_updated      integer;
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
    -- SECTION 2: CORE LOGIC (3 Steps)
    -- =========================================================================

    -- Guard: Check if booking is already refunded
    IF LOWER(COALESCE(v_booking.payment_status, '')) = 'refunded' THEN
        RAISE EXCEPTION 'Booking % has already been refunded.', p_booking_id;
    END IF;

    -- Locate original paid transaction in app.business_transactions (if present)
    SELECT * INTO v_paid_record
    FROM app.business_transactions
    WHERE reference_id   = p_booking_id
      AND reference_type = 'booking'
      AND status         = 'paid'
    ORDER BY created_at DESC
    LIMIT 1;

    -- Allow refund even if legacy paid row lives purely on bfbt, while enforcing paid guard
    IF NOT FOUND AND LOWER(COALESCE(v_booking.payment_status, '')) <> 'paid' THEN
        RAISE EXCEPTION 'No paid transaction found for booking: %. Only paid bookings can be refunded.', p_booking_id;
    END IF;

    -- Authoritative refund amount: defaults to full paid amount, or custom amount bounded by paid amount
    v_refund_amount := COALESCE(v_paid_record.final_amount, v_paid_record.amount, v_booking.final_amount, v_booking.total_price, 0);

    IF p_refund_amount IS NOT NULL THEN
        IF p_refund_amount <= 0 THEN
            RAISE EXCEPTION 'Refund amount must be greater than zero.';
        END IF;
        IF p_refund_amount > v_refund_amount THEN
            RAISE EXCEPTION 'Refund amount (%) exceeds original paid amount (%).', p_refund_amount, v_refund_amount;
        END IF;
        v_refund_amount := p_refund_amount;
    END IF;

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
    --    Preserves booking_status and original payment_method, and records refund_method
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
-- 5. UPDATE app.get_bookings_report_data (expose payment_method & refund_method)
-- =============================================================================
CREATE OR REPLACE FUNCTION app.get_bookings_report_data(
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
        COUNT(DISTINCT b.booking_id),

        COUNT(DISTINCT b.booking_id) FILTER (
            WHERE LOWER(TRIM(COALESCE(b.booking_status, ''))) = 'booked'
        ),
        COALESCE(SUM(COALESCE(b.final_amount, 0)) FILTER (
            WHERE LOWER(TRIM(COALESCE(b.booking_status, ''))) = 'booked'
        ), 0),

        COUNT(DISTINCT b.booking_id) FILTER (
            WHERE LOWER(TRIM(COALESCE(b.booking_status, ''))) = 'completed'
              AND LOWER(TRIM(COALESCE(b.payment_status, ''))) = 'paid'
        ),
        COALESCE(SUM(COALESCE(b.final_amount, 0)) FILTER (
            WHERE LOWER(TRIM(COALESCE(b.booking_status, ''))) = 'completed'
              AND LOWER(TRIM(COALESCE(b.payment_status, ''))) = 'paid'
        ), 0),

        COUNT(DISTINCT b.booking_id) FILTER (
            WHERE LOWER(TRIM(COALESCE(b.booking_status, ''))) = 'booked'
              AND LOWER(TRIM(COALESCE(b.payment_status, ''))) IN ('pending', 'pend', 'unpaid')
        ),
        COALESCE(SUM(COALESCE(b.final_amount, 0)) FILTER (
            WHERE LOWER(TRIM(COALESCE(b.booking_status, ''))) = 'booked'
              AND LOWER(TRIM(COALESCE(b.payment_status, ''))) IN ('pending', 'pend', 'unpaid')
        ), 0),

        COUNT(DISTINCT b.booking_id) FILTER (
            WHERE LOWER(TRIM(COALESCE(b.booking_status, ''))) = 'cancelled'
        ),
        COALESCE(SUM(COALESCE(b.final_amount, 0)) FILTER (
            WHERE LOWER(TRIM(COALESCE(b.booking_status, ''))) = 'cancelled'
        ), 0),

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

    -- Step 2.4: Fetch table rows (including native payment_method & refund_method)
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
                'payment_method', LOWER(TRIM(COALESCE(b.payment_method, ''))),
                'refund_method',  LOWER(TRIM(COALESCE(b.refund_method, ''))),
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
            payment_method,
            refund_method,
            payment_status,
            booking_status
        FROM app.bookings_for_business_transaction
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND booking_date BETWEEN v_start_date AND v_end_date
        ORDER BY booking_id, booking_date DESC, start_time DESC, updated_at DESC
    ) b;

    -- Step 2.5: Compile and return structured JSONB payload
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
$function$;
