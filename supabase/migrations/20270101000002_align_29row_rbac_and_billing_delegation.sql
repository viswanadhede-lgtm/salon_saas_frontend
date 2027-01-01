-- ============================================================================
-- Migration: 20270101000002_align_29row_rbac_and_billing_delegation.sql
-- Purpose:
--   1. Add rebook_booking & renew_membership granular sub-feature keys to
--      platform.plan_sub_features and backfill active role_permissions safely.
--   2. Enforce create_booking | rebook_booking | dashboard_create_booking in
--      app.create_booking_atomic and app.create_customer_atomic.
--   3. Split Assign vs Renew Membership enforcement via p_is_renewal on
--      app.assign_membership_atomic / public.assign_membership_atomic (dropping
--      the 18-arg overload cleanly so zero PostgREST ambiguity remains).
--   4. Remove notifications_mark_read restriction so all logged-in company users
--      can freely read & mark notifications read (keeping tenant & sub checks).
--   5. Switch billing/addon DB RPCs from Owner-only to granular check_permission
--      so Owners always pass and Managers granted billing_manage_addons /
--      billing_* permissions can act cleanly.
-- ============================================================================
BEGIN;

-- 1. Sync platform.plan_sub_features (+rebook_booking on all plans, +renew_membership on ADVANCE/PRO)
UPDATE platform.plan_sub_features SET sub_feature_key = '["dashboard_create_booking","create_booking","update_booking","cancel_booking","collect_payment","booking_refund","customer_create","customer_edit","customer_delete","customer_export","create_staff","update_staff","delete_staff","create_staff_schedule","edit_staff_schedule","delete_staff_schedule","create_service","update_service","delete_service","create_service_category","update_service_category","delete_service_category","create_package","update_package","delete_package","pos_checkout","pos_create_customer","create_product","update_product","delete_product","create_product_category","update_product_category","delete_product_category","pos_issue_refund","pos_export_sales","pending_payments_collect","payments_history_export","create_offer","update_offer","delete_offer","create_coupon","update_coupon","delete_coupon","create_membership","update_membership","delete_membership","assign_membership","cancel_membership","refund_membership","export_membership_usage","report_view_basic","report_financial_view","report_staff_performance_view","report_bookings_view","report_customers_view","report_product_sales_view","report_discount_usages_view","report_memberships_view","expenses_create","expenses_update","expenses_delete","user_create","user_update","user_delete","role_create","role_update","role_delete","billing_change_plan","billing_manage_addons","billing_edit_info","billing_export_history","billing_cancel_subscription","billing_renew_subscription","upcoming_collect_payment","report_detail_export","branch_create","branch_update","branch_delete","branch_switch","save_business_settings","save_contact_settings","save_hours_settings","save_tax_settings","save_payments_settings","save_notifications_settings","save_invoice_common","save_invoice_booking","save_invoice_pos","save_invoice_membership","notifications_mark_read","notifications_manage_settings","support_submit_ticket","support_submit_suggestion","support_submit_review","support_start_chat","ticket_send_reply","ticket_close","rebook_booking","renew_membership"]' WHERE plan_id = '7c2ffb6f-447e-4ebf-ab73-96d23fedbf89';
UPDATE platform.plan_sub_features SET sub_feature_key = '["dashboard_create_booking","create_booking","update_booking","cancel_booking","collect_payment","booking_refund","customer_create","customer_edit","customer_delete","customer_export","create_staff","update_staff","delete_staff","create_staff_schedule","edit_staff_schedule","delete_staff_schedule","create_service","update_service","delete_service","create_service_category","update_service_category","delete_service_category","create_package","update_package","delete_package","pos_checkout","pos_create_customer","create_product","update_product","delete_product","create_product_category","update_product_category","delete_product_category","pos_issue_refund","pos_export_sales","pending_payments_collect","payments_history_export","report_view_basic","report_financial_view","report_staff_performance_view","expenses_create","expenses_update","expenses_delete","user_create","user_update","user_delete","role_create","role_update","role_delete","billing_change_plan","billing_manage_addons","billing_edit_info","billing_export_history","billing_cancel_subscription","billing_renew_subscription","upcoming_collect_payment","report_detail_export","save_business_settings","save_contact_settings","save_hours_settings","save_tax_settings","save_payments_settings","save_notifications_settings","save_invoice_common","save_invoice_booking","save_invoice_pos","notifications_mark_read","notifications_manage_settings","support_submit_ticket","support_submit_suggestion","support_submit_review","support_start_chat","ticket_send_reply","ticket_close","rebook_booking"]' WHERE plan_id = 'a5a60414-89e7-421c-a805-581fb2aad82d';
UPDATE platform.plan_sub_features SET sub_feature_key = '["dashboard_create_booking","create_booking","update_booking","cancel_booking","collect_payment","booking_refund","customer_create","customer_edit","customer_delete","customer_export","create_staff","update_staff","delete_staff","create_staff_schedule","edit_staff_schedule","delete_staff_schedule","create_service","update_service","delete_service","create_service_category","update_service_category","delete_service_category","create_package","update_package","delete_package","pos_checkout","pos_create_customer","create_product","update_product","delete_product","create_product_category","update_product_category","delete_product_category","pos_issue_refund","pos_export_sales","pending_payments_collect","payments_history_export","create_offer","update_offer","delete_offer","create_coupon","update_coupon","delete_coupon","create_membership","update_membership","delete_membership","assign_membership","cancel_membership","refund_membership","export_membership_usage","report_view_basic","report_financial_view","report_staff_performance_view","report_bookings_view","report_customers_view","report_product_sales_view","report_discount_usages_view","report_memberships_view","expenses_create","expenses_update","expenses_delete","user_create","user_update","user_delete","role_create","role_update","role_delete","billing_change_plan","billing_manage_addons","billing_edit_info","billing_export_history","billing_cancel_subscription","billing_renew_subscription","upcoming_collect_payment","report_detail_export","branch_create","branch_update","branch_delete","branch_switch","save_business_settings","save_contact_settings","save_hours_settings","save_tax_settings","save_payments_settings","save_notifications_settings","save_invoice_common","save_invoice_booking","save_invoice_pos","save_invoice_membership","notifications_mark_read","notifications_manage_settings","support_submit_ticket","support_submit_suggestion","support_submit_review","support_start_chat","ticket_send_reply","ticket_close","rebook_booking","renew_membership"]' WHERE plan_id = '561ce84f-318b-466a-b8ec-e9342606843f';

