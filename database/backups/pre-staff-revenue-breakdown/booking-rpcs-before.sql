-- =============================================================================
-- READ-ONLY BACKUP: Booking RPCs (app schema) BEFORE Staff Revenue Breakdown
-- Captured At   : 2026-12-06T09:32:48.421Z
-- Supabase Proj : BharathBots (qxmgyxjwpxkdbgldpdil) | Region: ap-south-1 | PG: 17.6.1.104
-- Overloads Kept: Exact pg_get_functiondef(oid) output from PostgreSQL catalog
-- Note          : Companion public.* pass-through wrappers are documented in
--                 booking-rpcs-metadata-before.txt.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- [1/4] app.create_booking_atomic(p_booking_id uuid, p_company_id uuid, p_branch_id uuid, p_customer_id uuid, p_customer_name text, p_customer_email text, p_customer_phone text, p_is_new_customer boolean, p_services jsonb, p_booking_date date, p_notes text, p_booking_type text)
-- OID: 44794 | Returns: uuid | Lang: plpgsql | Security: SECURITY DEFINER | Owner: postgres
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION app.create_booking_atomic(p_booking_id uuid DEFAULT NULL::uuid, p_company_id uuid DEFAULT NULL::uuid, p_branch_id uuid DEFAULT NULL::uuid, p_customer_id uuid DEFAULT NULL::uuid, p_customer_name text DEFAULT NULL::text, p_customer_email text DEFAULT NULL::text, p_customer_phone text DEFAULT NULL::text, p_is_new_customer boolean DEFAULT false, p_services jsonb DEFAULT '[]'::jsonb, p_booking_date date DEFAULT NULL::date, p_notes text DEFAULT NULL::text, p_booking_type text DEFAULT 'walk-in'::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_created_by_id     uuid    := auth.uid();
    v_created_by_name   text;
    v_customer_rec      record;
    v_booking_date      date    := COALESCE(p_booking_date, CURRENT_DATE);
    v_service           jsonb;
    v_service_id        uuid;
    v_package_id        uuid;
    v_staff_id          uuid;
    v_service_name      text;
    v_staff_name        text;
    v_item_price        numeric;
    v_item_duration     integer;
    v_item_start        time;
    v_item_end          time;
    v_total_price       numeric := 0;
    v_total_duration    integer := 0;
    v_all_service_ids   text    := '';
    v_all_staff_ids     text    := '';
    v_all_service_names text    := '';
    v_all_staff_names   text    := '';
    v_earliest_start    time    := NULL;
    v_latest_end        time    := NULL;
    v_is_first          boolean := true;
BEGIN
    -- =========================================================================
    -- SECTION 1: SECURITY & AUTH GATES (The Vault Door)
    -- =========================================================================
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Access to company % / branch % denied.', p_company_id, p_branch_id;
    END IF;

    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_permission(p_company_id, 'create_booking');
    PERFORM shared.check_plan_feature(p_company_id, 'bookings_management');

    -- Basic input validation
    IF p_services IS NULL OR jsonb_array_length(p_services) = 0 THEN
        RAISE EXCEPTION 'At least one service must be selected for booking.';
    END IF;

    IF p_booking_id IS NULL THEN
        p_booking_id := gen_random_uuid();
    END IF;

    -- Grab user name for audit log
    SELECT name INTO v_created_by_name FROM shared.users WHERE user_id = v_created_by_id LIMIT 1;
    v_created_by_name := COALESCE(v_created_by_name, 'Staff');

    -- =========================================================================
    -- SECTION 2: CORE LOGIC (Verify Customer + Insert into 3 Tables)
    -- =========================================================================

    -- 2.1 Customer Verification (Match existing only — NO customer inserts)
    IF p_customer_id IS NOT NULL THEN
        SELECT customer_id, customer_name, customer_email, customer_phone
        INTO v_customer_rec
        FROM app.customers
        WHERE customer_id = p_customer_id AND company_id = p_company_id
        LIMIT 1;
    ELSIF p_customer_phone IS NOT NULL AND TRIM(p_customer_phone) <> '' THEN
        SELECT customer_id, customer_name, customer_email, customer_phone
        INTO v_customer_rec
        FROM app.customers
        WHERE company_id = p_company_id
          AND REGEXP_REPLACE(customer_phone, '[^0-9+]', '', 'g') = REGEXP_REPLACE(p_customer_phone, '[^0-9+]', '', 'g')
        LIMIT 1;
    END IF;

    IF v_customer_rec.customer_id IS NULL THEN
        RAISE EXCEPTION 'Customer not found. Please select or register a customer first.';
    END IF;

    -- 2.2 Table 1: Insert Line Items into app.bookings
    FOR v_service IN SELECT value FROM jsonb_array_elements(p_services)
    LOOP
        v_service_id    := NULLIF(v_service->>'service_id', '')::uuid;
        v_package_id    := NULLIF(v_service->>'package_id', '')::uuid; -- NULL if standalone service
        v_staff_id      := NULLIF(v_service->>'staff_id', '')::uuid;
        v_service_name  := COALESCE(NULLIF(TRIM(v_service->>'service_name'), ''), 'Service');
        v_staff_name    := COALESCE(NULLIF(TRIM(v_service->>'staff_name'), ''), 'Unassigned');
        v_item_price    := COALESCE((v_service->>'price')::numeric, 0);
        v_item_start    := COALESCE(NULLIF(v_service->>'start_time', '')::time, '09:00:00'::time);
        v_item_end      := NULLIF(v_service->>'end_time', '')::time;

        -- Resolve duration from JSON, or time interval, with midnight rollover protection
        v_item_duration := COALESCE(
            NULLIF(NULLIF(v_service->>'duration', ''), '0')::integer,
            CASE
                WHEN v_item_start IS NOT NULL AND v_item_end IS NOT NULL THEN
                    CASE
                        WHEN v_item_end >= v_item_start THEN
                            (EXTRACT(EPOCH FROM (v_item_end - v_item_start)) / 60)::integer
                        ELSE
                            -- Midnight rollover: adds 24 hours (1440 minutes)
                            ((EXTRACT(EPOCH FROM (v_item_end - v_item_start)) / 60)::integer + 1440)
                    END
                ELSE 30
            END
        );

        IF v_item_duration IS NULL OR v_item_duration <= 0 THEN
            v_item_duration := 30;
        END IF;

        IF v_item_end IS NULL THEN
            v_item_end := (v_item_start + (v_item_duration || ' minutes')::interval)::time;
        END IF;

        INSERT INTO app.bookings (
            id,             booking_id,     company_id,         branch_id,
            customer_id,    customer_name,  customer_mail,      customer_phone,
            service_id,     service_name,
            staff_id,       staff_name,
            package_id,     -- Written ONLY when service belongs to a package
            booking_date,
            start_time,     end_time,       duration,
            price,
            notes,          booking_status, payment_status,     booking_type,
            created_by_user_id,             created_by_user_name,
            created_at,     updated_at
        ) VALUES (
            gen_random_uuid(), p_booking_id, p_company_id,      p_branch_id,
            v_customer_rec.customer_id, v_customer_rec.customer_name, v_customer_rec.customer_email, v_customer_rec.customer_phone,
            v_service_id,   v_service_name,
            v_staff_id,     v_staff_name,
            v_package_id,
            v_booking_date,
            v_item_start,   v_item_end,     v_item_duration,
            v_item_price,
            p_notes,        'booked',       'unpaid',           COALESCE(p_booking_type, 'walk-in'),
            v_created_by_id,                v_created_by_name,
            NOW(),          NOW()
        );

        -- Accumulate totals
        v_total_price    := v_total_price + v_item_price;
        v_total_duration := v_total_duration + v_item_duration;

        -- Build comma-separated summary strings
        IF v_is_first THEN
            v_all_service_ids   := COALESCE(v_service_id::text, '');
            v_all_staff_ids     := COALESCE(v_staff_id::text, '');
            v_all_service_names := v_service_name;
            v_all_staff_names   := v_staff_name;
            v_is_first          := false;
        ELSE
            v_all_service_ids   := v_all_service_ids   || ', ' || COALESCE(v_service_id::text, '');
            v_all_staff_ids     := v_all_staff_ids     || ', ' || COALESCE(v_staff_id::text, '');
            v_all_service_names := v_all_service_names || ', ' || v_service_name;
            v_all_staff_names   := v_all_staff_names   || ', ' || v_staff_name;
        END IF;

        IF v_item_start IS NOT NULL AND (v_earliest_start IS NULL OR v_item_start < v_earliest_start) THEN
            v_earliest_start := v_item_start;
        END IF;
        IF v_item_end IS NOT NULL AND (v_latest_end IS NULL OR v_item_end > v_latest_end) THEN
            v_latest_end := v_item_end;
        END IF;
    END LOOP;

    -- 2.3 Table 2: Insert 1 Consolidated Row into app.bookings_for_business_transaction
    INSERT INTO app.bookings_for_business_transaction (
        id,
        booking_id,     company_id,     branch_id,
        customer_id,    customer_name,  customer_mail,  customer_phone,
        service_id,     service_name,
        staff_id,       staff_name,
        booking_date,   start_time,     end_time,
        total_price,    total_duration,
        notes,          booking_status, payment_status, booking_type,
        discount_type,  discount_name,  discount_amount,
        final_amount,
        created_by_user_id,             created_by_user_name,
        created_at,     updated_at
    ) VALUES (
        gen_random_uuid(),
        p_booking_id,   p_company_id,   p_branch_id,
        v_customer_rec.customer_id, v_customer_rec.customer_name, v_customer_rec.customer_email, v_customer_rec.customer_phone,
        v_all_service_ids,  v_all_service_names,
        v_all_staff_ids,    v_all_staff_names,
        v_booking_date, COALESCE(v_earliest_start, '09:00:00'::time), COALESCE(v_latest_end, '09:30:00'::time),
        v_total_price,  v_total_duration,
        p_notes,        'booked',       'unpaid',       COALESCE(p_booking_type, 'walk-in'),
        NULL, NULL, 0,
        v_total_price,
        v_created_by_id,                v_created_by_name,
        NOW(),          NOW()
    );

    -- 2.4 Table 3: Insert 1 Open Receivable into app.business_transactions
    -- FIX: payment_method omitted (NULL until collected), updated_at omitted (NULL until real update),
    --      created_by_user_name added, final_amount added (= total price as open receivable)
    INSERT INTO app.business_transactions (
        payment_id,
        company_id,         branch_id,
        reference_id,       reference_type,
        amount,             currency,
        status,
        notes,
        created_by,         created_by_user_name,
        final_amount,
        created_at
    ) VALUES (
        gen_random_uuid(),
        p_company_id,       p_branch_id,
        p_booking_id,       'booking',
        v_total_price,      'INR',
        'created',
        p_notes,
        v_created_by_id,    v_created_by_name,
        v_total_price,
        NOW()
    );

    RETURN p_booking_id;
END;
$function$;

-- -----------------------------------------------------------------------------
-- [2/4] app.update_booking_atomic(p_booking_id uuid, p_company_id uuid, p_branch_id uuid, p_booking_date date, p_start_time time without time zone, p_notes text, p_status text, p_services jsonb)
-- OID: 44812 | Returns: jsonb | Lang: plpgsql | Security: SECURITY DEFINER | Owner: postgres
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION app.update_booking_atomic(p_booking_id uuid, p_company_id uuid, p_branch_id uuid, p_booking_date date DEFAULT NULL::date, p_start_time time without time zone DEFAULT NULL::time without time zone, p_notes text DEFAULT NULL::text, p_status text DEFAULT 'booked'::text, p_services jsonb DEFAULT '[]'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_booking           record;
    v_booking_date      date;
    v_booking_time      time;
    v_notes             text;
    v_norm_status       text;
    v_service           jsonb;
    v_service_id        uuid;
    v_package_id        uuid;
    v_staff_id          uuid;
    v_service_name      text;
    v_staff_name        text;
    v_item_price        numeric;
    v_item_duration     integer;
    v_item_start        time;
    v_item_end          time;
    v_total_price       numeric := 0;
    v_total_duration    integer := 0;
    v_all_service_ids   text    := '';
    v_all_staff_ids     text    := '';
    v_all_service_names text    := '';
    v_all_staff_names   text    := '';
    v_earliest_start    time    := NULL;
    v_latest_end        time    := NULL;
    v_is_first          boolean := true;
BEGIN
    -- =========================================================================
    -- SECTION 1: SECURITY & AUTH GATES (The Vault Door)
    -- =========================================================================
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Access to company % / branch % denied.', p_company_id, p_branch_id;
    END IF;

    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_permission(p_company_id, 'update_booking');
    PERFORM shared.check_plan_feature(p_company_id, 'bookings_management');

    IF p_booking_id IS NULL THEN
        RAISE EXCEPTION 'booking_id is required.';
    END IF;

    IF p_services IS NULL OR jsonb_array_length(p_services) = 0 THEN
        RAISE EXCEPTION 'At least one service must be included in booking update.';
    END IF;

    -- =========================================================================
    -- SECTION 2: CORE LOGIC (Option A: 6 Steps)
    -- =========================================================================

    -- Step 1: Retrieve and validate existing booking summary
    SELECT * INTO v_booking
    FROM app.bookings_for_business_transaction
    WHERE booking_id = p_booking_id AND company_id = p_company_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Booking % not found for this company.', p_booking_id;
    END IF;

    IF LOWER(COALESCE(v_booking.booking_status, '')) = 'cancelled' THEN
        RAISE EXCEPTION 'Cannot update a booking that has already been cancelled.';
    END IF;

    -- Financial integrity guard: Cannot modify services/schedule/pricing on a paid booking
    IF LOWER(COALESCE(v_booking.payment_status, '')) = 'paid' THEN
        RAISE EXCEPTION 'Cannot edit a booking that has already been paid. Please issue a refund first if services or pricing need to change.';
    END IF;

    -- Financial integrity guard: Cannot modify services/schedule/pricing on a refunded booking
    IF LOWER(COALESCE(v_booking.payment_status, '')) = 'refunded' THEN
        RAISE EXCEPTION 'Cannot update a booking that has already been refunded.';
    END IF;

    -- Resolve fallback values from existing record if not provided
    v_booking_date := COALESCE(p_booking_date, v_booking.booking_date, CURRENT_DATE);
    v_booking_time := COALESCE(p_start_time, v_booking.start_time, '09:00:00'::time);
    v_norm_status  := LOWER(COALESCE(TRIM(p_status), v_booking.booking_status, 'booked'));
    v_notes        := COALESCE(p_notes, v_booking.notes);

    -- Step 2: Delete existing service rows in app.bookings
    DELETE FROM app.bookings WHERE booking_id = p_booking_id;

    -- Step 3: Insert rebuilt service rows in app.bookings
    FOR v_service IN SELECT value FROM jsonb_array_elements(p_services)
    LOOP
        v_service_id    := NULLIF(v_service->>'service_id', '')::uuid;
        v_package_id    := NULLIF(v_service->>'package_id', '')::uuid; -- Preserves package link
        v_staff_id      := NULLIF(v_service->>'staff_id', '')::uuid;
        v_service_name  := COALESCE(NULLIF(TRIM(v_service->>'service_name'), ''), 'Service');
        v_staff_name    := COALESCE(NULLIF(TRIM(v_service->>'staff_name'), ''), 'Unassigned');
        v_item_price    := COALESCE((v_service->>'price')::numeric, 0);
        v_item_start    := COALESCE(NULLIF(v_service->>'start_time', '')::time, v_booking_time);
        v_item_end      := NULLIF(v_service->>'end_time', '')::time;

        -- Resolve duration from JSON, or time interval, with midnight rollover protection
        v_item_duration := COALESCE(
            NULLIF(NULLIF(v_service->>'duration', ''), '0')::integer,
            CASE 
                WHEN v_item_start IS NOT NULL AND v_item_end IS NOT NULL THEN
                    CASE 
                        WHEN v_item_end >= v_item_start THEN
                            (EXTRACT(EPOCH FROM (v_item_end - v_item_start)) / 60)::integer
                        ELSE 
                            -- Midnight rollover: adds 24 hours (1440 minutes)
                            ((EXTRACT(EPOCH FROM (v_item_end - v_item_start)) / 60)::integer + 1440)
                    END
                ELSE 30
            END
        );

        IF v_item_duration IS NULL OR v_item_duration <= 0 THEN
            v_item_duration := 30;
        END IF;

        IF v_item_end IS NULL THEN
            v_item_end := (v_item_start + (v_item_duration || ' minutes')::interval)::time;
        END IF;

        INSERT INTO app.bookings (
            id,             booking_id,     company_id,         branch_id,
            customer_id,    customer_name,  customer_mail,      customer_phone,
            service_id,     service_name,
            staff_id,       staff_name,
            package_id,     -- Written ONLY when service belongs to a package
            booking_date,
            start_time,     end_time,       duration,
            price,
            notes,          booking_status, payment_status,     booking_type,
            created_by_user_id,             created_by_user_name,
            created_at,     updated_at
        ) VALUES (
            gen_random_uuid(), p_booking_id, p_company_id,      p_branch_id,
            v_booking.customer_id, v_booking.customer_name, v_booking.customer_mail, v_booking.customer_phone,
            v_service_id,   v_service_name,
            v_staff_id,     v_staff_name,
            v_package_id,
            v_booking_date,
            v_item_start,   v_item_end,     v_item_duration,
            v_item_price,
            v_notes,        v_norm_status,  COALESCE(v_booking.payment_status, 'unpaid'), COALESCE(v_booking.booking_type, 'walk-in'),
            v_booking.created_by_user_id,   v_booking.created_by_user_name,
            v_booking.created_at,           NOW()
        );

        v_total_price    := v_total_price + v_item_price;
        v_total_duration := v_total_duration + v_item_duration;

        IF v_is_first THEN
            v_all_service_ids   := COALESCE(v_service_id::text, '');
            v_all_staff_ids     := COALESCE(v_staff_id::text, '');
            v_all_service_names := v_service_name;
            v_all_staff_names   := v_staff_name;
            v_is_first          := false;
        ELSE
            v_all_service_ids   := v_all_service_ids   || ', ' || COALESCE(v_service_id::text, '');
            v_all_staff_ids     := v_all_staff_ids     || ', ' || COALESCE(v_staff_id::text, '');
            v_all_service_names := v_all_service_names || ', ' || v_service_name;
            v_all_staff_names   := v_all_staff_names   || ', ' || v_staff_name;
        END IF;

        IF v_item_start IS NOT NULL AND (v_earliest_start IS NULL OR v_item_start < v_earliest_start) THEN
            v_earliest_start := v_item_start;
        END IF;
        IF v_item_end IS NOT NULL AND (v_latest_end IS NULL OR v_item_end > v_latest_end) THEN
            v_latest_end := v_item_end;
        END IF;
    END LOOP;

    -- Step 4: Delete old summary row from app.bookings_for_business_transaction
    DELETE FROM app.bookings_for_business_transaction WHERE booking_id = p_booking_id;

    -- Step 5: Insert updated consolidated summary row (preserving original ID and created_at)
    INSERT INTO app.bookings_for_business_transaction (
        id,
        booking_id,     company_id,     branch_id,
        customer_id,    customer_name,  customer_mail,  customer_phone,
        service_id,     service_name,
        staff_id,       staff_name,
        booking_date,   start_time,     end_time,
        total_price,    total_duration,
        notes,          booking_status, payment_status, booking_type,
        discount_type,  discount_name,  discount_amount,
        final_amount,
        created_by_user_id,             created_by_user_name,
        created_at,     updated_at
    ) VALUES (
        v_booking.id,
        p_booking_id,   p_company_id,   p_branch_id,
        v_booking.customer_id, v_booking.customer_name, v_booking.customer_mail, v_booking.customer_phone,
        v_all_service_ids,  v_all_service_names,
        v_all_staff_ids,    v_all_staff_names,
        v_booking_date, COALESCE(v_earliest_start, v_booking_time), COALESCE(v_latest_end, v_booking_time),
        v_total_price,  v_total_duration,
        v_notes,        v_norm_status,  COALESCE(v_booking.payment_status, 'unpaid'), COALESCE(v_booking.booking_type, 'walk-in'),
        v_booking.discount_type, v_booking.discount_name, COALESCE(v_booking.discount_amount, 0),
        v_total_price - COALESCE(v_booking.discount_amount, 0),
        v_booking.created_by_user_id,   v_booking.created_by_user_name,
        v_booking.created_at,           NOW()
    );

    -- Step 6: Update open receivable in app.business_transactions (status = 'created' only)
    UPDATE app.business_transactions
    SET
        amount       = v_total_price,
        final_amount = v_total_price - COALESCE(v_booking.discount_amount, 0),
        updated_at   = NOW()
    WHERE reference_id   = p_booking_id
      AND reference_type = 'booking'
      AND status         = 'created';

    RETURN jsonb_build_object(
        'success',        true,
        'booking_id',     p_booking_id,
        'booking_date',   v_booking_date,
        'start_time',     v_booking_time,
        'total_price',    v_total_price,
        'total_duration', v_total_duration,
        'booking_status', v_norm_status,
        'message',        'Booking updated successfully via Option A'
    );
END;
$function$;

-- -----------------------------------------------------------------------------
-- [3/4] app.process_booking_payment_atomic(p_booking_id uuid, p_payment_method text, p_discount_type text, p_discount_name text, p_discount_amount numeric, p_final_amount numeric, p_notes text, p_discount_id uuid)
-- OID: 44827 | Returns: jsonb | Lang: plpgsql | Security: SECURITY DEFINER | Owner: postgres
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION app.process_booking_payment_atomic(p_booking_id uuid, p_payment_method text, p_discount_type text DEFAULT NULL::text, p_discount_name text DEFAULT NULL::text, p_discount_amount numeric DEFAULT NULL::numeric, p_final_amount numeric DEFAULT NULL::numeric, p_notes text DEFAULT NULL::text, p_discount_id uuid DEFAULT NULL::uuid)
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

-- -----------------------------------------------------------------------------
-- [4/4] app.process_booking_refund_atomic(p_booking_id uuid, p_refund_reason text, p_refund_notes text, p_refund_method text, p_company_id uuid, p_branch_id uuid, p_refund_amount numeric)
-- OID: 44845 | Returns: jsonb | Lang: plpgsql | Security: SECURITY DEFINER | Owner: postgres
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION app.process_booking_refund_atomic(p_booking_id uuid, p_refund_reason text DEFAULT NULL::text, p_refund_notes text DEFAULT NULL::text, p_refund_method text DEFAULT 'cash'::text, p_company_id uuid DEFAULT NULL::uuid, p_branch_id uuid DEFAULT NULL::uuid, p_refund_amount numeric DEFAULT NULL::numeric)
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