-- Backfill existing active role_permissions so existing Managers keep Rebook/Renew continuity unless revoked
UPDATE shared.role_permissions rp
SET permission_key = (
    SELECT jsonb_agg(DISTINCT elem)::text
    FROM (
        SELECT jsonb_array_elements_text(rp.permission_key::jsonb) AS elem
        UNION ALL
        SELECT 'rebook_booking' WHERE rp.permission_key::jsonb ? 'create_booking'
        UNION ALL
        SELECT 'renew_membership' WHERE rp.permission_key::jsonb ? 'assign_membership'
    ) s
),
updated_at = NOW()
WHERE LOWER(COALESCE(rp.status, '')) = 'active'
  AND rp.permission_key LIKE '[%]'
  AND (
    (rp.permission_key::jsonb ? 'create_booking' AND NOT (rp.permission_key::jsonb ? 'rebook_booking'))
    OR
    (rp.permission_key::jsonb ? 'assign_membership' AND NOT (rp.permission_key::jsonb ? 'renew_membership'))
  );

-- 2. Bookings & Customers Rebook Support
SELECT protection.unlock_object('create_booking_atomic', 'Support rebook_booking and dashboard_create_booking alongside create_booking in RBAC matrix');

CREATE OR REPLACE FUNCTION app.create_booking_atomic(p_booking_id uuid DEFAULT NULL::uuid, p_company_id uuid DEFAULT NULL::uuid, p_branch_id uuid DEFAULT NULL::uuid, p_customer_id uuid DEFAULT NULL::uuid, p_customer_name text DEFAULT NULL::text, p_customer_email text DEFAULT NULL::text, p_customer_phone text DEFAULT NULL::text, p_is_new_customer boolean DEFAULT false, p_services jsonb DEFAULT '[]'::jsonb, p_booking_date date DEFAULT NULL::date, p_notes text DEFAULT NULL::text, p_booking_type text DEFAULT 'walk-in'::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_created_by_id            uuid    := auth.uid();
    v_created_by_name          text;
    v_customer_rec             record;
    v_booking_date             date    := COALESCE(p_booking_date, CURRENT_DATE);
    v_service                  jsonb;
    v_service_id               uuid;
    v_package_id               uuid;
    v_staff_id                 uuid;
    v_service_name             text;
    v_staff_name               text;
    v_item_price               numeric;
    v_item_duration            integer;
    v_item_start               time;
    v_item_end                 time;
    v_total_price              numeric := 0;
    v_total_duration           integer := 0;
    v_all_service_ids          text    := '';
    v_all_staff_ids            text    := '';
    v_all_service_names        text    := '';
    v_all_staff_names          text    := '';
    v_earliest_start           time    := NULL;
    v_latest_end               time    := NULL;
    v_is_first                 boolean := true;
    v_line_item_ids            uuid[];
    v_service_idx              integer := 0;
    v_staff_revenue_breakdown  jsonb   := NULL;
BEGIN
    -- =========================================================================
    -- SECTION 1: SECURITY & AUTH GATES (The Vault Door)
    -- =========================================================================
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Access to company % / branch % denied.', p_company_id, p_branch_id;
    END IF;

    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_any_permission(p_company_id, ARRAY['create_booking', 'rebook_booking', 'dashboard_create_booking']);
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

    -- Pre-allocate per-service line IDs & validate/build staff revenue attribution before inserting
    SELECT COALESCE(array_agg(gen_random_uuid() ORDER BY ord), ARRAY[]::uuid[])
    INTO v_line_item_ids
    FROM jsonb_array_elements(p_services) WITH ORDINALITY AS t(val, ord);

    v_staff_revenue_breakdown := app._validate_and_build_staff_revenue_breakdown(
        p_company_id := p_company_id,
        p_branch_id  := p_branch_id,
        p_services   := p_services,
        p_line_ids   := v_line_item_ids,
        p_mode       := 'create',
        p_booking_id := p_booking_id
    );

    -- 2.2 Table 1: Insert Line Items into app.bookings
    FOR v_service IN SELECT value FROM jsonb_array_elements(p_services)
    LOOP
        v_service_idx   := v_service_idx + 1;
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
            v_line_item_ids[v_service_idx], p_booking_id, p_company_id, p_branch_id,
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
        created_at,     updated_at,
        staff_revenue_breakdown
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
        NOW(),          NOW(),
        v_staff_revenue_breakdown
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

SELECT protection.lock_object('create_booking_atomic');

CREATE OR REPLACE FUNCTION app.create_customer_atomic(p_company_id uuid, p_branch_id uuid, p_customer_name text, p_customer_phone text, p_customer_email text DEFAULT NULL::text, p_dob date DEFAULT NULL::date, p_tags text DEFAULT NULL::text, p_notes text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_clean_name   text := trim(p_customer_name);
    v_norm_phone   text;
    v_new_cust_id  uuid := gen_random_uuid();
    v_new_cust     app.customers%ROWTYPE;
BEGIN
    -- =========================================================================
    -- SECTION 1: SECURITY & PRECONDITIONS
    -- =========================================================================

    -- Step 1.1: Mandatory identifier NULL guards
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory' USING ERRCODE = 'P0001';
    END IF;
    IF p_branch_id IS NULL THEN
        RAISE EXCEPTION 'branch_id is mandatory' USING ERRCODE = 'P0001';
    END IF;

    -- Step 1.2: Field bounds & domain validation
    IF v_clean_name IS NULL OR v_clean_name = '' THEN
        RAISE EXCEPTION 'Customer name is required' USING ERRCODE = 'P0001';
    END IF;
    IF length(v_clean_name) > 150 THEN
        RAISE EXCEPTION 'Customer name cannot exceed 150 characters' USING ERRCODE = 'P0001';
    END IF;

    v_norm_phone := regexp_replace(COALESCE(p_customer_phone, ''), '\D', '', 'g');
    IF length(v_norm_phone) < 7 THEN
        RAISE EXCEPTION 'Customer phone number must contain at least 7 digits' USING ERRCODE = 'P0001';
    END IF;
    IF length(v_norm_phone) > 15 THEN
        RAISE EXCEPTION 'Customer phone number cannot exceed 15 digits' USING ERRCODE = 'P0001';
    END IF;

    IF p_dob IS NOT NULL AND p_dob > CURRENT_DATE THEN
        RAISE EXCEPTION 'Date of birth cannot be in the future' USING ERRCODE = 'P0001';
    END IF;

    -- Step 1.3: Tenant access verification
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Access denied: Invalid company or branch context.' USING ERRCODE = '42501';
    END IF;

    -- Step 1.4: Subscription check
    PERFORM shared.check_subscription(p_company_id);

    -- Step 1.5: Permission check
    PERFORM shared.check_any_permission(p_company_id, ARRAY['customer_create', 'pos_create_customer', 'create_booking', 'rebook_booking', 'dashboard_create_booking']);

    -- =========================================================================
    -- SECTION 2: SEQUENTIAL ATOMIC CORE LOGIC
    -- =========================================================================

    -- Step 2.1: Duplicate phone check with pessimistic locking
    PERFORM 1
    FROM app.customers
    WHERE company_id = p_company_id
      AND status <> 'deleted'
      AND (
          (length(regexp_replace(customer_phone, '\D', '', 'g')) >= 10 
           AND length(v_norm_phone) >= 10 
           AND RIGHT(regexp_replace(customer_phone, '\D', '', 'g'), 10) = RIGHT(v_norm_phone, 10))
          OR regexp_replace(customer_phone, '\D', '', 'g') = v_norm_phone
      )
    FOR UPDATE;

    IF FOUND THEN
        RAISE EXCEPTION 'A customer with this phone number already exists in this company' USING ERRCODE = 'P0001';
    END IF;

    -- Step 2.2: Insert Customer Record
    INSERT INTO app.customers (
        customer_id,
        company_id,
        branch_id,
        customer_name,
        customer_phone,
        customer_email,
        dob,
        tags,
        notes,
        status,
        total_spent,
        created_at,
        updated_at
    ) VALUES (
        v_new_cust_id,
        p_company_id,
        p_branch_id,
        v_clean_name,
        v_norm_phone,
        NULLIF(trim(p_customer_email), ''),
        p_dob,
        COALESCE(NULLIF(trim(p_tags), ''), 'new'),
        NULLIF(trim(p_notes), ''),
        'active',
        0.00,
        NOW(),
        NOW()
    )
    RETURNING * INTO v_new_cust;

    -- Step 2.3: Return JSONB
    RETURN to_jsonb(v_new_cust);
END;
$function$;

-- 3. Split Assign Membership vs Renew Membership on assign_membership_atomic
SELECT protection.unlock_object('assign_membership_atomic', 'Split assign_membership and renew_membership via p_is_renewal flag');

DROP FUNCTION IF EXISTS public.assign_membership_atomic(uuid, uuid, uuid, uuid, text, text, text, text, date, text, text, uuid, numeric, numeric, uuid, text, text, uuid);
DROP FUNCTION IF EXISTS app.assign_membership_atomic(uuid, uuid, uuid, uuid, text, text, text, text, date, text, text, uuid, numeric, numeric, uuid, text, text, uuid);

CREATE OR REPLACE FUNCTION app.assign_membership_atomic(p_company_id uuid, p_branch_id uuid, p_membership_id uuid, p_customer_id uuid, p_customer_phone text DEFAULT NULL::text, p_customer_name text DEFAULT NULL::text, p_customer_email text DEFAULT NULL::text, p_payment_method text DEFAULT 'cash'::text, p_purchase_date date DEFAULT CURRENT_DATE, p_discount_type text DEFAULT NULL::text, p_discount_name text DEFAULT NULL::text, p_discount_id uuid DEFAULT NULL::uuid, p_discount_amount numeric DEFAULT 0, p_final_amount numeric DEFAULT NULL::numeric, p_assigned_by_user_id uuid DEFAULT NULL::uuid, p_assigned_by_user_name text DEFAULT 'System'::text, p_notes text DEFAULT NULL::text, p_purchase_id uuid DEFAULT NULL::uuid, p_is_renewal boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    -- Resolved staff audit
    v_resolved_staff_id     uuid;
    v_resolved_staff_name   text;
    v_staff_rec             record;

    -- Validated payment method
    v_clean_method          text;

    -- Operational IDs
    v_purchase_id           uuid;
    v_payment_id            uuid;

    -- Step 1: Plan + customer validation result
    v_val                   jsonb;

    -- Resolved pricing (from Step 1 & Step 2)
    v_catalog_price         numeric;
    v_discount_amount       numeric := 0;
    v_final_amount          numeric;

    -- Step 2: Discount validation result & resolved fields
    v_disc                  jsonb;
    v_disc_code_or_id       text;
    v_disc_type_resolved    text;
    v_disc_id_resolved      uuid;
    v_disc_name_resolved    text;
BEGIN
    -- =========================================================================
    -- SECTION 1: SECURITY CHECKS & VAULT DOOR (unchanged)
    -- =========================================================================

    -- 1.1 Input Preconditions
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory';
    END IF;

    IF p_branch_id IS NULL THEN
        RAISE EXCEPTION 'branch_id is mandatory';
    END IF;

    IF p_membership_id IS NULL THEN
        RAISE EXCEPTION 'membership_id is mandatory';
    END IF;

    IF p_customer_id IS NULL THEN
        RAISE EXCEPTION 'customer_id is mandatory';
    END IF;

    -- 1.2 Tenant Boundary Enforcement
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Caller does not have permission to access company % or branch %',
            p_company_id, p_branch_id;
    END IF;

    -- 1.3 Gate 1: Subscription Active Check
    PERFORM shared.check_subscription(p_company_id);

    -- 1.4 Gate 2: RBAC Permission Check (Assign vs Renew split)
    IF COALESCE(p_is_renewal, false) THEN
        PERFORM shared.check_permission(p_company_id, 'renew_membership');
    ELSE
        PERFORM shared.check_permission(p_company_id, 'assign_membership');
    END IF;

    -- 1.5 Gate 3: Plan Feature Check
    PERFORM shared.check_plan_feature(p_company_id, 'marketing_memberships');

    -- 1.6 Authoritative Staff Resolution & Authorization
    IF auth.uid() IS NOT NULL THEN
        v_resolved_staff_id := auth.uid();
    ELSE
        v_resolved_staff_id := p_assigned_by_user_id;
    END IF;

    v_resolved_staff_name := TRIM(COALESCE(p_assigned_by_user_name, ''));

    IF v_resolved_staff_id IS NOT NULL THEN
        SELECT user_id, name INTO v_staff_rec
        FROM shared.users
        WHERE user_id = v_resolved_staff_id AND company_id = p_company_id;

        IF FOUND THEN
            IF v_resolved_staff_name = '' OR LOWER(v_resolved_staff_name) = 'system' THEN
                v_resolved_staff_name := v_staff_rec.name;
            END IF;
        ELSE
            SELECT staff_id, staff_name, branch_id INTO v_staff_rec
            FROM app.staff
            WHERE staff_id = v_resolved_staff_id AND company_id = p_company_id;

            IF FOUND THEN
                IF v_staff_rec.branch_id IS DISTINCT FROM p_branch_id THEN
                    RAISE EXCEPTION 'Staff % is not authorized or active for branch %',
                        v_resolved_staff_id, p_branch_id;
                END IF;
                IF v_resolved_staff_name = '' OR LOWER(v_resolved_staff_name) = 'system' THEN
                    v_resolved_staff_name := v_staff_rec.staff_name;
                END IF;
            END IF;
        END IF;
    END IF;

    IF v_resolved_staff_name = '' THEN
        v_resolved_staff_name := 'System';
    END IF;

    -- 1.7 Strict Payment Method Validation (No silent fallback)
    v_clean_method := LOWER(TRIM(COALESCE(p_payment_method, '')));
    IF v_clean_method NOT IN ('cash', 'upi', 'card') THEN
        RAISE EXCEPTION 'Invalid payment method: "%". Supported methods are cash, upi, card.',
            p_payment_method;
    END IF;

    -- 1.8 Duplicate Purchase ID Guard
    IF p_purchase_id IS NOT NULL THEN
        IF EXISTS (SELECT 1 FROM app.membership_purchases WHERE purchase_id = p_purchase_id) THEN
            RAISE EXCEPTION 'Duplicate purchase_id: %', p_purchase_id;
        END IF;
        v_purchase_id := p_purchase_id;
    ELSE
        v_purchase_id := gen_random_uuid();
    END IF;


    -- =========================================================================
    -- SECTION 2: CORE MEMBERSHIP ENROLLMENT (5 Steps)
    -- =========================================================================

    -- ── Step 1: Plan + Customer Verification & Validation ────────────────────
    -- Validates: plan exists & is active, customer exists & is active,
    -- duplicate active membership guard, expiry date calculation, catalog price.
    -- No discount logic here — discount is handled exclusively in Step 2.
    v_val := app.validate_assign_membership(
        p_company_id    => p_company_id,
        p_branch_id     => p_branch_id,
        p_membership_id => p_membership_id,
        p_customer_id   => p_customer_id,
        p_purchase_date => p_purchase_date
    );

    IF NOT (v_val->>'valid')::boolean THEN
        RAISE EXCEPTION 'Membership assignment validation failed: %', v_val->>'reason';
    END IF;

    -- Extract catalog price from Step 1 result
    v_catalog_price  := (v_val->>'catalog_price')::numeric;
    v_discount_amount := 0;
    v_final_amount   := v_catalog_price;

    -- ── Step 2: Authoritative Discount Validation (conditional) ──────────────
    -- Fires ONLY when a discount type is provided.
    -- Calls app.validate_discount to verify the discount is real, active,
    -- not exhausted, and applicable to 'membership' transactions.
    -- The authoritative discount_amount comes from this step — not from the caller.
    IF p_discount_type IS NOT NULL AND TRIM(COALESCE(p_discount_type, '')) <> '' THEN

        -- Resolve p_code_or_id:
        --   For 'coupon' type: p_discount_name holds the coupon code string
        --   For 'offer' type:  p_discount_id holds the offer UUID
        --   Fallback: p_discount_id as text
        v_disc_code_or_id := COALESCE(
            NULLIF(TRIM(COALESCE(p_discount_name, '')), ''),
            COALESCE(p_discount_id::text, ''),
            ''
        );

        v_disc := app.validate_discount(
            p_company_id      => p_company_id,
            p_branch_id       => p_branch_id,
            p_discount_type   => p_discount_type,
            p_code_or_id      => v_disc_code_or_id,
            p_bill_amount     => v_catalog_price,
            p_customer_id     => p_customer_id,
            p_applicable_type => 'membership'
        );

        IF NOT (v_disc->>'valid')::boolean THEN
            RAISE EXCEPTION 'Discount validation failed: %', v_disc->>'reason';
        END IF;

        -- Extract authoritative values from validate_discount result
        v_discount_amount     := GREATEST(0, COALESCE((v_disc->>'discount_amount')::numeric, 0));
        v_final_amount        := GREATEST(0, v_catalog_price - v_discount_amount);
        v_disc_type_resolved  := v_disc->>'discount_type';
        v_disc_id_resolved    := (v_disc->>'discount_id')::uuid;
        v_disc_name_resolved  := v_disc->>'discount_name';
    END IF;

    -- ── Step 3: Atomic INSERT — app.membership_purchases ─────────────────────
    INSERT INTO app.membership_purchases (
        purchase_id,
        company_id,
        branch_id,
        customer_id,
        customer_name,
        membership_id,
        plan_name,
        price,
        duration,
        purchase_date,
        expiry_date,
        status,
        payment_method,
        payment_status,
        assigned_by_user_id,
        assigned_by_user_name,
        discount_type,
        discount_name,
        discount_amount,
        final_amount,
        notes,
        created_at,
        updated_at
    ) VALUES (
        v_purchase_id,
        p_company_id,
        p_branch_id,
        p_customer_id,
        v_val->>'customer_name',
        p_membership_id,
        v_val->>'plan_name',
        v_catalog_price,
        (v_val->>'duration')::bigint,
        (v_val->>'purchase_date')::date,
        (v_val->>'expiry_date')::date,
        'active',
        v_clean_method,
        'paid',
        v_resolved_staff_id,
        v_resolved_staff_name,
        NULLIF(v_disc_type_resolved, ''),
        NULLIF(v_disc_name_resolved, ''),
        v_discount_amount,
        v_final_amount,
        NULLIF(TRIM(COALESCE(p_notes, '')), ''),
        NOW(),
        NOW()
    );

    -- ── Step 4: Atomic INSERT — app.business_transactions ────────────────────
    INSERT INTO app.business_transactions (
        company_id,
        branch_id,
        reference_id,
        reference_type,
        amount,
        final_amount,
        currency,
        payment_method,
        status,
        notes,
        created_by,
        created_by_user_name,
        paid_at,
        created_at,
        updated_at,
        discount_type,
        discount_name,
        discount_amount
    ) VALUES (
        p_company_id,
        p_branch_id,
        v_purchase_id,
        'membership',
        v_final_amount,
        v_final_amount,
        'INR',
        v_clean_method,
        'paid',
        COALESCE(
            NULLIF(TRIM(COALESCE(p_notes, '')), ''),
            'Membership Enrollment: ' || (v_val->>'plan_name')
        ),
        v_resolved_staff_id,
        v_resolved_staff_name,
        NOW(),
        NOW(),
        NOW(),
        NULLIF(v_disc_type_resolved, ''),
        NULLIF(v_disc_name_resolved, ''),
        v_discount_amount
    )
    RETURNING payment_id INTO v_payment_id;

    -- ── Step 5: Atomic INSERT — app.discount_usages (conditional) ────────────
    -- Fires ONLY when a discount was actually applied (discount_amount > 0
    -- and a valid discount_id was resolved from Step 2).
    IF v_discount_amount > 0 AND v_disc_id_resolved IS NOT NULL THEN
        INSERT INTO app.discount_usages (
            company_id,
            branch_id,
            customer_id,
            reference_type,
            reference_id,
            payment_id,
            discount_type,
            discount_id,
            membership_plan_id,
            discount_name,
            discount_amount,
            status,
            staff_id,
            staff_name,
            used_at,
            created_at,
            updated_at
        ) VALUES (
            p_company_id,
            p_branch_id,
            p_customer_id,
            'membership',
            v_purchase_id,
            v_payment_id,
            v_disc_type_resolved,
            v_disc_id_resolved,
            p_membership_id,
            v_disc_name_resolved,
            v_discount_amount,
            'applied',
            v_resolved_staff_id,
            v_resolved_staff_name,
            NOW(),
            NOW(),
            NOW()
        );
    END IF;

    -- Return standardized authoritative response
    RETURN jsonb_build_object(
        'success',          true,
        'purchase_id',      v_purchase_id,
        'payment_id',       v_payment_id,
        'customer_id',      p_customer_id,
        'customer_name',    v_val->>'customer_name',
        'plan_name',        v_val->>'plan_name',
        'purchase_date',    v_val->>'purchase_date',
        'expiry_date',      v_val->>'expiry_date',
        'catalog_price',    v_catalog_price,
        'discount_amount',  v_discount_amount,
        'final_amount',     v_final_amount
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.assign_membership_atomic(p_company_id uuid, p_branch_id uuid, p_membership_id uuid, p_customer_id uuid, p_customer_phone text DEFAULT NULL::text, p_customer_name text DEFAULT NULL::text, p_customer_email text DEFAULT NULL::text, p_payment_method text DEFAULT 'cash'::text, p_purchase_date date DEFAULT CURRENT_DATE, p_discount_type text DEFAULT NULL::text, p_discount_name text DEFAULT NULL::text, p_discount_id uuid DEFAULT NULL::uuid, p_discount_amount numeric DEFAULT 0, p_final_amount numeric DEFAULT NULL::numeric, p_assigned_by_user_id uuid DEFAULT NULL::uuid, p_assigned_by_user_name text DEFAULT 'System'::text, p_notes text DEFAULT NULL::text, p_purchase_id uuid DEFAULT NULL::uuid, p_is_renewal boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
BEGIN
    RETURN app.assign_membership_atomic(
        p_company_id,
        p_branch_id,
        p_membership_id,
        p_customer_id,
        p_customer_phone,
        p_customer_name,
        p_customer_email,
        p_payment_method,
        p_purchase_date,
        p_discount_type,
        p_discount_name,
        p_discount_id,
        p_discount_amount,
        p_final_amount,
        p_assigned_by_user_id,
        p_assigned_by_user_name,
        p_notes,
        p_purchase_id,
        p_is_renewal
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.assign_membership_atomic(uuid, uuid, uuid, uuid, text, text, text, text, date, text, text, uuid, numeric, numeric, uuid, text, text, uuid, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.assign_membership_atomic(uuid, uuid, uuid, uuid, text, text, text, text, date, text, text, uuid, numeric, numeric, uuid, text, text, uuid, boolean) TO authenticated, service_role;

SELECT protection.lock_object('assign_membership_atomic');

-- 4. Allow all logged-in company users to freely mark notifications read
CREATE OR REPLACE FUNCTION app.mark_notification_read_atomic(p_notification_id uuid, p_company_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_company_id uuid;
    v_branch_id  uuid;
BEGIN
    IF p_notification_id IS NULL THEN
        RAISE EXCEPTION 'p_notification_id is mandatory';
    END IF;

    SELECT company_id, branch_id
    INTO v_company_id, v_branch_id
    FROM app.notifications
    WHERE id = p_notification_id
    LIMIT 1;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Notification not found.';
    END IF;

    IF p_company_id IS NOT NULL AND v_company_id <> p_company_id THEN
        RAISE EXCEPTION 'Access denied: Notification does not belong to this company.' USING ERRCODE = '42501';
    END IF;

    IF NOT shared.verify_tenant_access(v_company_id, v_branch_id) THEN
        RAISE EXCEPTION 'Access denied: Invalid company or branch context.' USING ERRCODE = '42501';
    END IF;

    PERFORM shared.check_subscription(v_company_id);

    UPDATE app.notifications
    SET
        is_read = true,
        read_at = NOW()
    WHERE id = p_notification_id
      AND company_id = v_company_id;

    RETURN jsonb_build_object('success', true, 'notification_id', p_notification_id);
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('success', false, 'error', SQLERRM);
END;
$function$;

CREATE OR REPLACE FUNCTION public.mark_all_notifications_read(p_company_id uuid, p_branch_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_updated_count integer;
BEGIN
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory' USING ERRCODE = 'P0001';
    END IF;

    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Access denied: Invalid company or branch context.' USING ERRCODE = '42501';
    END IF;

    PERFORM shared.check_subscription(p_company_id);

    UPDATE app.notifications
    SET
        is_read = true,
        read_at = NOW()
    WHERE company_id = p_company_id
      AND is_read = false
      AND (p_branch_id IS NULL OR branch_id IS NULL OR branch_id = p_branch_id);

    GET DIAGNOSTICS v_updated_count = ROW_COUNT;

    RETURN jsonb_build_object(
        'success', true,
        'marked_read', v_updated_count
    );
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object(
        'success', false,
        'error', SQLERRM
    );
END;
$function$;

-- 5. Delegable Billing & Add-on Permissions (Owners always pass check_permission)
CREATE OR REPLACE FUNCTION app.cancel_subscription_addon_atomic(p_company_id uuid, p_addon_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
  v_now           timestamptz := NOW();
  v_updated_count integer := 0;
BEGIN
  IF NOT shared.verify_tenant_access(p_company_id, NULL) THEN
    RAISE EXCEPTION 'Access denied: Invalid company context.';
  END IF;

  PERFORM shared.check_permission(p_company_id, 'billing_manage_addons');

  UPDATE platform.subscription_add_ons
  SET
    status     = 'cancelling',
    updated_at = v_now
  WHERE company_id = p_company_id
    AND addon_id   = p_addon_id
    AND LOWER(COALESCE(status, '')) = 'active';

  GET DIAGNOSTICS v_updated_count = ROW_COUNT;

  IF v_updated_count = 0 THEN
    RAISE EXCEPTION 'No active add-on found to cancel.';
  END IF;

  RETURN jsonb_build_object(
    'success',  true,
    'message',  'Add-on scheduled for cancellation at cycle end',
    'addon_id', p_addon_id,
    'status',   'cancelling'
  );
END;
$function$;

CREATE OR REPLACE FUNCTION app.reactivate_subscription_addon_atomic(p_company_id uuid, p_addon_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
  v_now           timestamptz := NOW();
  v_updated_count integer := 0;
BEGIN
  IF NOT shared.verify_tenant_access(p_company_id, NULL) THEN
    RAISE EXCEPTION 'Access denied: Invalid company context.';
  END IF;

  PERFORM shared.check_permission(p_company_id, 'billing_manage_addons');

  UPDATE platform.subscription_add_ons
  SET
    status     = 'active',
    updated_at = v_now
  WHERE company_id = p_company_id
    AND addon_id   = p_addon_id
    AND LOWER(COALESCE(status, '')) = 'cancelling';

  GET DIAGNOSTICS v_updated_count = ROW_COUNT;

  IF v_updated_count = 0 THEN
    RAISE EXCEPTION 'No cancelling add-on found to reactivate.';
  END IF;

  RETURN jsonb_build_object(
    'success',  true,
    'message',  'Add-on reactivated successfully',
    'addon_id', p_addon_id,
    'status',   'active'
  );
END;
$function$;

CREATE OR REPLACE FUNCTION app.save_billing_information_atomic(p_company_id uuid, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
  v_existing_id uuid;
  v_new_id      uuid := gen_random_uuid();
  v_now         timestamptz := NOW();
BEGIN
  IF NOT shared.verify_tenant_access(p_company_id, NULL) THEN
    RAISE EXCEPTION 'Access denied: Invalid company context.';
  END IF;

  PERFORM shared.check_any_permission(p_company_id, ARRAY['billing_change_plan', 'billing_manage_addons', 'billing_cancel_subscription', 'billing_subscription_management']);

  SELECT id INTO v_existing_id
  FROM shared.company_billing_information
  WHERE company_id = p_company_id
  ORDER BY created_at DESC
  LIMIT 1;

  IF v_existing_id IS NOT NULL THEN
    UPDATE shared.company_billing_information SET
      legal_business_name = COALESCE(NULLIF(TRIM(p_data->>'legal_business_name'), ''), legal_business_name),
      gstin               = COALESCE(NULLIF(TRIM(p_data->>'gstin'), ''), gstin),
      pan                 = COALESCE(NULLIF(TRIM(p_data->>'pan'), ''), pan),
      billing_email       = COALESCE(NULLIF(TRIM(p_data->>'billing_email'), ''), billing_email),
      billing_phone       = COALESCE(NULLIF(TRIM(p_data->>'billing_phone'), ''), billing_phone),
      address_line_1      = COALESCE(NULLIF(TRIM(p_data->>'address_line_1'), ''), address_line_1),
      address_line_2      = COALESCE(NULLIF(TRIM(p_data->>'address_line_2'), ''), address_line_2),
      city                = COALESCE(NULLIF(TRIM(p_data->>'city'), ''), city),
      district            = COALESCE(NULLIF(TRIM(p_data->>'district'), ''), district),
      state               = COALESCE(NULLIF(TRIM(p_data->>'state'), ''), state),
      pin_code            = COALESCE(NULLIF(TRIM(p_data->>'pin_code'), ''), pin_code),
      country             = COALESCE(NULLIF(TRIM(p_data->>'country'), ''), country, 'India'),
      updated_at          = v_now
    WHERE id = v_existing_id;

    RETURN jsonb_build_object('success', true, 'id', v_existing_id);
  ELSE
    INSERT INTO shared.company_billing_information (
      id, company_id, legal_business_name, gstin, pan,
      billing_email, billing_phone, address_line_1, address_line_2,
      city, district, state, pin_code, country,
      created_at, updated_at
    ) VALUES (
      v_new_id, p_company_id,
      NULLIF(TRIM(p_data->>'legal_business_name'), ''),
      NULLIF(TRIM(p_data->>'gstin'), ''),
      NULLIF(TRIM(p_data->>'pan'), ''),
      NULLIF(TRIM(p_data->>'billing_email'), ''),
      NULLIF(TRIM(p_data->>'billing_phone'), ''),
      NULLIF(TRIM(p_data->>'address_line_1'), ''),
      NULLIF(TRIM(p_data->>'address_line_2'), ''),
      NULLIF(TRIM(p_data->>'city'), ''),
      NULLIF(TRIM(p_data->>'district'), ''),
      NULLIF(TRIM(p_data->>'state'), ''),
      NULLIF(TRIM(p_data->>'pin_code'), ''),
      COALESCE(NULLIF(TRIM(p_data->>'country'), ''), 'India'),
      v_now, v_now
    );

    RETURN jsonb_build_object('success', true, 'id', v_new_id);
  END IF;
END;
$function$;

NOTIFY pgrst, 'reload schema';
COMMIT;
