-- ============================================================================
-- Migration: 20270101000001_enforce_granular_rbac_permissions.sql
-- Purpose: Align PostgreSQL RBAC checks, plan features, tenant checks, and
--          legacy public RPC table references with the canonical granular RBAC
--          matrix & security model.
-- ============================================================================
BEGIN;

-- 1. New RBAC & Owner Helpers + Branch-Switch-Aware Tenant Access
CREATE OR REPLACE FUNCTION shared.check_any_permission(p_company_id uuid, p_required_keys text[])
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_uid         uuid := auth.uid();
    v_role        text := auth.role();
    v_user        record;
    v_perm_text   text;
    v_perm_arr    jsonb;
BEGIN
    -- service_role (Edge Functions, admin jobs) always bypasses RBAC
    IF v_role = 'service_role' THEN
        RETURN;
    END IF;

    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'PERMISSION_DENIED: No authenticated session.' USING ERRCODE = '42501';
    END IF;

    SELECT * INTO v_user
    FROM shared.users
    WHERE user_id = v_uid
      AND company_id = p_company_id
      AND status = 'active'
    LIMIT 1;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'PERMISSION_DENIED: User not found in company.' USING ERRCODE = '42501';
    END IF;

    IF LOWER(COALESCE(v_user.role_name, '')) IN ('owner', 'super_admin') THEN
        RETURN;
    END IF;

    SELECT permission_key INTO v_perm_text
    FROM shared.role_permissions
    WHERE role_id    = v_user.role_id
      AND company_id = p_company_id
      AND LOWER(COALESCE(status, '')) = 'active'
    LIMIT 1;

    IF v_perm_text IS NULL THEN
        RAISE EXCEPTION 'PERMISSION_DENIED: No permission record found for role.' USING ERRCODE = '42501';
    END IF;

    BEGIN
        v_perm_arr := v_perm_text::jsonb;
    EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'PERMISSION_DENIED: Malformed permission record.' USING ERRCODE = '42501';
    END;

    IF v_perm_arr ? 'ALL' OR (p_required_keys IS NOT NULL AND v_perm_arr ?| p_required_keys) THEN
        RETURN;
    END IF;

    RAISE EXCEPTION 'PERMISSION_DENIED: Missing one of permissions: %', array_to_string(p_required_keys, ', ')
        USING ERRCODE = 'P0001';
END;
$function$;

REVOKE ALL ON FUNCTION shared.check_any_permission(uuid, text[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION shared.check_any_permission(uuid, text[]) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION shared.check_owner_access(p_company_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_uid  uuid := auth.uid();
    v_role text := auth.role();
    v_user record;
    v_is_owner boolean := false;
BEGIN
    IF v_role = 'service_role' THEN
        RETURN;
    END IF;

    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'PERMISSION_DENIED: No authenticated session.' USING ERRCODE = '42501';
    END IF;

    SELECT * INTO v_user
    FROM shared.users
    WHERE user_id = v_uid
      AND company_id = p_company_id
      AND status = 'active'
    LIMIT 1;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'PERMISSION_DENIED: User not found in company.' USING ERRCODE = '42501';
    END IF;

    IF LOWER(COALESCE(v_user.role_name, '')) IN ('owner', 'super_admin') THEN
        v_is_owner := true;
    ELSE
        SELECT EXISTS (
            SELECT 1 FROM shared.companies c
            WHERE c.company_id = p_company_id
              AND c.owner_user_id = v_uid
        ) INTO v_is_owner;
    END IF;

    IF NOT v_is_owner THEN
        RAISE EXCEPTION 'PERMISSION_DENIED: Owner access required for this action.' USING ERRCODE = '42501';
    END IF;
END;
$function$;

REVOKE ALL ON FUNCTION shared.check_owner_access(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION shared.check_owner_access(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION shared.verify_tenant_access(p_company_id uuid, p_branch_id uuid DEFAULT NULL::uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_uid       uuid := auth.uid();
    v_role      text := auth.role();
    v_user      record;
    v_perm_text text;
    v_perm_arr  jsonb;
BEGIN
    -- Service role (admin / background edge functions) always permitted
    IF v_role = 'service_role' THEN
        RETURN true;
    END IF;

    -- If no authenticated JWT session (e.g. anon during dev bootstrap)
    IF v_uid IS NULL THEN
        IF EXISTS (SELECT 1 FROM shared.companies WHERE company_id = p_company_id AND status = 'active') THEN
            RETURN true;
        END IF;
        RETURN false;
    END IF;

    -- Lookup user in shared.users
    SELECT * INTO v_user
    FROM shared.users
    WHERE user_id = v_uid AND company_id = p_company_id AND status = 'active'
    LIMIT 1;

    IF NOT FOUND THEN
        RETURN false;
    END IF;

    -- If branch specified, verify user belongs to branch, is admin/owner, or holds branch_switch permission
    IF p_branch_id IS NOT NULL AND v_user.branch_id IS NOT NULL THEN
        IF v_user.branch_id <> p_branch_id THEN
            IF LOWER(COALESCE(v_user.role_name, '')) NOT IN ('owner', 'super_admin', 'admin') THEN
                SELECT permission_key INTO v_perm_text
                FROM shared.role_permissions
                WHERE role_id    = v_user.role_id
                  AND company_id = p_company_id
                  AND LOWER(COALESCE(status, '')) = 'active'
                LIMIT 1;

                IF v_perm_text IS NULL THEN
                    RETURN false;
                END IF;

                BEGIN
                    v_perm_arr := v_perm_text::jsonb;
                EXCEPTION WHEN OTHERS THEN
                    RETURN false;
                END;

                IF NOT (v_perm_arr ? 'ALL' OR v_perm_arr ? 'branch_switch') THEN
                    RETURN false;
                END IF;
            END IF;
        END IF;
    END IF;

    RETURN true;
END;
$function$;

-- 2. Fix ADVANCE plan features array (sync from stale ["feature_billing",...] to real ADVANCE feature keys)
UPDATE platform.plan_features
SET feature_key = '["dashboard_access","bookings_management","customers_management","staff_management","staff_schedules","services_management","pos_system","product_management","sales_history","pending_payments","payments_history","marketing_offers","marketing_coupons","marketing_memberships","analytics_overview","reports_access","analytics_expenses","company_settings","user_management","roles_permissions","billing_subscription_management","dashboard_todays_revenue","dashboard_upcoming_appointments","dashboard_completed_appointments","dashboard_no_shows_cancellations","reports_category","reports_detail","report_financial","report_staff_performance","report_bookings","report_customers","report_product_sales","report_discount_usages","report_memberships","branch_management","settings_business","settings_contact","settings_hours","settings_tax","settings_payments","settings_notifications","settings_invoice","settings_invoice_common","settings_invoice_booking","settings_invoice_pos","settings_invoice_membership","notifications","support","issue_history","user_guide","manage_addons"]'
WHERE plan_id = '7c2ffb6f-447e-4ebf-ab73-96d23fedbf89';

-- 3. Owner-Only Billing & Add-on RPCs + Subscription Details Tenant Guard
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

  PERFORM shared.check_owner_access(p_company_id);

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

  PERFORM shared.check_owner_access(p_company_id);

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

  PERFORM shared.check_owner_access(p_company_id);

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

CREATE OR REPLACE FUNCTION public.get_company_subscription_details(p_company_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_subscription_row      record;
    v_subscription_id       text;
    v_plan_id               uuid;
    v_cycle                 text := 'monthly';
    v_subscription_json     jsonb := NULL;
    v_features_json         jsonb := '{"included_keys": [], "excluded_keys": []}'::jsonb;
    v_active_addons_json    jsonb := '[]'::jsonb;
    v_available_addons_json jsonb := '[]'::jsonb;
    v_billing_settings_json jsonb := '{"tax_name": "GST", "tax_rate": 0, "is_active": false}'::jsonb;
    v_billing_info_json     jsonb := NULL;
    v_payment_history_json  jsonb := '[]'::jsonb;
    v_payment_method_json   jsonb := NULL;
    v_all_features          text[];
    v_included_features     text[];
    v_excluded_features     text[];
BEGIN
    -- 1. Validate required company_id & tenant access
    IF p_company_id IS NULL THEN
        RETURN jsonb_build_object(
            'success', false,
            'message', 'company_id is required'
        );
    END IF;

    IF NOT shared.verify_tenant_access(p_company_id, NULL) THEN
        RETURN jsonb_build_object(
            'success', false,
            'message', 'Access denied: Invalid company context.'
        );
    END IF;

    -- 2. Fetch active or latest subscription for this company
    -- Preference order: active, trial, past_due, cancelled
    SELECT 
        s.subscription_id,
        s.company_id,
        s.plan_id,
        s.user_id,
        s.name,
        s.email,
        s.phone,
        s.billing_cycle,
        s.status,
        s.subscription_start_date,
        s.subscription_end_date,
        s.next_billing_at,
        s.billing_amount,
        COALESCE(p.plan_name, s.plan_name, 'Growth') AS plan_name,
        s.auto_renew,
        s.razorpay_subscription_id,
        s.razorpay_customer_id,
        s.remarks,
        p.price_monthly,
        p.price_yearly,
        s.created_at,
        s.updated_at
    INTO v_subscription_row
    FROM public.subscriptions s
    LEFT JOIN public.plans p ON p.plan_id = s.plan_id
    WHERE s.company_id = p_company_id
      AND LOWER(COALESCE(s.status, '')) IN ('active', 'trial', 'past_due', 'cancelled')
    ORDER BY s.created_at DESC
    LIMIT 1;

    -- Fallback: If no subscription found with priority statuses, look for most recent row
    IF v_subscription_row.subscription_id IS NULL THEN
        SELECT 
            s.subscription_id,
            s.company_id,
            s.plan_id,
            s.user_id,
            s.name,
            s.email,
            s.phone,
            s.billing_cycle,
            s.status,
            s.subscription_start_date,
            s.subscription_end_date,
            s.next_billing_at,
            s.billing_amount,
            COALESCE(p.plan_name, s.plan_name, 'Growth') AS plan_name,
            s.auto_renew,
            s.razorpay_subscription_id,
            s.razorpay_customer_id,
            s.remarks,
            p.price_monthly,
            p.price_yearly,
            s.created_at,
            s.updated_at
        INTO v_subscription_row
        FROM public.subscriptions s
        LEFT JOIN public.plans p ON p.plan_id = s.plan_id
        WHERE s.company_id = p_company_id
        ORDER BY s.created_at DESC
        LIMIT 1;
    END IF;

    -- Format subscription JSON if record exists
    IF v_subscription_row.subscription_id IS NOT NULL THEN
        v_subscription_id := v_subscription_row.subscription_id;
        v_plan_id         := v_subscription_row.plan_id;
        v_cycle           := LOWER(COALESCE(v_subscription_row.billing_cycle, 'monthly'));

        v_subscription_json := jsonb_build_object(
            'subscription_id',          v_subscription_row.subscription_id,
            'company_id',               v_subscription_row.company_id,
            'plan_id',                  v_subscription_row.plan_id,
            'plan_name',                v_subscription_row.plan_name,
            'billing_cycle',            v_cycle,
            'billing_amount',           COALESCE(v_subscription_row.billing_amount, 0),
            'status',                   COALESCE(v_subscription_row.status, 'active'),
            'auto_renew',               COALESCE(v_subscription_row.auto_renew, true),
            'subscription_start_date',  v_subscription_row.subscription_start_date,
            'subscription_end_date',    v_subscription_row.subscription_end_date,
            'next_billing_at',          v_subscription_row.next_billing_at,
            'razorpay_subscription_id', v_subscription_row.razorpay_subscription_id,
            'razorpay_customer_id',     v_subscription_row.razorpay_customer_id,
            'remarks',                  v_subscription_row.remarks,
            'created_at',               v_subscription_row.created_at
        );
    END IF;

    -- 3. Plan Features Catalog & Included/Excluded Sets
    SELECT COALESCE(array_agg(DISTINCT feature_key), ARRAY[]::text[])
    INTO v_all_features
    FROM public.plan_features
    WHERE feature_key IS NOT NULL;

    IF v_plan_id IS NOT NULL THEN
        SELECT COALESCE(array_agg(DISTINCT feature_key), ARRAY[]::text[])
        INTO v_included_features
        FROM public.plan_features
        WHERE plan_id = v_plan_id;
    ELSE
        v_included_features := ARRAY[]::text[];
    END IF;

    SELECT COALESCE(array_agg(f), ARRAY[]::text[])
    INTO v_excluded_features
    FROM unnest(v_all_features) AS f
    WHERE f <> ALL(v_included_features);

    v_features_json := jsonb_build_object(
        'included_keys', to_jsonb(v_included_features),
        'excluded_keys', to_jsonb(v_excluded_features)
    );

    -- 4. Active Add-ons for current subscription
    IF v_subscription_id IS NOT NULL THEN
        SELECT COALESCE(jsonb_agg(
            jsonb_build_object(
                'id',             sa.addon_id,
                'sub_addon_id',   sa.id,
                'name',           COALESCE(sa.addon_name, a.name, 'Add-on'),
                'description',    COALESCE(a.description, ''),
                'price',          COALESCE(sa.price, CASE WHEN v_cycle IN ('yearly', 'annual', 'annually') THEN a.price_yearly ELSE a.price_monthly END, 0),
                'price_monthly',  COALESCE(a.price_monthly, 0),
                'price_yearly',   COALESCE(a.price_yearly, 0),
                'status',         COALESCE(sa.status, 'active'),
                'started_at',     sa.started_at,
                'ended_at',       sa.ended_at
            ) ORDER BY sa.started_at DESC, sa.id ASC
        ), '[]'::jsonb)
        INTO v_active_addons_json
        FROM public.subscription_add_ons sa
        LEFT JOIN public.add_ons a ON a.addon_id = sa.addon_id
        WHERE sa.subscription_id = v_subscription_id
          AND LOWER(COALESCE(sa.status, '')) IN ('active', 'cancelling');
    END IF;

    -- 5. Available Add-ons Master Catalog
    -- Uses price_monthly and price_yearly from add_ons definition
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id',                addon_id,
            'name',              name,
            'description',       COALESCE(description, ''),
            'price',             COALESCE(CASE WHEN v_cycle IN ('yearly', 'annual', 'annually') THEN price_yearly ELSE price_monthly END, price_monthly, 0),
            'price_monthly',     COALESCE(price_monthly, 0),
            'price_yearly',      COALESCE(price_yearly, 0),
            'duration_monthly',  duration_monthly,
            'duration_yearly',   duration_yearly,
            'status',            COALESCE(status, 'active')
        ) ORDER BY price_monthly ASC NULLS LAST, name ASC
    ), '[]'::jsonb)
    INTO v_available_addons_json
    FROM public.add_ons
    WHERE LOWER(COALESCE(status, 'active')) = 'active';

    IF jsonb_array_length(v_available_addons_json) = 0 THEN
        SELECT COALESCE(jsonb_agg(
            jsonb_build_object(
                'id',                addon_id,
                'name',              name,
                'description',       COALESCE(description, ''),
                'price',             COALESCE(CASE WHEN v_cycle IN ('yearly', 'annual', 'annually') THEN price_yearly ELSE price_monthly END, price_monthly, 0),
                'price_monthly',     COALESCE(price_monthly, 0),
                'price_yearly',      COALESCE(price_yearly, 0),
                'duration_monthly',  duration_monthly,
                'duration_yearly',   duration_yearly,
                'status',            COALESCE(status, 'active')
            ) ORDER BY price_monthly ASC NULLS LAST, name ASC
        ), '[]'::jsonb)
        INTO v_available_addons_json
        FROM public.add_ons;
    END IF;

    -- 6. Billing Settings (Tax configuration)
    SELECT jsonb_build_object(
        'tax_name',   COALESCE(TRIM(tax_name), 'GST'),
        'tax_rate',   COALESCE(tax_rate, 0),
        'is_active',  COALESCE(is_active, false)
    )
    INTO v_billing_settings_json
    FROM public.billing_settings
    WHERE company_id = p_company_id
    ORDER BY created_at DESC
    LIMIT 1;

    IF v_billing_settings_json IS NULL THEN
        v_billing_settings_json := jsonb_build_object(
            'tax_name',  'GST',
            'tax_rate',  0,
            'is_active', false
        );
    END IF;

    -- 7. Company Billing Information
    SELECT jsonb_build_object(
        'id',                  id,
        'company_id',          company_id,
        'legal_business_name', legal_business_name,
        'gstin',               gstin,
        'pan',                 pan,
        'billing_email',       billing_email,
        'billing_phone',       billing_phone,
        'address_line_1',      address_line_1,
        'address_line_2',      address_line_2,
        'city',                city,
        'district',            district,
        'state',               state,
        'pin_code',            pin_code,
        'country',             COALESCE(country, 'India')
    )
    INTO v_billing_info_json
    FROM public.company_billing_information
    WHERE company_id = p_company_id
    ORDER BY created_at DESC
    LIMIT 1;

    -- 8. Payment History (From payments table)
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id',              COALESCE(invoice_id, payment_id, order_id, 'PAY-' || id::text),
            'raw_id',          id,
            'order_id',        order_id,
            'payment_id',      payment_id,
            'invoice_id',      invoice_id,
            'subscription_id', subscription_id,
            'amount',          COALESCE(amount, 0),
            'status',          COALESCE(status, 'paid'),
            'payment_method',  COALESCE(payment_method, 'Razorpay'),
            'created_at',      created_at,
            'plan_id',         plan_id
        ) ORDER BY created_at DESC
    ), '[]'::jsonb)
    INTO v_payment_history_json
    FROM public.payments
    WHERE company_id = p_company_id;

    -- 9. Latest Payment Method Details
    SELECT jsonb_build_object(
        'payment_method', COALESCE(payment_method, 'Razorpay'),
        'payment_id',     payment_id,
        'created_at',     created_at
    )
    INTO v_payment_method_json
    FROM public.payments
    WHERE company_id = p_company_id
      AND LOWER(COALESCE(status, '')) = 'paid'
    ORDER BY created_at DESC
    LIMIT 1;

    -- 10. Assemble and Return Master Response
    RETURN jsonb_build_object(
        'success',              true,
        'company_id',           p_company_id,
        'subscription',         v_subscription_json,
        'features',             v_features_json,
        'active_addons',        v_active_addons_json,
        'available_addons',     v_available_addons_json,
        'billing_settings',     v_billing_settings_json,
        'billing_information',  v_billing_info_json,
        'payment_history',      v_payment_history_json,
        'payment_method',       v_payment_method_json
    );

EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object(
        'success', false,
        'message', SQLERRM,
        'detail',  SQLSTATE
    );
END;
$function$;

-- 4. Roles & Permissions RPCs
CREATE OR REPLACE FUNCTION app.create_role_atomic(p_company_id uuid, p_branch_id uuid, p_role_name text, p_description text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
  v_new_role_id uuid;
  v_exists      boolean;
BEGIN
  IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
    RAISE EXCEPTION 'Access denied: Invalid company or branch context.';
  END IF;

  PERFORM shared.check_subscription(p_company_id);
  PERFORM shared.check_plan_feature(p_company_id, 'roles_permissions');
  PERFORM shared.check_permission(p_company_id, 'role_create');

  IF LOWER(p_role_name) = 'owner' THEN
    RAISE EXCEPTION 'Owner is a protected role name and cannot be created.';
  END IF;

  -- Name uniqueness (case-insensitive) within company
  SELECT EXISTS(
    SELECT 1 FROM shared.roles
    WHERE company_id = p_company_id
      AND LOWER(role_name) = LOWER(p_role_name)
      AND status <> 'deleted'
  ) INTO v_exists;
  IF v_exists THEN
    RAISE EXCEPTION 'A role with this name already exists in your company.';
  END IF;

  v_new_role_id := gen_random_uuid();

  INSERT INTO shared.roles (
    role_id, company_id, branch_id,
    role_name, description,
    is_default, status,
    created_at, updated_at
  ) VALUES (
    v_new_role_id, p_company_id, p_branch_id,
    p_role_name, COALESCE(p_description, p_role_name || ' role'),
    false, 'active',
    NOW(), NOW()
  );

  RETURN jsonb_build_object('success', true, 'role_id', v_new_role_id);
END;
$function$;

CREATE OR REPLACE FUNCTION app.update_role_atomic(p_company_id uuid, p_role_id uuid, p_role_name text, p_description text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
  v_current_name text;
  v_exists       boolean;
BEGIN
  IF NOT shared.verify_tenant_access(p_company_id, NULL) THEN
    RAISE EXCEPTION 'Access denied: Invalid company or branch context.';
  END IF;

  PERFORM shared.check_subscription(p_company_id);
  PERFORM shared.check_plan_feature(p_company_id, 'roles_permissions');
  PERFORM shared.check_permission(p_company_id, 'role_update');

  SELECT role_name INTO v_current_name
  FROM shared.roles
  WHERE role_id = p_role_id AND company_id = p_company_id AND status <> 'deleted';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Role not found.';
  END IF;

  IF LOWER(v_current_name) = 'owner' THEN
    RAISE EXCEPTION 'Owner role cannot be modified.';
  END IF;

  IF LOWER(p_role_name) = 'owner' THEN
    RAISE EXCEPTION 'Owner is a protected role name.';
  END IF;

  -- Uniqueness check (excluding self)
  SELECT EXISTS(
    SELECT 1 FROM shared.roles
    WHERE company_id = p_company_id
      AND LOWER(role_name) = LOWER(p_role_name)
      AND role_id <> p_role_id
      AND status <> 'deleted'
  ) INTO v_exists;
  IF v_exists THEN
    RAISE EXCEPTION 'Another role with this name already exists.';
  END IF;

  UPDATE shared.roles SET
    role_name   = p_role_name,
    description = COALESCE(p_description, description),
    updated_at  = NOW()
  WHERE role_id = p_role_id AND company_id = p_company_id;

  RETURN jsonb_build_object('success', true);
END;
$function$;

CREATE OR REPLACE FUNCTION app.delete_role_atomic(p_company_id uuid, p_role_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
  v_role_name   text;
  v_user_count  integer;
BEGIN
  IF NOT shared.verify_tenant_access(p_company_id, NULL) THEN
    RAISE EXCEPTION 'Access denied: Invalid company or branch context.';
  END IF;

  PERFORM shared.check_subscription(p_company_id);
  PERFORM shared.check_plan_feature(p_company_id, 'roles_permissions');
  PERFORM shared.check_permission(p_company_id, 'role_delete');

  SELECT role_name INTO v_role_name
  FROM shared.roles
  WHERE role_id = p_role_id AND company_id = p_company_id AND status <> 'deleted';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Role not found.';
  END IF;

  IF LOWER(v_role_name) = 'owner' THEN
    RAISE EXCEPTION 'Owner role cannot be deleted.';
  END IF;

  -- Block deletion if active users are assigned to this role
  SELECT COUNT(*) INTO v_user_count
  FROM shared.users
  WHERE role_id = p_role_id AND company_id = p_company_id AND status = 'active';

  IF v_user_count > 0 THEN
    RAISE EXCEPTION 'Cannot delete role: % active user(s) are assigned to it. Reassign them first.', v_user_count;
  END IF;

  -- Soft-delete the role
  UPDATE shared.roles SET
    status     = 'deleted',
    updated_at = NOW()
  WHERE role_id = p_role_id AND company_id = p_company_id;

  -- Hard-delete all permission rows for this role
  DELETE FROM shared.role_permissions
  WHERE role_id = p_role_id AND company_id = p_company_id;

  RETURN jsonb_build_object('success', true);
END;
$function$;

CREATE OR REPLACE FUNCTION app.save_role_permissions_atomic(p_company_id uuid, p_branch_id uuid, p_role_id uuid, p_role_name text, p_permission_keys jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_role_name     text;
    v_existing_ids  uuid[];
    v_primary_id    uuid;
    v_extra_ids     uuid[];
BEGIN
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Access denied: Invalid company or branch context.';
    END IF;
    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_plan_feature(p_company_id, 'roles_permissions');
    IF EXISTS (
        SELECT 1 FROM shared.role_permissions
        WHERE role_id = p_role_id AND company_id = p_company_id
    ) THEN
        PERFORM shared.check_permission(p_company_id, 'role_update');
    ELSE
        PERFORM shared.check_any_permission(p_company_id, ARRAY['role_create', 'role_update']);
    END IF;

    SELECT role_name INTO v_role_name
    FROM shared.roles
    WHERE role_id = p_role_id AND company_id = p_company_id AND status <> 'deleted';

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Role not found.';
    END IF;

    IF LOWER(v_role_name) = 'owner' THEN
        RAISE EXCEPTION 'Owner role permissions cannot be modified.';
    END IF;

    SELECT ARRAY_AGG(id ORDER BY created_at) INTO v_existing_ids
    FROM shared.role_permissions
    WHERE role_id = p_role_id AND company_id = p_company_id;

    IF v_existing_ids IS NOT NULL AND array_length(v_existing_ids, 1) > 0 THEN
        v_primary_id := v_existing_ids[1];
        UPDATE shared.role_permissions SET
            branch_id      = p_branch_id,
            role_name      = p_role_name,
            permission_key = p_permission_keys::text,
            status         = 'active',
            updated_at     = NOW()
        WHERE id = v_primary_id;

        IF array_length(v_existing_ids, 1) > 1 THEN
            v_extra_ids := v_existing_ids[2:];
            DELETE FROM shared.role_permissions WHERE id = ANY(v_extra_ids);
        END IF;
    ELSE
        INSERT INTO shared.role_permissions (
            id, company_id, branch_id,
            role_id, role_name,
            permission_key, status,
            created_at, updated_at
        ) VALUES (
            gen_random_uuid(), p_company_id, p_branch_id,
            p_role_id, p_role_name,
            p_permission_keys::text, 'active',
            NOW(), NOW()
        );
    END IF;

    RETURN jsonb_build_object('success', true);
END;
$function$;

-- 5. Bookings Payment/Status & Product Stock (unlock protected booking RPCs, patch, and re-lock)
SELECT protection.unlock_object('process_booking_payment_atomic', 'Allow collect_payment, upcoming_collect_payment, and pending_payments_collect in RBAC alignment');
SELECT protection.unlock_object('update_booking_status_atomic', 'Enforce cancel_booking granular permission and allow collect roles to complete paid bookings');

CREATE OR REPLACE FUNCTION app.process_booking_payment_atomic(p_booking_id uuid, p_payment_method text, p_discount_type text DEFAULT NULL::text, p_discount_name text DEFAULT NULL::text, p_discount_amount numeric DEFAULT NULL::numeric, p_final_amount numeric DEFAULT NULL::numeric, p_notes text DEFAULT NULL::text, p_discount_id uuid DEFAULT NULL::uuid)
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
    PERFORM shared.check_any_permission(v_company_id, ARRAY['collect_payment', 'upcoming_collect_payment', 'pending_payments_collect']);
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

CREATE OR REPLACE FUNCTION app.update_booking_status_atomic(p_booking_id uuid, p_company_id uuid, p_branch_id uuid DEFAULT NULL::uuid, p_new_status text DEFAULT NULL::text, p_notes text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_booking           record;
    v_raw_status        text;
    v_norm_status       text;
    v_rows_updated      integer;
BEGIN
    -- =========================================================================
    -- SECTION 1: SECURITY & AUTH GATES (The Vault Door)
    -- =========================================================================
    IF p_booking_id IS NULL THEN
        RAISE EXCEPTION 'booking_id is required.';
    END IF;

    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is required.';
    END IF;

    -- Gate 1: Tenant check
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Access to company % / branch % denied.', p_company_id, p_branch_id;
    END IF;

    -- Gate 2: Subscription check
    PERFORM shared.check_subscription(p_company_id);

    -- Gate 3: Plan feature check
    PERFORM shared.check_plan_feature(p_company_id, 'bookings_management');

    -- Gate 4: Granular status permission check (completing post-payment allowed for collect roles too)
    v_raw_status := LOWER(TRIM(COALESCE(p_new_status, '')));
    IF v_raw_status = 'completed' THEN
        PERFORM shared.check_any_permission(p_company_id, ARRAY['cancel_booking', 'collect_payment', 'upcoming_collect_payment', 'pending_payments_collect']);
    ELSE
        PERFORM shared.check_permission(p_company_id, 'cancel_booking');
    END IF;

    -- =========================================================================
    -- SECTION 2: CORE LOGIC (3 Steps)
    -- =========================================================================

    -- ─────────────────────────────────────────────────────────────────────────
    -- Step 1: Status Alias Normalization & State Machine Guards
    -- ─────────────────────────────────────────────────────────────────────────
    v_raw_status := LOWER(TRIM(COALESCE(p_new_status, '')));

    IF v_raw_status IN ('in-progress', 'in_progress', 'in-service', 'inprogress') THEN
        v_norm_status := 'in_progress';
    ELSIF v_raw_status IN ('no-show', 'no_show', 'noshow') THEN
        v_norm_status := 'no-show';
    ELSIF v_raw_status IN ('booked', 'confirmed', 'completed', 'cancelled') THEN
        v_norm_status := v_raw_status;
    ELSE
        RAISE EXCEPTION 'Invalid booking status: %. Allowed: booked, confirmed, in_progress, completed, cancelled, no-show', p_new_status;
    END IF;

    -- Lock and fetch existing booking summary row
    SELECT * INTO v_booking
    FROM app.bookings_for_business_transaction
    WHERE booking_id = p_booking_id AND company_id = p_company_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Booking % not found for this company.', p_booking_id;
    END IF;

    -- State machine guardrails:
    -- Guard 1: Completed bookings cannot transition back to booked or in_progress
    IF LOWER(COALESCE(v_booking.booking_status, '')) = 'completed' AND v_norm_status IN ('booked', 'in_progress') THEN
        RAISE EXCEPTION 'Completed bookings cannot transition back to %', v_norm_status;
    END IF;

    -- Guard 2: Cancelled bookings cannot jump directly to completed
    IF LOWER(COALESCE(v_booking.booking_status, '')) = 'cancelled' AND v_norm_status = 'completed' THEN
        RAISE EXCEPTION 'Cancelled bookings cannot transition directly to completed';
    END IF;

    -- Guard 3: Completion requires paid status
    IF v_norm_status = 'completed' THEN
        IF LOWER(COALESCE(v_booking.payment_status, 'pending')) <> 'paid' THEN
            RAISE EXCEPTION 'Cannot mark booking as completed: Payment status is % (must be paid before completion)', v_booking.payment_status;
        END IF;
    END IF;

    -- ─────────────────────────────────────────────────────────────────────────
    -- Step 2: Atomic Update across Bookings Tables
    -- ─────────────────────────────────────────────────────────────────────────
    -- Update all line items in app.bookings
    UPDATE app.bookings
    SET
        booking_status = v_norm_status,
        notes          = COALESCE(p_notes, notes),
        updated_at     = NOW()
    WHERE booking_id = p_booking_id;

    -- Update summary row in app.bookings_for_business_transaction
    UPDATE app.bookings_for_business_transaction
    SET
        booking_status = v_norm_status,
        notes          = COALESCE(p_notes, notes),
        updated_at     = NOW()
    WHERE booking_id = p_booking_id;

    GET DIAGNOSTICS v_rows_updated = ROW_COUNT;
    IF v_rows_updated = 0 THEN
        RAISE EXCEPTION 'Failed to update booking summary for booking %', p_booking_id;
    END IF;

    -- ─────────────────────────────────────────────────────────────────────────
    -- Step 3: Financial Triad Synchronization (app.business_transactions)
    -- ─────────────────────────────────────────────────────────────────────────
    -- If status is cancelled or no-show, cancel any open unpaid receivable
    IF v_norm_status IN ('cancelled', 'no-show') THEN
        UPDATE app.business_transactions
        SET
            status     = 'cancelled',
            updated_at = NOW()
        WHERE reference_id   = p_booking_id
          AND reference_type = 'booking'
          AND status         = 'created';
    END IF;

    RETURN jsonb_build_object(
        'success',          true,
        'booking_id',       p_booking_id,
        'previous_status',  v_booking.booking_status,
        'new_status',       v_norm_status,
        'payment_status',   v_booking.payment_status,
        'message',          format('Booking status successfully updated from %s to %s', v_booking.booking_status, v_norm_status)
    );
END;
$function$;

CREATE OR REPLACE FUNCTION app.adjust_product_stock_atomic(p_company_id uuid, p_branch_id uuid, p_product_id uuid, p_delta_quantity bigint, p_reason text DEFAULT 'manual_adjustment'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_curr_stock bigint;
    v_prod_name text;
    v_new_stock bigint;
BEGIN
    -- 1. Tenant Verification, Subscription & Granular Permission
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Access denied: Invalid company or branch context.';
    END IF;
    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_plan_feature(p_company_id, 'product_management');
    PERFORM shared.check_permission(p_company_id, 'update_product');

    -- 2. Existence Check and Row Lock
    SELECT stock_quantity, product_name INTO v_curr_stock, v_prod_name
    FROM app.products
    WHERE product_id = p_product_id
      AND company_id = p_company_id
      AND status != 'deleted'
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Product not found or has been deleted.';
    END IF;

    -- 3. Negative Stock Guard
    v_new_stock := COALESCE(v_curr_stock, 0) + p_delta_quantity;
    IF v_new_stock < 0 THEN
        RAISE EXCEPTION 'Insufficient stock for product "%". Current stock: %, requested change: %.',
            v_prod_name, v_curr_stock, p_delta_quantity;
    END IF;

    -- 4. Update Stock
    UPDATE app.products
    SET stock_quantity = v_new_stock,
        updated_at = NOW()
    WHERE product_id = p_product_id
      AND company_id = p_company_id;

    RETURN jsonb_build_object(
        'product_id',     p_product_id,
        'product_name',   v_prod_name,
        'previous_stock', v_curr_stock,
        'delta',          p_delta_quantity,
        'new_stock',      v_new_stock,
        'reason',         COALESCE(p_reason, 'manual_adjustment')
    );
END;
$function$;

SELECT protection.lock_object('process_booking_payment_atomic');
SELECT protection.lock_object('update_booking_status_atomic');

-- 6. Offers & Coupons Granular RBAC
CREATE OR REPLACE FUNCTION app.create_offer_atomic(p_company_id uuid, p_branch_id uuid, p_offer_name text, p_discount_type text, p_discount_value numeric, p_min_bill_amount numeric DEFAULT NULL::numeric, p_valid_from date DEFAULT NULL::date, p_valid_to date DEFAULT NULL::date, p_all_services boolean DEFAULT false, p_all_products boolean DEFAULT false, p_all_memberships boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
    DECLARE
        v_clean_name    text := TRIM(COALESCE(p_offer_name, ''));
        v_clean_type    text := LOWER(TRIM(COALESCE(p_discount_type, '')));
        v_new_id        uuid := gen_random_uuid();
        v_offer         app.offers%ROWTYPE;
    BEGIN
        -- -------------------------------------------------------------------------
        -- SECTION 1: SECURITY CHECKS, PRECONDITIONS & AUTHORIZATION GATES
        -- -------------------------------------------------------------------------

        -- 1.1 Input Parameter Mandatory Guards
        IF p_company_id IS NULL THEN
            RAISE EXCEPTION 'company_id is mandatory.' USING ERRCODE = 'P0001';
        END IF;

        IF v_clean_name IS NULL OR v_clean_name = '' THEN
            RAISE EXCEPTION 'Offer name is required.' USING ERRCODE = 'P0001';
        END IF;

        IF p_discount_value IS NULL OR p_discount_value <= 0 THEN
            RAISE EXCEPTION 'Discount value must be greater than zero.' USING ERRCODE = 'P0001';
        END IF;

        -- 1.2 Multi-Tenant Boundary Enforcement
        IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
            RAISE EXCEPTION 'Access denied: Invalid company or branch context.' USING ERRCODE = '42501';
        END IF;

        -- 1.3 Gate 1: Subscription Active Check
        PERFORM shared.check_subscription(p_company_id);

        -- 1.4 Gate 2: SaaS Plan Feature Check (Ensures plan includes marketing offers)
        PERFORM shared.check_plan_feature(p_company_id, 'marketing_offers');

        -- 1.5 Gate 3: RBAC Permission Check (Ensures caller has marketing_offers permission)
        PERFORM shared.check_permission(p_company_id, 'create_offer');

        -- -------------------------------------------------------------------------
        -- SECTION 2: CORE BUSINESS LOGIC (SEQUENTIAL & ATOMIC)
        -- -------------------------------------------------------------------------

        -- Step 2.1: Duplicate Name Guard (per company and branch, non-deleted)
        IF EXISTS (
            SELECT 1 FROM app.offers
            WHERE company_id = p_company_id
              AND (branch_id = p_branch_id OR branch_id IS NULL OR p_branch_id IS NULL)
              AND LOWER(offer_name) = LOWER(v_clean_name)
              AND status != 'deleted'
        ) THEN
            RAISE EXCEPTION 'An offer with name "%" already exists.', v_clean_name USING ERRCODE = 'P0001';
        END IF;

        -- Step 2.2: Discount Type Normalization & Range Checks
        IF v_clean_type = 'flat' THEN
            v_clean_type := 'fixed';
        END IF;

        IF v_clean_type NOT IN ('percentage', 'fixed') THEN
            RAISE EXCEPTION 'Invalid discount type. Must be "percentage" or "fixed".' USING ERRCODE = 'P0001';
        END IF;

        IF v_clean_type = 'percentage' AND p_discount_value > 100 THEN
            RAISE EXCEPTION 'Percentage discount cannot exceed 100%%.' USING ERRCODE = 'P0001';
        END IF;

        -- Step 2.3: Date Validity Guard
        IF p_valid_from IS NOT NULL AND p_valid_to IS NOT NULL AND p_valid_from > p_valid_to THEN
            RAISE EXCEPTION 'Valid from date cannot be after valid to date.' USING ERRCODE = 'P0001';
        END IF;

        -- Step 2.4: Minimum Bill Amount Guard
        IF p_min_bill_amount IS NOT NULL AND p_min_bill_amount < 0 THEN
            RAISE EXCEPTION 'Minimum bill amount cannot be negative.' USING ERRCODE = 'P0001';
        END IF;

        -- Step 2.5: Atomic Insert into app.offers
        INSERT INTO app.offers (
            offer_id,
            id,
            company_id,
            branch_id,
            offer_name,
            discount_type,
            discount_value,
            min_bill_amount,
            valid_from,
            valid_to,
            status,
            all_services,
            all_products,
            all_memberships,
            created_at,
            updated_at
        ) VALUES (
            v_new_id,
            v_new_id,
            p_company_id,
            p_branch_id,
            v_clean_name,
            v_clean_type,
            p_discount_value,
            p_min_bill_amount,
            p_valid_from,
            p_valid_to,
            'active',
            COALESCE(p_all_services, false),
            COALESCE(p_all_products, false),
            COALESCE(p_all_memberships, false),
            NOW(),
            NOW()
        )
        RETURNING * INTO v_offer;

        -- Step 2.6: Authoritative Output
        RETURN to_jsonb(v_offer);
    END;
    $function$;

CREATE OR REPLACE FUNCTION app.update_offer_atomic(p_company_id uuid, p_branch_id uuid, p_offer_id uuid, p_offer_name text, p_discount_type text, p_discount_value numeric, p_min_bill_amount numeric DEFAULT NULL::numeric, p_valid_from date DEFAULT NULL::date, p_valid_to date DEFAULT NULL::date, p_status text DEFAULT 'active'::text, p_all_services boolean DEFAULT false, p_all_products boolean DEFAULT false, p_all_memberships boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
    DECLARE
        v_clean_name    text := TRIM(COALESCE(p_offer_name, ''));
        v_clean_type    text := LOWER(TRIM(COALESCE(p_discount_type, '')));
        v_offer         app.offers%ROWTYPE;
    BEGIN
        -- -------------------------------------------------------------------------
        -- SECTION 1: SECURITY CHECKS, PRECONDITIONS & AUTHORIZATION GATES
        -- -------------------------------------------------------------------------

        -- 1.1 Input Parameter Mandatory Guards
        IF p_company_id IS NULL THEN
            RAISE EXCEPTION 'company_id is mandatory.' USING ERRCODE = 'P0001';
        END IF;

        IF p_offer_id IS NULL THEN
            RAISE EXCEPTION 'offer_id is mandatory.' USING ERRCODE = 'P0001';
        END IF;

        IF v_clean_name IS NULL OR v_clean_name = '' THEN
            RAISE EXCEPTION 'Offer name is required.' USING ERRCODE = 'P0001';
        END IF;

        IF p_discount_value IS NULL OR p_discount_value <= 0 THEN
            RAISE EXCEPTION 'Discount value must be greater than zero.' USING ERRCODE = 'P0001';
        END IF;

        -- 1.2 Multi-Tenant Boundary Enforcement
        IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
            RAISE EXCEPTION 'Access denied: Invalid company or branch context.' USING ERRCODE = '42501';
        END IF;

        -- 1.3 Gate 1: Subscription Active Check
        PERFORM shared.check_subscription(p_company_id);

        -- 1.4 Gate 2: SaaS Plan Feature Check (Ensures plan includes marketing offers)
        PERFORM shared.check_plan_feature(p_company_id, 'marketing_offers');

        -- 1.5 Gate 3: RBAC Permission Check (Ensures caller has marketing_offers permission)
        PERFORM shared.check_permission(p_company_id, 'update_offer');

        -- 1.6 Precondition: Existence and Tenant Ownership Guard
        IF NOT EXISTS (
            SELECT 1 FROM app.offers
            WHERE (offer_id = p_offer_id OR id = p_offer_id)
              AND company_id = p_company_id
              AND status != 'deleted'
        ) THEN
            RAISE EXCEPTION 'Offer not found or access denied.' USING ERRCODE = 'P0001';
        END IF;

        -- -------------------------------------------------------------------------
        -- SECTION 2: CORE BUSINESS LOGIC (SEQUENTIAL & ATOMIC)
        -- -------------------------------------------------------------------------

        -- Step 2.1: Duplicate Name Collision Guard (Excluding Self)
        IF EXISTS (
            SELECT 1 FROM app.offers
            WHERE company_id = p_company_id
              AND (branch_id = p_branch_id OR branch_id IS NULL OR p_branch_id IS NULL)
              AND offer_id != p_offer_id AND id != p_offer_id
              AND LOWER(offer_name) = LOWER(v_clean_name)
              AND status != 'deleted'
        ) THEN
            RAISE EXCEPTION 'Another offer with name "%" already exists.', v_clean_name USING ERRCODE = 'P0001';
        END IF;

        -- Step 2.2: Discount Type Normalization & Range Checks
        IF v_clean_type = 'flat' THEN
            v_clean_type := 'fixed';
        END IF;

        IF v_clean_type NOT IN ('percentage', 'fixed') THEN
            RAISE EXCEPTION 'Invalid discount type. Must be "percentage" or "fixed".' USING ERRCODE = 'P0001';
        END IF;

        IF v_clean_type = 'percentage' AND p_discount_value > 100 THEN
            RAISE EXCEPTION 'Percentage discount cannot exceed 100%%.' USING ERRCODE = 'P0001';
        END IF;

        -- Step 2.3: Date Validity Guard
        IF p_valid_from IS NOT NULL AND p_valid_to IS NOT NULL AND p_valid_from > p_valid_to THEN
            RAISE EXCEPTION 'Valid from date cannot be after valid to date.' USING ERRCODE = 'P0001';
        END IF;

        -- Step 2.4: Minimum Bill Amount Guard
        IF p_min_bill_amount IS NOT NULL AND p_min_bill_amount < 0 THEN
            RAISE EXCEPTION 'Minimum bill amount cannot be negative.' USING ERRCODE = 'P0001';
        END IF;

        -- Step 2.5: Atomic Update
        UPDATE app.offers
        SET
            offer_name      = v_clean_name,
            discount_type   = v_clean_type,
            discount_value  = p_discount_value,
            min_bill_amount = p_min_bill_amount,
            valid_from      = p_valid_from,
            valid_to        = p_valid_to,
            status          = COALESCE(NULLIF(TRIM(p_status), ''), 'active'),
            all_services    = COALESCE(p_all_services, false),
            all_products    = COALESCE(p_all_products, false),
            all_memberships = COALESCE(p_all_memberships, false),
            updated_at      = NOW()
        WHERE (offer_id = p_offer_id OR id = p_offer_id)
          AND company_id = p_company_id
        RETURNING * INTO v_offer;

        -- Step 2.6: Authoritative Output
        RETURN to_jsonb(v_offer);
    END;
    $function$;

CREATE OR REPLACE FUNCTION app.delete_offer_atomic(p_company_id uuid, p_branch_id uuid, p_offer_id uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
    BEGIN
        -- -------------------------------------------------------------------------
        -- SECTION 1: SECURITY CHECKS & AUTHORIZATION GATES
        -- -------------------------------------------------------------------------

        -- 1.1 Input Parameter Mandatory Guards
        IF p_company_id IS NULL THEN
            RAISE EXCEPTION 'company_id is mandatory.' USING ERRCODE = 'P0001';
        END IF;

        IF p_offer_id IS NULL THEN
            RAISE EXCEPTION 'offer_id is mandatory.' USING ERRCODE = 'P0001';
        END IF;

        -- 1.2 Multi-Tenant Boundary Enforcement
        IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
            RAISE EXCEPTION 'Access denied: Invalid company or branch context.' USING ERRCODE = '42501';
        END IF;

        -- 1.3 Gate 1: Subscription Active Check
        PERFORM shared.check_subscription(p_company_id);

        -- 1.4 Gate 2: SaaS Plan Feature Check
        PERFORM shared.check_plan_feature(p_company_id, 'marketing_offers');

        -- 1.5 Gate 3: RBAC Permission Check
        PERFORM shared.check_permission(p_company_id, 'delete_offer');

        -- -------------------------------------------------------------------------
        -- SECTION 2: CORE BUSINESS LOGIC (SEQUENTIAL & ATOMIC)
        -- -------------------------------------------------------------------------

        -- Step 2.1: Target Offer Existence & Status Check
        IF NOT EXISTS (
            SELECT 1 FROM app.offers
            WHERE (offer_id = p_offer_id OR id = p_offer_id)
              AND company_id = p_company_id
              AND status != 'deleted'
        ) THEN
            RAISE EXCEPTION 'Offer not found or already deleted.' USING ERRCODE = 'P0001';
        END IF;

        -- Step 2.2: Safe Soft-Delete
        UPDATE app.offers
        SET status = 'deleted',
            updated_at = NOW()
        WHERE (offer_id = p_offer_id OR id = p_offer_id)
          AND company_id = p_company_id;

        -- Step 2.3: Return True Confirmation
        RETURN true;
    END;
    $function$;

CREATE OR REPLACE FUNCTION app.create_coupon_atomic(p_company_id uuid, p_branch_id uuid, p_coupon_code text, p_discount_type text, p_discount_value numeric, p_min_bill_amount numeric DEFAULT NULL::numeric, p_valid_from date DEFAULT NULL::date, p_valid_to date DEFAULT NULL::date, p_all_services boolean DEFAULT false, p_all_products boolean DEFAULT false, p_all_memberships boolean DEFAULT false, p_total_usage_limit bigint DEFAULT NULL::bigint, p_usage_per_customer bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
  DECLARE
      v_clean_code text;
      v_clean_type text;
      v_new_id uuid := gen_random_uuid();
      v_coupon app.coupons%ROWTYPE;
  BEGIN
      -- -------------------------------------------------------------------------
      -- SECTION 1: SECURITY CHECKS & AUTHORIZATION GATES
      -- -------------------------------------------------------------------------

      -- 1.1 Input Parameter Mandatory Guards
      IF p_company_id IS NULL THEN
          RAISE EXCEPTION 'company_id is mandatory.' USING ERRCODE = 'P0001';
      END IF;

      v_clean_code := UPPER(TRIM(COALESCE(p_coupon_code, '')));
      IF v_clean_code = '' THEN
          RAISE EXCEPTION 'Coupon code is required.' USING ERRCODE = 'P0001';
      END IF;

      IF p_discount_value IS NULL OR p_discount_value <= 0 THEN
          RAISE EXCEPTION 'Discount value must be greater than zero.' USING ERRCODE = 'P0001';
      END IF;

      -- 1.2 Multi-Tenant Boundary Enforcement
      IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
          RAISE EXCEPTION 'Access denied: Invalid company or branch context.' USING ERRCODE = '42501';
      END IF;

      -- 1.3 Gate 1: Subscription Active Check
      PERFORM shared.check_subscription(p_company_id);

      -- 1.4 Gate 2: SaaS Plan Feature Check
      PERFORM shared.check_plan_feature(p_company_id, 'marketing_coupons');

      -- 1.5 Gate 3: RBAC Permission Check
      PERFORM shared.check_permission(p_company_id, 'create_coupon');

      -- -------------------------------------------------------------------------
      -- SECTION 2: CORE BUSINESS LOGIC (SEQUENTIAL & ATOMIC)
      -- -------------------------------------------------------------------------

      -- Step 2.1: Duplicate Code Collision Guard
      IF EXISTS (
          SELECT 1 FROM app.coupons
          WHERE company_id = p_company_id
            AND (branch_id = p_branch_id OR branch_id IS NULL OR p_branch_id IS NULL)
            AND UPPER(coupon_code) = v_clean_code
            AND status != 'deleted'
      ) THEN
          RAISE EXCEPTION 'A coupon with code "%" already exists.', v_clean_code USING ERRCODE = 'P0001';
      END IF;

      -- Step 2.2: Discount Type Normalization & Validity Validation
      v_clean_type := LOWER(TRIM(COALESCE(p_discount_type, '')));
      IF v_clean_type = 'flat' THEN
          v_clean_type := 'fixed';
      END IF;

      IF v_clean_type NOT IN ('percentage', 'fixed') THEN
          RAISE EXCEPTION 'Invalid discount type. Must be "percentage" or "fixed".' USING ERRCODE = 'P0001';
      END IF;

      -- Step 2.3: Discount Value & Percentage Cap Validation
      IF v_clean_type = 'percentage' AND p_discount_value > 100 THEN
          RAISE EXCEPTION 'Percentage discount cannot exceed 100%%.' USING ERRCODE = 'P0001';
      END IF;

      -- Step 2.4: Date Range & Boundary Validation
      IF p_valid_from IS NOT NULL AND p_valid_to IS NOT NULL AND p_valid_from > p_valid_to THEN
          RAISE EXCEPTION 'Valid from date cannot be after valid to date.' USING ERRCODE = 'P0001';
      END IF;

      -- Step 2.5: Minimum Bill Amount Validation
      IF p_min_bill_amount IS NOT NULL AND p_min_bill_amount < 0 THEN
          RAISE EXCEPTION 'Minimum bill amount cannot be negative.' USING ERRCODE = 'P0001';
      END IF;

      -- Step 2.6: Atomic Insertion
      INSERT INTO app.coupons (
          coupon_id,
          id,
          company_id,
          branch_id,
          coupon_code,
          discount_type,
          discount_value,
          min_bill_amount,
          valid_from,
          valid_to,
          status,
          total_usage_limit,
          usage_per_customer,
          all_services,
          all_products,
          all_memberships,
          created_at,
          updated_at
      ) VALUES (
          v_new_id,
          v_new_id,
          p_company_id,
          p_branch_id,
          v_clean_code,
          v_clean_type,
          p_discount_value,
          p_min_bill_amount,
          p_valid_from,
          p_valid_to,
          'active',
          p_total_usage_limit,
          p_usage_per_customer,
          COALESCE(p_all_services, false),
          COALESCE(p_all_products, false),
          COALESCE(p_all_memberships, false),
          NOW(),
          NOW()
      )
      RETURNING * INTO v_coupon;

      -- Step 2.7: Return Created Row JSON
      RETURN to_jsonb(v_coupon);
  END;
  $function$;

CREATE OR REPLACE FUNCTION app.update_coupon_atomic(p_company_id uuid, p_branch_id uuid, p_coupon_id uuid, p_coupon_code text, p_discount_type text, p_discount_value numeric, p_min_bill_amount numeric DEFAULT NULL::numeric, p_valid_from date DEFAULT NULL::date, p_valid_to date DEFAULT NULL::date, p_status text DEFAULT 'active'::text, p_all_services boolean DEFAULT false, p_all_products boolean DEFAULT false, p_all_memberships boolean DEFAULT false, p_total_usage_limit bigint DEFAULT NULL::bigint, p_usage_per_customer bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
    DECLARE
        v_clean_code text;
        v_clean_type text;
        v_coupon app.coupons%ROWTYPE;
    BEGIN
        -- -------------------------------------------------------------------------
        -- SECTION 1: SECURITY CHECKS & AUTHORIZATION GATES
        -- -------------------------------------------------------------------------

        -- 1.1 Input Parameter Mandatory Guards
        IF p_company_id IS NULL THEN
            RAISE EXCEPTION 'company_id is mandatory.' USING ERRCODE = 'P0001';
        END IF;

        IF p_coupon_id IS NULL THEN
            RAISE EXCEPTION 'coupon_id is mandatory.' USING ERRCODE = 'P0001';
        END IF;

        v_clean_code := UPPER(TRIM(COALESCE(p_coupon_code, '')));
        IF v_clean_code = '' THEN
            RAISE EXCEPTION 'Coupon code is required.' USING ERRCODE = 'P0001';
        END IF;

        IF p_discount_value IS NULL OR p_discount_value <= 0 THEN
            RAISE EXCEPTION 'Discount value must be greater than zero.' USING ERRCODE = 'P0001';
        END IF;

        -- 1.2 Multi-Tenant Boundary Enforcement
        IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
            RAISE EXCEPTION 'Access denied: Invalid company or branch context.' USING ERRCODE = '42501';
        END IF;

        -- 1.3 Gate 1: Subscription Active Check
        PERFORM shared.check_subscription(p_company_id);

        -- 1.4 Gate 2: SaaS Plan Feature Check
        PERFORM shared.check_plan_feature(p_company_id, 'marketing_coupons');

        -- 1.5 Gate 3: RBAC Permission Check
        PERFORM shared.check_permission(p_company_id, 'update_coupon');

        -- -------------------------------------------------------------------------
        -- SECTION 2: CORE BUSINESS LOGIC (SEQUENTIAL & ATOMIC)
        -- -------------------------------------------------------------------------

        -- Step 2.1: Target Coupon Existence Precondition Check
        IF NOT EXISTS (
            SELECT 1 FROM app.coupons
            WHERE (coupon_id = p_coupon_id OR id = p_coupon_id)
              AND company_id = p_company_id
              AND status != 'deleted'
        ) THEN
            RAISE EXCEPTION 'Coupon not found or access denied.' USING ERRCODE = 'P0001';
        END IF;

        -- Step 2.2: Duplicate Code Collision Guard (Excluding Self)
        IF EXISTS (
            SELECT 1 FROM app.coupons
            WHERE company_id = p_company_id
              AND (branch_id = p_branch_id OR branch_id IS NULL OR p_branch_id IS NULL)
              AND coupon_id != p_coupon_id AND id != p_coupon_id
              AND UPPER(coupon_code) = v_clean_code
              AND status != 'deleted'
        ) THEN
            RAISE EXCEPTION 'Another coupon with code "%" already exists.', v_clean_code USING ERRCODE = 'P0001';
        END IF;

        -- Step 2.3: Discount Type Normalization & Validity Validation
        v_clean_type := LOWER(TRIM(COALESCE(p_discount_type, '')));
        IF v_clean_type = 'flat' THEN
            v_clean_type := 'fixed';
        END IF;

        IF v_clean_type NOT IN ('percentage', 'fixed') THEN
            RAISE EXCEPTION 'Invalid discount type. Must be "percentage" or "fixed".' USING ERRCODE = 'P0001';
        END IF;

        -- Step 2.4: Discount Value & Percentage Cap Validation
        IF v_clean_type = 'percentage' AND p_discount_value > 100 THEN
            RAISE EXCEPTION 'Percentage discount cannot exceed 100%%.' USING ERRCODE = 'P0001';
        END IF;

        -- Step 2.5: Date Range & Boundary Validation
        IF p_valid_from IS NOT NULL AND p_valid_to IS NOT NULL AND p_valid_from > p_valid_to THEN
            RAISE EXCEPTION 'Valid from date cannot be after valid to date.' USING ERRCODE = 'P0001';
        END IF;

        -- Step 2.6: Minimum Bill Amount Validation
        IF p_min_bill_amount IS NOT NULL AND p_min_bill_amount < 0 THEN
            RAISE EXCEPTION 'Minimum bill amount cannot be negative.' USING ERRCODE = 'P0001';
        END IF;

        -- Step 2.7: Atomic Row Update
        UPDATE app.coupons
        SET
            coupon_code        = v_clean_code,
            discount_type      = v_clean_type,
            discount_value     = p_discount_value,
            min_bill_amount    = p_min_bill_amount,
            valid_from         = p_valid_from,
            valid_to           = p_valid_to,
            status             = COALESCE(NULLIF(TRIM(p_status), ''), 'active'),
            total_usage_limit  = p_total_usage_limit,
            usage_per_customer = p_usage_per_customer,
            all_services       = COALESCE(p_all_services, false),
            all_products       = COALESCE(p_all_products, false),
            all_memberships    = COALESCE(p_all_memberships, false),
            updated_at         = NOW()
        WHERE (coupon_id = p_coupon_id OR id = p_coupon_id)
          AND company_id = p_company_id
        RETURNING * INTO v_coupon;

        -- Step 2.8: Return Updated Row JSON
        RETURN to_jsonb(v_coupon);
    END;
    $function$;

CREATE OR REPLACE FUNCTION app.delete_coupon_atomic(p_company_id uuid, p_branch_id uuid, p_coupon_id uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
    BEGIN
        -- -------------------------------------------------------------------------
        -- SECTION 1: SECURITY CHECKS & AUTHORIZATION GATES
        -- -------------------------------------------------------------------------

        -- 1.1 Input Parameter Mandatory Guards
        IF p_company_id IS NULL THEN
            RAISE EXCEPTION 'company_id is mandatory.' USING ERRCODE = 'P0001';
        END IF;

        IF p_coupon_id IS NULL THEN
            RAISE EXCEPTION 'coupon_id is mandatory.' USING ERRCODE = 'P0001';
        END IF;

        -- 1.2 Multi-Tenant Boundary Enforcement
        IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
            RAISE EXCEPTION 'Access denied: Invalid company or branch context.' USING ERRCODE = '42501';
        END IF;

        -- 1.3 Gate 1: Subscription Active Check
        PERFORM shared.check_subscription(p_company_id);

        -- 1.4 Gate 2: SaaS Plan Feature Check
        PERFORM shared.check_plan_feature(p_company_id, 'marketing_coupons');

        -- 1.5 Gate 3: RBAC Permission Check
        PERFORM shared.check_permission(p_company_id, 'delete_coupon');

        -- -------------------------------------------------------------------------
        -- SECTION 2: CORE BUSINESS LOGIC (SEQUENTIAL & ATOMIC)
        -- -------------------------------------------------------------------------

        -- Step 2.1: Target Coupon Existence Precondition Check
        IF NOT EXISTS (
            SELECT 1 FROM app.coupons
            WHERE (coupon_id = p_coupon_id OR id = p_coupon_id)
              AND company_id = p_company_id
              AND status != 'deleted'
        ) THEN
            RAISE EXCEPTION 'Coupon not found or already deleted.' USING ERRCODE = 'P0001';
        END IF;

        -- Step 2.2: Safe Soft-Delete
        UPDATE app.coupons
        SET status = 'deleted',
            updated_at = NOW()
        WHERE (coupon_id = p_coupon_id OR id = p_coupon_id)
          AND company_id = p_company_id;

        -- Step 2.3: Return True Confirmation
        RETURN true;
    END;
    $function$;

-- 7. Customers, Services, Packages & Branch Tenant Enforcement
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
    PERFORM shared.check_any_permission(p_company_id, ARRAY['customer_create', 'pos_create_customer', 'create_booking', 'dashboard_create_booking']);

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

CREATE OR REPLACE FUNCTION app.update_customer_atomic(p_company_id uuid, p_branch_id uuid, p_customer_id uuid, p_customer_name text, p_customer_phone text, p_customer_email text DEFAULT NULL::text, p_dob date DEFAULT NULL::date, p_tags text DEFAULT NULL::text, p_notes text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_clean_name    text := trim(p_customer_name);
    v_norm_phone    text;
    v_old_name      text;
    v_old_phone     text;
    v_updated_cust  app.customers%ROWTYPE;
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
    IF p_customer_id IS NULL THEN
        RAISE EXCEPTION 'customer_id is mandatory' USING ERRCODE = 'P0001';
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
    PERFORM shared.check_permission(p_company_id, 'customer_edit');

    -- =========================================================================
    -- SECTION 2: SEQUENTIAL ATOMIC CORE LOGIC
    -- =========================================================================

    -- Step 2.1: Lock & verify target customer
    SELECT customer_name, customer_phone
    INTO v_old_name, v_old_phone
    FROM app.customers
    WHERE customer_id = p_customer_id
      AND company_id  = p_company_id
      AND status <> 'deleted'
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Customer not found or access denied' USING ERRCODE = 'P0001';
    END IF;

    -- Step 2.2: Duplicate phone check against other active customers (if phone changed)
    IF v_norm_phone <> v_old_phone THEN
        PERFORM 1
        FROM app.customers
        WHERE company_id = p_company_id
          AND customer_id <> p_customer_id
          AND status <> 'deleted'
          AND (
              (length(regexp_replace(customer_phone, '\D', '', 'g')) >= 10 
               AND length(v_norm_phone) >= 10 
               AND RIGHT(regexp_replace(customer_phone, '\D', '', 'g'), 10) = RIGHT(v_norm_phone, 10))
              OR regexp_replace(customer_phone, '\D', '', 'g') = v_norm_phone
          )
        FOR UPDATE;

        IF FOUND THEN
            RAISE EXCEPTION 'Another customer with this phone number already exists in this company' USING ERRCODE = 'P0001';
        END IF;
    END IF;

    -- Step 2.3: Update Customer Record (preserving total_spent, last_visit, status)
    UPDATE app.customers
    SET
        customer_name  = v_clean_name,
        customer_phone = v_norm_phone,
        customer_email = NULLIF(trim(p_customer_email), ''),
        dob            = p_dob,
        tags           = NULLIF(trim(p_tags), ''),
        notes          = NULLIF(trim(p_notes), ''),
        updated_at     = NOW()
    WHERE customer_id  = p_customer_id
      AND company_id   = p_company_id
    RETURNING * INTO v_updated_cust;

    -- Step 2.4: Return JSONB
    RETURN to_jsonb(v_updated_cust);
END;
$function$;

CREATE OR REPLACE FUNCTION app.delete_customer_atomic(p_company_id uuid, p_branch_id uuid, p_customer_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_cust_name           text;
    v_active_bookings     integer := 0;
    v_active_memberships  integer := 0;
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
    IF p_customer_id IS NULL THEN
        RAISE EXCEPTION 'customer_id is mandatory' USING ERRCODE = 'P0001';
    END IF;

    -- Step 1.2: Tenant access verification
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Access denied: Invalid company or branch context.' USING ERRCODE = '42501';
    END IF;

    -- Step 1.3: Subscription check
    PERFORM shared.check_subscription(p_company_id);

    -- Step 1.4: Permission check
    PERFORM shared.check_permission(p_company_id, 'customer_delete');

    -- =========================================================================
    -- SECTION 2: SEQUENTIAL ATOMIC CORE LOGIC
    -- =========================================================================

    -- Step 2.1: Lock & verify target customer
    SELECT customer_name
    INTO v_cust_name
    FROM app.customers
    WHERE customer_id = p_customer_id
      AND company_id  = p_company_id
      AND status <> 'deleted'
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Customer not found or already deleted' USING ERRCODE = 'P0001';
    END IF;

    -- Step 2.2: Blocker 1 — Active or upcoming bookings (strictly using booking_status)
    SELECT COUNT(*) INTO v_active_bookings
    FROM app.bookings
    WHERE customer_id = p_customer_id
      AND company_id  = p_company_id
      AND booking_status IN ('booked', 'confirmed')
      AND booking_date >= CURRENT_DATE;

    IF v_active_bookings > 0 THEN
        RAISE EXCEPTION 'Cannot delete customer "%". They have % active or upcoming booking(s).'
            , v_cust_name, v_active_bookings
            USING ERRCODE = 'P0001';
    END IF;

    -- Step 2.3: Blocker 2 — Active memberships
    SELECT COUNT(*) INTO v_active_memberships
    FROM app.membership_purchases
    WHERE customer_id = p_customer_id
      AND company_id  = p_company_id
      AND status = 'active'
      AND (expiry_date IS NULL OR expiry_date >= CURRENT_DATE);

    IF v_active_memberships > 0 THEN
        RAISE EXCEPTION 'Cannot delete customer "%". They hold % active membership(s).'
            , v_cust_name, v_active_memberships
            USING ERRCODE = 'P0001';
    END IF;

    -- Step 2.4: Atomically soft-delete customer
    UPDATE app.customers
    SET status     = 'deleted',
        updated_at = NOW()
    WHERE customer_id = p_customer_id
      AND company_id  = p_company_id;

    -- Step 2.5: Return JSONB
    RETURN jsonb_build_object(
        'success',     true,
        'customer_id', p_customer_id,
        'status',      'deleted'
    );
END;
$function$;

CREATE OR REPLACE FUNCTION app.customers_page_clickable_total_spent(p_company_id uuid, p_branch_id uuid DEFAULT NULL::uuid, p_customer_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(services_total numeric, products_total numeric, memberships_total numeric, grand_total numeric)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'app', 'shared', 'platform', 'public', 'pg_temp'
AS $function$
BEGIN
    -- ── SECTION 1: Security & Preconditions (Fail-Fast) ────────────────────────
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'Company ID is required' USING ERRCODE = 'P0001';
    END IF;

    IF p_customer_id IS NULL THEN
        RAISE EXCEPTION 'Customer ID is required' USING ERRCODE = 'P0001';
    END IF;

    -- Tenant isolation check
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Access denied: Invalid company or branch context.' USING ERRCODE = '42501';
    END IF;

    -- Active subscription check
    PERFORM shared.check_subscription(p_company_id);

    -- Permission check
    PERFORM shared.check_permission(p_company_id, 'customers_management');

    -- Customer existence check within company
    IF NOT EXISTS (
        SELECT 1 FROM app.customers
        WHERE company_id = p_company_id
          AND customer_id = p_customer_id
          AND status != 'deleted'
    ) THEN
        RAISE EXCEPTION 'Customer not found' USING ERRCODE = 'P0001';
    END IF;

    -- ── SECTION 2: Pure Core Logic (Identical Sync to Function A) ──────────────
    RETURN QUERY
    WITH booking_tx AS (
        SELECT
            booking_id,
            SUM(
                CASE
                    WHEN LOWER(TRIM(COALESCE(payment_status, ''))) = 'refunded'
                        THEN -ABS(COALESCE(final_amount, total_price, 0))
                    WHEN LOWER(TRIM(COALESCE(payment_status, ''))) = 'paid'
                         OR LOWER(TRIM(COALESCE(booking_status, ''))) = 'completed'
                        THEN ABS(COALESCE(final_amount, total_price, 0))
                    ELSE 0
                END
            ) AS net_amount
        FROM app.bookings_for_business_transaction
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND customer_id = p_customer_id
          AND (
              LOWER(TRIM(COALESCE(payment_status, ''))) IN ('paid', 'refunded')
              OR LOWER(TRIM(COALESCE(booking_status, ''))) = 'completed'
          )
        GROUP BY booking_id
    ),
    sales_tx AS (
        SELECT
            sale_id,
            SUM(
                CASE
                    WHEN LOWER(TRIM(COALESCE(payment_status, ''))) = 'refunded'
                        THEN -ABS(COALESCE(final_amount, total_price, 0))
                    WHEN LOWER(TRIM(COALESCE(payment_status, ''))) = 'paid'
                        THEN ABS(COALESCE(final_amount, total_price, 0))
                    ELSE 0
                END
            ) AS net_amount
        FROM app.sales_for_business_transactions
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND customer_id = p_customer_id
          AND LOWER(TRIM(COALESCE(payment_status, ''))) IN ('paid', 'refunded')
        GROUP BY sale_id
    ),
    membership_tx AS (
        SELECT
            purchase_id,
            SUM(
                CASE
                    WHEN LOWER(TRIM(COALESCE(payment_status, ''))) = 'refunded'
                        THEN -ABS(COALESCE(final_amount, price, 0))
                    WHEN LOWER(TRIM(COALESCE(payment_status, ''))) = 'paid'
                         OR status IN ('active', 'expired')
                        THEN ABS(COALESCE(final_amount, price, 0))
                    ELSE 0
                END
            ) AS net_amount
        FROM app.membership_purchases
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND customer_id = p_customer_id
          AND (
              LOWER(TRIM(COALESCE(payment_status, ''))) IN ('paid', 'refunded')
              OR status IN ('active', 'expired')
          )
        GROUP BY purchase_id
    ),
    totals AS (
        SELECT
            GREATEST(0, COALESCE((SELECT SUM(net_amount) FROM booking_tx), 0))::numeric AS s_total,
            GREATEST(0, COALESCE((SELECT SUM(net_amount) FROM sales_tx), 0))::numeric AS p_total,
            GREATEST(0, COALESCE((SELECT SUM(net_amount) FROM membership_tx), 0))::numeric AS m_total
    )
    SELECT
        t.s_total AS services_total,
        t.p_total AS products_total,
        t.m_total AS memberships_total,
        (t.s_total + t.p_total + t.m_total)::numeric AS grand_total
    FROM totals t;
END;
$function$;

CREATE OR REPLACE FUNCTION app.global_customer_profile_modal(p_company_id uuid, p_branch_id uuid DEFAULT NULL::uuid, p_customer_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(customer_name text, customer_phone text, customer_email text, dob date, tags text, created_at timestamp with time zone, notes text, total_visits bigint, recent_bookings jsonb)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'app', 'shared', 'platform', 'public', 'pg_temp'
AS $function$
BEGIN
    -- =========================================================================
    -- SECTION 1: SECURITY & PRECONDITIONS (Fail-Fast)
    -- =========================================================================

    -- Step 1.1: Mandatory identifier NULL guards
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'Company ID is required' USING ERRCODE = 'P0001';
    END IF;

    IF p_customer_id IS NULL THEN
        RAISE EXCEPTION 'Customer ID is required' USING ERRCODE = 'P0001';
    END IF;

    -- Step 1.2: Strict Tenant isolation check
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Access denied: Invalid company or branch context.' USING ERRCODE = '42501';
    END IF;

    -- Step 1.3: Active subscription check
    PERFORM shared.check_subscription(p_company_id);

    -- Step 1.4: Permission check (Customers Management)
    PERFORM shared.check_permission(p_company_id, 'customers_management');

    -- Step 1.5: Customer existence & soft-delete guard within this company
    IF NOT EXISTS (
        SELECT 1 FROM app.customers
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND customer_id = p_customer_id
          AND status != 'deleted'
    ) THEN
        RAISE EXCEPTION 'Customer not found' USING ERRCODE = 'P0001';
    END IF;

    -- =========================================================================
    -- SECTION 2: SEQUENTIAL ATOMIC CORE LOGIC
    -- =========================================================================

    RETURN QUERY
    SELECT
        c.customer_name,
        c.customer_phone,
        c.customer_email,
        c.dob,
        c.tags,
        c.created_at,
        c.notes,

        -- Step 2.1: Total distinct visit days across all 3 streams (Physical Footfall - Method 1)
        (
            SELECT COUNT(DISTINCT visit_date)::bigint
            FROM (
                -- 1. Completed Bookings
                SELECT b.booking_date::date AS visit_date
                FROM app.bookings_for_business_transaction b
                WHERE b.company_id = p_company_id
                  AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
                  AND b.customer_id = p_customer_id
                  AND LOWER(TRIM(COALESCE(b.booking_status, ''))) = 'completed'
                  AND b.booking_date IS NOT NULL

                UNION ALL

                -- 2. Paid POS Sales (counter walk-in visits)
                SELECT s.created_at::date AS visit_date
                FROM app.sales_for_business_transactions s
                WHERE s.company_id = p_company_id
                  AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
                  AND s.customer_id = p_customer_id
                  AND LOWER(TRIM(COALESCE(s.payment_status, ''))) = 'paid'
                  AND s.created_at IS NOT NULL

                UNION ALL

                -- 3. Paid Membership Purchases
                SELECT m.purchase_date::date AS visit_date
                FROM app.membership_purchases m
                WHERE m.company_id = p_company_id
                  AND (p_branch_id IS NULL OR m.branch_id = p_branch_id)
                  AND m.customer_id = p_customer_id
                  AND LOWER(TRIM(COALESCE(m.payment_status, ''))) = 'paid'
                  AND m.purchase_date IS NOT NULL
            ) all_visits
        ) AS total_visits,

        -- Step 2.2: 5 Most recent bookings JSON (with both booking_status and status keys)
        COALESCE(
            (
                SELECT jsonb_agg(
                    jsonb_build_object(
                        'booking_id', recent.booking_id,
                        'booking_date', recent.booking_date,
                        'start_time', recent.start_time,
                        'service_name', recent.service_name,
                        'staff_name', recent.staff_name,
                        'final_amount', recent.final_amount,
                        'booking_status', recent.booking_status,
                        'status', recent.booking_status
                    )
                    ORDER BY recent.booking_date DESC, recent.start_time DESC
                )
                FROM (
                    SELECT
                        b.booking_id,
                        b.booking_date,
                        b.start_time,
                        b.service_name,
                        b.staff_name,
                        b.final_amount,
                        b.booking_status
                    FROM app.bookings_for_business_transaction b
                    WHERE b.company_id = p_company_id
                      AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
                      AND b.customer_id = p_customer_id
                    ORDER BY
                        b.booking_date DESC,
                        b.start_time DESC
                    LIMIT 5
                ) recent
            ),
            '[]'::jsonb
        ) AS recent_bookings

    FROM app.customers c
    WHERE c.company_id = p_company_id
      AND (p_branch_id IS NULL OR c.branch_id = p_branch_id)
      AND c.customer_id = p_customer_id
      AND c.status != 'deleted'
    LIMIT 1;
END;
$function$;

CREATE OR REPLACE FUNCTION app.sync_expired_memberships(p_company_id uuid, p_branch_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_count int;
BEGIN
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Access denied: Invalid company or branch context.' USING ERRCODE = '42501';
    END IF;

    WITH updated AS (
        UPDATE app.membership_purchases
        SET    status     = 'expired',
               updated_at = NOW()
        WHERE  company_id  = p_company_id
          AND  branch_id   = p_branch_id
          AND  status      = 'active'
          AND  expiry_date < CURRENT_DATE
        RETURNING purchase_id
    )
    SELECT COUNT(*) INTO v_count FROM updated;

    RETURN jsonb_build_object('success', true, 'expired_count', v_count);
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('success', false, 'error', SQLERRM);
END;
$function$;

CREATE OR REPLACE FUNCTION app.create_package_atomic(p_company_id uuid, p_branch_id uuid, p_package_name text, p_description text DEFAULT NULL::text, p_original_price numeric DEFAULT 0, p_final_price numeric DEFAULT 0, p_is_active boolean DEFAULT true, p_service_ids uuid[] DEFAULT '{}'::uuid[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_clean_name     text    := trim(p_package_name);
    v_new_pkg_id     uuid    := gen_random_uuid();
    v_is_active      boolean := COALESCE(p_is_active, true);
    v_status         text    := CASE WHEN v_is_active THEN 'active' ELSE 'inactive' END;
    v_valid_services int     := 0;
BEGIN
    -- =========================================================================
    -- SECTION 1: SECURITY & PRECONDITIONS
    -- =========================================================================

    -- Step 1.1: Mandatory identifier NULL guards
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is required' USING ERRCODE = 'P0001';
    END IF;
    IF p_branch_id IS NULL THEN
        RAISE EXCEPTION 'branch_id is required' USING ERRCODE = 'P0001';
    END IF;

    -- Step 1.2: Field bounds & domain validation
    IF v_clean_name IS NULL OR v_clean_name = '' THEN
        RAISE EXCEPTION 'Package name cannot be empty' USING ERRCODE = 'P0001';
    END IF;
    IF length(v_clean_name) > 150 THEN
        RAISE EXCEPTION 'Package name cannot exceed 150 characters' USING ERRCODE = 'P0001';
    END IF;
    IF p_original_price IS NULL OR p_original_price < 0 THEN
        RAISE EXCEPTION 'Original price must be a non-negative value' USING ERRCODE = 'P0001';
    END IF;
    IF p_final_price IS NULL OR p_final_price < 0 THEN
        RAISE EXCEPTION 'Final price must be a non-negative value' USING ERRCODE = 'P0001';
    END IF;
    IF p_final_price > p_original_price THEN
        RAISE EXCEPTION 'Final price cannot exceed original price' USING ERRCODE = 'P0001';
    END IF;
    IF p_service_ids IS NULL OR cardinality(p_service_ids) = 0 THEN
        RAISE EXCEPTION 'Package must contain at least one service' USING ERRCODE = 'P0001';
    END IF;

    -- Step 1.3: Tenant access verification
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Access denied: Invalid company or branch context.' USING ERRCODE = '42501';
    END IF;

    -- Step 1.4: Subscription check
    PERFORM shared.check_subscription(p_company_id);

    -- Step 1.5: Permission check
    PERFORM shared.check_permission(p_company_id, 'create_package');

    -- =========================================================================
    -- SECTION 2: SEQUENTIAL ATOMIC CORE LOGIC
    -- =========================================================================

    -- Step 2.1: Duplicate package name check (with row-level lock)
    PERFORM 1
    FROM app.packages
    WHERE company_id = p_company_id
      AND branch_id  = p_branch_id
      AND lower(trim(package_name)) = lower(v_clean_name)
      AND status <> 'deleted'
    FOR UPDATE;

    IF FOUND THEN
        RAISE EXCEPTION 'A package with this name already exists in this branch' USING ERRCODE = 'P0001';
    END IF;

    -- Step 2.2: Validate all service_ids are active and belong to this branch
    SELECT COUNT(*) INTO v_valid_services
    FROM app.services
    WHERE service_id = ANY(p_service_ids)
      AND company_id = p_company_id
      AND branch_id  = p_branch_id
      AND status <> 'deleted';

    IF v_valid_services <> cardinality(p_service_ids) THEN
        RAISE EXCEPTION 'One or more selected services are invalid or do not belong to this branch' USING ERRCODE = 'P0001';
    END IF;

    -- Step 2.3: Insert package
    INSERT INTO app.packages (
        package_id, company_id, branch_id, package_name, description,
        original_price, final_price, is_active, status, services_count,
        created_at, updated_at
    ) VALUES (
        v_new_pkg_id, p_company_id, p_branch_id, v_clean_name,
        NULLIF(trim(p_description), ''),
        p_original_price, p_final_price, v_is_active, v_status,
        v_valid_services, NOW(), NOW()
    );

    -- Step 2.4: Insert package_services (service_id + service_name snapshot)
    INSERT INTO app.package_services (package_id, service_id, service_name, created_at)
    SELECT v_new_pkg_id, s.service_id, s.service_name, NOW()
    FROM app.services s
    WHERE s.service_id = ANY(p_service_ids);

    RETURN jsonb_build_object(
        'success',        true,
        'package_id',     v_new_pkg_id,
        'package_name',   v_clean_name,
        'services_count', v_valid_services,
        'status',         v_status
    );
END;
$function$;

CREATE OR REPLACE FUNCTION app.update_package_atomic(p_company_id uuid, p_branch_id uuid, p_package_id uuid, p_package_name text DEFAULT NULL::text, p_description text DEFAULT NULL::text, p_original_price numeric DEFAULT NULL::numeric, p_final_price numeric DEFAULT NULL::numeric, p_is_active boolean DEFAULT NULL::boolean, p_service_ids uuid[] DEFAULT NULL::uuid[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_clean_name     text := NULLIF(trim(p_package_name), '');
    v_old_name       text;
    v_old_desc       text;
    v_curr_orig      numeric;
    v_curr_final     numeric;
    v_target_orig    numeric;
    v_target_final   numeric;
    v_is_active      boolean;
    v_status         text;
    v_valid_services int;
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
    IF p_package_id IS NULL THEN
        RAISE EXCEPTION 'package_id is mandatory' USING ERRCODE = 'P0001';
    END IF;

    -- Step 1.2: Field bounds & domain validation
    IF p_package_name IS NOT NULL AND v_clean_name IS NULL THEN
        RAISE EXCEPTION 'Package name cannot be empty' USING ERRCODE = 'P0001';
    END IF;
    IF v_clean_name IS NOT NULL AND length(v_clean_name) > 150 THEN
        RAISE EXCEPTION 'Package name cannot exceed 150 characters' USING ERRCODE = 'P0001';
    END IF;
    IF p_original_price IS NOT NULL AND p_original_price < 0 THEN
        RAISE EXCEPTION 'Original price must be a non-negative value' USING ERRCODE = 'P0001';
    END IF;
    IF p_final_price IS NOT NULL AND p_final_price < 0 THEN
        RAISE EXCEPTION 'Final price must be a non-negative value' USING ERRCODE = 'P0001';
    END IF;
    IF p_service_ids IS NOT NULL AND cardinality(p_service_ids) = 0 THEN
        RAISE EXCEPTION 'Package must contain at least one service' USING ERRCODE = 'P0001';
    END IF;

    -- Step 1.3: Tenant access verification
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Access denied: Invalid company or branch context.' USING ERRCODE = '42501';
    END IF;

    -- Step 1.4: Subscription check
    PERFORM shared.check_subscription(p_company_id);

    -- Step 1.5: Permission check
    PERFORM shared.check_permission(p_company_id, 'update_package');

    -- =========================================================================
    -- SECTION 2: SEQUENTIAL ATOMIC CORE LOGIC
    -- =========================================================================

    -- Step 2.1: Lock & verify target package
    SELECT package_name, description, original_price, final_price, is_active
    INTO v_old_name, v_old_desc, v_curr_orig, v_curr_final, v_is_active
    FROM app.packages
    WHERE package_id = p_package_id
      AND company_id = p_company_id
      AND branch_id  = p_branch_id
      AND status <> 'deleted'
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Package not found or does not belong to this branch' USING ERRCODE = 'P0001';
    END IF;

    -- Step 2.2: Compute & validate effective prices
    v_target_orig  := COALESCE(p_original_price, v_curr_orig);
    v_target_final := COALESCE(p_final_price, v_curr_final);

    IF v_target_final > v_target_orig THEN
        RAISE EXCEPTION 'Final price cannot exceed original price' USING ERRCODE = 'P0001';
    END IF;

    -- Step 2.3: Duplicate package name check (if name is being modified)
    IF v_clean_name IS NOT NULL AND lower(v_clean_name) <> lower(v_old_name) THEN
        PERFORM 1
        FROM app.packages
        WHERE company_id = p_company_id
          AND branch_id  = p_branch_id
          AND package_id <> p_package_id
          AND lower(trim(package_name)) = lower(v_clean_name)
          AND status <> 'deleted'
        FOR UPDATE;

        IF FOUND THEN
            RAISE EXCEPTION 'A package with this name already exists in this branch' USING ERRCODE = 'P0001';
        END IF;
    END IF;

    -- Step 2.4: Atomic service mapping replacement (if p_service_ids provided)
    IF p_service_ids IS NOT NULL THEN
        SELECT COUNT(*) INTO v_valid_services
        FROM app.services
        WHERE service_id = ANY(p_service_ids)
          AND company_id = p_company_id
          AND branch_id  = p_branch_id
          AND status <> 'deleted';

        IF v_valid_services <> cardinality(p_service_ids) THEN
            RAISE EXCEPTION 'One or more replacement services are invalid or do not belong to this branch' USING ERRCODE = 'P0001';
        END IF;

        DELETE FROM app.package_services WHERE package_id = p_package_id;

        INSERT INTO app.package_services (package_id, service_id, service_name, created_at)
        SELECT p_package_id, s.service_id, s.service_name, NOW()
        FROM app.services s
        WHERE s.service_id = ANY(p_service_ids);
    ELSE
        SELECT COUNT(*) INTO v_valid_services
        FROM app.package_services
        WHERE package_id = p_package_id;
    END IF;

    -- Step 2.5: Apply active status & update package row
    IF p_is_active IS NOT NULL THEN
        v_is_active := p_is_active;
    END IF;
    v_status := CASE WHEN v_is_active THEN 'active' ELSE 'inactive' END;

    UPDATE app.packages SET
        package_name   = COALESCE(v_clean_name, package_name),
        description    = CASE WHEN p_description IS NOT NULL THEN NULLIF(trim(p_description), '') ELSE description END,
        original_price = v_target_orig,
        final_price    = v_target_final,
        is_active      = v_is_active,
        status         = v_status,
        services_count = v_valid_services,
        updated_at     = NOW()
    WHERE package_id   = p_package_id;

    -- Step 2.6: Return JSONB result
    RETURN jsonb_build_object(
        'success',        true,
        'package_id',     p_package_id,
        'package_name',   COALESCE(v_clean_name, v_old_name),
        'services_count', v_valid_services,
        'status',         v_status
    );
END;
$function$;

CREATE OR REPLACE FUNCTION app.delete_package_atomic(p_company_id uuid, p_branch_id uuid, p_package_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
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
    IF p_package_id IS NULL THEN
        RAISE EXCEPTION 'package_id is mandatory' USING ERRCODE = 'P0001';
    END IF;

    -- Step 1.2: Tenant access verification
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Access denied: Invalid company or branch context.' USING ERRCODE = '42501';
    END IF;

    -- Step 1.3: Subscription check
    PERFORM shared.check_subscription(p_company_id);

    -- Step 1.4: Permission check
    PERFORM shared.check_permission(p_company_id, 'delete_package');

    -- =========================================================================
    -- SECTION 2: SEQUENTIAL ATOMIC CORE LOGIC
    -- =========================================================================

    -- Step 2.1: Lock & verify target package
    PERFORM 1
    FROM app.packages
    WHERE package_id = p_package_id
      AND company_id = p_company_id
      AND branch_id  = p_branch_id
      AND status <> 'deleted'
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Package not found or does not belong to this branch' USING ERRCODE = 'P0001';
    END IF;

    -- Step 2.2: Dependency check — block deletion if assigned to active bookings
    PERFORM 1
    FROM app.bookings
    WHERE package_id = p_package_id
      AND company_id = p_company_id
      AND branch_id  = p_branch_id
      AND booking_status = 'booked'
    LIMIT 1;

    IF FOUND THEN
        RAISE EXCEPTION 'Cannot delete package assigned to active bookings' USING ERRCODE = 'P0001';
    END IF;

    -- Step 2.3: Atomically soft-delete package
    UPDATE app.packages
    SET status     = 'deleted',
        is_active  = false,
        updated_at = NOW()
    WHERE package_id = p_package_id;

    -- Step 2.4: Return JSONB result
    RETURN jsonb_build_object(
        'success',    true,
        'package_id', p_package_id,
        'status',     'deleted'
    );
END;
$function$;

CREATE OR REPLACE FUNCTION app.create_service_atomic(p_company_id uuid, p_branch_id uuid, p_service_name text, p_category_id uuid, p_price numeric, p_duration bigint, p_description text DEFAULT NULL::text, p_status text DEFAULT 'active'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_clean_name    text := TRIM(p_service_name);
    v_status        text := LOWER(TRIM(COALESCE(p_status, 'active')));
    v_cat_name      text;
    v_service_id    uuid := gen_random_uuid();
BEGIN
    -- -------------------------------------------------------------------------
    -- SECTION 1: SECURITY CHECKS, PRECONDITIONS & AUTHORIZATION GATES
    -- -------------------------------------------------------------------------

    -- 1.1 Input Parameter Mandatory Guards
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory.' USING ERRCODE = 'P0001';
    END IF;

    IF p_branch_id IS NULL THEN
        RAISE EXCEPTION 'branch_id is mandatory.' USING ERRCODE = 'P0001';
    END IF;

    IF v_clean_name IS NULL OR v_clean_name = '' THEN
        RAISE EXCEPTION 'Service name is required.' USING ERRCODE = 'P0001';
    END IF;

    IF p_category_id IS NULL THEN
        RAISE EXCEPTION 'category_id is mandatory.' USING ERRCODE = 'P0001';
    END IF;

    IF p_price IS NULL OR p_price < 0 THEN
        RAISE EXCEPTION 'Service price must be 0 or greater.' USING ERRCODE = 'P0001';
    END IF;

    IF p_duration IS NULL OR p_duration < 1 THEN
        RAISE EXCEPTION 'Service duration must be at least 1 minute.' USING ERRCODE = 'P0001';
    END IF;

    IF v_status NOT IN ('active', 'inactive') THEN
        RAISE EXCEPTION 'Status must be active or inactive.' USING ERRCODE = 'P0001';
    END IF;

    -- 1.2 Tenant Boundary Enforcement
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized tenant access.' USING ERRCODE = '42501';
    END IF;

    -- 1.3 Gate 1: Subscription Active Check
    PERFORM shared.check_subscription(p_company_id);

    -- 1.4 Gate 2: RBAC Permission Check
    PERFORM shared.check_permission(p_company_id, 'create_service');

    -- -------------------------------------------------------------------------
    -- SECTION 2: CORE BUSINESS LOGIC (SEQUENTIAL & ATOMIC)
    -- -------------------------------------------------------------------------

    -- Step 1: Authoritative Category Validation & Name Resolution
    SELECT category_name INTO v_cat_name
    FROM app.service_categories
    WHERE category_id = p_category_id
      AND company_id  = p_company_id
      AND branch_id   = p_branch_id
      AND status <> 'deleted';

    IF v_cat_name IS NULL THEN
        RAISE EXCEPTION 'Selected service category is invalid or deleted.' USING ERRCODE = 'P0001';
    END IF;

    -- Step 2: Duplicate Service Name Guard (within category, non-deleted)
    IF EXISTS (
        SELECT 1 FROM app.services
        WHERE company_id  = p_company_id
          AND branch_id   = p_branch_id
          AND category_id = p_category_id
          AND LOWER(TRIM(service_name)) = LOWER(v_clean_name)
          AND status <> 'deleted'
    ) THEN
        RAISE EXCEPTION 'A service with this name already exists in this category.' USING ERRCODE = 'P0001';
    END IF;

    -- Step 3: Atomic Insert into app.services
    INSERT INTO app.services (
        service_id,
        company_id,
        branch_id,
        service_name,
        category_id,
        category_name,
        price,
        duration,
        description,
        status,
        created_at,
        updated_at
    ) VALUES (
        v_service_id,
        p_company_id,
        p_branch_id,
        v_clean_name,
        p_category_id,
        v_cat_name,
        p_price,
        p_duration,
        NULLIF(TRIM(p_description), ''),
        v_status,
        clock_timestamp(),
        clock_timestamp()
    );

    -- Step 4: Standardized Output Return
    RETURN jsonb_build_object(
        'success', true,
        'service_id', v_service_id,
        'service_name', v_clean_name,
        'category_id', p_category_id,
        'category_name', v_cat_name,
        'price', p_price,
        'duration', p_duration,
        'status', v_status
    );
END;
$function$;

CREATE OR REPLACE FUNCTION app.update_service_atomic(p_company_id uuid, p_branch_id uuid, p_service_id uuid, p_service_name text DEFAULT NULL::text, p_category_id uuid DEFAULT NULL::uuid, p_price numeric DEFAULT NULL::numeric, p_duration bigint DEFAULT NULL::bigint, p_description text DEFAULT NULL::text, p_status text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    -- Clean & normalize inputs
    v_clean_name        text := NULLIF(TRIM(p_service_name), '');
    v_status            text := NULLIF(LOWER(TRIM(p_status)), '');
    
    -- State variables
    v_old_name          text;
    v_old_cat_id        uuid;
    v_old_cat_name      text;
    v_target_name       text;
    v_target_cat_id     uuid;
    v_cat_name          text;
    v_updated_price     numeric;
    v_updated_duration  bigint;
    v_updated_status    text;
BEGIN
    -- -------------------------------------------------------------------------
    -- SECTION 1: SECURITY CHECKS, PRECONDITIONS & AUTHORIZATION GATES
    -- -------------------------------------------------------------------------

    -- 1.1 Mandatory Identifier Guards
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory.' USING ERRCODE = 'P0001';
    END IF;

    IF p_branch_id IS NULL THEN
        RAISE EXCEPTION 'branch_id is mandatory.' USING ERRCODE = 'P0001';
    END IF;

    IF p_service_id IS NULL THEN
        RAISE EXCEPTION 'service_id is mandatory.' USING ERRCODE = 'P0001';
    END IF;

    -- 1.2 Field Bounds & Domain Validation (if provided)
    IF p_service_name IS NOT NULL AND TRIM(p_service_name) = '' THEN
        RAISE EXCEPTION 'Service name cannot be empty.' USING ERRCODE = 'P0001';
    END IF;

    IF p_price IS NOT NULL AND p_price < 0 THEN
        RAISE EXCEPTION 'Service price must be 0 or greater.' USING ERRCODE = 'P0001';
    END IF;

    IF p_duration IS NOT NULL AND p_duration < 1 THEN
        RAISE EXCEPTION 'Service duration must be at least 1 minute.' USING ERRCODE = 'P0001';
    END IF;

    IF v_status IS NOT NULL AND v_status NOT IN ('active', 'inactive') THEN
        RAISE EXCEPTION 'Status must be active or inactive.' USING ERRCODE = 'P0001';
    END IF;

    -- 1.3 Tenant Boundary Enforcement
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized tenant access.' USING ERRCODE = '42501';
    END IF;

    -- 1.4 Gate 1: Subscription Active Check
    PERFORM shared.check_subscription(p_company_id);

    -- 1.5 Gate 2: RBAC Permission Check
    PERFORM shared.check_permission(p_company_id, 'update_service');

    -- -------------------------------------------------------------------------
    -- SECTION 2: CORE BUSINESS LOGIC (SEQUENTIAL & ATOMIC)
    -- -------------------------------------------------------------------------

    -- Step 1: Pessimistic Row Lock & Existing Service Verification
    SELECT service_name, category_id, category_name
    INTO v_old_name, v_old_cat_id, v_old_cat_name
    FROM app.services
    WHERE service_id = p_service_id
      AND company_id = p_company_id
      AND branch_id  = p_branch_id
      AND status <> 'deleted'
    FOR UPDATE;

    IF v_old_name IS NULL THEN
        RAISE EXCEPTION 'Service not found or does not belong to this branch.' USING ERRCODE = 'P0001';
    END IF;

    -- Determine target values
    v_target_name := COALESCE(v_clean_name, v_old_name);
    v_target_cat_id := COALESCE(p_category_id, v_old_cat_id);

    -- Step 2: Category Validation & Name Resolution (if category was updated)
    IF p_category_id IS NOT NULL AND p_category_id <> v_old_cat_id THEN
        SELECT category_name INTO v_cat_name
        FROM app.service_categories
        WHERE category_id = p_category_id
          AND company_id  = p_company_id
          AND branch_id   = p_branch_id
          AND status <> 'deleted';

        IF v_cat_name IS NULL THEN
            RAISE EXCEPTION 'Selected service category is invalid or deleted.' USING ERRCODE = 'P0001';
        END IF;
    ELSE
        v_cat_name := v_old_cat_name;
    END IF;

    -- Step 3: Duplicate Service Name Guard (Category-scoped, excluding self)
    IF LOWER(v_target_name) <> LOWER(v_old_name) OR v_target_cat_id <> v_old_cat_id THEN
        IF EXISTS (
            SELECT 1 FROM app.services
            WHERE company_id  = p_company_id
              AND branch_id   = p_branch_id
              AND category_id = v_target_cat_id
              AND service_id <> p_service_id
              AND LOWER(TRIM(service_name)) = LOWER(v_target_name)
              AND status <> 'deleted'
        ) THEN
            RAISE EXCEPTION 'A service with this name already exists in this category.' USING ERRCODE = 'P0001';
        END IF;
    END IF;

    -- Step 4: Atomic Update into app.services
    UPDATE app.services SET
        service_name  = v_target_name,
        category_id   = v_target_cat_id,
        category_name = v_cat_name,
        price         = COALESCE(p_price, price),
        duration      = COALESCE(p_duration, duration),
        description   = CASE 
            WHEN p_description IS NOT NULL THEN NULLIF(TRIM(p_description), '') 
            ELSE description 
        END,
        status        = COALESCE(v_status, status),
        updated_at    = clock_timestamp()
    WHERE service_id  = p_service_id
    RETURNING price, duration, status INTO v_updated_price, v_updated_duration, v_updated_status;

    -- Step 5: Cascade Service Name Update to app.package_services if renamed
    IF LOWER(v_target_name) <> LOWER(v_old_name) THEN
        UPDATE app.package_services
        SET service_name = v_target_name
        WHERE service_id = p_service_id;
    END IF;

    -- Step 6: Standardized Output Return
    RETURN jsonb_build_object(
        'success', true,
        'service_id', p_service_id,
        'service_name', v_target_name,
        'category_id', v_target_cat_id,
        'category_name', v_cat_name,
        'price', v_updated_price,
        'duration', v_updated_duration,
        'status', v_updated_status
    );
END;
$function$;

CREATE OR REPLACE FUNCTION app.delete_service_atomic(p_company_id uuid, p_branch_id uuid, p_service_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_service_name  text;
    v_status        text;
    v_pkg_names     text;
    v_active_bks    bigint;
BEGIN
    -- -------------------------------------------------------------------------
    -- SECTION 1: SECURITY CHECKS, PRECONDITIONS & AUTHORIZATION GATES
    -- -------------------------------------------------------------------------

    -- 1.1 Mandatory Identifier Guards
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory.' USING ERRCODE = 'P0001';
    END IF;

    IF p_branch_id IS NULL THEN
        RAISE EXCEPTION 'branch_id is mandatory.' USING ERRCODE = 'P0001';
    END IF;

    IF p_service_id IS NULL THEN
        RAISE EXCEPTION 'service_id is mandatory.' USING ERRCODE = 'P0001';
    END IF;

    -- 1.2 Tenant Boundary Enforcement
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized tenant access.' USING ERRCODE = '42501';
    END IF;

    -- 1.3 Gate 1: Subscription Active Check
    PERFORM shared.check_subscription(p_company_id);

    -- 1.4 Gate 2: RBAC Permission Check
    PERFORM shared.check_permission(p_company_id, 'delete_service');

    -- -------------------------------------------------------------------------
    -- SECTION 2: CORE BUSINESS LOGIC (SEQUENTIAL & ATOMIC)
    -- -------------------------------------------------------------------------

    -- Step 1: Pessimistic Row Lock & Service Verification
    SELECT service_name, status
    INTO v_service_name, v_status
    FROM app.services
    WHERE service_id = p_service_id
      AND company_id  = p_company_id
      AND branch_id   = p_branch_id
      AND status <> 'deleted'
    FOR UPDATE;

    IF v_service_name IS NULL THEN
        RAISE EXCEPTION 'Service not found or already deleted.' USING ERRCODE = 'P0001';
    END IF;

    -- Step 2: Package Dependency Guard
    -- Check if service is included in any active/non-deleted packages for this branch
    SELECT string_agg(p.package_name, ', ')
    INTO v_pkg_names
    FROM app.package_services ps
    JOIN app.packages p ON p.package_id = ps.package_id
    WHERE ps.service_id = p_service_id
      AND p.company_id = p_company_id
      AND p.branch_id  = p_branch_id
      AND p.status <> 'deleted';

    IF v_pkg_names IS NOT NULL THEN
        RAISE EXCEPTION 'Cannot delete service: Assigned to active package(s): %', v_pkg_names USING ERRCODE = 'P0001';
    END IF;

    -- Step 3: Active Bookings Dependency Guard
    -- Check if service has any pending/booked appointments in the future or open
    SELECT COUNT(*)
    INTO v_active_bks
    FROM app.bookings
    WHERE service_id = p_service_id
      AND company_id = p_company_id
      AND branch_id  = p_branch_id
      AND booking_status = 'booked';

    IF v_active_bks > 0 THEN
        RAISE EXCEPTION 'Cannot delete service: Has % active appointment(s) scheduled.', v_active_bks USING ERRCODE = 'P0001';
    END IF;

    -- Step 4: Atomic Soft Delete
    UPDATE app.services
    SET status     = 'deleted',
        updated_at = clock_timestamp()
    WHERE service_id = p_service_id;

    -- Step 5: Standardized JSON Return
    RETURN jsonb_build_object(
        'success', true,
        'service_id', p_service_id,
        'service_name', v_service_name,
        'status', 'deleted'
    );
END;
$function$;

CREATE OR REPLACE FUNCTION app.create_service_category_atomic(p_company_id uuid, p_branch_id uuid, p_category_name text, p_description text DEFAULT NULL::text, p_status text DEFAULT 'active'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_cat_id     uuid := gen_random_uuid();
    v_clean_name text := TRIM(p_category_name);
    v_status     text := LOWER(TRIM(COALESCE(p_status, 'active')));
BEGIN
    -- -------------------------------------------------------------------------
    -- SECTION 1: SECURITY CHECKS, PRECONDITIONS & AUTHORIZATION GATES
    -- -------------------------------------------------------------------------

    -- 1.1 Mandatory Identifier & Field Bounds Guards
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory.' USING ERRCODE = 'P0001';
    END IF;

    IF p_branch_id IS NULL THEN
        RAISE EXCEPTION 'branch_id is mandatory.' USING ERRCODE = 'P0001';
    END IF;

    IF v_clean_name IS NULL OR v_clean_name = '' THEN
        RAISE EXCEPTION 'Category name is required.' USING ERRCODE = 'P0001';
    END IF;

    IF length(v_clean_name) > 100 THEN
        RAISE EXCEPTION 'Category name must be 100 characters or fewer.' USING ERRCODE = 'P0001';
    END IF;

    IF v_status NOT IN ('active', 'inactive') THEN
        RAISE EXCEPTION 'Status must be active or inactive.' USING ERRCODE = 'P0001';
    END IF;

    -- 1.2 Tenant Boundary Enforcement
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized tenant access.' USING ERRCODE = '42501';
    END IF;

    -- 1.3 Gate 1: Subscription Active Check
    PERFORM shared.check_subscription(p_company_id);

    -- 1.4 Gate 2: RBAC Permission Check
    PERFORM shared.check_permission(p_company_id, 'create_service_category');

    -- -------------------------------------------------------------------------
    -- SECTION 2: CORE BUSINESS LOGIC (SEQUENTIAL & ATOMIC)
    -- -------------------------------------------------------------------------

    -- Step 1: Duplicate Category Name Guard (branch-scoped, non-deleted)
    IF EXISTS (
        SELECT 1 FROM app.service_categories
        WHERE company_id = p_company_id
          AND branch_id  = p_branch_id
          AND LOWER(TRIM(category_name)) = LOWER(v_clean_name)
          AND status <> 'deleted'
    ) THEN
        RAISE EXCEPTION 'A service category with this name already exists.' USING ERRCODE = 'P0001';
    END IF;

    -- Step 2: Atomic Insert into app.service_categories
    INSERT INTO app.service_categories (
        category_id,
        company_id,
        branch_id,
        category_name,
        description,
        status,
        created_at,
        updated_at
    ) VALUES (
        v_cat_id,
        p_company_id,
        p_branch_id,
        v_clean_name,
        NULLIF(TRIM(p_description), ''),
        v_status,
        clock_timestamp(),
        clock_timestamp()
    );

    -- Step 3: Standardized Output Return
    RETURN jsonb_build_object(
        'success', true,
        'category_id', v_cat_id,
        'category_name', v_clean_name,
        'status', v_status
    );
END;
$function$;

CREATE OR REPLACE FUNCTION app.update_service_category_atomic(p_company_id uuid, p_branch_id uuid, p_category_id uuid, p_category_name text DEFAULT NULL::text, p_description text DEFAULT NULL::text, p_status text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_clean_name        text := NULLIF(TRIM(p_category_name), '');
    v_status            text := NULLIF(LOWER(TRIM(p_status)), '');
    v_old_name          text;
    v_old_status        text;
    v_target_name       text;
    v_target_status     text;
    v_updated_services  integer := 0;
BEGIN
    -- -------------------------------------------------------------------------
    -- SECTION 1: SECURITY CHECKS, PRECONDITIONS & AUTHORIZATION GATES
    -- -------------------------------------------------------------------------

    -- 1.1 Mandatory Identifier Guards
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory.' USING ERRCODE = 'P0001';
    END IF;

    IF p_branch_id IS NULL THEN
        RAISE EXCEPTION 'branch_id is mandatory.' USING ERRCODE = 'P0001';
    END IF;

    IF p_category_id IS NULL THEN
        RAISE EXCEPTION 'category_id is mandatory.' USING ERRCODE = 'P0001';
    END IF;

    -- 1.2 Field Bounds & Domain Validation (if provided)
    IF p_category_name IS NOT NULL AND TRIM(p_category_name) = '' THEN
        RAISE EXCEPTION 'Category name cannot be empty.' USING ERRCODE = 'P0001';
    END IF;

    IF v_clean_name IS NOT NULL AND length(v_clean_name) > 100 THEN
        RAISE EXCEPTION 'Category name must be 100 characters or fewer.' USING ERRCODE = 'P0001';
    END IF;

    IF v_status IS NOT NULL AND v_status NOT IN ('active', 'inactive') THEN
        RAISE EXCEPTION 'Status must be active or inactive.' USING ERRCODE = 'P0001';
    END IF;

    -- 1.3 Tenant Boundary Enforcement
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized tenant access.' USING ERRCODE = '42501';
    END IF;

    -- 1.4 Gate 1: Subscription Active Check
    PERFORM shared.check_subscription(p_company_id);

    -- 1.5 Gate 2: RBAC Permission Check
    PERFORM shared.check_permission(p_company_id, 'update_service_category');

    -- -------------------------------------------------------------------------
    -- SECTION 2: CORE BUSINESS LOGIC (SEQUENTIAL & ATOMIC)
    -- -------------------------------------------------------------------------

    -- Step 1: Pessimistic Row Lock & Existing Category Verification
    SELECT category_name, status
    INTO v_old_name, v_old_status
    FROM app.service_categories
    WHERE category_id = p_category_id
      AND company_id  = p_company_id
      AND branch_id   = p_branch_id
      AND status <> 'deleted'
    FOR UPDATE;

    IF v_old_name IS NULL THEN
        RAISE EXCEPTION 'Category not found or does not belong to this branch.' USING ERRCODE = 'P0001';
    END IF;

    v_target_name := COALESCE(v_clean_name, v_old_name);
    v_target_status := COALESCE(v_status, v_old_status);

    -- Step 2: Duplicate Category Name Guard (branch-scoped, non-deleted, excluding self)
    IF LOWER(v_target_name) <> LOWER(v_old_name) THEN
        IF EXISTS (
            SELECT 1 FROM app.service_categories
            WHERE company_id = p_company_id
              AND branch_id  = p_branch_id
              AND category_id <> p_category_id
              AND LOWER(TRIM(category_name)) = LOWER(v_target_name)
              AND status <> 'deleted'
        ) THEN
            RAISE EXCEPTION 'A service category with this name already exists.' USING ERRCODE = 'P0001';
        END IF;
    END IF;

    -- Step 3: Atomic Update into app.service_categories
    UPDATE app.service_categories SET
        category_name = v_target_name,
        description   = CASE 
            WHEN p_description IS NOT NULL THEN NULLIF(TRIM(p_description), '') 
            ELSE description 
        END,
        status        = v_target_status,
        updated_at    = clock_timestamp()
    WHERE category_id = p_category_id;

    -- Step 4: Cascade Category Name Update to app.services if renamed
    IF LOWER(v_target_name) <> LOWER(v_old_name) THEN
        WITH updated_services AS (
            UPDATE app.services
            SET category_name = v_target_name,
                updated_at    = clock_timestamp()
            WHERE category_id = p_category_id
              AND company_id  = p_company_id
              AND branch_id   = p_branch_id
              AND status <> 'deleted'
            RETURNING service_id
        )
        SELECT COUNT(*) INTO v_updated_services FROM updated_services;
    END IF;

    -- Step 5: Standardized Output Return
    RETURN jsonb_build_object(
        'success', true,
        'category_id', p_category_id,
        'category_name', v_target_name,
        'status', v_target_status,
        'services_updated_count', v_updated_services
    );
END;
$function$;

CREATE OR REPLACE FUNCTION app.delete_service_category_atomic(p_company_id uuid, p_branch_id uuid, p_category_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_category_name text;
    v_status        text;
    v_active_svcs   bigint;
BEGIN
    -- -------------------------------------------------------------------------
    -- SECTION 1: SECURITY CHECKS, PRECONDITIONS & AUTHORIZATION GATES
    -- -------------------------------------------------------------------------

    -- 1.1 Mandatory Identifier Guards
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory.' USING ERRCODE = 'P0001';
    END IF;

    IF p_branch_id IS NULL THEN
        RAISE EXCEPTION 'branch_id is mandatory.' USING ERRCODE = 'P0001';
    END IF;

    IF p_category_id IS NULL THEN
        RAISE EXCEPTION 'category_id is mandatory.' USING ERRCODE = 'P0001';
    END IF;

    -- 1.2 Tenant Boundary Enforcement
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized tenant access.' USING ERRCODE = '42501';
    END IF;

    -- 1.3 Gate 1: Subscription Active Check
    PERFORM shared.check_subscription(p_company_id);

    -- 1.4 Gate 2: RBAC Permission Check
    PERFORM shared.check_permission(p_company_id, 'delete_service_category');

    -- -------------------------------------------------------------------------
    -- SECTION 2: CORE BUSINESS LOGIC (SEQUENTIAL & ATOMIC)
    -- -------------------------------------------------------------------------

    -- Step 1: Pessimistic Row Lock & Category Verification
    SELECT category_name, status
    INTO v_category_name, v_status
    FROM app.service_categories
    WHERE category_id = p_category_id
      AND company_id  = p_company_id
      AND branch_id   = p_branch_id
      AND status <> 'deleted'
    FOR UPDATE;

    IF v_category_name IS NULL THEN
        RAISE EXCEPTION 'Service category not found or already deleted.' USING ERRCODE = 'P0001';
    END IF;

    -- Step 2: Active Services Dependency Guard
    -- Block deletion if any active (non-deleted) services exist under this category
    SELECT COUNT(*)
    INTO v_active_svcs
    FROM app.services
    WHERE category_id = p_category_id
      AND company_id  = p_company_id
      AND branch_id   = p_branch_id
      AND status <> 'deleted';

    IF v_active_svcs > 0 THEN
        RAISE EXCEPTION 'Cannot delete category: It has % active service(s) assigned to it.', v_active_svcs USING ERRCODE = 'P0001';
    END IF;

    -- Step 3: Atomic Soft Delete
    UPDATE app.service_categories
    SET status     = 'deleted',
        updated_at = clock_timestamp()
    WHERE category_id = p_category_id;

    -- Step 4: Standardized Output Return
    RETURN jsonb_build_object(
        'success', true,
        'category_id', p_category_id,
        'category_name', v_category_name,
        'status', 'deleted'
    );
END;
$function$;

CREATE OR REPLACE FUNCTION shared.update_branch_atomic(p_company_id uuid, p_branch_id uuid, p_branch_name text, p_branch_phone text, p_branch_email text DEFAULT NULL::text, p_branch_code text DEFAULT NULL::text, p_manager_user_id uuid DEFAULT NULL::uuid, p_address_line_1 text DEFAULT NULL::text, p_address_line_2 text DEFAULT NULL::text, p_locality_area text DEFAULT NULL::text, p_landmark text DEFAULT NULL::text, p_city text DEFAULT NULL::text, p_district text DEFAULT NULL::text, p_state text DEFAULT NULL::text, p_pin_code text DEFAULT NULL::text, p_country text DEFAULT 'India'::text, p_branch_address text DEFAULT NULL::text, p_google_maps_url text DEFAULT NULL::text, p_latitude numeric DEFAULT NULL::numeric, p_longitude numeric DEFAULT NULL::numeric, p_status text DEFAULT 'active'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'shared', 'public', 'pg_temp'
AS $function$
DECLARE
    v_updated_branch shared.branches%ROWTYPE;
    v_manager_name   text;
    v_active_count   integer;
BEGIN
-- SECTION 1: SECURITY & PRECONDITIONS (Fail-Fast)
-- Step 1.1: NULL guards
IF p_company_id IS NULL THEN RETURN jsonb_build_object('success',false,'message','company_id is required'); END IF;
IF p_branch_id IS NULL THEN RETURN jsonb_build_object('success',false,'message','branch_id is required'); END IF;
IF p_branch_name IS NULL OR trim(p_branch_name) = '' THEN RETURN jsonb_build_object('success',false,'message','Branch name is required'); END IF;
-- Step 1.2: Field bounds & domain validation
IF char_length(trim(p_branch_name)) > 100 THEN RETURN jsonb_build_object('success',false,'message','Branch name must be 100 characters or fewer'); END IF;
IF p_branch_email IS NOT NULL AND char_length(trim(p_branch_email)) > 254 THEN RETURN jsonb_build_object('success',false,'message','Email address is too long'); END IF;
IF p_status NOT IN ('active','inactive') THEN RETURN jsonb_build_object('success',false,'message','Status must be active or inactive'); END IF;
-- Step 1.3: Tenant security
IF NOT shared.verify_tenant_access(p_company_id, NULL) THEN
    RAISE EXCEPTION 'Access denied: Invalid company context.' USING ERRCODE = '42501';
END IF;
-- Step 1.4: Subscription gate
PERFORM shared.check_subscription(p_company_id);
-- Step 1.5: Permission gate
PERFORM shared.check_permission(p_company_id,'branch_update');

-- SECTION 2: SEQUENTIAL ATOMIC CORE LOGIC
-- Step 2.1: Existence check with FOR UPDATE lock
IF NOT EXISTS (SELECT 1 FROM shared.branches WHERE branch_id=p_branch_id AND company_id=p_company_id AND status<>'deleted' FOR UPDATE) THEN
    RETURN jsonb_build_object('success',false,'message','Branch not found or access denied');
END IF;
-- Step 2.2: Duplicate name check (against OTHER branches of same company)
IF EXISTS (SELECT 1 FROM shared.branches WHERE company_id=p_company_id AND branch_id<>p_branch_id AND lower(trim(branch_name))=lower(trim(p_branch_name)) AND status<>'deleted') THEN
    RETURN jsonb_build_object('success',false,'message','Another branch with this name already exists');
END IF;
-- Step 2.3: Optional manager verification & name resolution
IF p_manager_user_id IS NOT NULL THEN
    SELECT name INTO v_manager_name FROM shared.users WHERE user_id=p_manager_user_id AND company_id=p_company_id AND status<>'deleted' LIMIT 1;
    IF v_manager_name IS NULL THEN RETURN jsonb_build_object('success',false,'message','Selected manager not found in this company'); END IF;
ELSE
    v_manager_name := NULL;
END IF;
-- Step 2.4: Last-active-branch guard - cannot deactivate the only active branch
IF p_status = 'inactive' THEN
    SELECT COUNT(*) INTO v_active_count
    FROM shared.branches
    WHERE company_id=p_company_id AND branch_id<>p_branch_id AND status='active';
    IF v_active_count = 0 THEN
        RETURN jsonb_build_object('success',false,'message','Cannot deactivate branch: a company must have at least one active branch.');
    END IF;
END IF;
-- Step 2.5: UPDATE shared.branches
UPDATE shared.branches SET
    branch_name=trim(p_branch_name), branch_phone=p_branch_phone, branch_email=p_branch_email,
    branch_code=p_branch_code, manager_id=p_manager_user_id, manager_name=v_manager_name,
    address_line_1=p_address_line_1, address_line_2=p_address_line_2, locality_area=p_locality_area,
    landmark=p_landmark, city=p_city, district=p_district, state=p_state, pin_code=p_pin_code,
    country=COALESCE(p_country,'India'), branch_address=p_branch_address, google_maps_url=p_google_maps_url,
    latitude=p_latitude, longitude=p_longitude, status=p_status, updated_at=now()
WHERE branch_id=p_branch_id AND company_id=p_company_id
RETURNING * INTO v_updated_branch;
-- Step 2.6: Return success
RETURN to_jsonb(v_updated_branch) || jsonb_build_object('success',true);
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('success',false,'message',SQLERRM);
END;
$function$;

CREATE OR REPLACE FUNCTION shared.delete_branch_atomic(p_company_id uuid, p_branch_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'shared', 'app', 'platform', 'public', 'pg_temp'
AS $function$
DECLARE
    v_non_deleted_count integer;
    v_booking_count     integer;
    v_staff_count       integer;
BEGIN

-- SECTION 1: SECURITY & PRECONDITIONS (Fail-Fast)
-- Step 1.1: NULL guards
IF p_company_id IS NULL THEN RETURN jsonb_build_object('success',false,'message','company_id is required'); END IF;
IF p_branch_id IS NULL THEN RETURN jsonb_build_object('success',false,'message','branch_id is required'); END IF;

-- Step 1.2: Tenant security
IF NOT shared.verify_tenant_access(p_company_id, NULL) THEN
    RAISE EXCEPTION 'Access denied: Invalid company context.' USING ERRCODE = '42501';
END IF;

-- Step 1.3: Subscription gate
PERFORM shared.check_subscription(p_company_id);

-- Step 1.4: Permission gate
PERFORM shared.check_permission(p_company_id, 'branch_delete');

-- SECTION 2: SEQUENTIAL ATOMIC CORE LOGIC
-- Step 2.1: Guard - must have at least 1 other non-deleted branch
SELECT COUNT(*) INTO v_non_deleted_count
FROM shared.branches
WHERE company_id = p_company_id AND branch_id <> p_branch_id AND status <> 'deleted';

IF v_non_deleted_count = 0 THEN
    RETURN jsonb_build_object('success',false,'message','Cannot delete branch: a company must have at least one operational branch.');
END IF;

-- Step 2.2: Guard - no active upcoming bookings (column is booking_status in app.bookings)
SELECT COUNT(*) INTO v_booking_count
FROM app.bookings
WHERE branch_id = p_branch_id AND company_id = p_company_id
  AND booking_status IN ('pending','confirmed','in_service');

IF v_booking_count > 0 THEN
    RETURN jsonb_build_object('success',false,'message',format('Cannot delete branch: %s active booking(s) are scheduled here. Complete or cancel them first.',v_booking_count));
END IF;

-- Step 2.3: Guard - no active staff assigned exclusively to this branch
SELECT COUNT(*) INTO v_staff_count
FROM app.staff
WHERE branch_id = p_branch_id AND company_id = p_company_id AND status = 'active';

IF v_staff_count > 0 THEN
    RETURN jsonb_build_object('success',false,'message',format('Cannot delete branch: %s active staff member(s) are assigned here. Reassign them first.',v_staff_count));
END IF;

-- Step 2.4: Soft-delete
UPDATE shared.branches SET status='deleted', updated_at=now()
WHERE branch_id=p_branch_id AND company_id=p_company_id AND status<>'deleted';

IF NOT FOUND THEN
    RETURN jsonb_build_object('success',false,'message','Branch not found or already deleted.');
END IF;

-- Step 2.5: Decrement platform.usage_counters (max_branches)
UPDATE platform.usage_counters
SET current_count = GREATEST(COALESCE(current_count,1) - 1, 0), updated_at=now()
WHERE company_id=p_company_id AND limit_key='max_branches';

-- Step 2.6: Return success
RETURN jsonb_build_object('success',true);

EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('success',false,'message',SQLERRM);
END;
$function$;

-- 8. Notifications & Company Settings Granular RBAC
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
    PERFORM shared.check_permission(v_company_id, 'notifications_mark_read');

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
    PERFORM shared.check_permission(p_company_id, 'notifications_mark_read');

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

CREATE OR REPLACE FUNCTION app.save_invoice_settings_atomic(p_company_id uuid, p_branch_id uuid, p_print_format text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_caller_uid uuid;
BEGIN
    -- SECTION 1: SECURITY
    v_caller_uid := auth.uid();
    IF v_caller_uid IS NULL THEN
        RAISE EXCEPTION 'PERMISSION_DENIED: No authenticated session' USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF p_company_id IS NULL OR p_branch_id IS NULL THEN
        RAISE EXCEPTION 'INVALID_ARGUMENT: p_company_id and p_branch_id are required' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF p_print_format IS NULL OR trim(p_print_format) = '' THEN
        RAISE EXCEPTION 'INVALID_ARGUMENT: p_print_format is required' USING ERRCODE = 'invalid_parameter_value';
    END IF;

    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'PERMISSION_DENIED: Invalid company or branch context' USING ERRCODE = 'insufficient_privilege';
    END IF;
    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_permission(p_company_id, 'save_invoice_common');

    -- SECTION 2: CORE LOGIC
    INSERT INTO app.invoice_settings (company_id, branch_id, print_format, created_at, updated_at)
    VALUES (p_company_id, p_branch_id, p_print_format, now(), now())
    ON CONFLICT (company_id, branch_id) DO UPDATE SET print_format = EXCLUDED.print_format, updated_at = now();

    RETURN jsonb_build_object('success', true);
EXCEPTION
    WHEN insufficient_privilege OR invalid_parameter_value THEN RAISE;
    WHEN OTHERS THEN RAISE EXCEPTION 'INTERNAL: %', SQLERRM USING ERRCODE = 'internal_error';
END;
$function$;

CREATE OR REPLACE FUNCTION app.save_notification_settings_atomic(p_company_id uuid, p_branch_id uuid, p_system_notifications jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_caller_uid uuid;
BEGIN
    -- ── SECTION 1: SECURITY ──────────────────────────────────

    -- 1. Require an authenticated session
    v_caller_uid := auth.uid();
    IF v_caller_uid IS NULL THEN
        RAISE EXCEPTION 'PERMISSION_DENIED: No authenticated session'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    -- 2. Validate required UUID params
    IF p_company_id IS NULL OR p_branch_id IS NULL THEN
        RAISE EXCEPTION 'INVALID_ARGUMENT: p_company_id and p_branch_id are required'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- 3. Validate p_system_notifications is a jsonb object (not null, not array)
    IF p_system_notifications IS NULL
       OR jsonb_typeof(p_system_notifications) <> 'object' THEN
        RAISE EXCEPTION 'INVALID_ARGUMENT: p_system_notifications must be a JSON object'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'PERMISSION_DENIED: Invalid company or branch context' USING ERRCODE = 'insufficient_privilege';
    END IF;
    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_permission(p_company_id, 'save_notifications_settings');

    -- ── SECTION 2: CORE LOGIC ────────────────────────────────

    INSERT INTO app.notification_settings (
        company_id,
        branch_id,
        system_notifications,
        created_at,
        updated_at
    )
    VALUES (
        p_company_id,
        p_branch_id,
        p_system_notifications,
        now(),
        now()
    )
    ON CONFLICT (company_id, branch_id)
    DO UPDATE SET
        system_notifications = EXCLUDED.system_notifications,
        updated_at           = now();

    RETURN jsonb_build_object('success', true);

EXCEPTION
    WHEN insufficient_privilege OR invalid_parameter_value THEN
        RAISE;
    WHEN OTHERS THEN
        RAISE EXCEPTION 'INTERNAL: Unexpected error in save_notification_settings_atomic: %', SQLERRM
            USING ERRCODE = 'internal_error';
END;
$function$;

CREATE OR REPLACE FUNCTION public.save_business_settings(p_company_id uuid, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_updated_at           timestamptz := NOW();
    v_legal_name           text;
    v_display_name         text;
    v_logo_url             text;
    v_cover_image_url      text;
    v_business_category    text;
    v_business_structure   text;
    v_business_description text;
    v_website              text;
    v_google_url           text;
    v_instagram_url        text;
    v_facebook_url         text;
BEGIN
    -- 1. Validate required company_id
    IF p_company_id IS NULL THEN
        RETURN jsonb_build_object(
            'success', false,
            'message', 'company_id is required'
        );
    END IF;

    IF NOT shared.verify_tenant_access(p_company_id, NULL) THEN
        RETURN jsonb_build_object(
            'success', false,
            'message', 'Access denied: Invalid company context.'
        );
    END IF;

    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_permission(p_company_id, 'save_business_settings');

    -- 2. Extract values from JSON payload
    v_legal_name           := NULLIF(TRIM(p_data->>'legal_business_name'), '');
    v_display_name         := NULLIF(TRIM(p_data->>'display_name'), '');
    v_logo_url             := p_data->>'logo_url';
    v_cover_image_url      := p_data->>'cover_image_url';
    v_business_category    := p_data->>'business_category';
    v_business_structure   := p_data->>'business_structure';
    v_business_description := p_data->>'business_description';
    v_website              := p_data->>'website';
    v_google_url           := p_data->>'google_business_profile_url';
    v_instagram_url        := p_data->>'instagram_url';
    v_facebook_url         := p_data->>'facebook_url';

    -- Validate business name fields
    IF v_legal_name IS NULL THEN
        RETURN jsonb_build_object(
            'success', false,
            'message', 'legal_business_name is required'
        );
    END IF;

    IF v_display_name IS NULL THEN
        v_display_name := v_legal_name;
    END IF;

    -- 3. Upsert into company_settings table
    UPDATE shared.company_settings
    SET
        legal_business_name         = v_legal_name,
        display_name                = v_display_name,
        logo_url                    = v_logo_url,
        cover_image_url             = v_cover_image_url,
        business_category           = v_business_category,
        business_structure          = v_business_structure,
        business_description        = v_business_description,
        website                     = v_website,
        google_business_profile_url = v_google_url,
        instagram_url               = v_instagram_url,
        facebook_url                = v_facebook_url,
        updated_at                  = v_updated_at
    WHERE company_id = p_company_id;

    IF NOT FOUND THEN
        INSERT INTO shared.company_settings (
            company_id,
            legal_business_name,
            display_name,
            logo_url,
            cover_image_url,
            business_category,
            business_structure,
            business_description,
            website,
            google_business_profile_url,
            instagram_url,
            facebook_url,
            created_at,
            updated_at
        ) VALUES (
            p_company_id,
            v_legal_name,
            v_display_name,
            v_logo_url,
            v_cover_image_url,
            v_business_category,
            v_business_structure,
            v_business_description,
            v_website,
            v_google_url,
            v_instagram_url,
            v_facebook_url,
            v_updated_at,
            v_updated_at
        );
    END IF;

    -- 4. Atomically sync branding with companies table
    UPDATE shared.companies
    SET
        company_name      = v_legal_name,
        display_name      = v_display_name,
        logo_url          = v_logo_url,
        business_category = v_business_category,
        updated_at        = v_updated_at
    WHERE company_id = p_company_id;

    RETURN jsonb_build_object(
        'success', true,
        'message', 'Business settings saved and synchronized successfully',
        'company_id', p_company_id,
        'updated_at', v_updated_at
    );

EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object(
        'success', false,
        'message', SQLERRM,
        'detail', SQLSTATE
    );
END;
$function$;

CREATE OR REPLACE FUNCTION shared.save_company_settings(p_company_id uuid, p_section text, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_now       timestamptz := NOW();
    v_clean_gst jsonb;
    v_gst_item  jsonb;
BEGIN

    -- =========================================================================
    -- SECTION 1: SECURITY CHECKS AND VALIDATION
    -- =========================================================================

    -- 1.1 Tenant Access Verification

    IF NOT shared.verify_tenant_access(p_company_id, NULL) THEN
        RAISE EXCEPTION
            'Access denied: Invalid or unauthorized company context.';
    END IF;


    -- 1.2 Section Validation

    IF p_section IS NULL
       OR p_section NOT IN ('business', 'contact', 'tax')
    THEN
        RAISE EXCEPTION
            'Invalid section: must be business, contact, or tax.';
    END IF;


    -- 1.3 Subscription & Granular Permission Verification

    PERFORM shared.check_subscription(p_company_id);

    IF COALESCE(auth.role(), '') <> 'service_role'
       AND auth.uid() IS NOT NULL
    THEN
        PERFORM shared.check_permission(
            p_company_id,
            CASE p_section
                WHEN 'business' THEN 'save_business_settings'
                WHEN 'contact'  THEN 'save_contact_settings'
                WHEN 'tax'      THEN 'save_tax_settings'
            END
        );
    END IF;


    -- 1.4 Payload Validation

    IF p_data IS NULL
       OR jsonb_typeof(p_data) <> 'object'
    THEN
        RAISE EXCEPTION
            'Payload p_data must be a valid JSONB object.';
    END IF;


    -- 1.5 Ensure Company Settings Row Exists

    INSERT INTO shared.company_settings (
        company_id,
        created_at,
        updated_at
    )
    VALUES (
        p_company_id,
        v_now,
        v_now
    )
    ON CONFLICT (company_id) DO NOTHING;


    -- =========================================================================
    -- SECTION 2: CORE LOGIC IMPLEMENTATION
    -- =========================================================================


    -- -------------------------------------------------------------------------
    -- GROUP A: BUSINESS TAB
    -- -------------------------------------------------------------------------

    IF p_section = 'business' THEN

        -- Required Field Validation

        IF NULLIF(
            TRIM(p_data->>'legal_business_name'),
            ''
        ) IS NULL THEN
            RAISE EXCEPTION
                'Legal business name is required.';
        END IF;

        IF NULLIF(
            TRIM(p_data->>'display_name'),
            ''
        ) IS NULL THEN
            RAISE EXCEPTION
                'Display / brand name is required.';
        END IF;


        -- Update shared.company_settings

        UPDATE shared.company_settings
        SET

            legal_business_name =
                TRIM(p_data->>'legal_business_name'),

            display_name =
                TRIM(p_data->>'display_name'),

            business_category =
                CASE
                    WHEN p_data ? 'business_category'
                    THEN COALESCE(
                        NULLIF(TRIM(p_data->>'business_category'), ''),
                        'salon_spa'
                    )
                    ELSE business_category
                END,

            business_description =
                CASE
                    WHEN p_data ? 'business_description'
                    THEN NULLIF(
                        TRIM(p_data->>'business_description'),
                        ''
                    )
                    ELSE business_description
                END,

            website =
                CASE
                    WHEN p_data ? 'website'
                    THEN NULLIF(TRIM(p_data->>'website'), '')
                    ELSE website
                END,

            instagram_url =
                CASE
                    WHEN p_data ? 'instagram_url'
                    THEN NULLIF(TRIM(p_data->>'instagram_url'), '')
                    ELSE instagram_url
                END,

            facebook_url =
                CASE
                    WHEN p_data ? 'facebook_url'
                    THEN NULLIF(TRIM(p_data->>'facebook_url'), '')
                    ELSE facebook_url
                END,

            logo_url =
                CASE
                    WHEN p_data ? 'logo_url'
                    THEN NULLIF(TRIM(p_data->>'logo_url'), '')
                    ELSE logo_url
                END,

            cover_image_url =
                CASE
                    WHEN p_data ? 'cover_image_url'
                    THEN NULLIF(TRIM(p_data->>'cover_image_url'), '')
                    ELSE cover_image_url
                END,

            updated_at = v_now

        WHERE company_id = p_company_id;


        -- Synchronize shared.companies

        UPDATE shared.companies
        SET

            company_name =
                TRIM(p_data->>'legal_business_name'),

            display_name =
                TRIM(p_data->>'display_name'),

            business_category =
                CASE
                    WHEN p_data ? 'business_category'
                    THEN COALESCE(
                        NULLIF(TRIM(p_data->>'business_category'), ''),
                        'salon_spa'
                    )
                    ELSE business_category
                END,

            logo_url =
                CASE
                    WHEN p_data ? 'logo_url'
                    THEN NULLIF(TRIM(p_data->>'logo_url'), '')
                    ELSE logo_url
                END,

            updated_at = v_now

        WHERE company_id = p_company_id;


    -- -------------------------------------------------------------------------
    -- GROUP B: CONTACT AND ADDRESS TAB
    -- -------------------------------------------------------------------------

    ELSIF p_section = 'contact' THEN

        -- Required Field Validation

        IF NULLIF(
            TRIM(COALESCE(
                p_data->>'primary_contact_name',
                p_data->>'contact_person_name'
            )),
            ''
        ) IS NULL THEN
            RAISE EXCEPTION
                'Primary contact person name is required.';
        END IF;

        IF NULLIF(
            TRIM(COALESCE(
                p_data->>'primary_contact_email',
                p_data->>'primary_email',
                p_data->>'email'
            )),
            ''
        ) IS NULL THEN
            RAISE EXCEPTION
                'Primary contact email address is required.';
        END IF;

        IF NULLIF(
            TRIM(COALESCE(
                p_data->>'primary_contact_phone',
                p_data->>'primary_phone',
                p_data->>'phone'
            )),
            ''
        ) IS NULL THEN
            RAISE EXCEPTION
                'Primary contact phone number is required.';
        END IF;


        -- Update shared.company_settings

        UPDATE shared.company_settings
        SET

            primary_contact_name =
                TRIM(COALESCE(
                    p_data->>'primary_contact_name',
                    p_data->>'contact_person_name'
                )),

            primary_contact_designation =
                CASE
                    WHEN p_data ? 'primary_contact_designation'
                      OR p_data ? 'designation'
                    THEN NULLIF(
                        TRIM(COALESCE(
                            p_data->>'primary_contact_designation',
                            p_data->>'designation'
                        )),
                        ''
                    )
                    ELSE primary_contact_designation
                END,

            primary_contact_email =
                TRIM(COALESCE(
                    p_data->>'primary_contact_email',
                    p_data->>'primary_email',
                    p_data->>'email'
                )),

            primary_contact_phone =
                TRIM(COALESCE(
                    p_data->>'primary_contact_phone',
                    p_data->>'primary_phone',
                    p_data->>'phone'
                )),

            alternate_contact_phone =
                CASE
                    WHEN p_data ? 'alternate_contact_phone'
                      OR p_data ? 'alternate_phone'
                    THEN NULLIF(
                        TRIM(COALESCE(
                            p_data->>'alternate_contact_phone',
                            p_data->>'alternate_phone'
                        )),
                        ''
                    )
                    ELSE alternate_contact_phone
                END,

            billing_same_as_primary =
                COALESCE(
                    (
                        COALESCE(
                            p_data->>'billing_same_as_primary',
                            p_data->>'same_as_primary_contact'
                        )
                    )::boolean,
                    billing_same_as_primary,
                    true
                ),

            billing_contact_name =
                CASE
                    WHEN p_data ? 'billing_contact_name'
                    THEN NULLIF(
                        TRIM(p_data->>'billing_contact_name'),
                        ''
                    )
                    ELSE billing_contact_name
                END,

            billing_contact_email =
                CASE
                    WHEN p_data ? 'billing_contact_email'
                      OR p_data ? 'billing_email'
                    THEN NULLIF(
                        TRIM(COALESCE(
                            p_data->>'billing_contact_email',
                            p_data->>'billing_email'
                        )),
                        ''
                    )
                    ELSE billing_contact_email
                END,

            billing_contact_phone =
                CASE
                    WHEN p_data ? 'billing_contact_phone'
                      OR p_data ? 'billing_phone'
                    THEN NULLIF(
                        TRIM(COALESCE(
                            p_data->>'billing_contact_phone',
                            p_data->>'billing_phone'
                        )),
                        ''
                    )
                    ELSE billing_contact_phone
                END,

            registered_address_line1 =
                CASE
                    WHEN p_data ? 'registered_address_line1'
                      OR p_data ? 'address_line_1'
                    THEN NULLIF(
                        TRIM(COALESCE(
                            p_data->>'registered_address_line1',
                            p_data->>'address_line_1'
                        )),
                        ''
                    )
                    ELSE registered_address_line1
                END,

            registered_address_line2 =
                CASE
                    WHEN p_data ? 'registered_address_line2'
                      OR p_data ? 'address_line_2'
                    THEN NULLIF(
                        TRIM(COALESCE(
                            p_data->>'registered_address_line2',
                            p_data->>'address_line_2'
                        )),
                        ''
                    )
                    ELSE registered_address_line2
                END,

            registered_locality =
                CASE
                    WHEN p_data ? 'registered_locality'
                      OR p_data ? 'locality_area'
                    THEN NULLIF(
                        TRIM(COALESCE(
                            p_data->>'registered_locality',
                            p_data->>'locality_area'
                        )),
                        ''
                    )
                    ELSE registered_locality
                END,

            registered_landmark =
                CASE
                    WHEN p_data ? 'registered_landmark'
                      OR p_data ? 'landmark'
                    THEN NULLIF(
                        TRIM(COALESCE(
                            p_data->>'registered_landmark',
                            p_data->>'landmark'
                        )),
                        ''
                    )
                    ELSE registered_landmark
                END,

            registered_city =
                CASE
                    WHEN p_data ? 'registered_city'
                      OR p_data ? 'city'
                    THEN NULLIF(
                        TRIM(COALESCE(
                            p_data->>'registered_city',
                            p_data->>'city'
                        )),
                        ''
                    )
                    ELSE registered_city
                END,

            registered_state =
                CASE
                    WHEN p_data ? 'registered_state'
                      OR p_data ? 'state'
                    THEN NULLIF(
                        TRIM(COALESCE(
                            p_data->>'registered_state',
                            p_data->>'state'
                        )),
                        ''
                    )
                    ELSE registered_state
                END,

            registered_pin_code =
                CASE
                    WHEN p_data ? 'registered_pin_code'
                      OR p_data ? 'pin_code'
                    THEN NULLIF(
                        TRIM(COALESCE(
                            p_data->>'registered_pin_code',
                            p_data->>'pin_code'
                        )),
                        ''
                    )
                    ELSE registered_pin_code
                END,

            registered_country =
                CASE
                    WHEN p_data ? 'registered_country'
                      OR p_data ? 'country'
                    THEN COALESCE(
                        NULLIF(
                            TRIM(COALESCE(
                                p_data->>'registered_country',
                                p_data->>'country'
                            )),
                            ''
                        ),
                        'India'
                    )
                    ELSE registered_country
                END,

            updated_at = v_now

        WHERE company_id = p_company_id;


        -- Synchronize Owner Details in shared.companies

        UPDATE shared.companies
        SET

            owner_name =
                TRIM(COALESCE(
                    p_data->>'primary_contact_name',
                    p_data->>'contact_person_name'
                )),

            owner_email =
                TRIM(COALESCE(
                    p_data->>'primary_contact_email',
                    p_data->>'primary_email',
                    p_data->>'email'
                )),

            owner_phone =
                TRIM(COALESCE(
                    p_data->>'primary_contact_phone',
                    p_data->>'primary_phone',
                    p_data->>'phone'
                )),

            updated_at = v_now

        WHERE company_id = p_company_id;


    -- -------------------------------------------------------------------------
    -- GROUP C: TAX AND GST REGISTRATIONS TAB
    -- -------------------------------------------------------------------------

    ELSIF p_section = 'tax' THEN

        -- GST JSONB Validation

        IF p_data ? 'gst_registrations' THEN

            IF jsonb_typeof(p_data->'gst_registrations') <> 'array' THEN
                RAISE EXCEPTION
                    'gst_registrations must be a JSONB array.';
            END IF;

            v_clean_gst := p_data->'gst_registrations';

            FOR v_gst_item IN
                SELECT value
                FROM jsonb_array_elements(v_clean_gst)
            LOOP

                IF jsonb_typeof(v_gst_item) <> 'object' THEN
                    RAISE EXCEPTION
                        'Each GST registration must be a JSONB object.';
                END IF;

                IF NULLIF(
                    TRIM(v_gst_item->>'gstin'),
                    ''
                ) IS NULL THEN
                    RAISE EXCEPTION
                        'GSTIN is required for every GST registration.';
                END IF;

                IF NULLIF(
                    TRIM(v_gst_item->>'state'),
                    ''
                ) IS NULL THEN
                    RAISE EXCEPTION
                        'State is required for every GST registration.';
                END IF;

            END LOOP;

        END IF;


        -- Update shared.company_settings

        UPDATE shared.company_settings
        SET

            pan_number =
                CASE
                    WHEN p_data ? 'pan_number'
                      OR p_data ? 'pan'
                    THEN NULLIF(
                        UPPER(TRIM(COALESCE(
                            p_data->>'pan_number',
                            p_data->>'pan'
                        ))),
                        ''
                    )
                    ELSE pan_number
                END,

            business_registration_number =
                CASE
                    WHEN p_data ? 'business_registration_number'
                    THEN NULLIF(
                        TRIM(p_data->>'business_registration_number'),
                        ''
                    )
                    ELSE business_registration_number
                END,

            business_registration_type =
                CASE
                    WHEN p_data ? 'business_registration_type'
                      OR p_data ? 'registration_type'
                    THEN NULLIF(
                        TRIM(COALESCE(
                            p_data->>'business_registration_type',
                            p_data->>'registration_type'
                        )),
                        ''
                    )
                    ELSE business_registration_type
                END,

            gst_registrations =
                CASE
                    WHEN p_data ? 'gst_registrations'
                    THEN v_clean_gst
                    ELSE gst_registrations
                END,

            updated_at = v_now

        WHERE company_id = p_company_id;

    END IF;


    -- =========================================================================
    -- SUCCESS RESPONSE
    -- =========================================================================

    RETURN jsonb_build_object(
        'success', true,
        'company_id', p_company_id,
        'section', p_section,
        'updated_at', v_now
    );

END;
$function$;

-- 9. Analytics & All Reports RBAC + Plan Feature Enforcement
CREATE OR REPLACE FUNCTION app.get_analytics_overview(p_company_id uuid, p_branch_id uuid DEFAULT NULL::uuid, p_start_date date DEFAULT ((CURRENT_DATE - '15 days'::interval))::date, p_end_date date DEFAULT CURRENT_DATE)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'app', 'shared', 'public'
AS $function$
DECLARE
    -- Normalised date parameters
    v_start_date             date := COALESCE(p_start_date, (CURRENT_DATE - INTERVAL '15 days')::date);
    v_end_date               date := COALESCE(p_end_date, CURRENT_DATE);
    v_temp_date              date;

    -- Comparison timeframe (previous equal period)
    v_period_days            int;
    v_prev_end_date          date;
    v_prev_start_date        date;

    -- Row 1: Revenue Summary (Core numbers from RPC 1)
    v_rev_bookings           numeric := 0;
    v_rev_products           numeric := 0;
    v_rev_memberships        numeric := 0;
    v_rev_total              numeric := 0;
    v_prev_rev_total         numeric := 0;
    v_prev_rev_book          numeric := 0;
    v_prev_rev_prod          numeric := 0;
    v_prev_rev_memb          numeric := 0;

    -- Row 2: Expenses & Net Revenue
    v_total_expenses         numeric := 0;
    v_prev_expenses          numeric := 0;
    v_net_revenue            numeric := 0;
    v_prev_net_rev           numeric := 0;

    -- Row 3: Revenue & Expense Breakdown
    v_chart_timeline         jsonb := '[]'::jsonb;
    v_expense_cats           jsonb := '[]'::jsonb;

    -- Row 4: Business Activity (with Status Breakdowns)
    v_act_bookings           bigint := 0;
    v_prev_act_book          bigint := 0;
    v_bk_completed           bigint := 0;
    v_bk_cancelled           bigint := 0;
    v_bk_noshow              bigint := 0;
    v_bk_refunded            bigint := 0;

    v_act_products           bigint := 0;
    v_prev_act_prod          bigint := 0;
    v_pr_completed           bigint := 0;
    v_pr_refunded            bigint := 0;

    v_act_memberships        bigint := 0;
    v_prev_act_memb          bigint := 0;
    v_mb_active              bigint := 0;
    v_mb_refunded            bigint := 0;

    -- Row 5: Sources Trend
    v_sources_trend          jsonb := '[]'::jsonb;

    -- Row 6: Top 5 Performers
    v_top_services           jsonb := '[]'::jsonb;
    v_top_products           jsonb := '[]'::jsonb;
    v_top_memberships        jsonb := '[]'::jsonb;

    -- Row 7: Customer Analytics (Cohort segmentation)
    v_cust_total             bigint := 0;
    v_prev_cust_total        bigint := 0;
    v_cust_regular           bigint := 0;
    v_prev_cust_regular      bigint := 0;
    v_cust_vip               bigint := 0;
    v_prev_cust_vip          bigint := 0;
    v_cust_loyal             bigint := 0;
    v_prev_cust_loyal        bigint := 0;

    -- Backward compatibility customer metrics
    v_cust_new               bigint := 0;
    v_prev_cust_new          bigint := 0;
    v_cust_returning         bigint := 0;
    v_prev_cust_ret          bigint := 0;
    v_cust_repeat_rate       numeric := 0;
    v_prev_cust_repeat       numeric := 0;

    -- Row 8: Staff Analytics
    v_staff_total            bigint := 0;
    v_staff_completed        bigint := 0;
    v_staff_revenue          numeric := 0;
    v_prev_staff_completed   bigint := 0;
    v_prev_staff_rev         numeric := 0;
    v_top_staff              jsonb := '[]'::jsonb;

    -- Row 9: Marketing Analytics
    v_mkt_coupons            bigint := 0;
    v_prev_mkt_coupons       bigint := 0;
    v_mkt_memberships        bigint := 0;
    v_prev_mkt_memb          bigint := 0;
    v_mkt_offers             bigint := 0;
    v_prev_mkt_offers        bigint := 0;
    v_mkt_discounts          numeric := 0;
    v_prev_mkt_disc          numeric := 0;

    -- Final JSON output
    v_result                 jsonb;
BEGIN
    -- Normalize inverted dates
    IF v_start_date > v_end_date THEN
        v_temp_date  := v_start_date;
        v_start_date := v_end_date;
        v_end_date   := v_temp_date;
    END IF;

    -- =========================================================================
    -- SECTION 1: SECURITY & MULTI-TENANT ISOLATION GATES
    -- =========================================================================

    -- Step 1.1: Mandatory identifier check
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory'
            USING ERRCODE = 'P0001';
    END IF;

    -- Step 1.2: Tenant access verification
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Caller does not have permission to access company % or branch %',
            p_company_id, p_branch_id
            USING ERRCODE = '42501';
    END IF;

    -- Step 1.3: Branch-company ownership check
    IF p_branch_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM shared.branches
        WHERE branch_id = p_branch_id
          AND company_id = p_company_id
    ) THEN
        RAISE EXCEPTION 'Unauthorized: branch % does not belong to company %',
            p_branch_id, p_company_id
            USING ERRCODE = '42501';
    END IF;

    -- Step 1.4: Active subscription, plan feature & RBAC check
    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_plan_feature(p_company_id, 'analytics_overview');
    PERFORM shared.check_permission(p_company_id, 'analytics_overview');

    -- =========================================================================
    -- SECTION 2: CORE BUSINESS LOGIC (9 ROWS)
    -- =========================================================================

    -- ── 0. TIME WINDOW DERIVATION ────────────────────────────────────────────
    v_period_days     := GREATEST(1, (v_end_date - v_start_date) + 1);
    v_prev_end_date   := v_start_date - 1;
    v_prev_start_date := v_prev_end_date - v_period_days + 1;

    -- ── 1. ROW 1: REVENUE SUMMARY (Via RPC 1) ────────────────────────────────
    -- Current Period
    SELECT 
        COALESCE(bookings_net_revenue, 0),
        COALESCE(products_net_revenue, 0),
        COALESCE(memberships_net_revenue, 0),
        COALESCE(total_net_revenue, 0)
    INTO v_rev_bookings, v_rev_products, v_rev_memberships, v_rev_total
    FROM app.three_core_modules_net_revenue_summary(
        p_company_id => p_company_id,
        p_branch_id  => p_branch_id,
        p_start_date => v_start_date,
        p_end_date   => v_end_date
    );

    -- Previous Period (for Growth % badges)
    SELECT 
        COALESCE(bookings_net_revenue, 0),
        COALESCE(products_net_revenue, 0),
        COALESCE(memberships_net_revenue, 0),
        COALESCE(total_net_revenue, 0)
    INTO v_prev_rev_book, v_prev_rev_prod, v_prev_rev_memb, v_prev_rev_total
    FROM app.three_core_modules_net_revenue_summary(
        p_company_id => p_company_id,
        p_branch_id  => p_branch_id,
        p_start_date => v_prev_start_date,
        p_end_date   => v_prev_end_date
    );

    -- ── 2. ROW 2: EXPENSES & NET REVENUE ──────────────────────────────────────
    -- Current Period Expenses
    SELECT COALESCE(SUM(amount), 0) INTO v_total_expenses
    FROM app.expenses
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND date BETWEEN v_start_date AND v_end_date
      AND (status IS NULL OR status <> 'deleted');

    -- Previous Period Expenses
    SELECT COALESCE(SUM(amount), 0) INTO v_prev_expenses
    FROM app.expenses
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND date BETWEEN v_prev_start_date AND v_prev_end_date
      AND (status IS NULL OR status <> 'deleted');

    -- Net Revenue / Profit
    v_net_revenue  := v_rev_total - v_total_expenses;
    v_prev_net_rev := v_prev_rev_total - v_prev_expenses;

    -- ── 3. ROW 3: REVENUE & EXPENSE ANALYSIS ──────────────────────────────────
    -- Daily Net Revenue & Expenses Timeline
    WITH daily_calendar AS (
        SELECT generate_series(v_start_date, v_end_date, INTERVAL '1 day')::date AS d_date
    ),
    daily_rev AS (
        SELECT 
            DATE(COALESCE(bt.paid_at, bt.created_at)) AS tx_date,
            GREATEST(0, COALESCE(SUM(
                CASE 
                    WHEN bt.status = 'paid' THEN ABS(COALESCE(bt.final_amount, bt.amount, 0))
                    WHEN bt.status = 'refunded' THEN -ABS(COALESCE(bt.final_amount, bt.amount, 0))
                    ELSE 0 
                END
            ), 0)) AS net_rev
        FROM app.business_transactions bt
        WHERE bt.company_id = p_company_id
          AND (p_branch_id IS NULL OR bt.branch_id = p_branch_id)
          AND DATE(COALESCE(bt.paid_at, bt.created_at)) BETWEEN v_start_date AND v_end_date
          AND bt.status IN ('paid', 'refunded')
        GROUP BY DATE(COALESCE(bt.paid_at, bt.created_at))
    ),
    daily_exp AS (
        SELECT date AS exp_date, COALESCE(SUM(amount), 0) AS total_exp
        FROM app.expenses
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND date BETWEEN v_start_date AND v_end_date
          AND (status IS NULL OR status <> 'deleted')
        GROUP BY date
    )
    SELECT jsonb_agg(
        jsonb_build_object(
            'date', TO_CHAR(c.d_date, 'YYYY-MM-DD'),
            'label', TO_CHAR(c.d_date, 'Mon DD'),
            'revenue', COALESCE(r.net_rev, 0),
            'expense', COALESCE(e.total_exp, 0)
        ) ORDER BY c.d_date ASC
    ) INTO v_chart_timeline
    FROM daily_calendar c
    LEFT JOIN daily_rev r ON c.d_date = r.tx_date
    LEFT JOIN daily_exp e ON c.d_date = e.exp_date;

    -- Expense Breakdown Donut
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'category', COALESCE(NULLIF(TRIM(category), ''), 'Other'),
            'amount', cat_total,
            'percentage', CASE WHEN v_total_expenses > 0 
                THEN ROUND((cat_total / v_total_expenses) * 100, 1) ELSE 0 END
        ) ORDER BY cat_total DESC
    ), '[]'::jsonb)
    INTO v_expense_cats
    FROM (
        SELECT category, SUM(amount) AS cat_total
        FROM app.expenses
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND date BETWEEN v_start_date AND v_end_date
          AND (status IS NULL OR status <> 'deleted')
        GROUP BY category
    ) sub;

    -- ── 4. ROW 4: BUSINESS ACTIVITY (WITH STATUS BREAKDOWNS) ──────────────────
    -- 1. Bookings Activity & Status Breakdown
    SELECT 
        COUNT(*),
        COUNT(*) FILTER (WHERE LOWER(TRIM(booking_status)) = 'completed' AND (payment_status IS NULL OR LOWER(TRIM(payment_status)) <> 'refunded')),
        COUNT(*) FILTER (WHERE LOWER(TRIM(booking_status)) = 'cancelled'),
        COUNT(*) FILTER (WHERE LOWER(TRIM(booking_status)) IN ('no-show', 'noshow', 'no_show')),
        COUNT(*) FILTER (WHERE LOWER(TRIM(payment_status)) = 'refunded' OR LOWER(TRIM(booking_status)) = 'refunded')
    INTO v_act_bookings, v_bk_completed, v_bk_cancelled, v_bk_noshow, v_bk_refunded
    FROM app.bookings_for_business_transaction
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND booking_date BETWEEN v_start_date AND v_end_date;

    -- Previous Period Bookings Count (for Growth %)
    SELECT COUNT(*) INTO v_prev_act_book
    FROM app.bookings_for_business_transaction
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND booking_date BETWEEN v_prev_start_date AND v_prev_end_date;

    -- 2. Products Activity & Status Breakdown
    SELECT 
        GREATEST(0, COALESCE(SUM(CASE 
            WHEN LOWER(TRIM(payment_status)) = 'paid' AND refund_reference_id IS NULL THEN COALESCE(total_quantity, 1)
            WHEN refund_reference_id IS NOT NULL OR LOWER(TRIM(payment_status)) = 'refunded' THEN -ABS(COALESCE(total_quantity, 1))
            ELSE 0 END), 0)),
        COALESCE(SUM(CASE WHEN LOWER(TRIM(payment_status)) = 'paid' AND refund_reference_id IS NULL THEN COALESCE(total_quantity, 1) ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN refund_reference_id IS NOT NULL OR LOWER(TRIM(payment_status)) = 'refunded' THEN ABS(COALESCE(total_quantity, 1)) ELSE 0 END), 0)
    INTO v_act_products, v_pr_completed, v_pr_refunded
    FROM app.sales_for_business_transactions
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND created_at::date BETWEEN v_start_date AND v_end_date;

    -- Previous Period Products Sold
    SELECT GREATEST(0, COALESCE(SUM(CASE 
        WHEN LOWER(TRIM(payment_status)) = 'paid' AND refund_reference_id IS NULL THEN COALESCE(total_quantity, 1)
        WHEN refund_reference_id IS NOT NULL OR LOWER(TRIM(payment_status)) = 'refunded' THEN -ABS(COALESCE(total_quantity, 1))
        ELSE 0 END), 0))
    INTO v_prev_act_prod
    FROM app.sales_for_business_transactions
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND created_at::date BETWEEN v_prev_start_date AND v_prev_end_date;

    -- 3. Memberships Activity & Status Breakdown
    SELECT 
        COUNT(*) FILTER (WHERE payment_status IS NULL OR LOWER(TRIM(payment_status)) <> 'refunded'),
        COUNT(*) FILTER (WHERE payment_status IS NULL OR LOWER(TRIM(payment_status)) <> 'refunded'),
        COUNT(*) FILTER (WHERE LOWER(TRIM(payment_status)) = 'refunded')
    INTO v_act_memberships, v_mb_active, v_mb_refunded
    FROM app.membership_purchases
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND COALESCE(purchase_date, created_at::date) BETWEEN v_start_date AND v_end_date;

    -- Previous Period Memberships Count
    SELECT COUNT(*) INTO v_prev_act_memb
    FROM app.membership_purchases
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND COALESCE(purchase_date, created_at::date) BETWEEN v_prev_start_date AND v_prev_end_date
      AND (payment_status IS NULL OR LOWER(TRIM(payment_status)) <> 'refunded');

    -- ── 5. ROW 5: REVENUE TREND BY BUSINESS SOURCE ───────────────────────────
    WITH daily_calendar AS (
        SELECT generate_series(v_start_date, v_end_date, INTERVAL '1 day')::date AS d_date
    ),
    daily_sources AS (
        SELECT 
            DATE(COALESCE(bt.paid_at, bt.created_at)) AS tx_date,
            GREATEST(0, COALESCE(SUM(CASE 
                WHEN bt.status = 'paid' AND bt.reference_type IN ('booking', 'service') THEN ABS(COALESCE(bt.final_amount, bt.amount, 0))
                WHEN bt.status = 'refunded' AND bt.reference_type IN ('booking', 'service') THEN -ABS(COALESCE(bt.final_amount, bt.amount, 0))
                ELSE 0 END), 0)) AS bookings_rev,
            GREATEST(0, COALESCE(SUM(CASE 
                WHEN bt.status = 'paid' AND bt.reference_type IN ('product', 'pos') THEN ABS(COALESCE(bt.final_amount, bt.amount, 0))
                WHEN bt.status = 'refunded' AND bt.reference_type IN ('product', 'pos') THEN -ABS(COALESCE(bt.final_amount, bt.amount, 0))
                ELSE 0 END), 0)) AS products_rev,
            GREATEST(0, COALESCE(SUM(CASE 
                WHEN bt.status = 'paid' AND bt.reference_type = 'membership' THEN ABS(COALESCE(bt.final_amount, bt.amount, 0))
                WHEN bt.status = 'refunded' AND bt.reference_type = 'membership' THEN -ABS(COALESCE(bt.final_amount, bt.amount, 0))
                ELSE 0 END), 0)) AS memberships_rev
        FROM app.business_transactions bt
        WHERE bt.company_id = p_company_id
          AND (p_branch_id IS NULL OR bt.branch_id = p_branch_id)
          AND DATE(COALESCE(bt.paid_at, bt.created_at)) BETWEEN v_start_date AND v_end_date
          AND bt.status IN ('paid', 'refunded')
        GROUP BY DATE(COALESCE(bt.paid_at, bt.created_at))
    )
    SELECT jsonb_agg(
        jsonb_build_object(
            'date', TO_CHAR(c.d_date, 'YYYY-MM-DD'),
            'label', TO_CHAR(c.d_date, 'Mon DD'),
            'bookings', COALESCE(s.bookings_rev, 0),
            'products', COALESCE(s.products_rev, 0),
            'memberships', COALESCE(s.memberships_rev, 0)
        ) ORDER BY c.d_date ASC
    ) INTO v_sources_trend
    FROM daily_calendar c
    LEFT JOIN daily_sources s ON c.d_date = s.tx_date;

    -- ── 6. ROW 6: TOP 5 PERFORMERS ───────────────────────────────────────────
    -- Top 5 Services (from bookings, excluding cancelled/refunded)
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'rank', sub.r,
            'name', sub.service_name,
            'count', sub.svc_count,
            'revenue', sub.svc_rev
        )
    ), '[]'::jsonb)
    INTO v_top_services
    FROM (
        SELECT 
            ROW_NUMBER() OVER (ORDER BY COUNT(*) DESC, SUM(COALESCE(price, 0)) DESC) AS r,
            COALESCE(NULLIF(TRIM(service_name), ''), 'Other Service') AS service_name,
            COUNT(*) AS svc_count,
            COALESCE(SUM(COALESCE(price, 0)), 0) AS svc_rev
        FROM app.bookings
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND booking_date BETWEEN v_start_date AND v_end_date
          AND (booking_status IS NULL OR LOWER(TRIM(booking_status)) NOT IN ('cancelled', 'no-show', 'noshow', 'no_show'))
          AND (payment_status IS NULL OR LOWER(TRIM(payment_status)) <> 'refunded')
        GROUP BY COALESCE(NULLIF(TRIM(service_name), ''), 'Other Service')
        LIMIT 5
    ) sub;

    -- Top 5 Products (from sales_for_business_transactions, NET of returns)
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'rank', sub.r,
            'name', sub.product_name,
            'count', sub.units_sold,
            'revenue', sub.prod_rev
        )
    ), '[]'::jsonb)
    INTO v_top_products
    FROM (
        SELECT 
            ROW_NUMBER() OVER (
                ORDER BY GREATEST(0, SUM(CASE WHEN LOWER(TRIM(COALESCE(payment_status, 'paid'))) = 'paid' AND refund_reference_id IS NULL THEN COALESCE(total_quantity, 1) WHEN refund_reference_id IS NOT NULL OR LOWER(TRIM(payment_status)) = 'refunded' THEN -ABS(COALESCE(total_quantity, 1)) ELSE 0 END)) DESC,
                         GREATEST(0, SUM(CASE WHEN LOWER(TRIM(COALESCE(payment_status, 'paid'))) = 'paid' AND refund_reference_id IS NULL THEN COALESCE(final_amount, total_price, 0) WHEN refund_reference_id IS NOT NULL OR LOWER(TRIM(payment_status)) = 'refunded' THEN -ABS(COALESCE(final_amount, total_price, 0)) ELSE 0 END)) DESC
            ) AS r,
            COALESCE(NULLIF(TRIM(ARRAY_TO_STRING(product_names, ', ')), ''), 'Other Product') AS product_name,
            GREATEST(0, SUM(CASE WHEN LOWER(TRIM(COALESCE(payment_status, 'paid'))) = 'paid' AND refund_reference_id IS NULL THEN COALESCE(total_quantity, 1) WHEN refund_reference_id IS NOT NULL OR LOWER(TRIM(payment_status)) = 'refunded' THEN -ABS(COALESCE(total_quantity, 1)) ELSE 0 END)) AS units_sold,
            GREATEST(0, SUM(CASE WHEN LOWER(TRIM(COALESCE(payment_status, 'paid'))) = 'paid' AND refund_reference_id IS NULL THEN COALESCE(final_amount, total_price, 0) WHEN refund_reference_id IS NOT NULL OR LOWER(TRIM(payment_status)) = 'refunded' THEN -ABS(COALESCE(final_amount, total_price, 0)) ELSE 0 END)) AS prod_rev
        FROM app.sales_for_business_transactions
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND created_at::date BETWEEN v_start_date AND v_end_date
          AND (payment_status IS NULL OR LOWER(TRIM(payment_status)) IN ('paid', 'refunded'))
        GROUP BY COALESCE(NULLIF(TRIM(ARRAY_TO_STRING(product_names, ', ')), ''), 'Other Product')
        HAVING GREATEST(0, SUM(CASE WHEN LOWER(TRIM(COALESCE(payment_status, 'paid'))) = 'paid' AND refund_reference_id IS NULL THEN COALESCE(total_quantity, 1) WHEN refund_reference_id IS NOT NULL OR LOWER(TRIM(payment_status)) = 'refunded' THEN -ABS(COALESCE(total_quantity, 1)) ELSE 0 END)) > 0
        LIMIT 5
    ) sub;

    -- Top 5 Memberships (from membership_purchases)
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'rank', sub.r,
            'name', sub.plan_name,
            'count', sub.plan_count,
            'revenue', sub.plan_rev
        )
    ), '[]'::jsonb)
    INTO v_top_memberships
    FROM (
        SELECT 
            ROW_NUMBER() OVER (ORDER BY COUNT(*) DESC, SUM(COALESCE(final_amount, price, 0)) DESC) AS r,
            COALESCE(NULLIF(TRIM(plan_name), ''), 'Standard Membership') AS plan_name,
            COUNT(*) AS plan_count,
            COALESCE(SUM(COALESCE(final_amount, price, 0)), 0) AS plan_rev
        FROM app.membership_purchases
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND COALESCE(purchase_date, created_at::date) BETWEEN v_start_date AND v_end_date
          AND (payment_status IS NULL OR LOWER(TRIM(payment_status)) <> 'refunded')
        GROUP BY COALESCE(NULLIF(TRIM(plan_name), ''), 'Standard Membership')
        LIMIT 5
    ) sub;

    -- ── 7. ROW 7: CUSTOMER CRM ANALYTICS (COHORT SEGMENTATION) ───────────────
    -- Transacting customers in current period
    WITH current_active_cust AS (
        SELECT customer_id, COUNT(*) AS visit_count
        FROM app.bookings_for_business_transaction
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND booking_date BETWEEN v_start_date AND v_end_date
          AND customer_id IS NOT NULL
          AND LOWER(TRIM(booking_status)) <> 'cancelled'
        GROUP BY customer_id
        UNION ALL
        SELECT customer_id, COUNT(*) AS visit_count
        FROM app.sales_for_business_transactions
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND created_at::date BETWEEN v_start_date AND v_end_date
          AND customer_id IS NOT NULL
          AND payment_status = 'paid'
        GROUP BY customer_id
        UNION ALL
        SELECT customer_id, COUNT(*) AS visit_count
        FROM app.membership_purchases
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND COALESCE(purchase_date, created_at::date) BETWEEN v_start_date AND v_end_date
          AND customer_id IS NOT NULL
          AND (payment_status IS NULL OR payment_status <> 'refunded')
        GROUP BY customer_id
    ),
    curr_cust_agg AS (
        SELECT customer_id, SUM(visit_count) AS total_visits
        FROM current_active_cust
        GROUP BY customer_id
    )
    SELECT 
        COUNT(*),
        COUNT(*) FILTER (WHERE c.tags ILIKE '%regular%'),
        COUNT(*) FILTER (WHERE c.tags ILIKE '%vip%'),
        COUNT(*) FILTER (WHERE a.total_visits > 1),
        COUNT(*) FILTER (WHERE c.created_at::date >= v_start_date),
        COUNT(*) FILTER (WHERE c.created_at::date < v_start_date)
    INTO v_cust_total, v_cust_regular, v_cust_vip, v_cust_loyal, v_cust_new, v_cust_returning
    FROM curr_cust_agg a
    LEFT JOIN app.customers c ON a.customer_id = c.customer_id;

    v_cust_repeat_rate := CASE 
        WHEN v_cust_total > 0 THEN ROUND((v_cust_returning::numeric / v_cust_total::numeric) * 100, 1)
        ELSE 0 
    END;

    -- Transacting customers in previous period (for trend badges)
    WITH prev_active_cust AS (
        SELECT customer_id, COUNT(*) AS visit_count
        FROM app.bookings_for_business_transaction
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND booking_date BETWEEN v_prev_start_date AND v_prev_end_date
          AND customer_id IS NOT NULL
          AND LOWER(TRIM(booking_status)) <> 'cancelled'
        GROUP BY customer_id
        UNION ALL
        SELECT customer_id, COUNT(*) AS visit_count
        FROM app.sales_for_business_transactions
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND created_at::date BETWEEN v_prev_start_date AND v_prev_end_date
          AND customer_id IS NOT NULL
          AND payment_status = 'paid'
        GROUP BY customer_id
        UNION ALL
        SELECT customer_id, COUNT(*) AS visit_count
        FROM app.membership_purchases
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND COALESCE(purchase_date, created_at::date) BETWEEN v_prev_start_date AND v_prev_end_date
          AND customer_id IS NOT NULL
          AND (payment_status IS NULL OR payment_status <> 'refunded')
        GROUP BY customer_id
    ),
    prev_cust_agg AS (
        SELECT customer_id, SUM(visit_count) AS total_visits
        FROM prev_active_cust
        GROUP BY customer_id
    )
    SELECT 
        COUNT(*),
        COUNT(*) FILTER (WHERE c.tags ILIKE '%regular%'),
        COUNT(*) FILTER (WHERE c.tags ILIKE '%vip%'),
        COUNT(*) FILTER (WHERE a.total_visits > 1),
        COUNT(*) FILTER (WHERE c.created_at::date >= v_prev_start_date),
        COUNT(*) FILTER (WHERE c.created_at::date < v_prev_start_date)
    INTO v_prev_cust_total, v_prev_cust_regular, v_prev_cust_vip, v_prev_cust_loyal, v_prev_cust_new, v_prev_cust_ret
    FROM prev_cust_agg a
    LEFT JOIN app.customers c ON a.customer_id = c.customer_id;

    v_prev_cust_repeat := CASE 
        WHEN v_prev_cust_total > 0 THEN ROUND((v_prev_cust_ret::numeric / v_prev_cust_total::numeric) * 100, 1)
        ELSE 0 
    END;

    -- ── 8. ROW 8: STAFF ANALYTICS ─────────────────────────────────────────────
    SELECT COUNT(*) INTO v_staff_total
    FROM app.staff
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND (status IS NULL OR LOWER(TRIM(status)) = 'active');

    -- Completed appointments (distinct bookings) & service revenue
    SELECT 
        COUNT(*),
        COALESCE(SUM(COALESCE(final_amount, total_price, 0)), 0)
    INTO v_staff_completed, v_staff_revenue
    FROM app.bookings_for_business_transaction
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND booking_date BETWEEN v_start_date AND v_end_date
      AND LOWER(TRIM(booking_status)) = 'completed';

    SELECT 
        COUNT(*),
        COALESCE(SUM(COALESCE(final_amount, total_price, 0)), 0)
    INTO v_prev_staff_completed, v_prev_staff_rev
    FROM app.bookings_for_business_transaction
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND booking_date BETWEEN v_prev_start_date AND v_prev_end_date
      AND LOWER(TRIM(booking_status)) = 'completed';

    -- Top 5 Staff Leaderboard (Bookings served & Revenue)
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'rank', sub.r,
            'name', sub.staff_name,
            'bookings', sub.completed_count,
            'revenue', sub.staff_rev
        )
    ), '[]'::jsonb)
    INTO v_top_staff
    FROM (
        SELECT 
            ROW_NUMBER() OVER (ORDER BY COUNT(DISTINCT b.booking_id) DESC, SUM(COALESCE(b.price, 0)) DESC) AS r,
            COALESCE(NULLIF(TRIM(b.staff_name), ''), 'Staff Member') AS staff_name,
            COUNT(DISTINCT b.booking_id) AS completed_count,
            COALESCE(SUM(COALESCE(b.price, 0)), 0) AS staff_rev
        FROM app.bookings b
        WHERE b.company_id = p_company_id
          AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
          AND b.booking_date BETWEEN v_start_date AND v_end_date
          AND LOWER(TRIM(b.booking_status)) = 'completed'
        GROUP BY COALESCE(NULLIF(TRIM(b.staff_name), ''), 'Staff Member')
        LIMIT 5
    ) sub;

    -- ── 9. ROW 9: MARKETING ANALYTICS (Using discount_usages with fallback) ──
    -- 1. Primary Query: discount_usages table
    SELECT 
        COUNT(*) FILTER (WHERE LOWER(TRIM(discount_type)) = 'coupon' AND status <> 'reversed'),
        COUNT(*) FILTER (WHERE LOWER(TRIM(discount_type)) = 'offer' AND status <> 'reversed'),
        GREATEST(0, COALESCE(SUM(CASE WHEN status <> 'reversed' THEN discount_amount - reversal_amount ELSE 0 END), 0))
    INTO v_mkt_coupons, v_mkt_offers, v_mkt_discounts
    FROM app.discount_usages
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND COALESCE(used_at, created_at)::date BETWEEN v_start_date AND v_end_date;

    SELECT 
        COUNT(*) FILTER (WHERE LOWER(TRIM(discount_type)) = 'coupon' AND status <> 'reversed'),
        COUNT(*) FILTER (WHERE LOWER(TRIM(discount_type)) = 'offer' AND status <> 'reversed'),
        GREATEST(0, COALESCE(SUM(CASE WHEN status <> 'reversed' THEN discount_amount - reversal_amount ELSE 0 END), 0))
    INTO v_prev_mkt_coupons, v_prev_mkt_offers, v_prev_mkt_disc
    FROM app.discount_usages
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND COALESCE(used_at, created_at)::date BETWEEN v_prev_start_date AND v_prev_end_date;

    -- 2. Fallback: If discount_usages has zero records
    IF v_mkt_coupons = 0 AND v_mkt_offers = 0 AND v_mkt_discounts = 0 THEN
        -- Fallback Coupons
        SELECT COUNT(*) INTO v_mkt_coupons
        FROM (
            SELECT 1 FROM app.bookings_for_business_transaction 
            WHERE company_id = p_company_id
              AND (p_branch_id IS NULL OR branch_id = p_branch_id)
              AND booking_date BETWEEN v_start_date AND v_end_date
              AND LOWER(discount_type) LIKE '%coupon%'
              AND (booking_status IS NULL OR LOWER(TRIM(booking_status)) <> 'cancelled')
              AND (payment_status IS NULL OR LOWER(TRIM(payment_status)) <> 'refunded')
            UNION ALL
            SELECT 1 FROM app.sales_for_business_transactions 
            WHERE company_id = p_company_id
              AND (p_branch_id IS NULL OR branch_id = p_branch_id)
              AND created_at::date BETWEEN v_start_date AND v_end_date
              AND LOWER(discount_type) LIKE '%coupon%'
              AND (payment_status IS NULL OR LOWER(TRIM(payment_status)) NOT IN ('cancelled', 'refunded'))
            UNION ALL
            SELECT 1 FROM app.membership_purchases
            WHERE company_id = p_company_id
              AND (p_branch_id IS NULL OR branch_id = p_branch_id)
              AND COALESCE(purchase_date, created_at::date) BETWEEN v_start_date AND v_end_date
              AND LOWER(discount_type) LIKE '%coupon%'
              AND (payment_status IS NULL OR LOWER(TRIM(payment_status)) <> 'refunded')
        ) c_fallback;

        SELECT COUNT(*) INTO v_prev_mkt_coupons
        FROM (
            SELECT 1 FROM app.bookings_for_business_transaction 
            WHERE company_id = p_company_id
              AND (p_branch_id IS NULL OR branch_id = p_branch_id)
              AND booking_date BETWEEN v_prev_start_date AND v_prev_end_date
              AND LOWER(discount_type) LIKE '%coupon%'
            UNION ALL
            SELECT 1 FROM app.sales_for_business_transactions 
            WHERE company_id = p_company_id
              AND (p_branch_id IS NULL OR branch_id = p_branch_id)
              AND created_at::date BETWEEN v_prev_start_date AND v_prev_end_date
              AND LOWER(discount_type) LIKE '%coupon%'
            UNION ALL
            SELECT 1 FROM app.membership_purchases
            WHERE company_id = p_company_id
              AND (p_branch_id IS NULL OR branch_id = p_branch_id)
              AND COALESCE(purchase_date, created_at::date) BETWEEN v_prev_start_date AND v_prev_end_date
              AND LOWER(discount_type) LIKE '%coupon%'
        ) c_prev_fallback;

        -- Fallback Offers
        SELECT COUNT(*) INTO v_mkt_offers
        FROM (
            SELECT 1 FROM app.bookings_for_business_transaction 
            WHERE company_id = p_company_id
              AND (p_branch_id IS NULL OR branch_id = p_branch_id)
              AND booking_date BETWEEN v_start_date AND v_end_date
              AND LOWER(discount_type) LIKE '%offer%'
              AND (booking_status IS NULL OR LOWER(TRIM(booking_status)) <> 'cancelled')
              AND (payment_status IS NULL OR LOWER(TRIM(payment_status)) <> 'refunded')
            UNION ALL
            SELECT 1 FROM app.sales_for_business_transactions 
            WHERE company_id = p_company_id
              AND (p_branch_id IS NULL OR branch_id = p_branch_id)
              AND created_at::date BETWEEN v_start_date AND v_end_date
              AND LOWER(discount_type) LIKE '%offer%'
              AND (payment_status IS NULL OR LOWER(TRIM(payment_status)) NOT IN ('cancelled', 'refunded'))
            UNION ALL
            SELECT 1 FROM app.membership_purchases
            WHERE company_id = p_company_id
              AND (p_branch_id IS NULL OR branch_id = p_branch_id)
              AND COALESCE(purchase_date, created_at::date) BETWEEN v_start_date AND v_end_date
              AND LOWER(discount_type) LIKE '%offer%'
              AND (payment_status IS NULL OR LOWER(TRIM(payment_status)) <> 'refunded')
        ) o_fallback;

        SELECT COUNT(*) INTO v_prev_mkt_offers
        FROM (
            SELECT 1 FROM app.bookings_for_business_transaction 
            WHERE company_id = p_company_id
              AND (p_branch_id IS NULL OR branch_id = p_branch_id)
              AND booking_date BETWEEN v_prev_start_date AND v_prev_end_date
              AND LOWER(discount_type) LIKE '%offer%'
            UNION ALL
            SELECT 1 FROM app.sales_for_business_transactions 
            WHERE company_id = p_company_id
              AND (p_branch_id IS NULL OR branch_id = p_branch_id)
              AND created_at::date BETWEEN v_prev_start_date AND v_prev_end_date
              AND LOWER(discount_type) LIKE '%offer%'
            UNION ALL
            SELECT 1 FROM app.membership_purchases
            WHERE company_id = p_company_id
              AND (p_branch_id IS NULL OR branch_id = p_branch_id)
              AND COALESCE(purchase_date, created_at::date) BETWEEN v_prev_start_date AND v_prev_end_date
              AND LOWER(discount_type) LIKE '%offer%'
        ) o_prev_fallback;

        -- Fallback Total Discounts
        SELECT COALESCE(SUM(discount_amount), 0) INTO v_mkt_discounts
        FROM app.business_transactions
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND DATE(COALESCE(paid_at, created_at)) BETWEEN v_start_date AND v_end_date
          AND status = 'paid';

        SELECT COALESCE(SUM(discount_amount), 0) INTO v_prev_mkt_disc
        FROM app.business_transactions
        WHERE company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id = p_branch_id)
          AND DATE(COALESCE(paid_at, created_at)) BETWEEN v_prev_start_date AND v_prev_end_date
          AND status = 'paid';
    END IF;

    -- Memberships Purchased (acquisition channel)
    v_mkt_memberships := v_act_memberships;
    v_prev_mkt_memb   := v_prev_act_memb;

    -- ── 10. CONSTRUCT COMPLETE JSON RETURN OBJECT ─────────────────────────────
    v_result := jsonb_build_object(
        'period', jsonb_build_object(
            'start_date', v_start_date,
            'end_date', v_end_date,
            'prev_start_date', v_prev_start_date,
            'prev_end_date', v_prev_end_date,
            'days', v_period_days
        ),
        'revenue_summary', jsonb_build_object(
            'total_revenue',        v_rev_total,
            'total_growth_pct',     CASE WHEN v_prev_rev_total > 0 THEN ROUND(((v_rev_total - v_prev_rev_total) / v_prev_rev_total) * 100, 1) WHEN v_prev_rev_total = 0 AND v_rev_total > 0 THEN 100.0 ELSE 0.0 END,
            'bookings_revenue',     v_rev_bookings,
            'bookings_growth_pct',  CASE WHEN v_prev_rev_book > 0 THEN ROUND(((v_rev_bookings - v_prev_rev_book) / v_prev_rev_book) * 100, 1) WHEN v_prev_rev_book = 0 AND v_rev_bookings > 0 THEN 100.0 ELSE 0.0 END,
            'products_revenue',     v_rev_products,
            'products_growth_pct',  CASE WHEN v_prev_rev_prod > 0 THEN ROUND(((v_rev_products - v_prev_rev_prod) / v_prev_rev_prod) * 100, 1) WHEN v_prev_rev_prod = 0 AND v_rev_products > 0 THEN 100.0 ELSE 0.0 END,
            'memberships_revenue',  v_rev_memberships,
            'memberships_growth_pct', CASE WHEN v_prev_rev_memb > 0 THEN ROUND(((v_rev_memberships - v_prev_rev_memb) / v_prev_rev_memb) * 100, 1) WHEN v_prev_rev_memb = 0 AND v_rev_memberships > 0 THEN 100.0 ELSE 0.0 END
        ),
        'expenses_net_revenue', jsonb_build_object(
            'total_expenses',       v_total_expenses,
            'expenses_growth_pct',  CASE WHEN v_prev_expenses > 0 THEN ROUND(((v_total_expenses - v_prev_expenses) / v_prev_expenses) * 100, 1) WHEN v_prev_expenses = 0 AND v_total_expenses > 0 THEN 100.0 ELSE 0.0 END,
            'net_revenue',          v_net_revenue,
            'net_growth_pct',       CASE WHEN v_prev_net_rev > 0 THEN ROUND(((v_net_revenue - v_prev_net_rev) / v_prev_net_rev) * 100, 1) WHEN v_prev_net_rev = 0 AND v_net_revenue > 0 THEN 100.0 ELSE 0.0 END
        ),
        'rev_exp_analysis', jsonb_build_object(
            'timeline', v_chart_timeline,
            'revenue_distribution', jsonb_build_object(
                'bookings',    v_rev_bookings,
                'products',    v_rev_products,
                'memberships', v_rev_memberships
            ),
            'expense_breakdown', v_expense_cats
        ),
        'business_activity', jsonb_build_object(
            'total_bookings',         v_act_bookings,
            'bookings_growth_pct',    CASE WHEN v_prev_act_book > 0 THEN ROUND(((v_act_bookings - v_prev_act_book)::numeric / v_prev_act_book::numeric) * 100, 1) WHEN v_prev_act_book = 0 AND v_act_bookings > 0 THEN 100.0 ELSE 0.0 END,
            'bookings_breakdown',     jsonb_build_object(
                'completed', v_bk_completed,
                'cancelled', v_bk_cancelled,
                'no_show',   v_bk_noshow,
                'refunded',  v_bk_refunded
            ),
            'products_sold',          v_act_products,
            'products_growth_pct',    CASE WHEN v_prev_act_prod > 0 THEN ROUND(((v_act_products - v_prev_act_prod)::numeric / v_prev_act_prod::numeric) * 100, 1) WHEN v_prev_act_prod = 0 AND v_act_products > 0 THEN 100.0 ELSE 0.0 END,
            'products_breakdown',     jsonb_build_object(
                'completed', v_pr_completed,
                'refunded',  v_pr_refunded
            ),
            'memberships_purchased',  v_act_memberships,
            'memberships_growth_pct', CASE WHEN v_prev_act_memb > 0 THEN ROUND(((v_act_memberships - v_prev_act_memb)::numeric / v_prev_act_memb::numeric) * 100, 1) WHEN v_prev_act_memb = 0 AND v_act_memberships > 0 THEN 100.0 ELSE 0.0 END,
            'memberships_breakdown',  jsonb_build_object(
                'active',    v_mb_active,
                'refunded',  v_mb_refunded
            )
        ),
        'sources_trend', v_sources_trend,
        'top_performers', jsonb_build_object(
            'services',    v_top_services,
            'products',    v_top_products,
            'memberships', v_top_memberships
        ),
        'customer_analytics', jsonb_build_object(
            'total_customers',      v_cust_total,
            'total_growth_pct',     CASE WHEN v_prev_cust_total > 0 THEN ROUND(((v_cust_total - v_prev_cust_total)::numeric / v_prev_cust_total::numeric) * 100, 1) WHEN v_prev_cust_total = 0 AND v_cust_total > 0 THEN 100.0 ELSE 0.0 END,
            'regular_customers',    v_cust_regular,
            'regular_growth_pct',   CASE WHEN v_prev_cust_regular > 0 THEN ROUND(((v_cust_regular - v_prev_cust_regular)::numeric / v_prev_cust_regular::numeric) * 100, 1) WHEN v_prev_cust_regular = 0 AND v_cust_regular > 0 THEN 100.0 ELSE 0.0 END,
            'vip_customers',        v_cust_vip,
            'vip_growth_pct',       CASE WHEN v_prev_cust_vip > 0 THEN ROUND(((v_cust_vip - v_prev_cust_vip)::numeric / v_prev_cust_vip::numeric) * 100, 1) WHEN v_prev_cust_vip = 0 AND v_cust_vip > 0 THEN 100.0 ELSE 0.0 END,
            'loyal_customers',      v_cust_loyal,
            'loyal_growth_pct',     CASE WHEN v_prev_cust_loyal > 0 THEN ROUND(((v_cust_loyal - v_prev_cust_loyal)::numeric / v_prev_cust_loyal::numeric) * 100, 1) WHEN v_prev_cust_loyal = 0 AND v_cust_loyal > 0 THEN 100.0 ELSE 0.0 END,
            -- Backward compatibility keys
            'new_customers',        v_cust_new,
            'new_growth_pct',       CASE WHEN v_prev_cust_new > 0 THEN ROUND(((v_cust_new - v_prev_cust_new)::numeric / v_prev_cust_new::numeric) * 100, 1) WHEN v_prev_cust_new = 0 AND v_cust_new > 0 THEN 100.0 ELSE 0.0 END,
            'returning_customers',  v_cust_returning,
            'returning_growth_pct', CASE WHEN v_prev_cust_ret > 0 THEN ROUND(((v_cust_returning - v_prev_cust_ret)::numeric / v_prev_cust_ret::numeric) * 100, 1) WHEN v_prev_cust_ret = 0 AND v_cust_returning > 0 THEN 100.0 ELSE 0.0 END,
            'repeat_visit_rate',    v_cust_repeat_rate,
            'repeat_growth_pct',    CASE WHEN v_prev_cust_repeat > 0 THEN ROUND((v_cust_repeat_rate - v_prev_cust_repeat), 1) WHEN v_prev_cust_repeat = 0 AND v_cust_repeat_rate > 0 THEN 100.0 ELSE 0.0 END
        ),
        'staff_analytics', jsonb_build_object(
            'total_staff',            v_staff_total,
            'completed_appointments', v_staff_completed,
            'completed_growth_pct',   CASE WHEN v_prev_staff_completed > 0 THEN ROUND(((v_staff_completed - v_prev_staff_completed)::numeric / v_prev_staff_completed::numeric) * 100, 1) WHEN v_prev_staff_completed = 0 AND v_staff_completed > 0 THEN 100.0 ELSE 0.0 END,
            'staff_service_revenue',  v_staff_revenue,
            'revenue_growth_pct',     CASE WHEN v_prev_staff_rev > 0 THEN ROUND(((v_staff_revenue - v_prev_staff_rev) / v_prev_staff_rev) * 100, 1) WHEN v_prev_staff_rev = 0 AND v_staff_revenue > 0 THEN 100.0 ELSE 0.0 END,
            'top_staff',              v_top_staff
        ),
        'marketing_analytics', jsonb_build_object(
            'coupons_redeemed',       v_mkt_coupons,
            'coupons_growth_pct',     CASE WHEN v_prev_mkt_coupons > 0 THEN ROUND(((v_mkt_coupons - v_prev_mkt_coupons)::numeric / v_prev_mkt_coupons::numeric) * 100, 1) WHEN v_prev_mkt_coupons = 0 AND v_mkt_coupons > 0 THEN 100.0 ELSE 0.0 END,
            'memberships_purchased',  v_mkt_memberships,
            'memberships_growth_pct', CASE WHEN v_prev_mkt_memb > 0 THEN ROUND(((v_mkt_memberships - v_prev_mkt_memb)::numeric / v_prev_mkt_memb::numeric) * 100, 1) WHEN v_prev_mkt_memb = 0 AND v_mkt_memberships > 0 THEN 100.0 ELSE 0.0 END,
            'offer_redemptions',      v_mkt_offers,
            'offers_growth_pct',      CASE WHEN v_prev_mkt_offers > 0 THEN ROUND(((v_mkt_offers - v_prev_mkt_offers)::numeric / v_prev_mkt_offers::numeric) * 100, 1) WHEN v_prev_mkt_offers = 0 AND v_mkt_offers > 0 THEN 100.0 ELSE 0.0 END,
            'total_discounts_given',  v_mkt_discounts,
            'discounts_growth_pct',   CASE WHEN v_prev_mkt_disc > 0 THEN ROUND(((v_mkt_discounts - v_prev_mkt_disc) / v_prev_mkt_disc) * 100, 1) WHEN v_prev_mkt_disc = 0 AND v_mkt_discounts > 0 THEN 100.0 ELSE 0.0 END
        )
    );

    RETURN v_result;
END;
$function$;

CREATE OR REPLACE FUNCTION app.get_bookings_report_data(p_company_id uuid, p_branch_id uuid DEFAULT NULL::uuid, p_start_date date DEFAULT NULL::date, p_end_date date DEFAULT NULL::date)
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

    -- Gate 1.5: Active SaaS subscription, plan feature & permission verification
    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_plan_feature(p_company_id, 'report_bookings');
    PERFORM shared.check_permission(p_company_id, 'report_bookings_view');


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

CREATE OR REPLACE FUNCTION app.get_discount_report_data(p_company_id uuid, p_branch_id uuid DEFAULT NULL::uuid, p_start_date date DEFAULT NULL::date, p_end_date date DEFAULT NULL::date, p_source text DEFAULT NULL::text, p_staff_name text DEFAULT NULL::text, p_status text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
/*
================================================================================
CALCULATION LOGIC & AUDIT NOTES (DISCOUNT REPORT)
================================================================================

Single Source Table:
  app.discount_usages (du)

Columns Used:
  id              - UUID primary key of each discount event
  company_id      - Tenant scoping (mandatory filter)
  branch_id       - Branch scoping (optional - NULL means all branches)
  discount_type   - Source of the discount: 'offer' | 'coupon' | 'membership'
  discount_name   - Human-readable name of the offer, coupon code, or membership plan
  discount_amount - The gross discount given (absolute value, always positive, stored correctly)
  reversal_amount - The amount reversed (absolute value, always positive if reversed, 0 if not)
  status          - Current state of the row: 'applied' | 'reversed'
  created_at      - Timestamp when the discount row was inserted (used for IST date filtering)
  staff_name      - Name of the staff member who applied the discount
  reference_type  - What the discount was applied to (e.g. 'pos_sale', 'booking') - not used in KPIs

Row Lifecycle:
  - ONE row per discount event.
  - Applied discount : status = 'applied',  reversal_amount = 0
  - Reversed discount: status = 'reversed', reversal_amount > 0
    (the SAME row is updated in-place; there is NO separate reversal row)

Date & Timezone Policy (IST Event-Date Attribution):
  - Filter & output both evaluate timestamps in 'Asia/Kolkata' IST date:
      (du.created_at AT TIME ZONE 'Asia/Kolkata')::date BETWEEN v_start_date AND v_end_date
  - Defaults: NULL dates default to current IST ('Asia/Kolkata') date.
  - Auto-swap: if p_start_date > p_end_date they are swapped to ensure a valid range.

Source Filter (p_source):
  - NULL or 'all' -> Group A logic (no source filter applied)
  - 'offer'       -> filter LOWER(TRIM(discount_type)) = 'offer'
  - 'coupon'      -> filter LOWER(TRIM(discount_type)) = 'coupon'
  - 'membership'  -> filter LOWER(TRIM(discount_type)) = 'membership'

Staff Filter (p_staff_name):
  - NULL or 'all' -> no staff filter
  - Any other value -> filter TRIM(staff_name) case-insensitively

Status Filter (p_status):
  - NULL or 'all' -> no status filter (both applied + reversed)
  - 'applied'     -> only applied rows (across all cards and table)
  - 'reversed'    -> only reversed rows (across all cards and table)

--------------------------------------------------------------------------------
Group A - Source = All Sources (p_source IS NULL or 'all')
--------------------------------------------------------------------------------
  Card 1 - Net / Gross Discounts:
    gross_discount_amount = SUM(du.discount_amount)  all scoped rows
    total_reversal_amount = SUM(du.reversal_amount)  all scoped rows (0 for applied rows)
    net_discount_amount   = gross_discount_amount - total_reversal_amount
    NOTE: Net is NOT clamped. Negative net values are preserved if reversals exceed discounts.

  Card 2 - Total Discounts Given & Reversals:
    total_count      = COUNT(*)                                                 within scoped rows
    reversals_count  = COUNT(*) FILTER (WHERE status = 'reversed')              within scoped rows
    reversals_amount = SUM(du.reversal_amount) FILTER (WHERE status = 'reversed') within scoped rows

  Card 3 - Highest Discount Source (by gross discount_amount):
    GROUP BY discount_type within scoped rows
    top_source = the discount_type group with the highest SUM(discount_amount)
    Returns: top_label (formatted source name), top_total, top_count

  Card 4 - Average Discount Given:
    total_count  = COUNT(*)  all scoped rows
    avg_discount = ROUND(gross_discount_amount / total_count, 2) (0 when total_count = 0)
    Returns: avg_discount, total_count, gross_discount_amount

  Card 5 - Top Staff (by gross discount_amount):
    GROUP BY staff_name (non-blank) within scoped rows
    top staff = the staff_name with the highest SUM(discount_amount)
    Returns: staff_name, staff_count, staff_total

--------------------------------------------------------------------------------
Group B - Source = One Specific Source (p_source IN ('offer','coupon','membership'))
--------------------------------------------------------------------------------
  Cards 1, 2, 4, 5: Same formulas as Group A with base dataset already
  filtered to LOWER(TRIM(discount_type)) = LOWER(TRIM(p_source)).

  Card 3 - Top Item within that Source:
    GROUP BY discount_name (non-blank) within scoped rows
    top item = the discount_name with the highest SUM(discount_amount)
    Returns: top_label (the name), top_total, top_count

--------------------------------------------------------------------------------
Return Shape (JSONB):
  {
    "stat_cards": {
      "card1": { gross_discount_amount, total_reversal_amount, net_discount_amount },
      "card2": { total_count, reversals_count, reversals_amount },
      "card3": { top_label, top_total, top_count },
      "card4": { avg_discount, total_count, gross_amount },
      "card5": { staff_name, staff_count, staff_total }
    },
    "rows": [
      { id, created_at, discount_type, discount_name,
        discount_amount, reversal_amount, final_discount, status, staff_name }
    ],
    "total_rows": N,
    "group":      "A" | "B",
    "source":     null | "offer" | "coupon" | "membership"
  }

  final_discount (per row) = discount_amount - reversal_amount
================================================================================
*/
DECLARE
    v_ist_today      date    := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
    v_start_date     date    := COALESCE(p_start_date, v_ist_today);
    v_end_date       date    := COALESCE(p_end_date,   v_ist_today);
    v_temp_date      date;

    v_clean_source   text    := LOWER(NULLIF(TRIM(p_source), ''));
    v_is_group_b     boolean := false;
    v_clean_staff    text    := NULLIF(TRIM(p_staff_name), '');
    v_clean_status   text    := LOWER(NULLIF(TRIM(p_status), ''));

    v_caller_role    text    := COALESCE(
                                    NULLIF(current_setting('request.jwt.claim.role', true), ''),
                                    NULLIF(auth.role(), ''),
                                    ''
                                );

    v_result         jsonb;
BEGIN
    -- =========================================================================
    -- SECTION 1: SECURITY CHECKS & TENANT ISOLATION GATES (FAIL-FAST)
    -- =========================================================================

    -- Gate 1.1: Explicitly block anonymous callers
    IF v_caller_role = 'anon' THEN
        RAISE EXCEPTION 'UNAUTHENTICATED: Authentication is required to access discount reports'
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

    -- Gate 1.5: Active SaaS subscription, plan feature & permission verification
    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_plan_feature(p_company_id, 'report_discount_usages');
    PERFORM shared.check_permission(p_company_id, 'report_discount_usages_view');


    -- =========================================================================
    -- SECTION 2: CORE LOGIC IMPLEMENTATION (app.discount_usages)
    -- =========================================================================

    -- Normalize filter parameters
    IF v_clean_source = 'all' THEN
        v_clean_source := NULL;
    END IF;
    v_is_group_b := (v_clean_source IS NOT NULL);

    IF LOWER(COALESCE(v_clean_staff, '')) = 'all' THEN
        v_clean_staff := NULL;
    END IF;

    IF v_clean_status = 'all' THEN
        v_clean_status := NULL;
    END IF;

    -- Auto-swap dates if passed in reverse order
    IF v_start_date > v_end_date THEN
        v_temp_date  := v_start_date;
        v_start_date := v_end_date;
        v_end_date   := v_temp_date;
    END IF;

    -- Single-pass scan over app.discount_usages so all 5 stat cards and the table
    -- operate on the exact same scoped dataset and IST event-date boundary.
    WITH scoped AS (
        SELECT
            du.id,
            (du.created_at AT TIME ZONE 'Asia/Kolkata')::date AS created_date,
            du.created_at,
            LOWER(TRIM(COALESCE(du.discount_type, '')))       AS norm_type,
            NULLIF(TRIM(du.discount_name), '')                AS clean_name,
            COALESCE(du.discount_amount, 0)                   AS discount_amount,
            COALESCE(du.reversal_amount, 0)                   AS reversal_amount,
            LOWER(TRIM(COALESCE(du.status, '')))              AS norm_status,
            NULLIF(TRIM(du.staff_name), '')                   AS clean_staff
        FROM app.discount_usages du
        WHERE du.company_id = p_company_id
          AND (p_branch_id    IS NULL OR du.branch_id = p_branch_id)
          AND (du.created_at AT TIME ZONE 'Asia/Kolkata')::date BETWEEN v_start_date AND v_end_date
          AND (NOT v_is_group_b       OR LOWER(TRIM(COALESCE(du.discount_type, ''))) = v_clean_source)
          AND (v_clean_staff  IS NULL OR LOWER(TRIM(COALESCE(du.staff_name, '')))   = LOWER(v_clean_staff))
          AND (v_clean_status IS NULL OR LOWER(TRIM(COALESCE(du.status, '')))       = v_clean_status)
    ),
    agg AS (
        SELECT
            COALESCE(SUM(discount_amount), 0) AS gross_disc,
            COALESCE(SUM(reversal_amount), 0) AS total_reversal,
            COALESCE(SUM(discount_amount), 0) - COALESCE(SUM(reversal_amount), 0) AS net_disc,
            COUNT(*) FILTER (WHERE norm_status = 'reversed') AS reversals_count,
            COALESCE(SUM(reversal_amount) FILTER (WHERE norm_status = 'reversed'), 0) AS reversals_amount,
            COUNT(*) AS total_count
        FROM scoped
    ),
    card3_top AS (
        SELECT
            CASE
                WHEN NOT v_is_group_b THEN
                    CASE norm_type
                        WHEN 'offer'      THEN 'Offers'
                        WHEN 'coupon'     THEN 'Coupon Codes'
                        WHEN 'membership' THEN 'Membership Discounts'
                        ELSE INITCAP(norm_type)
                    END
                ELSE clean_name
            END AS top_label,
            COALESCE(SUM(discount_amount), 0) AS top_total,
            COUNT(*) AS top_count
        FROM scoped
        WHERE (NOT v_is_group_b AND norm_type <> '')
           OR (v_is_group_b     AND clean_name IS NOT NULL)
        GROUP BY 1
        ORDER BY SUM(discount_amount) DESC, COUNT(*) DESC, 1 ASC
        LIMIT 1
    ),
    card5_top AS (
        SELECT
            MIN(clean_staff) AS staff_name,
            COUNT(*) AS staff_count,
            COALESCE(SUM(discount_amount), 0) AS staff_total
        FROM scoped
        WHERE clean_staff IS NOT NULL
        GROUP BY LOWER(clean_staff)
        ORDER BY SUM(discount_amount) DESC, COUNT(*) DESC, MIN(clean_staff) ASC
        LIMIT 1
    ),
    rows_cte AS (
        SELECT COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'id',              id,
                    'created_at',      created_date,
                    'discount_type',   NULLIF(norm_type, ''),
                    'discount_name',   clean_name,
                    'discount_amount', discount_amount,
                    'reversal_amount', reversal_amount,
                    'final_discount',  discount_amount - reversal_amount,
                    'status',          NULLIF(norm_status, ''),
                    'staff_name',      clean_staff
                )
                ORDER BY created_at DESC, id ASC
            ),
            '[]'::jsonb
        ) AS rows_json
        FROM scoped
    )
    SELECT jsonb_build_object(
        'stat_cards', jsonb_build_object(
            'card1', jsonb_build_object(
                'gross_discount_amount', a.gross_disc,
                'total_reversal_amount', a.total_reversal,
                'net_discount_amount',   a.net_disc
            ),
            'card2', jsonb_build_object(
                'total_count',      a.total_count,
                'reversals_count',  a.reversals_count,
                'reversals_amount', a.reversals_amount
            ),
            'card3', jsonb_build_object(
                'top_label', COALESCE((SELECT c3.top_label FROM card3_top c3), '-'),
                'top_total', COALESCE((SELECT c3.top_total FROM card3_top c3), 0),
                'top_count', COALESCE((SELECT c3.top_count FROM card3_top c3), 0)
            ),
            'card4', jsonb_build_object(
                'avg_discount', CASE
                                    WHEN a.total_count > 0 THEN ROUND(a.gross_disc / a.total_count, 2)
                                    ELSE 0
                                END,
                'total_count',  a.total_count,
                'gross_amount', a.gross_disc
            ),
            'card5', jsonb_build_object(
                'staff_name',  COALESCE((SELECT c5.staff_name  FROM card5_top c5), '-'),
                'staff_count', COALESCE((SELECT c5.staff_count FROM card5_top c5), 0),
                'staff_total', COALESCE((SELECT c5.staff_total FROM card5_top c5), 0)
            )
        ),
        'rows',       r.rows_json,
        'total_rows', a.total_count,
        'group',      CASE WHEN v_is_group_b THEN 'B' ELSE 'A' END,
        'source',     v_clean_source
    )
    INTO v_result
    FROM agg a
    CROSS JOIN rows_cte r;

    RETURN v_result;
END;
$function$;

CREATE OR REPLACE FUNCTION app.get_membership_report_data(p_company_id uuid, p_branch_id uuid DEFAULT NULL::uuid, p_start_date date DEFAULT NULL::date, p_end_date date DEFAULT NULL::date)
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

    -- Gate 1.5: Active SaaS subscription, plan feature & permission verification
    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_plan_feature(p_company_id, 'report_memberships');
    PERFORM shared.check_permission(p_company_id, 'report_memberships_view');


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

CREATE OR REPLACE FUNCTION app.get_product_sales_report_data(p_company_id uuid, p_branch_id uuid DEFAULT NULL::uuid, p_start_date date DEFAULT NULL::date, p_end_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
/*
================================================================================
CALCULATION LOGIC & AUDIT NOTES (PRODUCT SALES REPORT)
================================================================================
Source Tables:
  1. app.sales_for_business_transactions (sfbt) — Bill-level paid & refund summary rows
  2. app.discount_usages (du)                    — Original checkout discount records
  3. app.sales (s)                               — Line-item product & category rows
                                                   (INNER JOINed strictly to scoped sfbt)

Date & Timezone Policy (IST Event-Date Attribution):
  - All timestamps are evaluated in 'Asia/Kolkata' IST date:
      (created_at AT TIME ZONE 'Asia/Kolkata')::date BETWEEN v_start_date AND v_end_date
  - Each transaction row ('paid' sale or 'refunded' return) counts on the date that
    event occurred. If a customer returns an older bill today, that refund appears
    on today's report, and negative Net Sales / Units Sold are preserved as-is
    (NOT clamped to 0).

Core 4 Bill-Level Financial Calculations (All Categories):
  For a given sale_id in app.sales_for_business_transactions (1 'paid' row and
  0, 1, or multiple 'refunded' rows):

  1. Gross Sale:
     - Source: app.sales_for_business_transactions where payment_status = 'paid'
     - Column: SUM(COALESCE(sfbt.total_price, 0))

  2. Total Discount Amount Given:
     - Check paid row in app.sales_for_business_transactions (payment_status = 'paid'):
       * If COALESCE(sfbt.discount_amount, 0) = 0 -> Discount = 0 for that sale.
       * If COALESCE(sfbt.discount_amount, 0) <> 0 -> Look up the matching row in
         app.discount_usages where:
           du.reference_id   = sfbt.sale_id
           du.reference_type = 'pos_sale'
           du.company_id     = p_company_id
         and take COALESCE(du.discount_amount, 0).
     - NOTE: Use original du.discount_amount (do NOT subtract du.reversal_amount),
       because refund rows use sfbt.final_amount which already reflects proportional
       discount reversal. Subtracting reversal_amount here would double-count it.

  3. Total Refunds Amount Given:
     - Source: app.sales_for_business_transactions where payment_status = 'refunded'
       (across all refund rows matching the filter; refund values are stored positive)
     - Column: SUM(COALESCE(sfbt.final_amount, 0))

  4. Net Sale:
     - Formula: Gross Sale - Total Discount Amount Given - Total Refunds Amount Given
     - Negative net amounts are preserved and NOT clamped to 0.

Product & Category Breakdown Logic (via app.sales INNER JOIN scoped sfbt):
  - Because app.sales_for_business_transactions stores rolled-up arrays without per-item
    quantities or line prices, app.sales is INNER JOINed strictly to scoped sfbt rows:
      * Paid lines:     s.sale_id = sfbt.sale_id AND s.status = 'paid'
                        AND s.refund_reference_id IS NULL
      * Refunded lines: s.sale_id = sfbt.sale_id AND s.status = 'refunded'
                        AND s.refund_reference_id = sfbt.refund_reference_id
  - Line Units      = SUM(s.quantity WHERE paid) - SUM(s.quantity WHERE refunded)
  - Line Gross      = COALESCE(s.total_amount, 0) (when paid)
  - Line Discount   = bill_du_discount * (s.total_amount / sfbt_paid.total_price)
  - Line Refund     = sfbt_ref.final_amount * (s.total_amount / sfbt_ref.total_price)
  - Category / Product Net Revenue = Line Gross - Line Discount - Line Refund
  - Sum of all Category Net Sales reconciles identically to Total POS Net Sales.
================================================================================
*/
DECLARE
    v_ist_today         date := (NOW() AT TIME ZONE 'Asia/Kolkata')::date;
    v_start_date        date := COALESCE(p_start_date, v_ist_today);
    v_end_date          date := COALESCE(p_end_date,   v_ist_today);
    v_temp_date         date;

    v_caller_role       text := COALESCE(
                                    NULLIF(current_setting('request.jwt.claim.role', true), ''),
                                    NULLIF(auth.role(), ''),
                                    ''
                                );

    -- All-Categories Core KPI Totals
    v_gross_sales       numeric := 0;
    v_total_discounts   numeric := 0;
    v_total_refunds     numeric := 0;
    v_net_sales         numeric := 0;
    v_deductions        numeric := 0;

    v_gross_units       bigint  := 0;
    v_returned_units    bigint  := 0;
    v_net_units         bigint  := 0;
    v_unique_products   bigint  := 0;

    v_paid_bills        bigint  := 0;
    v_refund_bills      bigint  := 0;

    -- All-Categories Top Category & Top Product
    v_top_cat_name      text    := '—';
    v_top_cat_units     bigint  := 0;
    v_top_cat_rev       numeric := 0;

    v_top_prod_name     text    := '—';
    v_top_prod_units    bigint  := 0;
    v_top_prod_rev      numeric := 0;

    -- Category Breakdown & Table Rows
    v_by_category       jsonb   := '[]'::jsonb;
    v_rows              jsonb   := '[]'::jsonb;
BEGIN
    -- =========================================================================
    -- SECTION 1: SECURITY & TENANT ISOLATION GATES (FAIL-FAST)
    -- =========================================================================

    -- Gate 1.1: Explicitly block anonymous callers
    IF v_caller_role = 'anon' THEN
        RAISE EXCEPTION 'UNAUTHENTICATED: Authentication is required to access product sales reports'
            USING ERRCODE = '42501';
    END IF;

    -- Gate 1.2: Mandatory company identifier
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory'
            USING ERRCODE = 'P0001';
    END IF;

    -- Gate 1.3: Tenant & branch authorization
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

    -- Gate 1.5: Active SaaS subscription, plan feature & permission verification
    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_plan_feature(p_company_id, 'report_product_sales');
    PERFORM shared.check_permission(p_company_id, 'report_product_sales_view');

    -- =========================================================================
    -- SECTION 2: DATE NORMALIZATION
    -- =========================================================================
    IF v_start_date > v_end_date THEN
        v_temp_date  := v_start_date;
        v_start_date := v_end_date;
        v_end_date   := v_temp_date;
    END IF;

    -- =========================================================================
    -- SECTION 3: CORE BILL-LEVEL METRICS & ITEM BREAKDOWN (SINGLE SCOPED PASS)
    -- =========================================================================
    WITH du_per_sale AS (
        SELECT
            du.reference_id AS sale_id,
            COALESCE(SUM(COALESCE(du.discount_amount, 0)), 0) AS du_discount_amount
        FROM app.discount_usages du
        WHERE du.company_id     = p_company_id
          AND du.reference_type = 'pos_sale'
        GROUP BY du.reference_id
    ),
    scoped_sfbt AS (
        SELECT
            sfbt.id,
            sfbt.company_id,
            sfbt.branch_id,
            sfbt.sale_id,
            sfbt.refund_reference_id,
            COALESCE(sfbt.product_names,  ARRAY[]::text[]) AS product_names,
            COALESCE(sfbt.category_names, ARRAY[]::text[]) AS category_names,
            COALESCE(sfbt.category_ids,   ARRAY[]::uuid[]) AS category_ids,
            sfbt.customer_id,
            COALESCE(NULLIF(TRIM(sfbt.customer_name), ''), 'Walk-in') AS customer_name,
            COALESCE(sfbt.total_quantity, 0) AS total_quantity,
            COALESCE(sfbt.total_price, 0)    AS total_price,
            LOWER(TRIM(COALESCE(sfbt.payment_method, ''))) AS payment_method,
            LOWER(TRIM(COALESCE(sfbt.payment_status, ''))) AS payment_status,
            sfbt.staff_id,
            COALESCE(NULLIF(TRIM(sfbt.staff_name), ''), '—') AS staff_name,
            COALESCE(sfbt.discount_name, '') AS discount_name,
            COALESCE(sfbt.discount_amount, 0) AS sfbt_discount_amount,
            -- Discount Calculation Note:
            -- Paid row only: if sfbt.discount_amount = 0 or NULL -> 0;
            -- otherwise pull original du.discount_amount for sale_id.
            CASE
                WHEN LOWER(TRIM(COALESCE(sfbt.payment_status, ''))) = 'paid'
                 AND COALESCE(sfbt.discount_amount, 0) <> 0
                THEN COALESCE(du.du_discount_amount, 0)
                ELSE 0::numeric
            END AS calc_discount_amount,
            COALESCE(sfbt.final_amount, 0) AS final_amount,
            sfbt.created_at
        FROM app.sales_for_business_transactions sfbt
        LEFT JOIN du_per_sale du
               ON du.sale_id = sfbt.sale_id
              AND LOWER(TRIM(COALESCE(sfbt.payment_status, ''))) = 'paid'
        WHERE sfbt.company_id = p_company_id
          AND (p_branch_id IS NULL OR sfbt.branch_id = p_branch_id)
          AND (sfbt.created_at AT TIME ZONE 'Asia/Kolkata')::date BETWEEN v_start_date AND v_end_date
          AND LOWER(TRIM(COALESCE(sfbt.payment_status, ''))) IN ('paid', 'refunded')
    ),
    bill_totals AS (
        SELECT
            COUNT(*) FILTER (WHERE payment_status = 'paid')     AS paid_bills,
            COUNT(*) FILTER (WHERE payment_status = 'refunded') AS refund_bills,
            COALESCE(SUM(total_price)          FILTER (WHERE payment_status = 'paid'), 0)     AS gross_sales,
            COALESCE(SUM(calc_discount_amount) FILTER (WHERE payment_status = 'paid'), 0)     AS total_discounts,
            COALESCE(SUM(final_amount)         FILTER (WHERE payment_status = 'refunded'), 0) AS total_refunds,
            COALESCE(SUM(total_quantity)       FILTER (WHERE payment_status = 'paid'), 0)     AS gross_units,
            COALESCE(SUM(total_quantity)       FILTER (WHERE payment_status = 'refunded'), 0) AS returned_units
        FROM scoped_sfbt
    ),
    scoped_lines AS (
        SELECT
            s.id AS line_id,
            sfbt.payment_status AS event_status,
            s.product_id,
            COALESCE(NULLIF(TRIM(s.product_name), ''), 'Unknown Product') AS product_name,
            COALESCE(s.product_id::text, LOWER(COALESCE(NULLIF(TRIM(s.product_name), ''), 'unknown'))) AS prod_key,
            s.category_id,
            COALESCE(
                NULLIF(TRIM(pc.category_name), ''),
                NULLIF(TRIM(s.category_name), ''),
                'Uncategorized'
            ) AS category_name,
            COALESCE(
                s.category_id::text,
                LOWER(COALESCE(NULLIF(TRIM(pc.category_name), ''), NULLIF(TRIM(s.category_name), ''), 'uncategorized'))
            ) AS cat_key,
            COALESCE(s.quantity, 0) AS quantity,
            CASE
                WHEN sfbt.payment_status = 'paid' THEN COALESCE(s.total_amount, 0)
                ELSE 0::numeric
            END AS line_gross,
            CASE
                WHEN sfbt.payment_status = 'paid' AND sfbt.total_price > 0
                THEN sfbt.calc_discount_amount * (COALESCE(s.total_amount, 0) / sfbt.total_price)
                ELSE 0::numeric
            END AS line_discount,
            CASE
                WHEN sfbt.payment_status = 'refunded' AND sfbt.total_price > 0
                THEN sfbt.final_amount * (COALESCE(s.total_amount, 0) / sfbt.total_price)
                ELSE 0::numeric
            END AS line_refund
        FROM scoped_sfbt sfbt
        INNER JOIN app.sales s
                ON s.company_id = sfbt.company_id
               AND s.sale_id    = sfbt.sale_id
               AND LOWER(TRIM(COALESCE(s.status, ''))) = sfbt.payment_status
               AND (
                   (sfbt.payment_status = 'paid'     AND s.refund_reference_id IS NULL AND sfbt.refund_reference_id IS NULL)
                   OR
                   (sfbt.payment_status = 'refunded' AND s.refund_reference_id = sfbt.refund_reference_id)
               )
        LEFT JOIN app.product_categories pc
               ON pc.category_id = s.category_id
              AND pc.company_id  = p_company_id
    ),
    line_agg_all AS (
        SELECT
            COUNT(DISTINCT product_id) FILTER (WHERE event_status = 'paid') AS unique_products
        FROM scoped_lines
    ),
    cat_agg AS (
        SELECT
            cat_key,
            MAX(category_id::text) AS category_id,
            MAX(category_name)     AS category_name,
            COALESCE(SUM(quantity) FILTER (WHERE event_status = 'paid'), 0)
              - COALESCE(SUM(quantity) FILTER (WHERE event_status = 'refunded'), 0) AS units_sold,
            COUNT(DISTINCT product_id) FILTER (WHERE event_status = 'paid')         AS unique_products_sold,
            ROUND(COALESCE(SUM(line_gross), 0), 2)                                  AS gross_sales,
            ROUND(COALESCE(SUM(line_discount), 0), 2)                               AS discounts_given,
            ROUND(COALESCE(SUM(line_refund), 0), 2)                                 AS refunds_given,
            ROUND(COALESCE(SUM(line_gross) - SUM(line_discount) - SUM(line_refund), 0), 2) AS net_sales
        FROM scoped_lines
        GROUP BY cat_key
    ),
    top_cat AS (
        SELECT
            category_name,
            units_sold,
            net_sales
        FROM cat_agg
        ORDER BY units_sold DESC, net_sales DESC, category_name ASC
        LIMIT 1
    ),
    prod_agg_all AS (
        SELECT
            prod_key,
            MAX(product_name) AS product_name,
            COALESCE(SUM(quantity) FILTER (WHERE event_status = 'paid'), 0)
              - COALESCE(SUM(quantity) FILTER (WHERE event_status = 'refunded'), 0) AS units_sold,
            ROUND(COALESCE(SUM(line_gross) - SUM(line_discount) - SUM(line_refund), 0), 2) AS net_sales
        FROM scoped_lines
        GROUP BY prod_key
    ),
    top_prod_all AS (
        SELECT
            product_name,
            units_sold,
            net_sales
        FROM prod_agg_all
        ORDER BY units_sold DESC, net_sales DESC, product_name ASC
        LIMIT 1
    ),
    cat_prod_agg AS (
        SELECT
            cat_key,
            MAX(product_name) AS product_name,
            COALESCE(SUM(quantity) FILTER (WHERE event_status = 'paid'), 0)
              - COALESCE(SUM(quantity) FILTER (WHERE event_status = 'refunded'), 0) AS units_sold,
            ROUND(COALESCE(SUM(line_gross) - SUM(line_discount) - SUM(line_refund), 0), 2) AS net_sales,
            ROW_NUMBER() OVER (
                PARTITION BY cat_key
                ORDER BY
                    (COALESCE(SUM(quantity) FILTER (WHERE event_status = 'paid'), 0)
                     - COALESCE(SUM(quantity) FILTER (WHERE event_status = 'refunded'), 0)) DESC,
                    ROUND(COALESCE(SUM(line_gross) - SUM(line_discount) - SUM(line_refund), 0), 2) DESC,
                    MAX(product_name) ASC
            ) AS rn
        FROM scoped_lines
        GROUP BY cat_key, prod_key
    ),
    cat_top_prod AS (
        SELECT
            cat_key,
            product_name AS top_product_name,
            units_sold   AS top_product_units,
            net_sales    AS top_product_revenue
        FROM cat_prod_agg
        WHERE rn = 1
    ),
    all_totals AS (
        SELECT
            ROUND(bt.gross_sales, 2)                                             AS gross_sales,
            ROUND(bt.total_discounts, 2)                                         AS total_discounts,
            ROUND(bt.total_refunds, 2)                                           AS total_refunds,
            ROUND(bt.gross_sales - bt.total_discounts - bt.total_refunds, 2)     AS net_sales,
            ROUND(bt.total_discounts + bt.total_refunds, 2)                      AS deductions,
            bt.gross_units,
            bt.returned_units,
            (bt.gross_units - bt.returned_units)                                 AS net_units,
            bt.paid_bills,
            bt.refund_bills,
            COALESCE(laa.unique_products, 0)                                     AS unique_products
        FROM bill_totals bt
        CROSS JOIN line_agg_all laa
    ),
    by_cat_json AS (
        SELECT COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'category_id',          COALESCE(ca.category_id, ''),
                    'category_name',        ca.category_name,
                    'net_sales',            ca.net_sales,
                    'gross_sales',          ca.gross_sales,
                    'units_sold',           ca.units_sold,
                    'unique_products_sold', ca.unique_products_sold,
                    'discounts_given',      ca.discounts_given,
                    'refunds_given',        ca.refunds_given,
                    'deductions',           ROUND(ca.discounts_given + ca.refunds_given, 2),
                    'top_product_name',     COALESCE(ctp.top_product_name, '—'),
                    'top_product_units',    COALESCE(ctp.top_product_units, 0),
                    'top_product_revenue',  COALESCE(ctp.top_product_revenue, 0),
                    'contribution_pct',     CASE
                                                WHEN at.net_sales > 0
                                                THEN ROUND((ca.net_sales / at.net_sales) * 100, 1)
                                                ELSE 0
                                            END,
                    'total_pos_net_sales',  at.net_sales
                )
                ORDER BY ca.category_name ASC
            ),
            '[]'::jsonb
        ) AS categories_json
        FROM cat_agg ca
        CROSS JOIN all_totals at
        LEFT JOIN cat_top_prod ctp ON ctp.cat_key = ca.cat_key
    ),
    rows_json AS (
        SELECT COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'sale_id',             sfbt.sale_id::text,
                    'refund_reference_id', COALESCE(sfbt.refund_reference_id::text, ''),
                    'date',                TO_CHAR(sfbt.created_at AT TIME ZONE 'Asia/Kolkata', 'DD Mon YYYY'),
                    'raw_date',            TO_CHAR(sfbt.created_at AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD'),
                    'time',                TO_CHAR(sfbt.created_at AT TIME ZONE 'Asia/Kolkata', 'HH12:MI AM'),
                    'customer',            sfbt.customer_name,
                    'customer_id',         COALESCE(sfbt.customer_id::text, ''),
                    'products',            to_jsonb(sfbt.product_names),
                    'categories',          to_jsonb(sfbt.category_names),
                    'category_ids',        to_jsonb(sfbt.category_ids),
                    'staff',               sfbt.staff_name,
                    'staff_id',            COALESCE(sfbt.staff_id::text, ''),
                    'qty',                 sfbt.total_quantity,
                    'amount',              sfbt.total_price,
                    'discount',            CASE
                                               WHEN sfbt.payment_status = 'paid' THEN ROUND(sfbt.calc_discount_amount, 2)
                                               ELSE ROUND(sfbt.sfbt_discount_amount, 2)
                                           END,
                    'discount_name',       sfbt.discount_name,
                    'final_amount',        sfbt.final_amount,
                    'payment_method',      sfbt.payment_method,
                    'payment_status',      sfbt.payment_status
                )
                ORDER BY sfbt.created_at DESC
            ),
            '[]'::jsonb
        ) AS rows_data
        FROM scoped_sfbt sfbt
    )
    SELECT
        at.gross_sales,
        at.total_discounts,
        at.total_refunds,
        at.net_sales,
        at.deductions,
        at.gross_units,
        at.returned_units,
        at.net_units,
        at.unique_products,
        at.paid_bills,
        at.refund_bills,
        COALESCE((SELECT category_name FROM top_cat), '—'),
        COALESCE((SELECT units_sold    FROM top_cat), 0),
        COALESCE((SELECT net_sales     FROM top_cat), 0),
        COALESCE((SELECT product_name  FROM top_prod_all), '—'),
        COALESCE((SELECT units_sold    FROM top_prod_all), 0),
        COALESCE((SELECT net_sales     FROM top_prod_all), 0),
        bcj.categories_json,
        rj.rows_data
    INTO
        v_gross_sales,
        v_total_discounts,
        v_total_refunds,
        v_net_sales,
        v_deductions,
        v_gross_units,
        v_returned_units,
        v_net_units,
        v_unique_products,
        v_paid_bills,
        v_refund_bills,
        v_top_cat_name,
        v_top_cat_units,
        v_top_cat_rev,
        v_top_prod_name,
        v_top_prod_units,
        v_top_prod_rev,
        v_by_category,
        v_rows
    FROM all_totals at
    CROSS JOIN by_cat_json bcj
    CROSS JOIN rows_json rj;

    -- =========================================================================
    -- SECTION 4: RETURN STRUCTURED PAYLOAD
    -- =========================================================================
    RETURN jsonb_build_object(
        'period', jsonb_build_object(
            'start_date', v_start_date::text,
            'end_date',   v_end_date::text
        ),
        'stat_cards', jsonb_build_object(
            'all', jsonb_build_object(
                'net_sales',              v_net_sales,
                'gross_sales',            v_gross_sales,
                'units_sold',             v_net_units,
                'gross_units',            v_gross_units,
                'returned_units',         v_returned_units,
                'unique_products',        v_unique_products,
                'discounts_and_refunds',  v_deductions,
                'discounts_given',        v_total_discounts,
                'refunds_given',          v_total_refunds,
                'top_category_name',      v_top_cat_name,
                'top_category_units',     v_top_cat_units,
                'top_category_revenue',   v_top_cat_rev,
                'top_product_name',       v_top_prod_name,
                'top_product_units',      v_top_prod_units,
                'top_product_revenue',    v_top_prod_rev,
                'paid_bills',             v_paid_bills,
                'refund_bills',           v_refund_bills
            ),
            'by_category', COALESCE(v_by_category, '[]'::jsonb)
        ),
        'rows', COALESCE(v_rows, '[]'::jsonb)
    );
END;
$function$;

CREATE OR REPLACE FUNCTION app.get_product_sales_report(p_company_id uuid, p_branch_id uuid DEFAULT NULL::uuid, p_start_date date DEFAULT NULL::date, p_end_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    -- Date Range Normalization
    v_start_date                date := COALESCE(p_start_date, (DATE_TRUNC('month', CURRENT_DATE))::date);
    v_end_date                  date := COALESCE(p_end_date, CURRENT_DATE);
    v_temp_date                 date;

    -- Group 1 Overview Variables
    v_total_sales               numeric := 0;
    v_total_discounts           numeric := 0;
    v_total_refunds             numeric := 0;
    v_net_sales                 numeric := 0;
    v_gross_quantity            bigint  := 0;
    v_returned_quantity         bigint  := 0;
    v_quantity_sold             bigint  := 0;
    v_unique_products_sold      bigint  := 0;
    v_active_categories_count   bigint  := 0;

    -- Group 2 Product-Wise Variables
    v_pw_total_net_units        bigint  := 0;
    v_pw_total_returned_units   bigint  := 0;
    v_pw_total_net_revenue      numeric := 0;

    -- Sub-Report Payload JSONBs
    v_prod_overview             jsonb;
    v_prod_wise                 jsonb;
    v_prod_category             jsonb;
    v_prod_transactions         jsonb;
    v_prod_discounts            jsonb;
    v_prod_returns              jsonb;
    v_prod_payments             jsonb;
BEGIN
    -- Normalize inverted date bounds
    IF v_start_date > v_end_date THEN
        v_temp_date  := v_start_date;
        v_start_date := v_end_date;
        v_end_date   := v_temp_date;
    END IF;

    -- =========================================================================
    -- SECTION 1: SECURITY & TENANT ISOLATION GATES
    -- =========================================================================

    -- Gate 1.1: Mandatory company identification
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory'
            USING ERRCODE = 'P0001';
    END IF;

    -- Gate 1.2: Tenant access verification
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Caller does not have permission to access company % or branch %',
            p_company_id, p_branch_id
            USING ERRCODE = '42501';
    END IF;

    -- Gate 1.3: Branch-company ownership check (if branch_id provided)
    IF p_branch_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM shared.branches
        WHERE branch_id = p_branch_id
          AND company_id = p_company_id
    ) THEN
        RAISE EXCEPTION 'Unauthorized: branch % does not belong to company %',
            p_branch_id, p_company_id
            USING ERRCODE = '42501';
    END IF;

    -- Gate 1.4: Active subscription, plan feature & permission check
    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_plan_feature(p_company_id, 'report_product_sales');
    PERFORM shared.check_permission(p_company_id, 'report_product_sales_view');

    -- =========================================================================
    -- SECTION 2: CORE REPORTING ENGINE
    -- =========================================================================

    -- =========================================================================
    -- GROUP 1: PRODUCT SALES OVERVIEW (prod_overview)
    -- =========================================================================

    -- Step 1: Stat Card 1 - Total Sales (Gross Billed Sales)
    -- Paid gross total_price minus Refunded gross total_price
    SELECT
        COALESCE(SUM(CASE WHEN payment_status = 'paid' THEN total_price ELSE 0 END), 0) -
        COALESCE(SUM(CASE WHEN payment_status = 'refunded' THEN ABS(total_price) ELSE 0 END), 0)
    INTO v_total_sales
    FROM app.sales_for_business_transactions
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND created_at::date BETWEEN v_start_date AND v_end_date;

    -- Step 2 & 3: Stat Card 2 - Net Sales, Discounts & Refunds
    -- Total Product Discounts Given (from app.discount_usages where reference_type = 'pos_sale')
    SELECT
        COALESCE(SUM(discount_amount - COALESCE(reversal_amount, 0)), 0)
    INTO v_total_discounts
    FROM app.discount_usages
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND reference_type = 'pos_sale'
      AND used_at::date BETWEEN v_start_date AND v_end_date;

    -- Total Refunds Given (from app.sales_for_business_transactions where payment_status = 'refunded')
    SELECT
        COALESCE(SUM(ABS(final_amount)), 0)
    INTO v_total_refunds
    FROM app.sales_for_business_transactions
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND payment_status = 'refunded'
      AND created_at::date BETWEEN v_start_date AND v_end_date;

    -- Net Sales = Total Sales - Discounts - Refunds
    v_net_sales := GREATEST(0, v_total_sales - v_total_discounts - v_total_refunds);

    -- Step 4: Stat Card 3 - Quantity Sold (Net Retail Units)
    SELECT
        COALESCE(SUM(CASE WHEN payment_status = 'paid' THEN ABS(total_quantity) ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN payment_status = 'refunded' THEN ABS(total_quantity) ELSE 0 END), 0)
    INTO v_gross_quantity, v_returned_quantity
    FROM app.sales_for_business_transactions
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND created_at::date BETWEEN v_start_date AND v_end_date;

    v_quantity_sold := GREATEST(0, v_gross_quantity - v_returned_quantity);

    -- Step 5: Stat Card 4 - Unique Products Sold & Active Categories (Approach 1)
    SELECT
        COALESCE((
            SELECT COUNT(DISTINCT p)
            FROM app.sales_for_business_transactions s,
                 LATERAL unnest(s.product_ids) AS p
            WHERE s.company_id = p_company_id
              AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
              AND s.created_at::date BETWEEN v_start_date AND v_end_date
              AND s.payment_status = 'paid'
        ), 0),
        COALESCE((
            SELECT COUNT(DISTINCT c)
            FROM app.sales_for_business_transactions s,
                 LATERAL unnest(s.category_names) AS c
            WHERE s.company_id = p_company_id
              AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
              AND s.created_at::date BETWEEN v_start_date AND v_end_date
              AND s.payment_status = 'paid'
              AND c IS NOT NULL AND TRIM(c) <> ''
        ), 0)
    INTO v_unique_products_sold, v_active_categories_count;

    -- Build GROUP 1 JSON Payload
    SELECT jsonb_build_object(
        'kpis', jsonb_build_object(
            'total_sales',             v_total_sales,
            'net_sales',               v_net_sales,
            'total_discounts',         v_total_discounts,
            'total_refunds',           v_total_refunds,
            'gross_quantity',          v_gross_quantity,
            'quantity_sold',           v_quantity_sold,
            'quantity_returned',       v_returned_quantity,
            'unique_products',         v_unique_products_sold,
            'active_categories_count', v_active_categories_count
        ),
        -- Dual-Axis Trend: Left Y-Axis (Revenue), Right Y-Axis (Quantity Units)
        'trend', (
            SELECT jsonb_build_object(
                'labels',          COALESCE(jsonb_agg(t.day_label   ORDER BY t.d), '[]'::jsonb),
                'revenue_values',  COALESCE(jsonb_agg(t.revenue     ORDER BY t.d), '[]'::jsonb),
                'quantity_values', COALESCE(jsonb_agg(t.units       ORDER BY t.d), '[]'::jsonb),
                'values',          COALESCE(jsonb_agg(t.revenue     ORDER BY t.d), '[]'::jsonb)
            )
            FROM (
                SELECT
                    d::date AS d,
                    TO_CHAR(d::date, 'DD Mon') AS day_label,
                    COALESCE(SUM(
                        CASE 
                            WHEN s.payment_status = 'paid' THEN s.final_amount
                            WHEN s.payment_status = 'refunded' THEN -ABS(s.final_amount)
                            ELSE 0
                        END
                    ), 0) AS revenue,
                    COALESCE(SUM(
                        CASE
                            WHEN s.payment_status = 'paid' THEN s.total_quantity
                            WHEN s.payment_status = 'refunded' THEN -ABS(s.total_quantity)
                            ELSE 0
                        END
                    ), 0) AS units
                FROM generate_series(v_start_date, v_end_date, '1 day'::interval) d
                LEFT JOIN app.sales_for_business_transactions s
                  ON s.created_at::date = d::date
                 AND s.company_id = p_company_id
                 AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
                GROUP BY d::date
                ORDER BY d::date
            ) t
        ),
        -- Donut Chart: Net Sales by Category
        'categories', (
            SELECT jsonb_build_object(
                'labels', COALESCE(jsonb_agg(c.cat_name ORDER BY c.net_rev DESC), '[]'::jsonb),
                'values', COALESCE(jsonb_agg(c.net_rev  ORDER BY c.net_rev DESC), '[]'::jsonb)
            )
            FROM (
                SELECT
                    COALESCE(NULLIF(TRIM(category_name), ''), 'Uncategorised') AS cat_name,
                    ROUND(GREATEST(0,
                        SUM(CASE WHEN status = 'paid' THEN total_amount ELSE 0 END) -
                        SUM(CASE WHEN status = 'refunded' THEN ABS(total_amount) ELSE 0 END)
                    ), 2) AS net_rev
                FROM app.sales
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND created_at::date BETWEEN v_start_date AND v_end_date
                GROUP BY COALESCE(NULLIF(TRIM(category_name), ''), 'Uncategorised')
                ORDER BY net_rev DESC
            ) c
        ),
        -- Transactions Table: both 'paid' and 'refunded' transactions
        'sales_transactions', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'sale_id',         t.sale_id,
                    'created_at',      TO_CHAR(t.created_at AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD, HH12:MI AM'),
                    'customer_name',   COALESCE(t.customer_name, 'Walk-in Customer'),
                    'customer_phone',  COALESCE(t.customer_phone, '—'),
                    'staff_name',      COALESCE(t.staff_name, '—'),
                    'product_names',   t.product_names,
                    'category_names',  t.category_names,
                    'total_quantity',  ABS(t.total_quantity),
                    'total_price',     ABS(t.total_price),
                    'discount_amount', ABS(COALESCE(t.discount_amount, 0)),
                    'discount_name',   t.discount_name,
                    'final_amount',    ABS(t.final_amount),
                    'payment_method',  t.payment_method,
                    'payment_status',  t.payment_status
                )
            ORDER BY t.created_at DESC), '[]'::jsonb)
            FROM (
                SELECT *
                FROM app.sales_for_business_transactions
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND created_at::date BETWEEN v_start_date AND v_end_date
                ORDER BY created_at DESC
                LIMIT 500
            ) t
        )
    ) INTO v_prod_overview;

    -- =========================================================================
    -- GROUP 2: PRODUCT-WISE SALES REPORT (prod_wise)
    -- =========================================================================
    -- Aggregate Group 2 Totals directly from item-level app.sales
    SELECT
        GREATEST(0, COALESCE(SUM(CASE WHEN status = 'paid' THEN quantity ELSE 0 END) -
                             SUM(CASE WHEN status = 'refunded' THEN quantity ELSE 0 END), 0))::bigint,
        COALESCE(SUM(CASE WHEN status = 'refunded' THEN quantity ELSE 0 END), 0)::bigint,
        GREATEST(0, COALESCE(SUM(CASE WHEN status = 'paid' THEN total_amount ELSE 0 END) -
                             SUM(CASE WHEN status = 'refunded' THEN total_amount ELSE 0 END), 0))
    INTO v_pw_total_net_units, v_pw_total_returned_units, v_pw_total_net_revenue
    FROM app.sales
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND created_at::date BETWEEN v_start_date AND v_end_date;

    SELECT jsonb_build_object(
        'kpis', (
            WITH product_stats AS (
                SELECT
                    product_id,
                    product_name,
                    category_name,
                    COALESCE(SUM(CASE WHEN status = 'paid'     THEN quantity     ELSE 0 END), 0)::bigint AS units_sold,
                    COALESCE(SUM(CASE WHEN status = 'refunded' THEN quantity     ELSE 0 END), 0)::bigint AS units_returned,
                    (COALESCE(SUM(CASE WHEN status = 'paid'     THEN quantity     ELSE 0 END), 0) -
                     COALESCE(SUM(CASE WHEN status = 'refunded' THEN quantity     ELSE 0 END), 0))::bigint AS net_units,
                    COALESCE(SUM(CASE WHEN status = 'paid'     THEN total_amount ELSE 0 END), 0)         AS gross_revenue,
                    COALESCE(SUM(CASE WHEN status = 'refunded' THEN total_amount ELSE 0 END), 0)         AS refund_revenue,
                    GREATEST(0,
                        COALESCE(SUM(CASE WHEN status = 'paid'     THEN total_amount ELSE 0 END), 0) -
                        COALESCE(SUM(CASE WHEN status = 'refunded' THEN total_amount ELSE 0 END), 0)
                    ) AS net_revenue
                FROM app.sales
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND created_at::date BETWEEN v_start_date AND v_end_date
                GROUP BY product_id, product_name, category_name
            ),
            top_product AS (
                SELECT product_name, net_units, net_revenue
                FROM product_stats
                ORDER BY net_units DESC, net_revenue DESC
                LIMIT 1
            ),
            category_stats AS (
                SELECT
                    COALESCE(NULLIF(TRIM(category_name), ''), 'Uncategorised') AS cat_name,
                    (COALESCE(SUM(CASE WHEN status = 'paid'     THEN quantity ELSE 0 END), 0) -
                     COALESCE(SUM(CASE WHEN status = 'refunded' THEN quantity ELSE 0 END), 0))::bigint AS net_cat_units
                FROM app.sales
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND created_at::date BETWEEN v_start_date AND v_end_date
                GROUP BY COALESCE(NULLIF(TRIM(category_name), ''), 'Uncategorised')
            ),
            top_category AS (
                SELECT cat_name, net_cat_units
                FROM category_stats
                ORDER BY net_cat_units DESC
                LIMIT 1
            )
            SELECT jsonb_build_object(
                -- 4 Confirmed Stat Cards
                -- Card 1: Total Products Sold
                'total_units_sold',           v_pw_total_net_units,
                'total_units_returned',       v_pw_total_returned_units,
                -- Card 2: Top-Selling Product
                'top_selling_product_name',   COALESCE((SELECT product_name FROM top_product), '—'),
                'top_selling_units',          COALESCE((SELECT net_units FROM top_product), 0),
                -- Card 3: Top Product Contribution
                'top_product_volume_share',   CASE WHEN v_pw_total_net_units > 0 AND (SELECT net_units FROM top_product) IS NOT NULL
                                                  THEN ROUND(((SELECT net_units FROM top_product)::numeric / v_pw_total_net_units) * 100, 1)::text || '%'
                                                  ELSE '0%' END,
                'top_product_revenue_share',  CASE WHEN v_pw_total_net_revenue > 0 AND (SELECT net_revenue FROM top_product) IS NOT NULL
                                                  THEN ROUND(((SELECT net_revenue FROM top_product)::numeric / v_pw_total_net_revenue) * 100, 1)::text || '%'
                                                  ELSE '0%' END,
                'top_product_revenue_amount', COALESCE((SELECT net_revenue FROM top_product), 0),
                -- Card 4: Product Category Leader
                'category_leader_name',       COALESCE((SELECT cat_name FROM top_category), '—'),
                'category_leader_units',      COALESCE((SELECT net_cat_units FROM top_category), 0),
                -- Backward compatibility aliases
                'total_units',                v_pw_total_net_units,
                'gross_units',                v_pw_total_net_units + v_pw_total_returned_units,
                'net_revenue',                v_pw_total_net_revenue,
                'top_sku_name',               COALESCE((SELECT product_name FROM top_product), '—'),
                'top_sku_units',              COALESCE((SELECT net_units FROM top_product), 0),
                'top_sku_pct',                CASE WHEN v_pw_total_net_units > 0 AND (SELECT net_units FROM top_product) IS NOT NULL
                                                  THEN ROUND(((SELECT net_units FROM top_product)::numeric / v_pw_total_net_units) * 100, 1)::text || '%'
                                                  ELSE '0%' END,
                'returned_units',             v_pw_total_returned_units,
                'refunded_amount',            v_total_refunds
            )
        ),
        'trend', (
            WITH top_cats AS (
                SELECT COALESCE(NULLIF(TRIM(category_name), ''), 'General') AS cat_name,
                       SUM(CASE WHEN status = 'paid' THEN quantity ELSE 0 END) AS total_units
                FROM app.sales
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND created_at::date BETWEEN v_start_date AND v_end_date
                GROUP BY COALESCE(NULLIF(TRIM(category_name), ''), 'General')
                ORDER BY total_units DESC
                LIMIT 4
            ),
            distinct_days AS (
                SELECT created_at::date AS sale_date, TO_CHAR(created_at::date, 'DD Mon') AS day_label
                FROM app.sales
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND created_at::date BETWEEN v_start_date AND v_end_date
                GROUP BY created_at::date
                ORDER BY sale_date
            ),
            day_cat_counts AS (
                SELECT
                    s.created_at::date AS sale_date,
                    CASE WHEN tc.cat_name IS NOT NULL THEN tc.cat_name ELSE 'Other Categories' END AS cat_group,
                    SUM(CASE WHEN s.status = 'paid' THEN s.quantity ELSE 0 END)::bigint AS units
                FROM app.sales s
                LEFT JOIN top_cats tc ON tc.cat_name = COALESCE(NULLIF(TRIM(s.category_name), ''), 'General')
                WHERE s.company_id = p_company_id
                  AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
                  AND s.created_at::date BETWEEN v_start_date AND v_end_date
                GROUP BY s.created_at::date, CASE WHEN tc.cat_name IS NOT NULL THEN tc.cat_name ELSE 'Other Categories' END
            ),
            cat_groups AS (
                SELECT DISTINCT cat_group FROM day_cat_counts
            )
            SELECT jsonb_build_object(
                'labels',   COALESCE((SELECT jsonb_agg(day_label ORDER BY sale_date) FROM distinct_days), '[]'::jsonb),
                'datasets', COALESCE((SELECT jsonb_agg(
                                jsonb_build_object(
                                    'label', cg.cat_group,
                                    'data', (
                                        SELECT COALESCE(jsonb_agg(COALESCE(dcc.units, 0) ORDER BY d.sale_date), '[]'::jsonb)
                                        FROM distinct_days d
                                        LEFT JOIN day_cat_counts dcc ON dcc.sale_date = d.sale_date AND dcc.cat_group = cg.cat_group
                                    )
                                )
                            ) FROM cat_groups cg), '[]'::jsonb),
                'values',   COALESCE((SELECT jsonb_agg(tot.daily_units ORDER BY tot.sale_date)
                                      FROM (
                                          SELECT s.created_at::date AS sale_date, SUM(CASE WHEN s.status = 'paid' THEN s.quantity ELSE 0 END)::bigint AS daily_units
                                          FROM app.sales s
                                          WHERE s.company_id = p_company_id
                                            AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
                                            AND s.created_at::date BETWEEN v_start_date AND v_end_date
                                          GROUP BY s.created_at::date
                                      ) tot), '[]'::jsonb)
            )
        ),
        'distribution', (
            WITH top_5_skus AS (
                SELECT
                    COALESCE(product_name, 'Unknown') AS product_name,
                    (COALESCE(SUM(CASE WHEN status = 'paid' THEN quantity ELSE 0 END), 0) -
                     COALESCE(SUM(CASE WHEN status = 'refunded' THEN quantity ELSE 0 END), 0))::bigint AS net_units
                FROM app.sales
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND created_at::date BETWEEN v_start_date AND v_end_date
                GROUP BY product_name
                HAVING (COALESCE(SUM(CASE WHEN status = 'paid' THEN quantity ELSE 0 END), 0) -
                        COALESCE(SUM(CASE WHEN status = 'refunded' THEN quantity ELSE 0 END), 0)) > 0
                ORDER BY net_units DESC
                LIMIT 5
            ),
            all_skus AS (
                SELECT
                    COALESCE(product_name, 'Unknown') AS product_name,
                    (COALESCE(SUM(CASE WHEN status = 'paid' THEN quantity ELSE 0 END), 0) -
                     COALESCE(SUM(CASE WHEN status = 'refunded' THEN quantity ELSE 0 END), 0))::bigint AS net_units
                FROM app.sales
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND created_at::date BETWEEN v_start_date AND v_end_date
                GROUP BY product_name
            ),
            other_skus AS (
                SELECT
                    'All Other Products' AS product_name,
                    COALESCE(SUM(a.net_units), 0)::bigint AS net_units
                FROM all_skus a
                WHERE a.product_name NOT IN (SELECT product_name FROM top_5_skus)
                  AND a.net_units > 0
            ),
            combined AS (
                SELECT product_name, net_units, 1 AS sort_order FROM top_5_skus
                UNION ALL
                SELECT product_name, net_units, 2 AS sort_order FROM other_skus WHERE net_units > 0
            )
            SELECT jsonb_build_object(
                'labels', COALESCE((SELECT jsonb_agg(product_name ORDER BY sort_order, net_units DESC) FROM combined), '[]'::jsonb),
                'values', COALESCE((SELECT jsonb_agg(net_units     ORDER BY sort_order, net_units DESC) FROM combined), '[]'::jsonb)
            )
        ),
        'rows', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'rank',      s.rn,
                    'name',      s.product_name,
                    'sku',       COALESCE(s.sku, '—'),
                    'category',  COALESCE(s.category_name, 'General'),
                    'sold',      s.units_sold,
                    'returned',  s.units_returned,
                    'net_units', s.net_units,
                    'gross',     s.gross_sales,
                    'disc',      s.discounts,
                    'refund',    s.refund_amount,
                    'net',       s.net_sales,
                    'pct',       CASE WHEN v_pw_total_net_units > 0
                                      THEN ROUND((s.net_units::numeric / v_pw_total_net_units) * 100, 1)::text || '%'
                                      ELSE '0%' END,
                    'txns',      s.txns
                )
            ORDER BY s.net_units DESC, s.net_sales DESC), '[]'::jsonb)
            FROM (
                SELECT
                    ROW_NUMBER() OVER (ORDER BY (
                        COALESCE(SUM(CASE WHEN s.status = 'paid' THEN s.quantity ELSE 0 END), 0) -
                        COALESCE(SUM(CASE WHEN s.status = 'refunded' THEN s.quantity ELSE 0 END), 0)
                    ) DESC,
                    GREATEST(0,
                        COALESCE(SUM(CASE WHEN s.status = 'paid' THEN s.total_amount ELSE 0 END), 0) -
                        COALESCE(SUM(CASE WHEN s.status = 'refunded' THEN s.total_amount ELSE 0 END), 0)
                    ) DESC) AS rn,
                    COALESCE(s.product_id, p.product_id) AS product_id,
                    COALESCE(p.product_name, s.product_name) AS product_name,
                    'SKU-' || UPPER(SUBSTRING(COALESCE(s.product_id, p.product_id)::text, 1, 6)) AS sku,
                    COALESCE(p.category_name, s.category_name, 'General') AS category_name,
                    COALESCE(SUM(CASE WHEN s.status = 'paid'     THEN s.quantity     ELSE 0 END), 0)::bigint AS units_sold,
                    COALESCE(SUM(CASE WHEN s.status = 'refunded' THEN s.quantity     ELSE 0 END), 0)::bigint AS units_returned,
                    (COALESCE(SUM(CASE WHEN s.status = 'paid'     THEN s.quantity     ELSE 0 END), 0) -
                     COALESCE(SUM(CASE WHEN s.status = 'refunded' THEN s.quantity     ELSE 0 END), 0))::bigint AS net_units,
                    COALESCE(SUM(CASE WHEN s.status = 'paid'     THEN s.total_amount ELSE 0 END), 0)         AS gross_sales,
                    0::numeric                                                                               AS discounts,
                    COALESCE(SUM(CASE WHEN s.status = 'refunded' THEN s.total_amount ELSE 0 END), 0)         AS refund_amount,
                    GREATEST(0,
                        COALESCE(SUM(CASE WHEN s.status = 'paid'     THEN s.total_amount ELSE 0 END), 0) -
                        COALESCE(SUM(CASE WHEN s.status = 'refunded' THEN s.total_amount ELSE 0 END), 0)
                    ) AS net_sales,
                    COUNT(DISTINCT CASE WHEN s.status = 'paid' THEN s.sale_id END)::bigint AS txns
                FROM app.sales s
                LEFT JOIN app.products p ON p.product_id = s.product_id
                WHERE s.company_id = p_company_id
                  AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
                  AND s.created_at::date BETWEEN v_start_date AND v_end_date
                GROUP BY COALESCE(s.product_id, p.product_id), COALESCE(p.product_name, s.product_name), COALESCE(p.category_name, s.category_name, 'General')
                HAVING COUNT(s.id) > 0
            ) s
        )
    ) INTO v_prod_wise;

    -- =========================================================================
    -- GROUP 3: SALES BY CATEGORY REPORT (prod_category)
    -- =========================================================================
    SELECT jsonb_build_object(
        'kpis', (
            WITH cat_summary AS (
                SELECT
                    category_name,
                    GREATEST(0,
                        SUM(CASE WHEN status = 'paid'     THEN total_amount ELSE 0 END) -
                        SUM(CASE WHEN status = 'refunded' THEN total_amount ELSE 0 END)
                    ) AS net_rev
                FROM app.sales
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND created_at::date BETWEEN v_start_date AND v_end_date
                GROUP BY category_name
            ),
            top_cat AS (
                SELECT category_name, net_rev
                FROM cat_summary
                ORDER BY net_rev DESC
                LIMIT 1
            )
            SELECT jsonb_build_object(
                'total_categories', (SELECT COUNT(DISTINCT category_id) FROM app.product_categories WHERE company_id = p_company_id),
                'catalog_pct',      '100% catalog active',
                'top_category',     COALESCE((SELECT category_name FROM top_cat), '—'),
                'top_category_rev', COALESCE((SELECT net_rev FROM top_cat), 0),
                'top_category_pct', CASE WHEN v_net_sales > 0 AND (SELECT net_rev FROM top_cat) IS NOT NULL
                                         THEN ROUND(((SELECT net_rev FROM top_cat) / v_net_sales) * 100, 1)::text || '%'
                                         ELSE '0%' END,
                'items_sold',       v_quantity_sold,
                'avg_items_per_cat',CASE WHEN (SELECT COUNT(*) FROM cat_summary) > 0
                                         THEN ROUND(v_quantity_sold::numeric / (SELECT COUNT(*) FROM cat_summary), 0)
                                         ELSE 0 END,
                'avg_rev_per_cat',  CASE WHEN (SELECT COUNT(*) FROM cat_summary) > 0
                                         THEN ROUND(v_net_sales / (SELECT COUNT(*) FROM cat_summary), 0)
                                         ELSE 0 END
            )
        ),
        'comparison', (
            SELECT jsonb_build_object(
                'labels', COALESCE(jsonb_agg(c.cat_name ORDER BY c.net_rev DESC), '[]'::jsonb),
                'values', COALESCE(jsonb_agg(c.net_rev  ORDER BY c.net_rev DESC), '[]'::jsonb)
            )
            FROM (
                SELECT
                    COALESCE(category_name, 'Uncategorised') AS cat_name,
                    ROUND(GREATEST(0,
                        SUM(CASE WHEN status = 'paid'     THEN total_amount ELSE 0 END) -
                        SUM(CASE WHEN status = 'refunded' THEN total_amount ELSE 0 END)
                    ), 2) AS net_rev
                FROM app.sales
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND created_at::date BETWEEN v_start_date AND v_end_date
                GROUP BY category_name
            ) c
        ),
        'rows', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'name',     c.cat_name,
                    'skus',     c.skus,
                    'units',    c.units_sold,
                    'returned', c.units_returned,
                    'gross',    c.gross_rev,
                    'disc',     c.discounts,
                    'refund',   c.refunded,
                    'net',      c.net_rev,
                    'pct',      CASE WHEN v_net_sales > 0
                                     THEN ROUND((c.net_rev / v_net_sales) * 100, 1)::text || '%'
                                     ELSE '0%' END,
                    'top',      COALESCE(c.top_product, '—')
                )
            ORDER BY c.net_rev DESC), '[]'::jsonb)
            FROM (
                SELECT
                    COALESCE(s.category_name, 'Uncategorised') AS cat_name,
                    COUNT(DISTINCT s.product_id)::bigint       AS skus,
                    COALESCE(SUM(CASE WHEN s.status = 'paid'     THEN s.quantity     ELSE 0 END), 0)::bigint AS units_sold,
                    COALESCE(SUM(CASE WHEN s.status = 'refunded' THEN s.quantity     ELSE 0 END), 0)::bigint AS units_returned,
                    COALESCE(SUM(CASE WHEN s.status = 'paid'     THEN s.total_amount ELSE 0 END), 0)         AS gross_rev,
                    0::numeric                                                                               AS discounts,
                    COALESCE(SUM(CASE WHEN s.status = 'refunded' THEN s.total_amount ELSE 0 END), 0)         AS refunded,
                    GREATEST(0,
                        COALESCE(SUM(CASE WHEN s.status = 'paid'     THEN s.total_amount ELSE 0 END), 0) -
                        COALESCE(SUM(CASE WHEN s.status = 'refunded' THEN s.total_amount ELSE 0 END), 0)
                    ) AS net_rev,
                    (
                        SELECT s2.product_name
                        FROM app.sales s2
                        WHERE s2.company_id = p_company_id
                          AND (p_branch_id IS NULL OR s2.branch_id = p_branch_id)
                          AND s2.created_at::date BETWEEN v_start_date AND v_end_date
                          AND s2.category_name IS NOT DISTINCT FROM s.category_name
                          AND s2.status = 'paid'
                        GROUP BY s2.product_name
                        ORDER BY SUM(s2.quantity) DESC
                        LIMIT 1
                    ) AS top_product
                FROM app.sales s
                WHERE s.company_id = p_company_id
                  AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
                  AND s.created_at::date BETWEEN v_start_date AND v_end_date
                GROUP BY s.category_name
            ) c
        )
    ) INTO v_prod_category;

    -- =========================================================================
    -- GROUP 4: DISCOUNTS REPORT (prod_discounts)
    -- =========================================================================
    SELECT jsonb_build_object(
        'kpis', (
            SELECT jsonb_build_object(
                'total_discounts',     v_total_discounts,
                'discount_rate',       CASE WHEN v_total_sales > 0
                                            THEN ROUND((v_total_discounts / v_total_sales) * 100, 1)::text || '%'
                                            ELSE '0%' END,
                'gross_sales',         v_total_sales,
                'discounted_sales',    COUNT(DISTINCT reference_id),
                'discounted_pct',      '—',
                'full_price_sales',    0,
                'avg_discount_sale',   CASE WHEN COUNT(DISTINCT reference_id) > 0
                                            THEN ROUND(v_total_discounts / COUNT(DISTINCT reference_id), 0)
                                            ELSE 0 END,
                'top_discount_driver', 'Coupons & Promos',
                'top_driver_amount',   v_total_discounts,
                'top_driver_pct',      '100%'
            )
            FROM app.discount_usages
            WHERE company_id = p_company_id
              AND (p_branch_id IS NULL OR branch_id = p_branch_id)
              AND reference_type = 'pos_sale'
              AND used_at::date BETWEEN v_start_date AND v_end_date
        ),
        'trend', (
            SELECT jsonb_build_object(
                'labels', COALESCE(jsonb_agg(t.day_label ORDER BY t.d), '[]'::jsonb),
                'values', COALESCE(jsonb_agg(t.disc      ORDER BY t.d), '[]'::jsonb)
            )
            FROM (
                SELECT
                    d::date AS d,
                    TO_CHAR(d::date, 'DD Mon') AS day_label,
                    COALESCE(SUM(u.discount_amount - COALESCE(u.reversal_amount, 0)), 0) AS disc
                FROM generate_series(v_start_date, v_end_date, '1 day'::interval) d
                LEFT JOIN app.discount_usages u
                  ON u.used_at::date = d::date
                 AND u.company_id = p_company_id
                 AND (p_branch_id IS NULL OR u.branch_id = p_branch_id)
                 AND u.reference_type = 'pos_sale'
                GROUP BY d::date
                ORDER BY d::date
            ) t
        ),
        'discount_types', (
            SELECT jsonb_build_object(
                'labels', COALESCE(jsonb_agg(t.label ORDER BY t.val DESC), '[]'::jsonb),
                'values', COALESCE(jsonb_agg(t.val   ORDER BY t.val DESC), '[]'::jsonb)
            )
            FROM (
                SELECT
                    INITCAP(COALESCE(discount_type, 'General')) AS label,
                    ROUND(SUM(discount_amount - COALESCE(reversal_amount, 0)), 2) AS val
                FROM app.discount_usages
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND reference_type = 'pos_sale'
                  AND used_at::date BETWEEN v_start_date AND v_end_date
                GROUP BY discount_type
            ) t
        ),
        'rows', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'ref',      u.reference_id,
                    'date',     TO_CHAR(u.used_at AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD, HH12:MI AM'),
                    'customer', COALESCE(c.customer_name, 'Walk-in'),
                    'product',  COALESCE(s.product_names[1], 'Retail Sale'),
                    'category', COALESCE(s.category_names[1], 'General'),
                    'type',     INITCAP(COALESCE(u.discount_type, 'Promo')),
                    'code',     COALESCE(u.discount_name, '—'),
                    'before',   COALESCE(s.total_price, 0),
                    'discount', u.discount_amount - COALESCE(u.reversal_amount, 0),
                    'after',    COALESCE(s.final_amount, 0),
                    'pct',      CASE WHEN COALESCE(s.total_price, 0) > 0
                                     THEN ROUND(((u.discount_amount - COALESCE(u.reversal_amount, 0)) / s.total_price) * 100, 1)::text || '%'
                                     ELSE '0%' END
                )
            ORDER BY u.used_at DESC), '[]'::jsonb)
            FROM app.discount_usages u
            LEFT JOIN app.sales_for_business_transactions s ON s.sale_id = u.reference_id
            LEFT JOIN app.customers c ON c.customer_id = u.customer_id
            WHERE u.company_id = p_company_id
              AND (p_branch_id IS NULL OR u.branch_id = p_branch_id)
              AND u.reference_type = 'pos_sale'
              AND u.used_at::date BETWEEN v_start_date AND v_end_date
            LIMIT 500
        )
    ) INTO v_prod_discounts;

    -- =========================================================================
    -- GROUP 5: PRODUCT RETURNS & REFUNDS REPORT (prod_returns)
    -- =========================================================================
    SELECT jsonb_build_object(
        'kpis', (
            SELECT jsonb_build_object(
                'returned_units',   v_returned_quantity,
                'units_sold',       v_quantity_sold,
                'return_rate',      CASE WHEN v_gross_quantity > 0
                                         THEN ROUND((v_returned_quantity::numeric / v_gross_quantity) * 100, 1)::text || '%'
                                         ELSE '0%' END,
                'refunded_amount',  v_total_refunds,
                'avg_refund_per_return', CASE WHEN v_returned_quantity > 0
                                              THEN ROUND(v_total_refunds / v_returned_quantity, 0)
                                              ELSE 0 END,
                'repeat_returns',   0,
                'repeat_customers', 0
            )
        ),
        'trend', (
            SELECT jsonb_build_object(
                'labels', COALESCE(jsonb_agg(t.day_label ORDER BY t.d), '[]'::jsonb),
                'values', COALESCE(jsonb_agg(t.refunds   ORDER BY t.d), '[]'::jsonb)
            )
            FROM (
                SELECT
                    d::date AS d,
                    TO_CHAR(d::date, 'DD Mon') AS day_label,
                    COALESCE(SUM(ABS(s.final_amount)), 0) AS refunds
                FROM generate_series(v_start_date, v_end_date, '1 day'::interval) d
                LEFT JOIN app.sales_for_business_transactions s
                  ON s.created_at::date = d::date
                 AND s.company_id = p_company_id
                 AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
                 AND s.payment_status = 'refunded'
                GROUP BY d::date
                ORDER BY d::date
            ) t
        ),
        'reasons', (
            SELECT jsonb_build_object(
                'labels', COALESCE(jsonb_agg(r.reason ORDER BY r.cnt DESC), '[]'::jsonb),
                'values', COALESCE(jsonb_agg(r.cnt    ORDER BY r.cnt DESC), '[]'::jsonb)
            )
            FROM (
                SELECT
                    COALESCE(NULLIF(TRIM(refund_reason), ''), 'Customer Request') AS reason,
                    COUNT(*)::bigint AS cnt
                FROM app.sales_for_business_transactions
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND payment_status = 'refunded'
                  AND created_at::date BETWEEN v_start_date AND v_end_date
                GROUP BY COALESCE(NULLIF(TRIM(refund_reason), ''), 'Customer Request')
            ) r
        ),
        'rows', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'ref',       s.sale_id,
                    'datetime',  TO_CHAR(s.created_at AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD, HH12:MI AM'),
                    'customer',  COALESCE(s.customer_name, 'Walk-in'),
                    'product',   COALESCE(s.product_names[1], '—'),
                    'qty',       ABS(s.total_quantity),
                    'refund',    ABS(s.final_amount),
                    'method',    UPPER(s.payment_method),
                    'reason',    COALESCE(s.refund_reason, 'Customer Return'),
                    'status',    'Refunded'
                )
            ORDER BY s.created_at DESC), '[]'::jsonb)
            FROM app.sales_for_business_transactions s
            WHERE s.company_id = p_company_id
              AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
              AND s.payment_status = 'refunded'
              AND s.created_at::date BETWEEN v_start_date AND v_end_date
            LIMIT 500
        )
    ) INTO v_prod_returns;

    -- =========================================================================
    -- RETURN REPORT PAYLOAD
    -- =========================================================================
    RETURN jsonb_build_object(
        'prod_overview',     v_prod_overview,
        'prod_wise',         v_prod_wise,
        'prod_category',     v_prod_category,
        'prod_discounts',    v_prod_discounts,
        'prod_returns',      v_prod_returns
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_customers_report(p_company_id uuid, p_branch_id uuid DEFAULT NULL::uuid, p_start_date date DEFAULT ((CURRENT_DATE - '30 days'::interval))::date, p_end_date date DEFAULT CURRENT_DATE, p_customer_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    -- Output wrapper
    v_result jsonb;

    -- Search CRM Directory (always included for search bar autocomplete)
    v_crm_directory jsonb := '[]'::jsonb;

    -- =========================================================================
    -- SUB-REPORT 1: OVERVIEW VARIABLES (when p_customer_id IS NULL)
    -- =========================================================================
    v_total_customers          bigint := 0;
    v_new_customers            bigint := 0;
    v_returning_customers      bigint := 0;

    v_membership_clients       bigint := 0;
    v_membership_pen_pct       numeric := 0;
    v_membership_expiring_soon bigint := 0;

    v_vip_clients              bigint := 0;
    v_regular_clients          bigint := 0;
    v_vip_pct                  numeric := 0;
    v_regular_pct              numeric := 0;

    v_loyal_clients            bigint := 0;
    v_repeat_rate_pct          numeric := 0;
    v_loyal_avg_visits         numeric := 0;

    v_trend_months             jsonb := '[]'::jsonb;
    v_trend_customers          jsonb := '[]'::jsonb;
    v_trend_revenue            jsonb := '[]'::jsonb;

    v_registry_rows            jsonb := '[]'::jsonb;

    -- =========================================================================
    -- SUB-REPORT 2: 360° INSIGHTS VARIABLES (when p_customer_id IS NOT NULL)
    -- =========================================================================
    v_cust_name                text;
    v_cust_phone               text;
    v_cust_email               text;
    v_cust_dob                 text;
    v_cust_joined              text;
    v_cust_tag                 text;
    v_cust_notes               text;
    v_cust_status              text;

    v_cust_spent_total         numeric := 0;
    v_cust_spent_bookings      numeric := 0;
    v_cust_spent_products      numeric := 0;
    v_cust_spent_memberships   numeric := 0;

    v_cust_visits_count        bigint := 0;
    v_cust_avg_per_visit       numeric := 0;

    v_cust_bookings_pct        numeric := 0;
    v_cust_products_pct        numeric := 0;
    v_cust_memberships_pct     numeric := 0;

    v_cust_discounts_count     bigint := 0;
    v_cust_discounts_saved     numeric := 0;

    v_cust_monthly_months      jsonb := '[]'::jsonb;
    v_cust_monthly_bookings    jsonb := '[]'::jsonb;
    v_cust_monthly_products    jsonb := '[]'::jsonb;
    v_cust_monthly_memberships jsonb := '[]'::jsonb;

    v_cust_bookings_rows       jsonb := '[]'::jsonb;
    v_cust_products_rows       jsonb := '[]'::jsonb;
    v_cust_memberships_rows    jsonb := '[]'::jsonb;
BEGIN
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory' USING ERRCODE = 'P0001';
    END IF;
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Access to company % or branch % denied.', p_company_id, p_branch_id USING ERRCODE = '42501';
    END IF;
    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_plan_feature(p_company_id, 'report_customers');
    PERFORM shared.check_permission(p_company_id, 'report_customers_view');

    -- ─────────────────────────────────────────────────────────────────────────
    -- 0. GLOBAL CRM SEARCH DIRECTORY (Top 100 recent/active customers)
    -- ─────────────────────────────────────────────────────────────────────────
    SELECT COALESCE(jsonb_agg(d), '[]'::jsonb)
    INTO v_crm_directory
    FROM (
        SELECT
            c.customer_id AS id,
            c.customer_name AS name,
            COALESCE(c.customer_phone, '') AS phone,
            COALESCE(c.customer_email, '') AS email,
            CASE
                WHEN c.tags::text ILIKE '%VIP%' THEN 'VIP'
                WHEN EXISTS (
                    SELECT 1 FROM public.membership_purchases mp
                    WHERE mp.customer_id = c.customer_id
                      AND mp.status = 'active'
                      AND mp.expiry_date >= CURRENT_DATE
                ) THEN 'Member'
                ELSE 'Regular'
            END AS tag
        FROM public.customers c
        WHERE c.company_id = p_company_id
          AND (p_branch_id IS NULL OR c.branch_id = p_branch_id)
        ORDER BY c.created_at DESC
        LIMIT 100
    ) d;

    -- =========================================================================
    -- BRANCH A: SUB-REPORT 1 — CUSTOMER OVERVIEW (when p_customer_id IS NULL)
    -- =========================================================================
    IF p_customer_id IS NULL THEN

        -- 1. Base Customer Counts (Total, New in period, Returning)
        SELECT
            COUNT(*),
            COUNT(*) FILTER (WHERE c.created_at::date BETWEEN p_start_date AND p_end_date)
        INTO
            v_total_customers,
            v_new_customers
        FROM public.customers c
        WHERE c.company_id = p_company_id
          AND (p_branch_id IS NULL OR c.branch_id = p_branch_id);

        v_returning_customers := GREATEST(v_total_customers - v_new_customers, 0);

        -- 2. Membership Clients (Active subscriptions & expiring soon)
        SELECT
            COUNT(DISTINCT mp.customer_id),
            COUNT(DISTINCT mp.customer_id) FILTER (
                WHERE mp.expiry_date BETWEEN CURRENT_DATE AND (CURRENT_DATE + '30 days'::interval)::date
            )
        INTO
            v_membership_clients,
            v_membership_expiring_soon
        FROM public.membership_purchases mp
        WHERE mp.company_id = p_company_id
          AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
          AND mp.status = 'active'
          AND mp.expiry_date >= CURRENT_DATE;

        IF v_total_customers > 0 THEN
            v_membership_pen_pct := ROUND(((v_membership_clients::numeric / v_total_customers::numeric) * 100.0), 1);
        END IF;

        -- 3. VIP vs Regular Clients
        SELECT
            COUNT(*) FILTER (WHERE c.tags::text ILIKE '%VIP%')
        INTO
            v_vip_clients
        FROM public.customers c
        WHERE c.company_id = p_company_id
          AND (p_branch_id IS NULL OR c.branch_id = p_branch_id);

        v_regular_clients := GREATEST(v_total_customers - v_vip_clients, 0);

        IF v_total_customers > 0 THEN
            v_vip_pct := ROUND(((v_vip_clients::numeric / v_total_customers::numeric) * 100.0), 1);
            v_regular_pct := ROUND(((v_regular_clients::numeric / v_total_customers::numeric) * 100.0), 1);
        END IF;

        -- 4. Loyal Customers (2+ completed visits in selected period)
        WITH customer_visits AS (
            SELECT
                b.customer_id,
                COUNT(b.booking_id) AS visit_count
            FROM public.bookings_for_business_transaction b
            WHERE b.company_id = p_company_id
              AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
              AND b.booking_date BETWEEN p_start_date AND p_end_date
              AND LOWER(TRIM(b.status)) = 'completed'
              AND b.customer_id IS NOT NULL
            GROUP BY b.customer_id
        )
        SELECT
            COUNT(*) FILTER (WHERE visit_count >= 2),
            COALESCE(ROUND(AVG(visit_count) FILTER (WHERE visit_count >= 2), 1), 0)
        INTO
            v_loyal_clients,
            v_loyal_avg_visits
        FROM customer_visits;

        IF v_total_customers > 0 THEN
            v_repeat_rate_pct := ROUND(((v_loyal_clients::numeric / v_total_customers::numeric) * 100.0), 1);
        END IF;

        -- 5. Left Chart: Monthly Trend (Last 6 Months: Unique Customers vs Total Revenue)
        WITH months_series AS (
            SELECT
                DATE_TRUNC('month', m)::date AS month_start,
                (DATE_TRUNC('month', m) + '1 month'::interval - '1 day'::interval)::date AS month_end,
                TO_CHAR(m, 'Mon') AS month_label
            FROM GENERATE_SERIES(
                DATE_TRUNC('month', CURRENT_DATE - '5 months'::interval)::date,
                DATE_TRUNC('month', CURRENT_DATE)::date,
                '1 month'::interval
            ) m
        ),
        monthly_bookings AS (
            SELECT
                DATE_TRUNC('month', b.booking_date)::date AS m_start,
                COUNT(DISTINCT b.customer_id) AS cust_count,
                COALESCE(SUM(b.final_amount), 0) AS rev
            FROM public.bookings_for_business_transaction b
            WHERE b.company_id = p_company_id
              AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
              AND LOWER(TRIM(b.status)) = 'completed'
              AND b.booking_date >= (CURRENT_DATE - '6 months'::interval)::date
            GROUP BY 1
        ),
        monthly_sales AS (
            SELECT
                DATE_TRUNC('month', s.created_at::date)::date AS m_start,
                COUNT(DISTINCT s.customer_id) AS cust_count,
                COALESCE(SUM(s.final_amount), 0) AS rev
            FROM public.sales_for_business_transactions s
            WHERE s.company_id = p_company_id
              AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
              AND s.created_at >= (CURRENT_DATE - '6 months'::interval)
            GROUP BY 1
        ),
        monthly_memberships AS (
            SELECT
                DATE_TRUNC('month', mp.purchase_date)::date AS m_start,
                COUNT(DISTINCT mp.customer_id) AS cust_count,
                COALESCE(SUM(mp.final_amount), 0) AS rev
            FROM public.membership_purchases mp
            WHERE mp.company_id = p_company_id
              AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
              AND mp.purchase_date >= (CURRENT_DATE - '6 months'::interval)::date
            GROUP BY 1
        )
        SELECT
            jsonb_agg(ms.month_label ORDER BY ms.month_start),
            jsonb_agg(COALESCE(mb.cust_count, 0) ORDER BY ms.month_start),
            jsonb_agg(
                ROUND(COALESCE(mb.rev, 0) + COALESCE(msl.rev, 0) + COALESCE(mmp.rev, 0))
                ORDER BY ms.month_start
            )
        INTO
            v_trend_months,
            v_trend_customers,
            v_trend_revenue
        FROM months_series ms
        LEFT JOIN monthly_bookings mb ON mb.m_start = ms.month_start
        LEFT JOIN monthly_sales msl ON msl.m_start = ms.month_start
        LEFT JOIN monthly_memberships mmp ON mmp.m_start = ms.month_start;

        -- 6. Customer Registry Table (Aggregating Spend, Visits, and Cohorts)
        WITH cust_bookings AS (
            SELECT
                b.customer_id,
                COUNT(b.booking_id) AS total_visits,
                COALESCE(SUM(b.final_amount), 0) AS spent_bookings,
                COALESCE(SUM(b.discount_amount), 0) AS discounts_bookings,
                MAX(b.booking_date) AS last_booking_date
            FROM public.bookings_for_business_transaction b
            WHERE b.company_id = p_company_id
              AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
              AND LOWER(TRIM(b.status)) = 'completed'
            GROUP BY b.customer_id
        ),
        cust_pos AS (
            SELECT
                s.customer_id,
                COALESCE(SUM(s.final_amount), 0) AS spent_products,
                COALESCE(SUM(s.discount_amount), 0) AS discounts_products,
                MAX(s.created_at::date) AS last_pos_date
            FROM public.sales_for_business_transactions s
            WHERE s.company_id = p_company_id
              AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
            GROUP BY s.customer_id
        ),
        cust_memberships AS (
            SELECT
                mp.customer_id,
                COALESCE(SUM(mp.final_amount), 0) AS spent_memberships,
                COALESCE(SUM(mp.discount_amount), 0) AS discounts_memberships,
                BOOL_OR(mp.status = 'active' AND mp.expiry_date >= CURRENT_DATE) AS has_active_membership
            FROM public.membership_purchases mp
            WHERE mp.company_id = p_company_id
              AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
            GROUP BY mp.customer_id
        )
        SELECT COALESCE(jsonb_agg(r), '[]'::jsonb)
        INTO v_registry_rows
        FROM (
            SELECT
                c.customer_id AS id,
                c.customer_name AS name,
                COALESCE(c.customer_phone, '—') AS phone,
                COALESCE(c.customer_email, '—') AS email,
                TO_CHAR(c.created_at, 'DD Mon YYYY') AS joined,
                COALESCE(cb.total_visits, 0) AS visits,
                COALESCE(cb.spent_bookings, 0) + COALESCE(cp.spent_products, 0) + COALESCE(cm.spent_memberships, 0) AS spent,
                COALESCE(cb.spent_bookings, 0) AS spent_bookings,
                COALESCE(cp.spent_products, 0) AS spent_products,
                COALESCE(cm.spent_memberships, 0) AS spent_memberships,
                COALESCE(cb.discounts_bookings, 0) + COALESCE(cp.discounts_products, 0) + COALESCE(cm.discounts_memberships, 0) AS discounts,
                CASE
                    WHEN cb.last_booking_date IS NOT NULL THEN
                        TO_CHAR(cb.last_booking_date, 'DD Mon YYYY') || ' (' || (CURRENT_DATE - cb.last_booking_date)::text || ' days ago)'
                    WHEN c.last_visit IS NOT NULL AND TRIM(c.last_visit::text) <> '' THEN
                        TO_CHAR(c.last_visit::date, 'DD Mon YYYY')
                    ELSE 'No visits yet'
                END AS last_visit,
                CASE
                    WHEN c.tags::text ILIKE '%VIP%' THEN 'VIP'
                    WHEN COALESCE(cm.has_active_membership, false) THEN 'Member'
                    ELSE 'Regular'
                END AS tag,
                (COALESCE(cb.total_visits, 0) >= 2) AS is_loyal,
                (c.tags::text ILIKE '%VIP%') AS is_vip,
                COALESCE(cm.has_active_membership, false) AS is_member
            FROM public.customers c
            LEFT JOIN cust_bookings cb ON cb.customer_id = c.customer_id
            LEFT JOIN cust_pos cp ON cp.customer_id = c.customer_id
            LEFT JOIN cust_memberships cm ON cm.customer_id = c.customer_id
            WHERE c.company_id = p_company_id
              AND (p_branch_id IS NULL OR c.branch_id = p_branch_id)
            ORDER BY spent DESC, visits DESC
            LIMIT 250
        ) r;

        -- Construct Sub-Report 1 Output JSON
        v_result := jsonb_build_object(
            'sub_report', 'cust-metrics',
            'kpis', jsonb_build_object(
                'total_customers', v_total_customers,
                'new_customers', v_new_customers,
                'returning_customers', v_returning_customers,
                'membership_clients', v_membership_clients,
                'membership_pen_pct', v_membership_pen_pct,
                'membership_expiring_soon', v_membership_expiring_soon,
                'vip_clients', v_vip_clients,
                'regular_clients', v_regular_clients,
                'vip_pct', v_vip_pct,
                'regular_pct', v_regular_pct,
                'loyal_clients', v_loyal_clients,
                'repeat_rate_pct', v_repeat_rate_pct,
                'loyal_avg_visits', v_loyal_avg_visits
            ),
            'trend_chart', jsonb_build_object(
                'months', v_trend_months,
                'customers', v_trend_customers,
                'revenue', v_trend_revenue
            ),
            'tier_distribution', jsonb_build_object(
                'regular_count', v_regular_clients,
                'regular_pct', v_regular_pct,
                'vip_count', v_vip_clients,
                'vip_pct', v_vip_pct,
                'member_count', v_membership_clients,
                'member_pct', v_membership_pen_pct
            ),
            'registry_table', v_registry_rows,
            'crm_directory', v_crm_directory
        );

        RETURN v_result;

    -- =========================================================================
    -- BRANCH B: SUB-REPORT 2 — CUSTOMER 360° INSIGHTS (when p_customer_id IS NOT NULL)
    -- =========================================================================
    ELSE

        -- 1. Fetch Customer Master Profile
        SELECT
            c.customer_name,
            COALESCE(c.customer_phone, '—'),
            COALESCE(c.customer_email, '—'),
            CASE
                WHEN c.dob IS NOT NULL AND TRIM(c.dob::text) <> '' THEN
                    TO_CHAR(c.dob::date, 'DD Mon YYYY')
                ELSE 'Not Specified'
            END,
            TO_CHAR(c.created_at, 'DD Mon YYYY'),
            CASE
                WHEN c.tags::text ILIKE '%VIP%' THEN 'VIP'
                WHEN EXISTS (
                    SELECT 1 FROM public.membership_purchases mp
                    WHERE mp.customer_id = c.customer_id
                      AND mp.status = 'active'
                      AND mp.expiry_date >= CURRENT_DATE
                ) THEN 'Member'
                ELSE 'Regular'
            END,
            COALESCE(c.notes, ''),
            COALESCE(c.status, 'Active')
        INTO
            v_cust_name,
            v_cust_phone,
            v_cust_email,
            v_cust_dob,
            v_cust_joined,
            v_cust_tag,
            v_cust_notes,
            v_cust_status
        FROM public.customers c
        WHERE c.customer_id = p_customer_id
          AND c.company_id = p_company_id;

        IF v_cust_name IS NULL THEN
            RETURN jsonb_build_object('error', 'Customer not found');
        END IF;

        -- 2. Spending Totals Across the 3 Streams & Visits Count
        SELECT
            COALESCE(COUNT(b.booking_id) FILTER (WHERE LOWER(TRIM(b.status)) = 'completed'), 0),
            COALESCE(SUM(b.final_amount) FILTER (WHERE LOWER(TRIM(b.status)) = 'completed'), 0),
            COALESCE(SUM(b.discount_amount), 0)
        INTO
            v_cust_visits_count,
            v_cust_spent_bookings,
            v_cust_discounts_saved
        FROM public.bookings_for_business_transaction b
        WHERE b.customer_id = p_customer_id;

        SELECT
            COALESCE(SUM(s.final_amount), 0),
            v_cust_discounts_saved + COALESCE(SUM(s.discount_amount), 0)
        INTO
            v_cust_spent_products,
            v_cust_discounts_saved
        FROM public.sales_for_business_transactions s
        WHERE s.customer_id = p_customer_id;

        SELECT
            COALESCE(SUM(mp.final_amount), 0),
            v_cust_discounts_saved + COALESCE(SUM(mp.discount_amount), 0)
        INTO
            v_cust_spent_memberships,
            v_cust_discounts_saved
        FROM public.membership_purchases mp
        WHERE mp.customer_id = p_customer_id;

        -- Total Lifetime Spent
        v_cust_spent_total := v_cust_spent_bookings + v_cust_spent_products + v_cust_spent_memberships;

        IF v_cust_spent_total > 0 THEN
            v_cust_bookings_pct    := ROUND(((v_cust_spent_bookings / v_cust_spent_total) * 100.0), 1);
            v_cust_products_pct    := ROUND(((v_cust_spent_products / v_cust_spent_total) * 100.0), 1);
            v_cust_memberships_pct := ROUND(((v_cust_spent_memberships / v_cust_spent_total) * 100.0), 1);
        END IF;

        IF v_cust_visits_count > 0 THEN
            v_cust_avg_per_visit := ROUND(v_cust_spent_total / v_cust_visits_count);
        ELSE
            v_cust_avg_per_visit := v_cust_spent_total;
        END IF;

        -- Discounts used count from discount_usages
        SELECT COUNT(*)
        INTO v_cust_discounts_count
        FROM public.discount_usages du
        WHERE du.customer_id = p_customer_id;

        IF v_cust_discounts_count = 0 AND v_cust_discounts_saved > 0 THEN
            v_cust_discounts_count := 1;
        END IF;

        -- 3. Monthly Spend Breakdown for Customer (Last 6 Months)
        WITH months_series AS (
            SELECT
                DATE_TRUNC('month', m)::date AS month_start,
                TO_CHAR(m, 'Mon') AS month_label
            FROM GENERATE_SERIES(
                DATE_TRUNC('month', CURRENT_DATE - '5 months'::interval)::date,
                DATE_TRUNC('month', CURRENT_DATE)::date,
                '1 month'::interval
            ) m
        ),
        c_bookings AS (
            SELECT
                DATE_TRUNC('month', b.booking_date)::date AS m_start,
                COALESCE(SUM(b.final_amount), 0) AS amt
            FROM public.bookings_for_business_transaction b
            WHERE b.customer_id = p_customer_id
              AND LOWER(TRIM(b.status)) = 'completed'
              AND b.booking_date >= (CURRENT_DATE - '6 months'::interval)::date
            GROUP BY 1
        ),
        c_sales AS (
            SELECT
                DATE_TRUNC('month', s.created_at::date)::date AS m_start,
                COALESCE(SUM(s.final_amount), 0) AS amt
            FROM public.sales_for_business_transactions s
            WHERE s.customer_id = p_customer_id
              AND s.created_at >= (CURRENT_DATE - '6 months'::interval)
            GROUP BY 1
        ),
        c_memberships AS (
            SELECT
                DATE_TRUNC('month', mp.purchase_date)::date AS m_start,
                COALESCE(SUM(mp.final_amount), 0) AS amt
            FROM public.membership_purchases mp
            WHERE mp.customer_id = p_customer_id
              AND mp.purchase_date >= (CURRENT_DATE - '6 months'::interval)::date
            GROUP BY 1
        )
        SELECT
            jsonb_agg(ms.month_label ORDER BY ms.month_start),
            jsonb_agg(ROUND(COALESCE(cb.amt, 0)) ORDER BY ms.month_start),
            jsonb_agg(ROUND(COALESCE(cs.amt, 0)) ORDER BY ms.month_start),
            jsonb_agg(ROUND(COALESCE(cm.amt, 0)) ORDER BY ms.month_start)
        INTO
            v_cust_monthly_months,
            v_cust_monthly_bookings,
            v_cust_monthly_products,
            v_cust_monthly_memberships
        FROM months_series ms
        LEFT JOIN c_bookings cb ON cb.m_start = ms.month_start
        LEFT JOIN c_sales cs ON cs.m_start = ms.month_start
        LEFT JOIN c_memberships cm ON cm.m_start = ms.month_start;

        -- 4. Activity Ledger Tab 1: Bookings History
        SELECT COALESCE(jsonb_agg(br), '[]'::jsonb)
        INTO v_cust_bookings_rows
        FROM (
            SELECT
                TO_CHAR(b.booking_date, 'DD Mon YYYY') || 
                CASE 
                    WHEN b.start_time IS NOT NULL THEN ', ' || TO_CHAR(b.start_time, 'HH12:MI AM')
                    ELSE ''
                END AS col_datetime,
                b.service_name AS col_service,
                COALESCE(b.staff_name, 'Unassigned') AS col_staff,
                b.total_price AS col_gross,
                CASE
                    WHEN COALESCE(b.discount_amount, 0) > 0 THEN
                        '-₹' || b.discount_amount::text || ' (' || COALESCE(b.discount_name, 'Promo') || ')'
                    ELSE '—'
                END AS col_discount,
                b.final_amount AS col_final,
                COALESCE(b.payment_status, 'Paid') AS col_payment,
                COALESCE(b.status, 'Completed') AS col_status
            FROM public.bookings_for_business_transaction b
            WHERE b.customer_id = p_customer_id
            ORDER BY b.booking_date DESC, b.start_time DESC NULLS LAST
            LIMIT 50
        ) br;

        -- 5. Activity Ledger Tab 2: Retail POS Purchases
        SELECT COALESCE(jsonb_agg(pr), '[]'::jsonb)
        INTO v_cust_products_rows
        FROM (
            SELECT
                TO_CHAR(s.created_at, 'DD Mon YYYY') AS col_date,
                array_to_string(s.product_names, ', ') AS col_products,
                array_to_string(s.category_names, ', ') AS col_categories,
                COALESCE(s.total_quantity, 1) AS col_qty,
                s.total_price AS col_gross,
                CASE
                    WHEN COALESCE(s.discount_amount, 0) > 0 THEN
                        '-₹' || s.discount_amount::text || ' (' || COALESCE(s.discount_name, 'Offer') || ')'
                    ELSE '—'
                END AS col_discount,
                s.final_amount AS col_final,
                COALESCE(s.payment_method, 'Cash') AS col_payment,
                COALESCE(s.staff_name, 'Desk') AS col_billed_by
            FROM public.sales_for_business_transactions s
            WHERE s.customer_id = p_customer_id
            ORDER BY s.created_at DESC
            LIMIT 50
        ) pr;

        -- 6. Activity Ledger Tab 3: Memberships Plans
        SELECT COALESCE(jsonb_agg(mr), '[]'::jsonb)
        INTO v_cust_memberships_rows
        FROM (
            SELECT
                mp.plan_name AS col_plan,
                TO_CHAR(mp.purchase_date, 'DD Mon YYYY') AS col_purchase_date,
                COALESCE(mp.duration::text, '12 Months') AS col_duration,
                TO_CHAR(mp.expiry_date, 'DD Mon YYYY') AS col_expiry_date,
                mp.price AS col_plan_price,
                CASE
                    WHEN COALESCE(mp.discount_amount, 0) > 0 THEN
                        '-₹' || mp.discount_amount::text || ' (' || COALESCE(mp.discount_name, 'Promo') || ')'
                    ELSE '—'
                END AS col_discount,
                mp.final_amount AS col_final,
                COALESCE(mp.payment_method, 'UPI') AS col_payment,
                COALESCE(mp.status, 'active') AS col_status
            FROM public.membership_purchases mp
            WHERE mp.customer_id = p_customer_id
            ORDER BY mp.purchase_date DESC
            LIMIT 20
        ) mr;

        -- Construct Sub-Report 2 Output JSON
        v_result := jsonb_build_object(
            'sub_report', 'cust-insights',
            'profile', jsonb_build_object(
                'id', p_customer_id,
                'name', v_cust_name,
                'phone', v_cust_phone,
                'email', v_cust_email,
                'dob', v_cust_dob,
                'joined', v_cust_joined,
                'tag', v_cust_tag,
                'notes', v_cust_notes,
                'status', v_cust_status,
                'discounts_used_count', v_cust_discounts_count,
                'discounts_total_saved', v_cust_discounts_saved
            ),
            'spend_kpis', jsonb_build_object(
                'spent_total', v_cust_spent_total,
                'visits_total', v_cust_visits_count,
                'avg_per_visit', v_cust_avg_per_visit,
                'spent_bookings', v_cust_spent_bookings,
                'bookings_pct', v_cust_bookings_pct,
                'spent_products', v_cust_spent_products,
                'products_pct', v_cust_products_pct,
                'spent_memberships', v_cust_spent_memberships,
                'memberships_pct', v_cust_memberships_pct
            ),
            'monthly_trend', jsonb_build_object(
                'months', v_cust_monthly_months,
                'bookings', v_cust_monthly_bookings,
                'products', v_cust_monthly_products,
                'memberships', v_cust_monthly_memberships
            ),
            'wallet_share', jsonb_build_object(
                'bookings_val', v_cust_spent_bookings,
                'bookings_pct', v_cust_bookings_pct,
                'products_val', v_cust_spent_products,
                'products_pct', v_cust_products_pct,
                'memberships_val', v_cust_spent_memberships,
                'memberships_pct', v_cust_memberships_pct,
                'total_val', v_cust_spent_total
            ),
            'ledger', jsonb_build_object(
                'bookings', v_cust_bookings_rows,
                'products', v_cust_products_rows,
                'memberships', v_cust_memberships_rows
            ),
            'crm_directory', v_crm_directory
        );

        RETURN v_result;

    END IF;

END;
$function$;

CREATE OR REPLACE FUNCTION public.get_discount_report(p_company_id uuid, p_branch_id uuid DEFAULT NULL::uuid, p_start_date date DEFAULT NULL::date, p_end_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    -- Standardized Date Bounds
    v_start_date date;
    v_end_date   date;

    -- KPI Aggregates
    v_total_amount      numeric := 0;
    v_total_count       bigint  := 0;
    v_coupon_amount     numeric := 0;
    v_coupon_count      bigint  := 0;
    v_coupon_pct        numeric := 0;
    v_offer_amount      numeric := 0;
    v_offer_count       bigint  := 0;
    v_offer_pct         numeric := 0;
    v_membership_amount numeric := 0;
    v_membership_count  bigint  := 0;
    v_membership_pct    numeric := 0;

    -- Donut Share Percentages (by count)
    v_donut_coupon_pct     numeric := 0;
    v_donut_offer_pct      numeric := 0;
    v_donut_membership_pct numeric := 0;

    -- JSON Outputs
    v_timeline jsonb := '{}'::jsonb;
    v_ledger   jsonb := '[]'::jsonb;
    v_result   jsonb;
BEGIN
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory' USING ERRCODE = 'P0001';
    END IF;
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Access to company % or branch % denied.', p_company_id, p_branch_id USING ERRCODE = '42501';
    END IF;
    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_plan_feature(p_company_id, 'report_discount_usages');
    PERFORM shared.check_permission(p_company_id, 'report_discount_usages_view');
    -- ─────────────────────────────────────────────────────────────────────────
    -- 0. Standardize Date Window (Default to trailing 30 days if not supplied)
    -- ─────────────────────────────────────────────────────────────────────────
    v_start_date := COALESCE(p_start_date, (CURRENT_DATE - INTERVAL '30 days')::date);
    v_end_date   := COALESCE(p_end_date, CURRENT_DATE);

    -- ─────────────────────────────────────────────────────────────────────────
    -- 1. Calculate KPI Metrics & Distribution Aggregates
    -- (Net Discount Amount = discount_amount - reversal_amount)
    -- ─────────────────────────────────────────────────────────────────────────
    SELECT
        COALESCE(SUM(GREATEST(du.discount_amount - du.reversal_amount, 0)), 0),
        COUNT(*),
        COALESCE(SUM(GREATEST(du.discount_amount - du.reversal_amount, 0)) FILTER (WHERE LOWER(TRIM(du.discount_type)) = 'coupon'), 0),
        COUNT(*) FILTER (WHERE LOWER(TRIM(du.discount_type)) = 'coupon'),
        COALESCE(SUM(GREATEST(du.discount_amount - du.reversal_amount, 0)) FILTER (WHERE LOWER(TRIM(du.discount_type)) = 'offer'), 0),
        COUNT(*) FILTER (WHERE LOWER(TRIM(du.discount_type)) = 'offer'),
        COALESCE(SUM(GREATEST(du.discount_amount - du.reversal_amount, 0)) FILTER (WHERE LOWER(TRIM(du.discount_type)) = 'membership'), 0),
        COUNT(*) FILTER (WHERE LOWER(TRIM(du.discount_type)) = 'membership')
    INTO
        v_total_amount,
        v_total_count,
        v_coupon_amount,
        v_coupon_count,
        v_offer_amount,
        v_offer_count,
        v_membership_amount,
        v_membership_count
    FROM public.discount_usages du
    WHERE du.company_id = p_company_id
      AND (p_branch_id IS NULL OR du.branch_id = p_branch_id)
      AND du.used_at::date >= v_start_date
      AND du.used_at::date <= v_end_date;

    -- Calculate % of Total Discount Value
    IF v_total_amount > 0 THEN
        v_coupon_pct     := ROUND((v_coupon_amount / v_total_amount) * 100);
        v_offer_pct      := ROUND((v_offer_amount / v_total_amount) * 100);
        v_membership_pct := ROUND((v_membership_amount / v_total_amount) * 100);
    ELSE
        v_coupon_pct     := 0;
        v_offer_pct      := 0;
        v_membership_pct := 0;
    END IF;

    -- Calculate % of Total Redemption Count (for Donut slices)
    IF v_total_count > 0 THEN
        v_donut_coupon_pct     := ROUND((v_coupon_count::numeric / v_total_count::numeric) * 100);
        v_donut_offer_pct      := ROUND((v_offer_count::numeric / v_total_count::numeric) * 100);
        v_donut_membership_pct := ROUND((v_membership_count::numeric / v_total_count::numeric) * 100);
    ELSE
        v_donut_coupon_pct     := 0;
        v_donut_offer_pct      := 0;
        v_donut_membership_pct := 0;
    END IF;

    -- ─────────────────────────────────────────────────────────────────────────
    -- 2. Build Timeline (Line Chart: 6-Month Trend for Coupons, Offers, Memberships)
    -- ─────────────────────────────────────────────────────────────────────────
    WITH months_series AS (
        SELECT
            DATE_TRUNC('month', m)::date AS month_start,
            TO_CHAR(m, 'Mon') AS month_label
        FROM GENERATE_SERIES(
            DATE_TRUNC('month', v_end_date - INTERVAL '5 months')::date,
            DATE_TRUNC('month', v_end_date)::date,
            '1 month'::interval
        ) m
    ),
    monthly_discounts AS (
        SELECT
            DATE_TRUNC('month', du.used_at::date)::date AS m_start,
            COALESCE(SUM(GREATEST(du.discount_amount - du.reversal_amount, 0)) FILTER (WHERE LOWER(TRIM(du.discount_type)) = 'coupon'), 0) AS coupon_net,
            COALESCE(SUM(GREATEST(du.discount_amount - du.reversal_amount, 0)) FILTER (WHERE LOWER(TRIM(du.discount_type)) = 'offer'), 0) AS offer_net,
            COALESCE(SUM(GREATEST(du.discount_amount - du.reversal_amount, 0)) FILTER (WHERE LOWER(TRIM(du.discount_type)) = 'membership'), 0) AS mem_net
        FROM public.discount_usages du
        WHERE du.company_id = p_company_id
          AND (p_branch_id IS NULL OR du.branch_id = p_branch_id)
          AND du.used_at::date >= (DATE_TRUNC('month', v_end_date - INTERVAL '5 months')::date)
          AND du.used_at::date <= v_end_date
        GROUP BY 1
    )
    SELECT
        jsonb_build_object(
            'labels',      COALESCE(jsonb_agg(ms.month_label ORDER BY ms.month_start), '[]'::jsonb),
            'coupons',     COALESCE(jsonb_agg(ROUND(COALESCE(md.coupon_net, 0)) ORDER BY ms.month_start), '[]'::jsonb),
            'offers',      COALESCE(jsonb_agg(ROUND(COALESCE(md.offer_net, 0)) ORDER BY ms.month_start), '[]'::jsonb),
            'memberships', COALESCE(jsonb_agg(ROUND(COALESCE(md.mem_net, 0)) ORDER BY ms.month_start), '[]'::jsonb)
        )
    INTO v_timeline
    FROM months_series ms
    LEFT JOIN monthly_discounts md ON md.m_start = ms.month_start;

    -- ─────────────────────────────────────────────────────────────────────────
    -- 3. Build Detailed Records Ledger (4 Tabs in Frontend Table)
    -- Joins with public.customers to fetch customer name and phone
    -- ─────────────────────────────────────────────────────────────────────────
    SELECT COALESCE(jsonb_agg(d_row), '[]'::jsonb)
    INTO v_ledger
    FROM (
        SELECT
            du.id,
            TO_CHAR(du.used_at, 'YYYY-MM-DD HH24:MI') AS used_at,
            COALESCE(c.customer_name, 'Walk-in Customer') AS customer_name,
            COALESCE(c.customer_phone, '') AS customer_phone,
            COALESCE(du.staff_name, 'Staff') AS staff_name,
            LOWER(TRIM(COALESCE(du.discount_type, 'discount'))) AS discount_type,
            COALESCE(du.discount_name, 'Standard Discount') AS discount_name,
            INITCAP(COALESCE(du.reference_type, 'Booking')) AS reference_type,
            UPPER(SUBSTRING(COALESCE(du.reference_type, 'BK') FROM 1 FOR 3)) || '-' || SUBSTRING(du.reference_id::text FROM 1 FOR 6) AS reference_code,
            COALESCE(du.discount_amount, 0) AS discount_amount,
            COALESCE(du.reversal_amount, 0) AS reversal_amount,
            GREATEST(COALESCE(du.discount_amount, 0) - COALESCE(du.reversal_amount, 0), 0) AS net_amount,
            COALESCE(du.status, 'applied') AS status,
            du.reversal_reason
        FROM public.discount_usages du
        LEFT JOIN public.customers c ON c.customer_id = du.customer_id
        WHERE du.company_id = p_company_id
          AND (p_branch_id IS NULL OR du.branch_id = p_branch_id)
          AND du.used_at::date >= v_start_date
          AND du.used_at::date <= v_end_date
        ORDER BY du.used_at DESC
        LIMIT 500
    ) d_row;

    -- ─────────────────────────────────────────────────────────────────────────
    -- 4. Package Master Output Payload
    -- ─────────────────────────────────────────────────────────────────────────
    v_result := jsonb_build_object(
        'kpis', jsonb_build_object(
            'total_discounts_amount', ROUND(v_total_amount, 2),
            'total_discounts_count',  v_total_count,
            'coupon_amount',          ROUND(v_coupon_amount, 2),
            'coupon_count',           v_coupon_count,
            'coupon_pct',             v_coupon_pct,
            'offer_amount',           ROUND(v_offer_amount, 2),
            'offer_count',            v_offer_count,
            'offer_pct',              v_offer_pct,
            'membership_amount',      ROUND(v_membership_amount, 2),
            'membership_count',       v_membership_count,
            'membership_pct',         v_membership_pct
        ),
        'timeline', v_timeline,
        'distribution', jsonb_build_object(
            'total_amount', ROUND(v_total_amount, 2),
            'total_count',  v_total_count,
            'coupons', jsonb_build_object(
                'amount', ROUND(v_coupon_amount, 2),
                'count',  v_coupon_count,
                'pct',    v_donut_coupon_pct
            ),
            'offers', jsonb_build_object(
                'amount', ROUND(v_offer_amount, 2),
                'count',  v_offer_count,
                'pct',    v_donut_offer_pct
            ),
            'memberships', jsonb_build_object(
                'amount', ROUND(v_membership_amount, 2),
                'count',  v_membership_count,
                'pct',    v_donut_membership_pct
            )
        ),
        'ledger', v_ledger
    );

    RETURN v_result;

END;
$function$;

CREATE OR REPLACE FUNCTION public.get_financial_report(p_company_id uuid, p_branch_id uuid DEFAULT NULL::uuid, p_start_date date DEFAULT NULL::date, p_end_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    -- Standardized Date Bounds
    v_start_date            date;
    v_end_date              date;

    -- Shared Global Totals
    v_total_bookings_rev    numeric := 0;
    v_total_retail_rev      numeric := 0;
    v_total_membership_rev  numeric := 0;
    v_gross_revenue         numeric := 0;

    v_total_expenses        numeric := 0;
    v_total_refunds         numeric := 0;
    v_total_outflow         numeric := 0;
    v_net_profit            numeric := 0;
    v_operating_margin_pct  numeric := 0;

    v_total_discounts_net   numeric := 0;
    v_total_collected_paid  numeric := 0;
    v_cash_in_drawer        numeric := 0;
    v_upi_collected         numeric := 0;
    v_card_collected        numeric := 0;
    v_other_collected       numeric := 0;

    -- Pending Dues Global Pre-computations
    v_total_pending_dues    numeric := 0;
    v_pending_count         integer := 0;
    v_avg_due_per_client    numeric := 0;
    v_aged_dues_over_15d    numeric := 0;

    -- Sub-Report JSON Containers
    v_overview_json         jsonb;
    v_revenue_json          jsonb;
    v_payments_json         jsonb;
    v_expenses_json         jsonb;
    v_discounts_json        jsonb;
    v_refunds_json          jsonb;
    v_dues_json             jsonb;
BEGIN
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory' USING ERRCODE = 'P0001';
    END IF;
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Access to company % or branch % denied.', p_company_id, p_branch_id USING ERRCODE = '42501';
    END IF;
    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_plan_feature(p_company_id, 'report_financial');
    PERFORM shared.check_permission(p_company_id, 'report_financial_view');
    -- ─────────────────────────────────────────────────────────────────────────
    -- 0. Standardize Date Window (Default: Current Month to Date)
    -- ─────────────────────────────────────────────────────────────────────────
    v_start_date := COALESCE(p_start_date, DATE_TRUNC('month', CURRENT_DATE)::date);
    v_end_date   := COALESCE(p_end_date, CURRENT_DATE);

    -- ─────────────────────────────────────────────────────────────────────────
    -- 1. Pre-calculate High-Level Inflows & Outflows
    -- ─────────────────────────────────────────────────────────────────────────
    -- A. Service Bookings Revenue (Paid)
    SELECT COALESCE(SUM(COALESCE(b.final_amount, b.total_price, 0)), 0)
    INTO v_total_bookings_rev
    FROM public.bookings_for_business_transaction b
    WHERE b.company_id = p_company_id
      AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
      AND b.booking_date >= v_start_date
      AND b.booking_date <= v_end_date
      AND LOWER(COALESCE(b.payment_status, '')) = 'paid';

    -- B. Retail Product Sales Revenue (Paid)
    SELECT COALESCE(SUM(COALESCE(s.final_amount, s.total_price, 0)), 0)
    INTO v_total_retail_rev
    FROM public.sales_for_business_transactions s
    WHERE s.company_id = p_company_id
      AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
      AND s.created_at::date >= v_start_date
      AND s.created_at::date <= v_end_date
      AND LOWER(COALESCE(s.payment_status, '')) = 'paid';

    -- C. Membership Purchases Revenue (Paid)
    SELECT COALESCE(SUM(COALESCE(m.final_amount, m.price, 0)), 0)
    INTO v_total_membership_rev
    FROM public.membership_purchases m
    WHERE m.company_id = p_company_id
      AND (p_branch_id IS NULL OR m.branch_id = p_branch_id)
      AND COALESCE(m.purchase_date, m.created_at::date) >= v_start_date
      AND COALESCE(m.purchase_date, m.created_at::date) <= v_end_date
      AND LOWER(COALESCE(m.payment_status, '')) = 'paid';

    v_gross_revenue := v_total_bookings_rev + v_total_retail_rev + v_total_membership_rev;

    -- D. Operating Expenses
    SELECT COALESCE(SUM(e.amount), 0)
    INTO v_total_expenses
    FROM public.expenses e
    WHERE e.company_id = p_company_id
      AND (p_branch_id IS NULL OR e.branch_id = p_branch_id)
      AND e.date >= v_start_date
      AND e.date <= v_end_date
      AND LOWER(COALESCE(e.status, '')) != 'deleted';

    -- E. Refunds (from business_transactions)
    SELECT COALESCE(SUM(COALESCE(bt.final_amount, bt.amount, 0)), 0)
    INTO v_total_refunds
    FROM public.business_transactions bt
    WHERE bt.company_id = p_company_id
      AND (p_branch_id IS NULL OR bt.branch_id = p_branch_id)
      AND COALESCE(bt.paid_at::date, bt.created_at::date) >= v_start_date
      AND COALESCE(bt.paid_at::date, bt.created_at::date) <= v_end_date
      AND LOWER(COALESCE(bt.status, '')) = 'refunded';

    -- F. Net Discounts (from discount_usages)
    SELECT COALESCE(SUM(GREATEST(COALESCE(du.discount_amount, 0) - COALESCE(du.reversal_amount, 0), 0)), 0)
    INTO v_total_discounts_net
    FROM public.discount_usages du
    WHERE du.company_id = p_company_id
      AND (p_branch_id IS NULL OR du.branch_id = p_branch_id)
      AND du.used_at::date >= v_start_date
      AND du.used_at::date <= v_end_date;

    -- G. Total Realized Outflows & Profit
    v_total_outflow := v_total_expenses + v_total_refunds;
    v_net_profit := v_gross_revenue - v_total_outflow;
    IF v_gross_revenue > 0 THEN
        v_operating_margin_pct := ROUND((v_net_profit / v_gross_revenue) * 100);
    ELSE
        v_operating_margin_pct := 0;
    END IF;

    -- H. Payment Methods Breakdown (from business_transactions where status = 'paid')
    -- Using COALESCE(bt.final_amount, bt.amount, 0) ensures POS sales with populated amount are never missed
    SELECT
        COALESCE(SUM(COALESCE(bt.final_amount, bt.amount, 0)), 0),
        COALESCE(SUM(COALESCE(bt.final_amount, bt.amount, 0)) FILTER (WHERE LOWER(TRIM(bt.payment_method)) = 'cash'), 0),
        COALESCE(SUM(COALESCE(bt.final_amount, bt.amount, 0)) FILTER (WHERE LOWER(TRIM(bt.payment_method)) ILIKE '%upi%'), 0),
        COALESCE(SUM(COALESCE(bt.final_amount, bt.amount, 0)) FILTER (WHERE LOWER(TRIM(bt.payment_method)) ILIKE '%card%'), 0),
        COALESCE(SUM(COALESCE(bt.final_amount, bt.amount, 0)) FILTER (WHERE LOWER(TRIM(bt.payment_method)) NOT IN ('cash') AND LOWER(TRIM(bt.payment_method)) NOT ILIKE '%upi%' AND LOWER(TRIM(bt.payment_method)) NOT ILIKE '%card%'), 0)
    INTO
        v_total_collected_paid,
        v_cash_in_drawer,
        v_upi_collected,
        v_card_collected,
        v_other_collected
    FROM public.business_transactions bt
    WHERE bt.company_id = p_company_id
      AND (p_branch_id IS NULL OR bt.branch_id = p_branch_id)
      AND COALESCE(bt.paid_at::date, bt.created_at::date) >= v_start_date
      AND COALESCE(bt.paid_at::date, bt.created_at::date) <= v_end_date
      AND LOWER(COALESCE(bt.status, '')) = 'paid';

    -- I. Pending Dues (Bookings + POS Product Sales)
    SELECT
        COALESCE(SUM(amt), 0),
        COALESCE(SUM(cnt), 0),
        COALESCE(SUM(aged), 0)
    INTO
        v_total_pending_dues,
        v_pending_count,
        v_aged_dues_over_15d
    FROM (
        SELECT
            SUM(COALESCE(b.final_amount, b.total_price, 0)) AS amt,
            COUNT(*) AS cnt,
            SUM(CASE WHEN b.created_at < (CURRENT_DATE - INTERVAL '15 days') THEN COALESCE(b.final_amount, b.total_price, 0) ELSE 0 END) AS aged
        FROM public.bookings_for_business_transaction b
        WHERE b.company_id = p_company_id
          AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
          AND LOWER(COALESCE(b.payment_status, '')) = 'pending'
        UNION ALL
        SELECT
            SUM(COALESCE(s.final_amount, s.total_price, 0)) AS amt,
            COUNT(*) AS cnt,
            SUM(CASE WHEN s.created_at < (CURRENT_DATE - INTERVAL '15 days') THEN COALESCE(s.final_amount, s.total_price, 0) ELSE 0 END) AS aged
        FROM public.sales_for_business_transactions s
        WHERE s.company_id = p_company_id
          AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
          AND LOWER(COALESCE(s.payment_status, '')) = 'pending'
    ) dues_calc;

    IF v_pending_count > 0 THEN
        v_avg_due_per_client := ROUND(v_total_pending_dues / v_pending_count);
    ELSE
        v_avg_due_per_client := 0;
    END IF;


    -- =========================================================================
    -- SUB-REPORT 1: FINANCIAL OVERVIEW (P&L Summary)
    -- =========================================================================
    SELECT jsonb_build_object(
        'kpis', jsonb_build_object(
            'gross_revenue',        v_gross_revenue,
            'total_outflow',        v_total_outflow,
            'net_profit',           v_net_profit,
            'operating_margin_pct', v_operating_margin_pct,
            'total_expenses',       v_total_expenses,
            'total_discounts',      v_total_discounts_net,
            'total_refunds',        v_total_refunds
        ),
        'timeline', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'date',        t.day_str,
                    'inflow',      t.inflow,
                    'outflow',     t.outflow
                ) ORDER BY t.day_date
            ), '[]'::jsonb)
            FROM (
                SELECT
                    d.d::date AS day_date,
                    TO_CHAR(d.d, 'Mon DD') AS day_str,
                    COALESCE(SUM(COALESCE(bt.final_amount, bt.amount, 0)) FILTER (WHERE LOWER(bt.status) = 'paid'), 0) AS inflow,
                    COALESCE(SUM(COALESCE(bt.final_amount, bt.amount, 0)) FILTER (WHERE LOWER(bt.status) = 'refunded'), 0) +
                    COALESCE((SELECT SUM(e.amount) FROM public.expenses e WHERE e.company_id = p_company_id AND (p_branch_id IS NULL OR e.branch_id = p_branch_id) AND e.date = d.d::date AND LOWER(COALESCE(e.status, '')) != 'deleted'), 0) AS outflow
                FROM generate_series(v_start_date::timestamp, v_end_date::timestamp, '1 day'::interval) d(d)
                LEFT JOIN public.business_transactions bt
                  ON bt.company_id = p_company_id
                 AND (p_branch_id IS NULL OR bt.branch_id = p_branch_id)
                 AND COALESCE(bt.paid_at::date, bt.created_at::date) = d.d::date
                GROUP BY d.d
            ) t
        ),
        'outflow_distribution', jsonb_build_object(
            'labels', jsonb_build_array('Operating Expenses', 'Discounts Given', 'Customer Refunds'),
            'values', jsonb_build_array(v_total_expenses, v_total_discounts_net, v_total_refunds)
        ),
        'ledger', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'date',           TO_CHAR(d.d, 'YYYY-MM-DD'),
                    'bookings_rev',   t.b_rev,
                    'retail_rev',     t.p_rev,
                    'membership_rev', t.m_rev,
                    'gross',          t.b_rev + t.p_rev + t.m_rev,
                    'discounts',      t.disc,
                    'expenses',       t.exp,
                    'refunds',        t.ref,
                    'net',            (t.b_rev + t.p_rev + t.m_rev) - (t.exp + t.ref),
                    'margin',         CASE WHEN (t.b_rev + t.p_rev + t.m_rev) > 0
                                           THEN ROUND((((t.b_rev + t.p_rev + t.m_rev) - (t.exp + t.ref)) / (t.b_rev + t.p_rev + t.m_rev)) * 100)
                                           ELSE 0 END
                ) ORDER BY d.d DESC
            ), '[]'::jsonb)
            FROM generate_series(v_start_date::timestamp, v_end_date::timestamp, '1 day'::interval) d(d)
            CROSS JOIN LATERAL (
                SELECT
                    COALESCE((SELECT SUM(COALESCE(b.final_amount, b.total_price, 0)) FROM public.bookings_for_business_transaction b WHERE b.company_id = p_company_id AND (p_branch_id IS NULL OR b.branch_id = p_branch_id) AND b.booking_date = d.d::date AND LOWER(COALESCE(b.payment_status,'')) = 'paid'), 0) AS b_rev,
                    COALESCE((SELECT SUM(COALESCE(s.final_amount, s.total_price, 0)) FROM public.sales_for_business_transactions s WHERE s.company_id = p_company_id AND (p_branch_id IS NULL OR s.branch_id = p_branch_id) AND s.created_at::date = d.d::date AND LOWER(COALESCE(s.payment_status,'')) = 'paid'), 0) AS p_rev,
                    COALESCE((SELECT SUM(COALESCE(m.final_amount, m.price, 0)) FROM public.membership_purchases m WHERE m.company_id = p_company_id AND (p_branch_id IS NULL OR m.branch_id = p_branch_id) AND COALESCE(m.purchase_date, m.created_at::date) = d.d::date AND LOWER(COALESCE(m.payment_status,'')) = 'paid'), 0) AS m_rev,
                    COALESCE((SELECT SUM(GREATEST(COALESCE(du.discount_amount,0) - COALESCE(du.reversal_amount,0),0)) FROM public.discount_usages du WHERE du.company_id = p_company_id AND (p_branch_id IS NULL OR du.branch_id = p_branch_id) AND du.used_at::date = d.d::date), 0) AS disc,
                    COALESCE((SELECT SUM(e.amount) FROM public.expenses e WHERE e.company_id = p_company_id AND (p_branch_id IS NULL OR e.branch_id = p_branch_id) AND e.date = d.d::date AND LOWER(COALESCE(e.status,'')) != 'deleted'), 0) AS exp,
                    COALESCE((SELECT SUM(COALESCE(bt.final_amount, bt.amount, 0)) FROM public.business_transactions bt WHERE bt.company_id = p_company_id AND (p_branch_id IS NULL OR bt.branch_id = p_branch_id) AND COALESCE(bt.paid_at::date, bt.created_at::date) = d.d::date AND LOWER(COALESCE(bt.status,'')) = 'refunded'), 0) AS ref
            ) t
            WHERE (t.b_rev + t.p_rev + t.m_rev + t.exp + t.ref + t.disc) > 0
        )
    ) INTO v_overview_json;


    -- =========================================================================
    -- SUB-REPORT 2: REVENUE STREAMS (Multi-Channel Inflows)
    -- =========================================================================
    SELECT jsonb_build_object(
        'kpis', jsonb_build_object(
            'total_revenue',      v_gross_revenue,
            'service_revenue',    v_total_bookings_rev,
            'retail_revenue',     v_total_retail_rev,
            'membership_revenue', v_total_membership_rev,
            'service_pct',        CASE WHEN v_gross_revenue > 0 THEN ROUND((v_total_bookings_rev / v_gross_revenue) * 100) ELSE 0 END,
            'retail_pct',         CASE WHEN v_gross_revenue > 0 THEN ROUND((v_total_retail_rev / v_gross_revenue) * 100) ELSE 0 END,
            'membership_pct',     CASE WHEN v_gross_revenue > 0 THEN ROUND((v_total_membership_rev / v_gross_revenue) * 100) ELSE 0 END
        ),
        'timeline', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'date',           t.day_str,
                    'service_rev',    t.b_rev,
                    'retail_rev',     t.p_rev,
                    'membership_rev', t.m_rev,
                    'total',          t.b_rev + t.p_rev + t.m_rev
                ) ORDER BY t.day_date
            ), '[]'::jsonb)
            FROM (
                SELECT
                    d.d::date AS day_date,
                    TO_CHAR(d.d, 'Mon DD') AS day_str,
                    COALESCE((SELECT SUM(COALESCE(b.final_amount, b.total_price, 0)) FROM public.bookings_for_business_transaction b WHERE b.company_id = p_company_id AND (p_branch_id IS NULL OR b.branch_id = p_branch_id) AND b.booking_date = d.d::date AND LOWER(COALESCE(b.payment_status,'')) = 'paid'), 0) AS b_rev,
                    COALESCE((SELECT SUM(COALESCE(s.final_amount, s.total_price, 0)) FROM public.sales_for_business_transactions s WHERE s.company_id = p_company_id AND (p_branch_id IS NULL OR s.branch_id = p_branch_id) AND s.created_at::date = d.d::date AND LOWER(COALESCE(s.payment_status,'')) = 'paid'), 0) AS p_rev,
                    COALESCE((SELECT SUM(COALESCE(m.final_amount, m.price, 0)) FROM public.membership_purchases m WHERE m.company_id = p_company_id AND (p_branch_id IS NULL OR m.branch_id = p_branch_id) AND COALESCE(m.purchase_date, m.created_at::date) = d.d::date AND LOWER(COALESCE(m.payment_status,'')) = 'paid'), 0) AS m_rev
                FROM generate_series(v_start_date::timestamp, v_end_date::timestamp, '1 day'::interval) d(d)
            ) t
        ),
        'distribution', jsonb_build_object(
            'labels', jsonb_build_array('Service Bookings', 'Retail Products', 'Membership Plans'),
            'values', jsonb_build_array(v_total_bookings_rev, v_total_retail_rev, v_total_membership_rev)
        ),
        'ledgers', jsonb_build_object(
            'services', (
                SELECT COALESCE(jsonb_agg(
                    jsonb_build_object(
                        'ref_code',       COALESCE(SUBSTRING(b.booking_id::text, 1, 8), 'BK'),
                        'ref_id',         b.booking_id,
                        'date',           TO_CHAR(COALESCE(b.created_at, b.booking_date::timestamp), 'DD Mon, HH12:MI AM'),
                        'stream_type',    'Service',
                        'customer_name',  COALESCE(b.customer_name, 'Guest Customer'),
                        'customer_phone', COALESCE(b.customer_phone, '—'),
                        'staff_name',     COALESCE(b.staff_name, 'Unassigned'),
                        'gross',          COALESCE(b.total_price, 0),
                        'discount',       COALESCE(b.discount_amount, 0),
                        'final_paid',     COALESCE(b.final_amount, b.total_price, 0),
                        'status',         COALESCE(b.payment_status, 'paid')
                    ) ORDER BY b.created_at DESC
                ), '[]'::jsonb)
                FROM (
                    SELECT * FROM public.bookings_for_business_transaction b
                    WHERE b.company_id = p_company_id
                      AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
                      AND b.booking_date BETWEEN v_start_date AND v_end_date
                      AND LOWER(COALESCE(b.payment_status, '')) = 'paid'
                    ORDER BY b.created_at DESC
                    LIMIT 200
                ) b
            ),
            'products', (
                SELECT COALESCE(jsonb_agg(
                    jsonb_build_object(
                        'ref_code',       COALESCE(SUBSTRING(s.sale_id::text, 1, 8), 'POS'),
                        'ref_id',         s.sale_id,
                        'date',           TO_CHAR(s.created_at, 'DD Mon, HH12:MI AM'),
                        'stream_type',    'Product',
                        'customer_name',  COALESCE(s.customer_name, 'Walk-in Client'),
                        'customer_phone', COALESCE(s.customer_phone, '—'),
                        'staff_name',     COALESCE(s.staff_name, 'Store Staff'),
                        'gross',          COALESCE(s.total_price, 0),
                        'discount',       COALESCE(s.discount_amount, 0),
                        'final_paid',     COALESCE(s.final_amount, s.total_price, 0),
                        'status',         COALESCE(s.payment_status, 'paid')
                    ) ORDER BY s.created_at DESC
                ), '[]'::jsonb)
                FROM (
                    SELECT * FROM public.sales_for_business_transactions s
                    WHERE s.company_id = p_company_id
                      AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
                      AND s.created_at::date BETWEEN v_start_date AND v_end_date
                      AND LOWER(COALESCE(s.payment_status, '')) = 'paid'
                    ORDER BY s.created_at DESC
                    LIMIT 200
                ) s
            ),
            'memberships', (
                SELECT COALESCE(jsonb_agg(
                    jsonb_build_object(
                        'ref_code',       COALESCE(SUBSTRING(m.purchase_id::text, 1, 8), 'MEM'),
                        'ref_id',         m.purchase_id,
                        'date',           TO_CHAR(COALESCE(m.created_at, m.purchase_date::timestamp), 'DD Mon, HH12:MI AM'),
                        'stream_type',    'Membership',
                        'customer_name',  COALESCE(m.customer_name, 'Member'),
                        'customer_phone', '—',
                        'staff_name',     COALESCE(m.assigned_by_user_name, 'Desk'),
                        'gross',          COALESCE(m.price, 0),
                        'discount',       COALESCE(m.discount_amount, 0),
                        'final_paid',     COALESCE(m.final_amount, m.price, 0),
                        'status',         COALESCE(m.payment_status, 'paid')
                    ) ORDER BY m.created_at DESC
                ), '[]'::jsonb)
                FROM (
                    SELECT * FROM public.membership_purchases m
                    WHERE m.company_id = p_company_id
                      AND (p_branch_id IS NULL OR m.branch_id = p_branch_id)
                      AND COALESCE(m.purchase_date, m.created_at::date) BETWEEN v_start_date AND v_end_date
                      AND LOWER(COALESCE(m.payment_status, '')) = 'paid'
                    ORDER BY m.created_at DESC
                    LIMIT 200
                ) m
            )
        )
    ) INTO v_revenue_json;


    -- =========================================================================
    -- SUB-REPORT 3: PAYMENTS & TENDER MODES
    -- =========================================================================
    SELECT jsonb_build_object(
        'kpis', jsonb_build_object(
            'total_collected', v_total_collected_paid,
            'cash_in_drawer',  v_cash_in_drawer,
            'upi_amount',      v_upi_collected,
            'card_amount',     v_card_collected,
            'other_amount',    v_other_collected,
            'payment_count',   (SELECT COUNT(*) FROM public.business_transactions WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND COALESCE(paid_at::date, created_at::date) BETWEEN v_start_date AND v_end_date AND LOWER(COALESCE(status,'')) = 'paid')
        ),
        'timeline', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'date',   t.day_str,
                    'amount', t.amount
                ) ORDER BY t.day_date
            ), '[]'::jsonb)
            FROM (
                SELECT
                    d.d::date AS day_date,
                    TO_CHAR(d.d, 'Mon DD') AS day_str,
                    COALESCE(SUM(COALESCE(bt.final_amount, bt.amount, 0)), 0) AS amount
                FROM generate_series(v_start_date::timestamp, v_end_date::timestamp, '1 day'::interval) d(d)
                LEFT JOIN public.business_transactions bt
                  ON bt.company_id = p_company_id
                 AND (p_branch_id IS NULL OR bt.branch_id = p_branch_id)
                 AND COALESCE(bt.paid_at::date, bt.created_at::date) = d.d::date
                 AND LOWER(COALESCE(bt.status, '')) = 'paid'
                GROUP BY d.d
            ) t
        ),
        'distribution', jsonb_build_object(
            'labels', jsonb_build_array('Cash in Drawer', 'UPI / QR Codes', 'Cards & POS', 'Others / Bank'),
            'values', jsonb_build_array(v_cash_in_drawer, v_upi_collected, v_card_collected, v_other_collected)
        ),
        'ledgers', jsonb_build_object(
            'all', (
                SELECT COALESCE(jsonb_agg(
                    jsonb_build_object(
                        'payment_id', SUBSTRING(bt.payment_id::text, 1, 8),
                        'date',       TO_CHAR(COALESCE(bt.paid_at, bt.created_at), 'DD Mon, HH12:MI AM'),
                        'order_ref',  '#' || SUBSTRING(COALESCE(bt.reference_id::text, '00000000'), 1, 8),
                        'stream',     INITCAP(COALESCE(bt.reference_type, 'Service')),
                        'method',     UPPER(COALESCE(bt.payment_method, 'Cash')),
                        'gross',      COALESCE(bt.amount, 0),
                        'discount',   COALESCE(bt.discount_amount, 0),
                        'settled',    COALESCE(bt.final_amount, bt.amount, 0),
                        'notes',      COALESCE(bt.notes, 'Settled Verified')
                    ) ORDER BY bt.created_at DESC
                ), '[]'::jsonb)
                FROM (
                    SELECT * FROM public.business_transactions bt
                    WHERE bt.company_id = p_company_id
                      AND (p_branch_id IS NULL OR bt.branch_id = p_branch_id)
                      AND COALESCE(bt.paid_at::date, bt.created_at::date) BETWEEN v_start_date AND v_end_date
                      AND LOWER(COALESCE(bt.status, '')) = 'paid'
                    ORDER BY COALESCE(bt.paid_at, bt.created_at) DESC
                    LIMIT 250
                ) bt
            )
        )
    ) INTO v_payments_json;


    -- =========================================================================
    -- SUB-REPORT 4: OPERATING EXPENSES
    -- =========================================================================
    SELECT jsonb_build_object(
        'kpis', jsonb_build_object(
            'total_expenses',     v_total_expenses,
            'expense_count',      (SELECT COUNT(*) FROM public.expenses WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND date BETWEEN v_start_date AND v_end_date AND LOWER(COALESCE(status,'')) != 'deleted'),
            'avg_expense',        (SELECT COALESCE(ROUND(AVG(amount)), 0) FROM public.expenses WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND date BETWEEN v_start_date AND v_end_date AND LOWER(COALESCE(status,'')) != 'deleted'),
            'expense_ratio_pct',  CASE WHEN v_gross_revenue > 0 THEN ROUND((v_total_expenses / v_gross_revenue) * 100) ELSE 0 END,
            'top_category',       COALESCE((SELECT category FROM public.expenses WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND date BETWEEN v_start_date AND v_end_date AND LOWER(COALESCE(status,'')) != 'deleted' GROUP BY category ORDER BY SUM(amount) DESC LIMIT 1), 'General Supplies')
        ),
        'timeline', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'date',   t.day_str,
                    'amount', t.amount
                ) ORDER BY t.day_date
            ), '[]'::jsonb)
            FROM (
                SELECT
                    d.d::date AS day_date,
                    TO_CHAR(d.d, 'Mon DD') AS day_str,
                    COALESCE(SUM(e.amount), 0) AS amount
                FROM generate_series(v_start_date::timestamp, v_end_date::timestamp, '1 day'::interval) d(d)
                LEFT JOIN public.expenses e
                  ON e.company_id = p_company_id
                 AND (p_branch_id IS NULL OR e.branch_id = p_branch_id)
                 AND e.date = d.d::date
                 AND LOWER(COALESCE(e.status, '')) != 'deleted'
                GROUP BY d.d
            ) t
        ),
        'distribution', (
            SELECT COALESCE(jsonb_build_object(
                'labels', jsonb_agg(cat.category),
                'values', jsonb_agg(cat.total_amt)
            ), '{"labels":[], "values":[]}'::jsonb)
            FROM (
                SELECT
                    COALESCE(NULLIF(TRIM(category), ''), 'Miscellaneous') AS category,
                    SUM(amount) AS total_amt
                FROM public.expenses
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND date BETWEEN v_start_date AND v_end_date
                  AND LOWER(COALESCE(status, '')) != 'deleted'
                GROUP BY 1
                ORDER BY total_amt DESC
                LIMIT 6
            ) cat
        ),
        'ledgers', jsonb_build_object(
            'all', (
                SELECT COALESCE(jsonb_agg(
                    jsonb_build_object(
                        'date',        TO_CHAR(e.date, 'YYYY-MM-DD'),
                        'expense_id',  SUBSTRING(e.expense_id::text, 1, 8),
                        'category',    COALESCE(e.category, 'General'),
                        'recipient',   COALESCE(e.notes, 'Vendor / Store'),
                        'amount',      COALESCE(e.amount, 0),
                        'logged_by',   COALESCE(e.staff_name, 'Staff'),
                        'notes',       COALESCE(e.notes, '—'),
                        'status',      COALESCE(e.status, 'completed')
                    ) ORDER BY e.date DESC
                ), '[]'::jsonb)
                FROM (
                    SELECT * FROM public.expenses e
                    WHERE e.company_id = p_company_id
                      AND (p_branch_id IS NULL OR e.branch_id = p_branch_id)
                      AND e.date BETWEEN v_start_date AND v_end_date
                      AND LOWER(COALESCE(e.status, '')) != 'deleted'
                    ORDER BY e.date DESC
                    LIMIT 200
                ) e
            )
        )
    ) INTO v_expenses_json;


    -- =========================================================================
    -- SUB-REPORT 5: DISCOUNTS & DEDUCTIONS (Revenue Leaks)
    -- =========================================================================
    SELECT jsonb_build_object(
        'kpis', jsonb_build_object(
            'total_net_discounts',  v_total_discounts_net,
            'erosion_rate_pct',     CASE WHEN v_gross_revenue > 0 THEN ROUND((v_total_discounts_net / v_gross_revenue) * 100) ELSE 0 END,
            'offer_discounts',      COALESCE((SELECT SUM(GREATEST(discount_amount - reversal_amount, 0)) FROM public.discount_usages WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND used_at::date BETWEEN v_start_date AND v_end_date AND LOWER(discount_type) = 'offer'), 0),
            'coupon_discounts',     COALESCE((SELECT SUM(GREATEST(discount_amount - reversal_amount, 0)) FROM public.discount_usages WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND used_at::date BETWEEN v_start_date AND v_end_date AND LOWER(discount_type) = 'coupon'), 0),
            'membership_discounts', COALESCE((SELECT SUM(GREATEST(discount_amount - reversal_amount, 0)) FROM public.discount_usages WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND used_at::date BETWEEN v_start_date AND v_end_date AND LOWER(discount_type) = 'membership'), 0)
        ),
        'timeline', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'date',   t.day_str,
                    'amount', t.amount
                ) ORDER BY t.day_date
            ), '[]'::jsonb)
            FROM (
                SELECT
                    d.d::date AS day_date,
                    TO_CHAR(d.d, 'Mon DD') AS day_str,
                    COALESCE(SUM(GREATEST(du.discount_amount - du.reversal_amount, 0)), 0) AS amount
                FROM generate_series(v_start_date::timestamp, v_end_date::timestamp, '1 day'::interval) d(d)
                LEFT JOIN public.discount_usages du
                  ON du.company_id = p_company_id
                 AND (p_branch_id IS NULL OR du.branch_id = p_branch_id)
                 AND du.used_at::date = d.d::date
                GROUP BY d.d
            ) t
        ),
        'distribution', jsonb_build_object(
            'labels', jsonb_build_array('Special Offers', 'Coupon Codes', 'Membership Perks'),
            'values', jsonb_build_array(
                COALESCE((SELECT SUM(GREATEST(discount_amount - reversal_amount, 0)) FROM public.discount_usages WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND used_at::date BETWEEN v_start_date AND v_end_date AND LOWER(discount_type) = 'offer'), 0),
                COALESCE((SELECT SUM(GREATEST(discount_amount - reversal_amount, 0)) FROM public.discount_usages WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND used_at::date BETWEEN v_start_date AND v_end_date AND LOWER(discount_type) = 'coupon'), 0),
                COALESCE((SELECT SUM(GREATEST(discount_amount - reversal_amount, 0)) FROM public.discount_usages WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND used_at::date BETWEEN v_start_date AND v_end_date AND LOWER(discount_type) = 'membership'), 0)
            )
        ),
        'ledgers', jsonb_build_object(
            'all', (
                SELECT COALESCE(jsonb_agg(
                    jsonb_build_object(
                        'date',         TO_CHAR(du.used_at, 'DD Mon, HH12:MI AM'),
                        'ref_id',       '#' || SUBSTRING(COALESCE(du.reference_id::text, '00000000'), 1, 8),
                        'type',         COALESCE(du.discount_type, 'Discount'),
                        'name',         COALESCE(du.discount_name, 'Promotion'),
                        'customer',     'Customer',
                        'applied_on',   INITCAP(COALESCE(du.reference_type, 'Service')),
                        'gross',        COALESCE(du.discount_amount, 0),
                        'reversal',     COALESCE(du.reversal_amount, 0),
                        'net',          GREATEST(COALESCE(du.discount_amount, 0) - COALESCE(du.reversal_amount, 0), 0),
                        'staff',        COALESCE(du.staff_name, 'Staff'),
                        'status',       COALESCE(du.status, 'applied')
                    ) ORDER BY du.used_at DESC
                ), '[]'::jsonb)
                FROM (
                    SELECT * FROM public.discount_usages du
                    WHERE du.company_id = p_company_id
                      AND (p_branch_id IS NULL OR du.branch_id = p_branch_id)
                      AND du.used_at::date BETWEEN v_start_date AND v_end_date
                    ORDER BY du.used_at DESC
                    LIMIT 200
                ) du
            )
        )
    ) INTO v_discounts_json;


    -- =========================================================================
    -- SUB-REPORT 6: REFUNDS & RETURNS (Outgoing Leaks)
    -- =========================================================================
    SELECT jsonb_build_object(
        'kpis', jsonb_build_object(
            'total_refunded',      v_total_refunds,
            'refund_count',        (SELECT COUNT(*) FROM public.business_transactions WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND COALESCE(paid_at::date, created_at::date) BETWEEN v_start_date AND v_end_date AND LOWER(COALESCE(status,'')) = 'refunded'),
            'refund_rate_pct',     CASE WHEN v_gross_revenue > 0 THEN ROUND((v_total_refunds / v_gross_revenue) * 100) ELSE 0 END,
            'avg_refund',          (SELECT COALESCE(ROUND(AVG(COALESCE(final_amount, amount, 0))), 0) FROM public.business_transactions WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND COALESCE(paid_at::date, created_at::date) BETWEEN v_start_date AND v_end_date AND LOWER(COALESCE(status,'')) = 'refunded'),
            'booking_refunds',     COALESCE((SELECT SUM(COALESCE(final_amount, amount, 0)) FROM public.business_transactions WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND COALESCE(paid_at::date, created_at::date) BETWEEN v_start_date AND v_end_date AND LOWER(COALESCE(status,'')) = 'refunded' AND reference_type = 'booking'), 0),
            'product_refunds',     COALESCE((SELECT SUM(COALESCE(final_amount, amount, 0)) FROM public.business_transactions WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND COALESCE(paid_at::date, created_at::date) BETWEEN v_start_date AND v_end_date AND LOWER(COALESCE(status,'')) = 'refunded' AND reference_type = 'product'), 0),
            'membership_refunds',  COALESCE((SELECT SUM(COALESCE(final_amount, amount, 0)) FROM public.business_transactions WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND COALESCE(paid_at::date, created_at::date) BETWEEN v_start_date AND v_end_date AND LOWER(COALESCE(status,'')) = 'refunded' AND reference_type = 'membership'), 0)
        ),
        'timeline', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'date',   t.day_str,
                    'amount', t.amount
                ) ORDER BY t.day_date
            ), '[]'::jsonb)
            FROM (
                SELECT
                    d.d::date AS day_date,
                    TO_CHAR(d.d, 'Mon DD') AS day_str,
                    COALESCE(SUM(COALESCE(bt.final_amount, bt.amount, 0)), 0) AS amount
                FROM generate_series(v_start_date::timestamp, v_end_date::timestamp, '1 day'::interval) d(d)
                LEFT JOIN public.business_transactions bt
                  ON bt.company_id = p_company_id
                 AND (p_branch_id IS NULL OR bt.branch_id = p_branch_id)
                 AND COALESCE(bt.paid_at::date, bt.created_at::date) = d.d::date
                 AND LOWER(COALESCE(bt.status, '')) = 'refunded'
                GROUP BY d.d
            ) t
        ),
        'distribution', jsonb_build_object(
            'labels', jsonb_build_array('Booking Cancellations', 'POS Product Returns', 'Membership Cancellations'),
            'values', jsonb_build_array(
                COALESCE((SELECT SUM(COALESCE(final_amount, amount, 0)) FROM public.business_transactions WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND COALESCE(paid_at::date, created_at::date) BETWEEN v_start_date AND v_end_date AND LOWER(COALESCE(status,'')) = 'refunded' AND reference_type = 'booking'), 0),
                COALESCE((SELECT SUM(COALESCE(final_amount, amount, 0)) FROM public.business_transactions WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND COALESCE(paid_at::date, created_at::date) BETWEEN v_start_date AND v_end_date AND LOWER(COALESCE(status,'')) = 'refunded' AND reference_type = 'product'), 0),
                COALESCE((SELECT SUM(COALESCE(final_amount, amount, 0)) FROM public.business_transactions WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND COALESCE(paid_at::date, created_at::date) BETWEEN v_start_date AND v_end_date AND LOWER(COALESCE(status,'')) = 'refunded' AND reference_type = 'membership'), 0)
            )
        ),
        'ledgers', jsonb_build_object(
            'all', (
                SELECT COALESCE(jsonb_agg(
                    jsonb_build_object(
                        'refund_id',       SUBSTRING(bt.payment_id::text, 1, 8),
                        'date',            TO_CHAR(COALESCE(bt.paid_at, bt.created_at), 'DD Mon, YYYY'),
                        'order_ref',       '#' || SUBSTRING(COALESCE(bt.reference_id::text, '00000000'), 1, 8),
                        'stream',          INITCAP(COALESCE(bt.reference_type, 'Service')),
                        'customer',        COALESCE(
                                               (SELECT b.customer_name FROM public.bookings_for_business_transaction b WHERE b.booking_id = bt.reference_id AND bt.reference_type = 'booking' LIMIT 1),
                                               (SELECT s.customer_name FROM public.sales_for_business_transactions s WHERE s.sale_id = bt.reference_id AND bt.reference_type = 'product' LIMIT 1),
                                               'Customer'
                                           ),
                        'phone',           COALESCE(
                                               (SELECT b.customer_phone FROM public.bookings_for_business_transaction b WHERE b.booking_id = bt.reference_id AND bt.reference_type = 'booking' LIMIT 1),
                                               (SELECT s.customer_phone FROM public.sales_for_business_transactions s WHERE s.sale_id = bt.reference_id AND bt.reference_type = 'product' LIMIT 1),
                                               '—'
                                           ),
                        'original_price',  COALESCE(bt.amount, 0),
                        'refund_amount',   COALESCE(bt.final_amount, bt.amount, 0),
                        'method',          COALESCE(bt.payment_method, 'Original Mode'),
                        'reason',          COALESCE(bt.notes, 'Cancelled / Refunded')
                    ) ORDER BY bt.created_at DESC
                ), '[]'::jsonb)
                FROM (
                    SELECT * FROM public.business_transactions bt
                    WHERE bt.company_id = p_company_id
                      AND (p_branch_id IS NULL OR bt.branch_id = p_branch_id)
                      AND COALESCE(bt.paid_at::date, bt.created_at::date) BETWEEN v_start_date AND v_end_date
                      AND LOWER(COALESCE(bt.status, '')) = 'refunded'
                    ORDER BY COALESCE(bt.paid_at, bt.created_at) DESC
                    LIMIT 200
                ) bt
            )
        )
    ) INTO v_refunds_json;


    -- =========================================================================
    -- SUB-REPORT 7: PENDING DUES & RECEIVABLES
    -- =========================================================================
    SELECT jsonb_build_object(
        'kpis', jsonb_build_object(
            'total_pending_dues',  v_total_pending_dues,
            'pending_count',       v_pending_count,
            'avg_due_per_client',  v_avg_due_per_client,
            'aged_dues_over_15d',  v_aged_dues_over_15d
        ),
        'timeline', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'date',   t.day_str,
                    'amount', t.amount
                ) ORDER BY t.day_date
            ), '[]'::jsonb)
            FROM (
                SELECT
                    d.d::date AS day_date,
                    TO_CHAR(d.d, 'Mon DD') AS day_str,
                    COALESCE((
                        SELECT SUM(COALESCE(b.final_amount, b.total_price, 0))
                        FROM public.bookings_for_business_transaction b
                        WHERE b.company_id = p_company_id
                          AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
                          AND b.booking_date = d.d::date
                          AND LOWER(COALESCE(b.payment_status, '')) = 'pending'
                    ), 0) +
                    COALESCE((
                        SELECT SUM(COALESCE(s.final_amount, s.total_price, 0))
                        FROM public.sales_for_business_transactions s
                        WHERE s.company_id = p_company_id
                          AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
                          AND s.created_at::date = d.d::date
                          AND LOWER(COALESCE(s.payment_status, '')) = 'pending'
                    ), 0) AS amount
                FROM generate_series(v_start_date::timestamp, v_end_date::timestamp, '1 day'::interval) d(d)
            ) t
        ),
        'distribution', jsonb_build_object(
            'labels', jsonb_build_array('Service Appointments', 'Retail POS Sales', 'Membership Dues'),
            'values', jsonb_build_array(
                COALESCE((SELECT SUM(COALESCE(final_amount, total_price, 0)) FROM public.bookings_for_business_transaction WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND LOWER(COALESCE(payment_status,'')) = 'pending'), 0),
                COALESCE((SELECT SUM(COALESCE(final_amount, total_price, 0)) FROM public.sales_for_business_transactions WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id) AND LOWER(COALESCE(payment_status,'')) = 'pending'), 0),
                0
            )
        ),
        'ledgers', jsonb_build_object(
            'all', (
                SELECT COALESCE(jsonb_agg(
                    jsonb_build_object(
                        'invoice_ref', due_items.invoice_ref,
                        'date',        due_items.date_str,
                        'stream',      due_items.stream,
                        'customer',    due_items.customer,
                        'phone',       due_items.phone,
                        'total',       due_items.total,
                        'paid',        0,
                        'due',         due_items.due,
                        'aging',       due_items.aging,
                        'status',      'pending'
                    )
                ), '[]'::jsonb)
                FROM (
                    -- Pending Service Bookings
                    SELECT
                        '#' || SUBSTRING(b.booking_id::text, 1, 8) AS invoice_ref,
                        TO_CHAR(COALESCE(b.booking_date::timestamp, b.created_at), 'DD Mon, YYYY') AS date_str,
                        'Service' AS stream,
                        COALESCE(b.customer_name, 'Client') AS customer,
                        COALESCE(b.customer_phone, '—') AS phone,
                        COALESCE(b.total_price, 0) AS total,
                        COALESCE(b.final_amount, b.total_price, 0) AS due,
                        (CURRENT_DATE - COALESCE(b.booking_date, b.created_at::date)) || ' Days' AS aging,
                        COALESCE(b.booking_date::timestamp, b.created_at) AS sort_date
                    FROM public.bookings_for_business_transaction b
                    WHERE b.company_id = p_company_id
                      AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
                      AND LOWER(COALESCE(b.payment_status, '')) = 'pending'

                    UNION ALL

                    -- Pending POS Product Sales
                    SELECT
                        '#' || SUBSTRING(s.sale_id::text, 1, 8) AS invoice_ref,
                        TO_CHAR(s.created_at, 'DD Mon, YYYY') AS date_str,
                        'Product' AS stream,
                        COALESCE(s.customer_name, 'Client') AS customer,
                        COALESCE(s.customer_phone, '—') AS phone,
                        COALESCE(s.total_price, 0) AS total,
                        COALESCE(s.final_amount, s.total_price, 0) AS due,
                        (CURRENT_DATE - s.created_at::date) || ' Days' AS aging,
                        s.created_at AS sort_date
                    FROM public.sales_for_business_transactions s
                    WHERE s.company_id = p_company_id
                      AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
                      AND LOWER(COALESCE(s.payment_status, '')) = 'pending'

                    ORDER BY sort_date DESC
                    LIMIT 200
                ) due_items
            )
        )
    ) INTO v_dues_json;


    -- =========================================================================
    -- RETURN CONSOLIDATED MASTER FINANCIAL REPORT
    -- =========================================================================
    RETURN jsonb_build_object(
        'overview',         v_overview_json,
        'revenue',          v_revenue_json,
        'payments',         v_payments_json,
        'expenses',         v_expenses_json,
        'discounts',        v_discounts_json,
        'refunds',          v_refunds_json,
        'dues',             v_dues_json,
        -- Dual-key naming for direct type mapping compatibility:
        'fin_overview',     v_overview_json,
        'fin_revenue',      v_revenue_json,
        'fin_payments',     v_payments_json,
        'fin_expenses',     v_expenses_json,
        'fin_discounts',    v_discounts_json,
        'fin_refunds',      v_refunds_json,
        'fin_pending_dues', v_dues_json
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.get_memberships_report(p_company_id uuid, p_branch_id uuid DEFAULT NULL::uuid, p_start_date date DEFAULT NULL::date, p_end_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_start_date            date;
    v_end_date              date;

    v_total_revenue         numeric := 0;
    v_total_discounts       numeric := 0;
    v_total_refunds         numeric := 0;
    v_plans_sold            bigint  := 0;
    v_active_members        bigint  := 0;
    v_total_customers       bigint  := 0;
    v_benefits_redeemed     numeric := 0;
    v_member_visits         bigint  := 0;

    v_mem_overview          jsonb;
    v_mem_sales             jsonb;
    v_mem_members           jsonb;
    v_mem_usage             jsonb;
    v_mem_cancellations     jsonb;
BEGIN
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory' USING ERRCODE = 'P0001';
    END IF;
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Access to company % or branch % denied.', p_company_id, p_branch_id USING ERRCODE = '42501';
    END IF;
    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_plan_feature(p_company_id, 'report_memberships');
    PERFORM shared.check_permission(p_company_id, 'report_memberships_view');
    v_start_date := COALESCE(p_start_date, DATE_TRUNC('month', CURRENT_DATE)::date);
    v_end_date   := COALESCE(p_end_date,   CURRENT_DATE);

    -- ================================================================
    -- SHARED AGGREGATES (period-filtered purchases)
    -- ================================================================
    SELECT
        COALESCE(SUM(CASE WHEN mp.status NOT IN ('cancelled','refunded') THEN mp.final_amount    ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN mp.status NOT IN ('cancelled','refunded') THEN mp.discount_amount ELSE 0 END), 0),
        COALESCE(SUM(CASE WHEN mp.status IN ('cancelled','refunded')     THEN mp.final_amount    ELSE 0 END), 0),
        COUNT(CASE  WHEN mp.status NOT IN ('cancelled','refunded') THEN 1 END)
    INTO
        v_total_revenue, v_total_discounts, v_total_refunds, v_plans_sold
    FROM public.membership_purchases mp
    WHERE mp.company_id = p_company_id
      AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
      AND mp.purchase_date BETWEEN v_start_date AND v_end_date;

    -- Active members snapshot (ALL-TIME, not date-filtered)
    SELECT COUNT(*)
    INTO v_active_members
    FROM public.membership_purchases
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND status = 'active'
      AND expiry_date >= CURRENT_DATE;

    -- Total customers for penetration %
    SELECT COUNT(*)
    INTO v_total_customers
    FROM public.customers
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id);

    -- Benefits redeemed via discount_usages (period-filtered)
    SELECT
        COALESCE(SUM(discount_amount), 0),
        COUNT(*)
    INTO v_benefits_redeemed, v_member_visits
    FROM public.discount_usages
    WHERE company_id = p_company_id
      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
      AND membership_plan_id IS NOT NULL
      AND status = 'applied'
      AND used_at::date BETWEEN v_start_date AND v_end_date;

    -- ================================================================
    -- 1. MEM OVERVIEW
    -- ================================================================
    SELECT jsonb_build_object(

        'kpis', jsonb_build_object(
            'total_revenue',         v_total_revenue,
            'total_discounts',       v_total_discounts,
            'total_refunds',         v_total_refunds,
            'active_members',        v_active_members,
            'total_clients_pct',     CASE WHEN v_total_customers > 0
                                       THEN ROUND((v_active_members::numeric / v_total_customers) * 100, 1)::text || '%'
                                       ELSE '0%' END,
            'benefits_redeemed',     v_benefits_redeemed,
            'benefits_visits_count', v_member_visits,
            'program_multiplier',    CASE WHEN v_total_revenue > 0
                                       THEN ROUND((v_benefits_redeemed / NULLIF(v_total_revenue, 0))::numeric, 1)::text || 'x'
                                       ELSE '0x' END
        ),

        'trend', (
            SELECT jsonb_build_object(
                'labels', COALESCE(jsonb_agg(t.mo_label   ORDER BY t.mo_start), '[]'::jsonb),
                'values', COALESCE(jsonb_agg(t.mo_revenue ORDER BY t.mo_start), '[]'::jsonb)
            )
            FROM (
                SELECT
                    DATE_TRUNC('month', purchase_date)   AS mo_start,
                    TO_CHAR(purchase_date, 'Mon YYYY')   AS mo_label,
                    ROUND(SUM(final_amount), 2)          AS mo_revenue
                FROM public.membership_purchases
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND status NOT IN ('cancelled','refunded')
                  AND purchase_date BETWEEN v_start_date AND v_end_date
                GROUP BY DATE_TRUNC('month', purchase_date), TO_CHAR(purchase_date, 'Mon YYYY')
            ) t
        ),

        'plan_tiers', (
            SELECT jsonb_build_object(
                'labels', COALESCE(jsonb_agg(p.plan_name     ORDER BY p.member_count DESC), '[]'::jsonb),
                'values', COALESCE(jsonb_agg(p.member_count  ORDER BY p.member_count DESC), '[]'::jsonb)
            )
            FROM (
                SELECT
                    plan_name,
                    COUNT(*) AS member_count
                FROM public.membership_purchases
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND status = 'active'
                  AND expiry_date >= CURRENT_DATE
                GROUP BY plan_name
                ORDER BY member_count DESC
                LIMIT 6
            ) p
        ),

        'rows', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'datetime',    TO_CHAR(mp.purchase_date, 'YYYY-MM-DD'),
                    'ref',         mp.purchase_id,
                    'customer',    COALESCE(mp.customer_name, 'Unknown'),
                    'phone',       COALESCE(c.customer_phone, ''),
                    'plan',        mp.plan_name,
                    'duration',    mp.duration,
                    'expiry',      CASE
                                     WHEN mp.status IN ('cancelled','refunded') THEN 'Cancelled · refunded'
                                     WHEN mp.expiry_date < CURRENT_DATE         THEN 'Expired · ' || (CURRENT_DATE - mp.expiry_date) || ' days ago'
                                     WHEN mp.expiry_date <= CURRENT_DATE + 30   THEN 'Expiring Soon · in ' || (mp.expiry_date - CURRENT_DATE) || ' days'
                                     ELSE 'Active · in ' || (mp.expiry_date - CURRENT_DATE) || ' days'
                                   END,
                    'final_amount', mp.final_amount,
                    'method',       UPPER(COALESCE(mp.payment_method, 'N/A')),
                    'staff',        COALESCE(mp.assigned_by_user_name, '—'),
                    'status',       INITCAP(mp.status)
                )
            ORDER BY mp.purchase_date DESC), '[]'::jsonb)
            FROM (
                SELECT mp.*
                FROM public.membership_purchases mp
                WHERE mp.company_id = p_company_id
                  AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
                  AND mp.purchase_date BETWEEN v_start_date AND v_end_date
                ORDER BY mp.purchase_date DESC
                LIMIT 500
            ) mp
            LEFT JOIN public.customers c ON c.customer_id = mp.customer_id
        )

    ) INTO v_mem_overview;

    -- ================================================================
    -- 2. MEM SALES
    -- ================================================================
    SELECT jsonb_build_object(

        'kpis', jsonb_build_object(
            'gross_billed',      v_total_revenue + v_total_discounts,
            'discounts_given',   v_total_discounts,
            'net_revenue',       v_total_revenue,
            'plans_sold',        v_plans_sold,
            'aov',               CASE WHEN v_plans_sold > 0
                                   THEN ROUND(v_total_revenue / v_plans_sold, 0) ELSE 0 END,
            'avg_duration_days', (
                SELECT ROUND(AVG(mp.duration), 0)
                FROM public.membership_purchases mp
                WHERE mp.company_id = p_company_id
                  AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
                  AND mp.purchase_date BETWEEN v_start_date AND v_end_date
                  AND mp.status NOT IN ('cancelled','refunded')
            ),
            'upi_share', (
                SELECT CASE WHEN v_total_revenue > 0
                    THEN ROUND((COALESCE(SUM(CASE WHEN LOWER(payment_method) = 'upi'  THEN final_amount ELSE 0 END), 0) / v_total_revenue) * 100, 1)::text || '%'
                    ELSE '0%' END
                FROM public.membership_purchases
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND purchase_date BETWEEN v_start_date AND v_end_date
                  AND status NOT IN ('cancelled','refunded')
            ),
            'card_share', (
                SELECT CASE WHEN v_total_revenue > 0
                    THEN ROUND((COALESCE(SUM(CASE WHEN LOWER(payment_method) = 'card' THEN final_amount ELSE 0 END), 0) / v_total_revenue) * 100, 1)::text || '%'
                    ELSE '0%' END
                FROM public.membership_purchases
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND purchase_date BETWEEN v_start_date AND v_end_date
                  AND status NOT IN ('cancelled','refunded')
            ),
            'cash_share', (
                SELECT CASE WHEN v_total_revenue > 0
                    THEN ROUND((COALESCE(SUM(CASE WHEN LOWER(payment_method) = 'cash' THEN final_amount ELSE 0 END), 0) / v_total_revenue) * 100, 1)::text || '%'
                    ELSE '0%' END
                FROM public.membership_purchases
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND purchase_date BETWEEN v_start_date AND v_end_date
                  AND status NOT IN ('cancelled','refunded')
            )
        ),

        'trend', (
            SELECT jsonb_build_object(
                'labels', COALESCE(jsonb_agg(t.day_label ORDER BY t.sale_date), '[]'::jsonb),
                'values', COALESCE(jsonb_agg(t.daily_rev ORDER BY t.sale_date), '[]'::jsonb)
            )
            FROM (
                SELECT
                    purchase_date                              AS sale_date,
                    TO_CHAR(purchase_date, 'DD Mon')          AS day_label,
                    ROUND(SUM(final_amount), 2)               AS daily_rev
                FROM public.membership_purchases
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND purchase_date BETWEEN v_start_date AND v_end_date
                  AND status NOT IN ('cancelled','refunded')
                GROUP BY purchase_date
            ) t
        ),

        'tenders', (
            SELECT jsonb_build_object(
                'labels', COALESCE(jsonb_agg(t.method ORDER BY t.total DESC), '[]'::jsonb),
                'values', COALESCE(jsonb_agg(t.total  ORDER BY t.total DESC), '[]'::jsonb)
            )
            FROM (
                SELECT
                    UPPER(COALESCE(payment_method, 'Other')) AS method,
                    ROUND(SUM(final_amount), 2)              AS total
                FROM public.membership_purchases
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND purchase_date BETWEEN v_start_date AND v_end_date
                  AND status NOT IN ('cancelled','refunded')
                GROUP BY UPPER(COALESCE(payment_method, 'Other'))
            ) t
        ),

        'rows', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'date',      TO_CHAR(mp.purchase_date, 'YYYY-MM-DD'),
                    'ref',       mp.purchase_id,
                    'customer',  COALESCE(mp.customer_name, 'Unknown'),
                    'phone',     COALESCE(c.customer_phone, ''),
                    'plan',      mp.plan_name,
                    'duration',  mp.duration,
                    'gross',     mp.price,
                    'disc',      COALESCE(mp.discount_amount, 0),
                    'disc_name', COALESCE(mp.discount_name, '—'),
                    'net',       mp.final_amount,
                    'method',    UPPER(COALESCE(mp.payment_method, 'N/A')),
                    'staff',     COALESCE(mp.assigned_by_user_name, '—')
                )
            ORDER BY mp.purchase_date DESC), '[]'::jsonb)
            FROM (
                SELECT mp.*
                FROM public.membership_purchases mp
                WHERE mp.company_id = p_company_id
                  AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
                  AND mp.purchase_date BETWEEN v_start_date AND v_end_date
                  AND mp.status NOT IN ('cancelled','refunded')
                ORDER BY mp.purchase_date DESC
                LIMIT 500
            ) mp
            LEFT JOIN public.customers c ON c.customer_id = mp.customer_id
        )

    ) INTO v_mem_sales;

    -- ================================================================
    -- 3. MEM MEMBERS
    -- ================================================================
    SELECT jsonb_build_object(

        'kpis', jsonb_build_object(
            'active_members',   v_active_members,
            'expiring_30d', (
                SELECT COUNT(*)
                FROM public.membership_purchases
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND status = 'active'
                  AND expiry_date >= CURRENT_DATE
                  AND expiry_date <= CURRENT_DATE + 30
            ),
            'expired_count', (
                SELECT COUNT(*)
                FROM public.membership_purchases
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND (status = 'expired' OR (status = 'active' AND expiry_date < CURRENT_DATE))
            ),
            'retention_rate', (
                WITH renewed AS (
                    SELECT customer_id
                    FROM public.membership_purchases
                    WHERE company_id = p_company_id
                      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                    GROUP BY customer_id
                    HAVING COUNT(*) > 1
                ),
                total_buyers AS (
                    SELECT COUNT(DISTINCT customer_id) AS cnt
                    FROM public.membership_purchases
                    WHERE company_id = p_company_id
                      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                )
                SELECT CASE WHEN (SELECT cnt FROM total_buyers) > 0
                    THEN ROUND(((SELECT COUNT(*) FROM renewed)::numeric / (SELECT cnt FROM total_buyers)) * 100, 1)::text || '%'
                    ELSE '0%' END
            ),
            'healthy_target', '> 75% target'
        ),

        'horizon', (
            SELECT jsonb_build_object(
                'labels', jsonb_build_array('Next 7 Days', 'Next 15 Days', 'Next 30 Days', 'Next 60 Days', '90+ Days'),
                'values', jsonb_build_array(
                    (SELECT COUNT(*) FROM public.membership_purchases
                     WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                       AND status = 'active' AND expiry_date BETWEEN CURRENT_DATE AND CURRENT_DATE + 7),
                    (SELECT COUNT(*) FROM public.membership_purchases
                     WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                       AND status = 'active' AND expiry_date BETWEEN CURRENT_DATE + 8 AND CURRENT_DATE + 15),
                    (SELECT COUNT(*) FROM public.membership_purchases
                     WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                       AND status = 'active' AND expiry_date BETWEEN CURRENT_DATE + 16 AND CURRENT_DATE + 30),
                    (SELECT COUNT(*) FROM public.membership_purchases
                     WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                       AND status = 'active' AND expiry_date BETWEEN CURRENT_DATE + 31 AND CURRENT_DATE + 60),
                    (SELECT COUNT(*) FROM public.membership_purchases
                     WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                       AND status = 'active' AND expiry_date > CURRENT_DATE + 60)
                )
            )
        ),

        'status_split', (
            SELECT jsonb_build_object(
                'labels', jsonb_build_array('Active (>30d)', 'Expiring (<=30d)', 'Expired', 'Cancelled'),
                'values', jsonb_build_array(
                    (SELECT COUNT(*) FROM public.membership_purchases
                     WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                       AND status = 'active' AND expiry_date > CURRENT_DATE + 30),
                    (SELECT COUNT(*) FROM public.membership_purchases
                     WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                       AND status = 'active' AND expiry_date BETWEEN CURRENT_DATE AND CURRENT_DATE + 30),
                    (SELECT COUNT(*) FROM public.membership_purchases
                     WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                       AND (status = 'expired' OR (status = 'active' AND expiry_date < CURRENT_DATE))),
                    (SELECT COUNT(*) FROM public.membership_purchases
                     WHERE company_id = p_company_id AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                       AND status IN ('cancelled','refunded'))
                )
            )
        ),

        'rows', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'customer',    COALESCE(mp.customer_name, 'Unknown'),
                    'phone',       COALESCE(c.customer_phone, ''),
                    'plan',        mp.plan_name,
                    'join_date',   TO_CHAR(mp.purchase_date, 'YYYY-MM-DD'),
                    'expiry_date', TO_CHAR(mp.expiry_date, 'YYYY-MM-DD'),
                    'days_rem',    (mp.expiry_date - CURRENT_DATE),
                    'visits', (
                        SELECT COUNT(*)
                        FROM public.discount_usages du
                        WHERE du.customer_id = mp.customer_id
                          AND du.membership_plan_id = mp.membership_id
                          AND du.status = 'applied'
                    ),
                    'spend', (
                        SELECT COALESCE(SUM(du.discount_amount), 0)
                        FROM public.discount_usages du
                        WHERE du.customer_id = mp.customer_id
                          AND du.membership_plan_id = mp.membership_id
                          AND du.status = 'applied'
                    ),
                    'branch',  COALESCE(mp.branch_id::text, '—'),
                    'status',  CASE
                                 WHEN mp.status IN ('cancelled','refunded')     THEN 'Cancelled'
                                 WHEN mp.expiry_date < CURRENT_DATE             THEN 'Expired'
                                 WHEN mp.expiry_date <= CURRENT_DATE + 30       THEN 'Expiring Soon'
                                 ELSE 'Active'
                               END
                )
            ORDER BY mp.expiry_date ASC), '[]'::jsonb)
            FROM (
                SELECT mp.*
                FROM public.membership_purchases mp
                WHERE mp.company_id = p_company_id
                  AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
                  AND mp.status IN ('active','expired','cancelled','refunded')
                ORDER BY mp.expiry_date ASC
                LIMIT 500
            ) mp
            LEFT JOIN public.customers c ON c.customer_id = mp.customer_id
        )

    ) INTO v_mem_members;

    -- ================================================================
    -- 4. MEM USAGE
    -- ================================================================
    SELECT jsonb_build_object(

        'kpis', jsonb_build_object(
            'discounts_claimed',   v_benefits_redeemed,
            'member_visits',       v_member_visits,
            'total_service_spend', (
                SELECT COALESCE(SUM(b.final_amount), 0)
                FROM public.bookings_for_business_transaction b
                WHERE b.company_id = p_company_id
                  AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
                  AND b.payment_status IN ('paid','partial')
                  AND b.created_at::date BETWEEN v_start_date AND v_end_date
                  AND EXISTS (
                      SELECT 1 FROM public.membership_purchases mp2
                      WHERE mp2.customer_id = b.customer_id
                        AND mp2.status = 'active'
                        AND mp2.expiry_date >= CURRENT_DATE
                  )
            ),
            'spend_multiplier', CASE WHEN v_total_revenue > 0
                                  THEN ROUND((v_benefits_redeemed / NULLIF(v_total_revenue, 0))::numeric, 1)::text || 'x'
                                  ELSE '0x' END,
            'avg_visit_spend',  CASE WHEN v_member_visits > 0
                                  THEN ROUND(v_benefits_redeemed / v_member_visits, 0)
                                  ELSE 0 END
        ),

        'monthly_comparison', (
            SELECT jsonb_build_object(
                'labels', COALESCE(jsonb_agg(t.mo_label   ORDER BY t.mo_start), '[]'::jsonb),
                'values', COALESCE(jsonb_agg(t.mo_benefit ORDER BY t.mo_start), '[]'::jsonb)
            )
            FROM (
                SELECT
                    DATE_TRUNC('month', used_at)      AS mo_start,
                    TO_CHAR(used_at, 'Mon YYYY')      AS mo_label,
                    ROUND(SUM(discount_amount), 2)    AS mo_benefit
                FROM public.discount_usages
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND membership_plan_id IS NOT NULL
                  AND status = 'applied'
                  AND used_at::date BETWEEN v_start_date AND v_end_date
                GROUP BY DATE_TRUNC('month', used_at), TO_CHAR(used_at, 'Mon YYYY')
            ) t
        ),

        'categories', (
            SELECT jsonb_build_object(
                'labels', COALESCE(jsonb_agg(cat.ref_type ORDER BY cat.total DESC), '[]'::jsonb),
                'values', COALESCE(jsonb_agg(cat.total   ORDER BY cat.total DESC), '[]'::jsonb)
            )
            FROM (
                SELECT
                    INITCAP(COALESCE(reference_type, 'Other')) AS ref_type,
                    ROUND(SUM(discount_amount), 2)             AS total
                FROM public.discount_usages
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND membership_plan_id IS NOT NULL
                  AND status = 'applied'
                  AND used_at::date BETWEEN v_start_date AND v_end_date
                GROUP BY INITCAP(COALESCE(reference_type, 'Other'))
            ) cat
        ),

        'rows', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'datetime',  TO_CHAR(du.used_at AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD, HH12:MI AM'),
                    'ref',       COALESCE(du.reference_id::text, '—'),
                    'customer',  COALESCE(c.customer_name, 'Unknown'),
                    'plan',      COALESCE(mp.plan_name, '—'),
                    'service',   COALESCE(du.discount_name, '—'),
                    'staff',     '—',
                    'discount',  du.discount_amount,
                    'status',    INITCAP(du.status)
                )
            ORDER BY du.used_at DESC), '[]'::jsonb)
            FROM (
                SELECT *
                FROM public.discount_usages
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND membership_plan_id IS NOT NULL
                  AND status = 'applied'
                  AND used_at::date BETWEEN v_start_date AND v_end_date
                ORDER BY used_at DESC
                LIMIT 500
            ) du
            LEFT JOIN public.customers c ON c.customer_id = du.customer_id
            LEFT JOIN public.membership_purchases mp
                ON mp.customer_id = du.customer_id
               AND mp.membership_id = du.membership_plan_id
        )

    ) INTO v_mem_usage;

    -- ================================================================
    -- 5. MEM CANCELLATIONS
    -- ================================================================
    SELECT jsonb_build_object(

        'kpis', jsonb_build_object(
            'total_cancelled', (
                SELECT COUNT(*)
                FROM public.membership_purchases
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND status IN ('cancelled','refunded')
                  AND purchase_date BETWEEN v_start_date AND v_end_date
            ),
            'total_refunded',  v_total_refunds,
            'churn_rate', (
                WITH total_in_period AS (
                    SELECT COUNT(*) AS cnt
                    FROM public.membership_purchases
                    WHERE company_id = p_company_id
                      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                      AND purchase_date BETWEEN v_start_date AND v_end_date
                ),
                cancelled_in_period AS (
                    SELECT COUNT(*) AS cnt
                    FROM public.membership_purchases
                    WHERE company_id = p_company_id
                      AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                      AND status IN ('cancelled','refunded')
                      AND purchase_date BETWEEN v_start_date AND v_end_date
                )
                SELECT CASE WHEN (SELECT cnt FROM total_in_period) > 0
                    THEN ROUND(((SELECT cnt FROM cancelled_in_period)::numeric / (SELECT cnt FROM total_in_period)) * 100, 1)::text || '%'
                    ELSE '0%' END
            ),
            'avg_lifespan_days', (
                SELECT COALESCE(ROUND(AVG(
                    CASE
                        WHEN cancelled_date IS NOT NULL THEN (cancelled_date - purchase_date)
                        ELSE (expiry_date - purchase_date)
                    END
                ), 0), 0)
                FROM public.membership_purchases
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND status IN ('cancelled','refunded')
                  AND purchase_date BETWEEN v_start_date AND v_end_date
            ),
            'healthy_benchmark', '< 5% churn'
        ),

        'monthly_trend', (
            SELECT jsonb_build_object(
                'labels', COALESCE(jsonb_agg(t.mo_label  ORDER BY t.mo_start), '[]'::jsonb),
                'values', COALESCE(jsonb_agg(t.mo_refund ORDER BY t.mo_start), '[]'::jsonb)
            )
            FROM (
                SELECT
                    DATE_TRUNC('month', purchase_date)   AS mo_start,
                    TO_CHAR(purchase_date, 'Mon YYYY')   AS mo_label,
                    ROUND(SUM(final_amount), 2)          AS mo_refund
                FROM public.membership_purchases
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND status IN ('cancelled','refunded')
                  AND purchase_date BETWEEN v_start_date AND v_end_date
                GROUP BY DATE_TRUNC('month', purchase_date), TO_CHAR(purchase_date, 'Mon YYYY')
            ) t
        ),

        'plans_breakdown', (
            SELECT jsonb_build_object(
                'labels', COALESCE(jsonb_agg(p.plan_name    ORDER BY p.cancel_count DESC), '[]'::jsonb),
                'values', COALESCE(jsonb_agg(p.cancel_count ORDER BY p.cancel_count DESC), '[]'::jsonb)
            )
            FROM (
                SELECT
                    plan_name,
                    COUNT(*) AS cancel_count
                FROM public.membership_purchases
                WHERE company_id = p_company_id
                  AND (p_branch_id IS NULL OR branch_id = p_branch_id)
                  AND status IN ('cancelled','refunded')
                  AND purchase_date BETWEEN v_start_date AND v_end_date
                GROUP BY plan_name
                ORDER BY cancel_count DESC
                LIMIT 6
            ) p
        ),

        'rows', (
            SELECT COALESCE(jsonb_agg(
                jsonb_build_object(
                    'cancel_date',   TO_CHAR(COALESCE(mp.cancelled_date, mp.updated_at::date), 'YYYY-MM-DD'),
                    'purchase_date', TO_CHAR(mp.purchase_date, 'YYYY-MM-DD'),
                    'ref',           mp.purchase_id,
                    'customer',      COALESCE(mp.customer_name, 'Unknown'),
                    'phone',         COALESCE(c.customer_phone, ''),
                    'plan',          mp.plan_name,
                    'paid',          mp.final_amount,
                    'refund',        mp.final_amount,
                    'mode',          UPPER(COALESCE(mp.payment_method, 'N/A')),
                    'days_active',   COALESCE(
                                         mp.cancelled_date - mp.purchase_date,
                                         mp.expiry_date    - mp.purchase_date
                                     ),
                    'reason',        COALESCE(mp.notes, 'Customer requested cancellation')
                )
            ORDER BY mp.purchase_date DESC), '[]'::jsonb)
            FROM (
                SELECT mp.*
                FROM public.membership_purchases mp
                WHERE mp.company_id = p_company_id
                  AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
                  AND mp.status IN ('cancelled','refunded')
                  AND mp.purchase_date BETWEEN v_start_date AND v_end_date
                ORDER BY mp.purchase_date DESC
                LIMIT 200
            ) mp
            LEFT JOIN public.customers c ON c.customer_id = mp.customer_id
        )

    ) INTO v_mem_cancellations;

    -- ================================================================
    -- FINAL RETURN
    -- ================================================================
    RETURN jsonb_build_object(
        'mem_overview',      v_mem_overview,
        'mem_sales',         v_mem_sales,
        'mem_members',       v_mem_members,
        'mem_usage',         v_mem_usage,
        'mem_cancellations', v_mem_cancellations
    );

END;
$function$;

CREATE OR REPLACE FUNCTION public.get_staff_report(p_company_id uuid, p_branch_id uuid DEFAULT NULL::uuid, p_start_date date DEFAULT ((CURRENT_DATE - '30 days'::interval))::date, p_end_date date DEFAULT CURRENT_DATE, p_staff_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_result jsonb;

    v_staff_directory jsonb := '[]'::jsonb;

    v_total_staff          bigint := 0;
    v_active_staff         bigint := 0;
    v_on_leave_staff       bigint := 0;
    v_inactive_staff       bigint := 0;

    v_top_performer_name   text := '—';
    v_top_performer_rev    numeric := 0;
    v_top_performer_bks    bigint := 0;

    v_total_completed_bks  bigint := 0;
    v_avg_bookings_staff   numeric := 0;

    v_active_pct           numeric := 0;
    v_on_leave_pct         numeric := 0;
    v_inactive_pct         numeric := 0;

    v_trend_months         jsonb := '[]'::jsonb;
    v_trend_active         jsonb := '[]'::jsonb;
    v_trend_leave          jsonb := '[]'::jsonb;
    v_trend_joined         jsonb := '[]'::jsonb;

    v_s_name               text;
    v_s_role               text;
    v_s_phone              text;
    v_s_email              text;
    v_s_joined             text;
    v_s_status             text;
    v_s_services           text;
    v_s_notes              text;

    v_salon_total_rev      numeric := 0;
    v_salon_bookings_rev   numeric := 0;
    v_salon_products_rev   numeric := 0;
    v_salon_memberships_rev numeric := 0;

    v_staff_total_rev      numeric := 0;
    v_staff_bookings_rev   numeric := 0;
    v_staff_products_rev   numeric := 0;
    v_staff_memberships_rev numeric := 0;

    v_staff_total_share_pct      numeric := 0;
    v_staff_bookings_share_pct   numeric := 0;
    v_staff_products_share_pct   numeric := 0;
    v_staff_memberships_share_pct numeric := 0;

    v_mix_bookings_pct     numeric := 0;
    v_mix_products_pct     numeric := 0;
    v_mix_memberships_pct  numeric := 0;

    v_staff_monthly_months jsonb := '[]'::jsonb;
    v_staff_monthly_bks    jsonb := '[]'::jsonb;
    v_staff_monthly_prods  jsonb := '[]'::jsonb;
    v_staff_monthly_membs  jsonb := '[]'::jsonb;

    v_ledger_bookings      jsonb := '[]'::jsonb;
    v_ledger_products      jsonb := '[]'::jsonb;
    v_ledger_memberships   jsonb := '[]'::jsonb;

BEGIN
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory' USING ERRCODE = 'P0001';
    END IF;
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Access to company % or branch % denied.', p_company_id, p_branch_id USING ERRCODE = '42501';
    END IF;
    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_plan_feature(p_company_id, 'report_staff_performance');
    PERFORM shared.check_permission(p_company_id, 'report_staff_performance_view');

    -- ─────────────────────────────────────────────────────────────────────────
    -- 0. PRE-FETCH STAFF DIRECTORY (Always Included for Search & Leaderboard)
    -- ─────────────────────────────────────────────────────────────────────────
    WITH staff_metrics AS (
        SELECT
            s.staff_id,
            s.staff_name,
            COALESCE(s.role_name, 'Staff') AS role_name,
            COALESCE(s.phone, '—') AS phone,
            COALESCE(s.email, '—') AS email,
            COALESCE(s.status, 'active') AS status,
            COALESCE(s.services_offered, 'All Services') AS services_offered,
            TO_CHAR(COALESCE(s.joined_at, s.created_at), 'DD Mon YYYY') AS joined_formatted,

            COALESCE(bk.completed_bookings, 0) AS completed_bookings,
            COALESCE(bk.service_revenue, 0) AS service_revenue,
            COALESCE(ps.retail_sales, 0) AS retail_sales,
            COALESCE(ms.membership_sales, 0) AS membership_sales,
            (COALESCE(bk.service_revenue, 0) + COALESCE(ps.retail_sales, 0) + COALESCE(ms.membership_sales, 0)) AS total_revenue,

            CASE
                WHEN COALESCE(bk.completed_bookings, 0) > 0 THEN
                    ROUND(COALESCE(bk.service_revenue, 0) / bk.completed_bookings)
                ELSE 0
            END AS avg_ticket,

            -- Discount Given (total discounts applied by this staff member)
            COALESCE(dg.discount_given, 0) AS discount_given

        FROM public.staff s

        -- Bookings aggregation
        LEFT JOIN (
            SELECT
                COALESCE(st.staff_id, s_name.staff_id) AS resolved_staff_id,
                COUNT(*) AS completed_bookings,
                COALESCE(SUM(b.final_amount), 0) AS service_revenue
            FROM public.bookings_for_business_transaction b
            LEFT JOIN public.staff st 
              ON NULLIF(TRIM(b.staff_id), '') = st.staff_id::text
              AND (p_company_id IS NULL OR st.company_id = p_company_id)
            LEFT JOIN public.staff s_name 
              ON NULLIF(TRIM(b.staff_id), '') IS NULL 
              AND LOWER(TRIM(b.staff_name)) = LOWER(TRIM(s_name.staff_name))
              AND (p_company_id IS NULL OR s_name.company_id = p_company_id)
              AND (b.branch_id IS NULL OR s_name.branch_id = b.branch_id)
            WHERE (p_company_id IS NULL OR b.company_id = p_company_id)
              AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
              AND b.booking_date BETWEEN p_start_date AND p_end_date
              AND LOWER(TRIM(COALESCE(b.status, ''))) = 'completed'
            GROUP BY 1
        ) bk ON bk.resolved_staff_id = s.staff_id

        -- Product Sales aggregation
        LEFT JOIN (
            SELECT
                COALESCE(sale.staff_id, s_name.staff_id) AS resolved_staff_id,
                COALESCE(SUM(sale.final_amount), 0) AS retail_sales
            FROM public.sales_for_business_transactions sale
            LEFT JOIN public.staff s_name 
              ON sale.staff_id IS NULL 
              AND LOWER(TRIM(sale.staff_name)) = LOWER(TRIM(s_name.staff_name))
              AND (p_company_id IS NULL OR s_name.company_id = p_company_id)
              AND (sale.branch_id IS NULL OR s_name.branch_id = sale.branch_id)
            WHERE (p_company_id IS NULL OR sale.company_id = p_company_id)
              AND (p_branch_id IS NULL OR sale.branch_id = p_branch_id)
              AND sale.created_at::date BETWEEN p_start_date AND p_end_date
            GROUP BY 1
        ) ps ON ps.resolved_staff_id = s.staff_id

        -- Membership Purchases aggregation
        LEFT JOIN (
            SELECT
                COALESCE(mp.assigned_by_user_id, s_name.staff_id) AS resolved_staff_id,
                COALESCE(SUM(mp.final_amount), 0) AS membership_sales
            FROM public.membership_purchases mp
            LEFT JOIN public.staff s_name 
              ON mp.assigned_by_user_id IS NULL 
              AND LOWER(TRIM(mp.assigned_by_user_name)) = LOWER(TRIM(s_name.staff_name))
              AND (p_company_id IS NULL OR s_name.company_id = p_company_id)
              AND (mp.branch_id IS NULL OR s_name.branch_id = mp.branch_id)
            WHERE (p_company_id IS NULL OR mp.company_id = p_company_id)
              AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
              AND mp.purchase_date BETWEEN p_start_date AND p_end_date
            GROUP BY 1
        ) ms ON ms.resolved_staff_id = s.staff_id

        -- Discount Given aggregation (from discount_usages, matched by staff_id or staff_name)
        LEFT JOIN (
            SELECT
                COALESCE(du.staff_id, s_name.staff_id) AS resolved_staff_id,
                COALESCE(SUM(CASE WHEN du.status != 'reversed' THEN du.discount_amount - COALESCE(du.reversal_amount, 0) ELSE 0 END), 0) AS discount_given
            FROM public.discount_usages du
            LEFT JOIN public.staff s_name
              ON du.staff_id IS NULL
              AND du.staff_name IS NOT NULL
              AND LOWER(TRIM(du.staff_name)) = LOWER(TRIM(s_name.staff_name))
              AND (p_company_id IS NULL OR s_name.company_id = p_company_id)
              AND (du.branch_id IS NULL OR s_name.branch_id = du.branch_id)
            WHERE (p_company_id IS NULL OR du.company_id = p_company_id)
              AND (p_branch_id IS NULL OR du.branch_id = p_branch_id)
              AND du.used_at::date BETWEEN p_start_date AND p_end_date
            GROUP BY 1
        ) dg ON dg.resolved_staff_id = s.staff_id

        WHERE (p_company_id IS NULL OR s.company_id = p_company_id)
          AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
          AND LOWER(TRIM(COALESCE(s.status, ''))) != 'deleted'
        ORDER BY (COALESCE(bk.service_revenue, 0) + COALESCE(ps.retail_sales, 0) + COALESCE(ms.membership_sales, 0)) DESC, s.staff_name ASC
    )
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id', sm.staff_id,
            'name', sm.staff_name,
            'role', sm.role_name,
            'phone', sm.phone,
            'email', sm.email,
            'status', sm.status,
            'services_offered', sm.services_offered,
            'joined', sm.joined_formatted,
            'completed_bookings', sm.completed_bookings,
            'service_revenue', sm.service_revenue,
            'retail_sales', sm.retail_sales,
            'membership_sales', sm.membership_sales,
            'total_revenue', sm.total_revenue,
            'avg_ticket', sm.avg_ticket,
            'discount_given', sm.discount_given
        )
    ), '[]'::jsonb)
    INTO v_staff_directory
    FROM staff_metrics sm;


    -- =========================================================================
    -- ROUTE 1: SUB-REPORT 1: STAFF OVERVIEW (when p_staff_id IS NULL)
    -- =========================================================================
    IF p_staff_id IS NULL THEN

        SELECT
            COUNT(*),
            COUNT(*) FILTER (WHERE LOWER(TRIM(COALESCE(s.status, 'active'))) = 'active'),
            COUNT(*) FILTER (WHERE LOWER(TRIM(COALESCE(s.status, ''))) LIKE '%leave%'),
            COUNT(*) FILTER (WHERE LOWER(TRIM(COALESCE(s.status, ''))) = 'inactive')
        INTO
            v_total_staff,
            v_active_staff,
            v_on_leave_staff,
            v_inactive_staff
        FROM public.staff s
        WHERE (p_company_id IS NULL OR s.company_id = p_company_id)
          AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
          AND LOWER(TRIM(COALESCE(s.status, ''))) != 'deleted';

        IF v_total_staff > 0 THEN
            v_active_pct   := ROUND((v_active_staff::numeric   / v_total_staff::numeric) * 100.0);
            v_on_leave_pct := ROUND((v_on_leave_staff::numeric / v_total_staff::numeric) * 100.0);
            v_inactive_pct := ROUND((v_inactive_staff::numeric / v_total_staff::numeric) * 100.0);
        END IF;

        IF jsonb_array_length(v_staff_directory) > 0 THEN
            v_top_performer_name := COALESCE(v_staff_directory->0->>'name', '—');
            v_top_performer_rev  := COALESCE((v_staff_directory->0->>'total_revenue')::numeric, 0);
            v_top_performer_bks  := COALESCE((v_staff_directory->0->>'completed_bookings')::bigint, 0);
        END IF;

        SELECT COUNT(*)
        INTO v_total_completed_bks
        FROM public.bookings_for_business_transaction b
        WHERE (p_company_id IS NULL OR b.company_id = p_company_id)
          AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
          AND b.booking_date BETWEEN p_start_date AND p_end_date
          AND LOWER(TRIM(COALESCE(b.status, ''))) = 'completed';

        IF v_active_staff > 0 THEN
            v_avg_bookings_staff := ROUND(v_total_completed_bks::numeric / v_active_staff::numeric, 1);
        ELSE
            v_avg_bookings_staff := v_total_completed_bks;
        END IF;

        WITH months_series AS (
            SELECT
                DATE_TRUNC('month', m)::date AS month_start,
                TO_CHAR(m, 'Mon') AS month_label
            FROM GENERATE_SERIES(
                DATE_TRUNC('month', CURRENT_DATE - '5 months'::interval)::date,
                DATE_TRUNC('month', CURRENT_DATE)::date,
                '1 month'::interval
            ) m
        ),
        monthly_staff AS (
            SELECT
                ms.month_start,
                ms.month_label,
                (
                    SELECT COUNT(*)
                    FROM public.staff s
                    WHERE (p_company_id IS NULL OR s.company_id = p_company_id)
                      AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
                      AND DATE_TRUNC('month', COALESCE(s.joined_at, s.created_at))::date = ms.month_start
                ) AS new_joined,
                v_active_staff AS active_count,
                v_on_leave_staff AS leave_count
            FROM months_series ms
            ORDER BY ms.month_start ASC
        )
        SELECT
            COALESCE(jsonb_agg(month_label ORDER BY month_start), '[]'::jsonb),
            COALESCE(jsonb_agg(active_count ORDER BY month_start), '[]'::jsonb),
            COALESCE(jsonb_agg(leave_count ORDER BY month_start), '[]'::jsonb),
            COALESCE(jsonb_agg(new_joined ORDER BY month_start), '[]'::jsonb)
        INTO
            v_trend_months,
            v_trend_active,
            v_trend_leave,
            v_trend_joined
        FROM monthly_staff;

        v_result := jsonb_build_object(
            'sub_report', 'staff-overview',
            'kpis', jsonb_build_object(
                'total_staff', v_total_staff,
                'active_staff', v_active_staff,
                'on_leave_staff', v_on_leave_staff,
                'inactive_staff', v_inactive_staff,
                'top_performer_name', v_top_performer_name,
                'top_performer_revenue', v_top_performer_rev,
                'top_performer_bookings', v_top_performer_bks,
                'avg_bookings_per_staff', v_avg_bookings_staff
            ),
            'capacity_trend', jsonb_build_object(
                'months', v_trend_months,
                'active_staff', v_trend_active,
                'on_leave', v_trend_leave,
                'new_joined', v_trend_joined
            ),
            'status_distribution', jsonb_build_object(
                'total', v_total_staff,
                'active', v_active_staff,
                'active_pct', v_active_pct,
                'on_leave', v_on_leave_staff,
                'on_leave_pct', v_on_leave_pct,
                'inactive', v_inactive_staff,
                'inactive_pct', v_inactive_pct
            ),
            'staff_directory', v_staff_directory
        );

        RETURN v_result;

    -- =========================================================================
    -- ROUTE 2: SUB-REPORT 2: STAFF 360° INSIGHTS (when p_staff_id IS NOT NULL)
    -- =========================================================================
    ELSE

        IF p_staff_id IS NULL AND jsonb_array_length(v_staff_directory) > 0 THEN
            p_staff_id := (v_staff_directory->0->>'id')::uuid;
        END IF;

        SELECT
            s.staff_name,
            COALESCE(s.role_name, 'Staff'),
            COALESCE(s.phone, '—'),
            COALESCE(s.email, '—'),
            TO_CHAR(COALESCE(s.joined_at, s.created_at), 'DD Mon YYYY'),
            COALESCE(s.status, 'active'),
            COALESCE(s.services_offered, 'All Services'),
            COALESCE(s.notes, '—')
        INTO
            v_s_name,
            v_s_role,
            v_s_phone,
            v_s_email,
            v_s_joined,
            v_s_status,
            v_s_services,
            v_s_notes
        FROM public.staff s
        WHERE s.staff_id = p_staff_id;

        IF v_s_name IS NULL THEN
            SELECT
                s.staff_id,
                s.staff_name,
                COALESCE(s.role_name, 'Staff'),
                COALESCE(s.phone, '—'),
                COALESCE(s.email, '—'),
                TO_CHAR(COALESCE(s.joined_at, s.created_at), 'DD Mon YYYY'),
                COALESCE(s.status, 'active'),
                COALESCE(s.services_offered, 'All Services'),
                COALESCE(s.notes, '—')
            INTO
                p_staff_id,
                v_s_name,
                v_s_role,
                v_s_phone,
                v_s_email,
                v_s_joined,
                v_s_status,
                v_s_services,
                v_s_notes
            FROM public.staff s
            WHERE (p_company_id IS NULL OR s.company_id = p_company_id)
              AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
              AND LOWER(TRIM(COALESCE(s.status, ''))) != 'deleted'
            ORDER BY s.staff_name ASC
            LIMIT 1;
        END IF;

        SELECT COALESCE(SUM(b.final_amount), 0)
        INTO v_salon_bookings_rev
        FROM public.bookings_for_business_transaction b
        WHERE (p_company_id IS NULL OR b.company_id = p_company_id)
          AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
          AND b.booking_date BETWEEN p_start_date AND p_end_date
          AND LOWER(TRIM(COALESCE(b.status, ''))) = 'completed';

        SELECT COALESCE(SUM(sale.final_amount), 0)
        INTO v_salon_products_rev
        FROM public.sales_for_business_transactions sale
        WHERE (p_company_id IS NULL OR sale.company_id = p_company_id)
          AND (p_branch_id IS NULL OR sale.branch_id = p_branch_id)
          AND sale.created_at::date BETWEEN p_start_date AND p_end_date;

        SELECT COALESCE(SUM(mp.final_amount), 0)
        INTO v_salon_memberships_rev
        FROM public.membership_purchases mp
        WHERE (p_company_id IS NULL OR mp.company_id = p_company_id)
          AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
          AND mp.purchase_date BETWEEN p_start_date AND p_end_date;

        v_salon_total_rev := v_salon_bookings_rev + v_salon_products_rev + v_salon_memberships_rev;

        SELECT COALESCE(SUM(b.final_amount), 0)
        INTO v_staff_bookings_rev
        FROM public.bookings_for_business_transaction b
        WHERE (p_company_id IS NULL OR b.company_id = p_company_id)
          AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
          AND (
              (NULLIF(TRIM(b.staff_id), '') IS NOT NULL AND b.staff_id = p_staff_id::text)
              OR (NULLIF(TRIM(b.staff_id), '') IS NULL AND v_s_name IS NOT NULL AND LOWER(TRIM(b.staff_name)) = LOWER(TRIM(v_s_name)))
          )
          AND b.booking_date BETWEEN p_start_date AND p_end_date
          AND LOWER(TRIM(COALESCE(b.status, ''))) = 'completed';

        SELECT COALESCE(SUM(sale.final_amount), 0)
        INTO v_staff_products_rev
        FROM public.sales_for_business_transactions sale
        WHERE (p_company_id IS NULL OR sale.company_id = p_company_id)
          AND (p_branch_id IS NULL OR sale.branch_id = p_branch_id)
          AND (
              (sale.staff_id IS NOT NULL AND sale.staff_id = p_staff_id)
              OR (sale.staff_id IS NULL AND v_s_name IS NOT NULL AND LOWER(TRIM(sale.staff_name)) = LOWER(TRIM(v_s_name)))
          )
          AND sale.created_at::date BETWEEN p_start_date AND p_end_date;

        SELECT COALESCE(SUM(mp.final_amount), 0)
        INTO v_staff_memberships_rev
        FROM public.membership_purchases mp
        WHERE (p_company_id IS NULL OR mp.company_id = p_company_id)
          AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
          AND (
              (mp.assigned_by_user_id IS NOT NULL AND mp.assigned_by_user_id = p_staff_id)
              OR (mp.assigned_by_user_id IS NULL AND v_s_name IS NOT NULL AND LOWER(TRIM(mp.assigned_by_user_name)) = LOWER(TRIM(v_s_name)))
          )
          AND mp.purchase_date BETWEEN p_start_date AND p_end_date;

        v_staff_total_rev := v_staff_bookings_rev + v_staff_products_rev + v_staff_memberships_rev;

        IF v_salon_total_rev > 0 THEN
            v_staff_total_share_pct := ROUND((v_staff_total_rev / v_salon_total_rev) * 100.0, 1);
        END IF;
        IF v_salon_bookings_rev > 0 THEN
            v_staff_bookings_share_pct := ROUND((v_staff_bookings_rev / v_salon_bookings_rev) * 100.0, 1);
        END IF;
        IF v_salon_products_rev > 0 THEN
            v_staff_products_share_pct := ROUND((v_staff_products_rev / v_salon_products_rev) * 100.0, 1);
        END IF;
        IF v_salon_memberships_rev > 0 THEN
            v_staff_memberships_share_pct := ROUND((v_staff_memberships_rev / v_salon_memberships_rev) * 100.0, 1);
        END IF;

        IF v_staff_total_rev > 0 THEN
            v_mix_bookings_pct    := ROUND((v_staff_bookings_rev    / v_staff_total_rev) * 100.0, 1);
            v_mix_products_pct    := ROUND((v_staff_products_rev    / v_staff_total_rev) * 100.0, 1);
            v_mix_memberships_pct := ROUND((v_staff_memberships_rev / v_staff_total_rev) * 100.0, 1);
        END IF;

        WITH months_series AS (
            SELECT
                DATE_TRUNC('month', m)::date AS month_start,
                TO_CHAR(m, 'Mon') AS month_label
            FROM GENERATE_SERIES(
                DATE_TRUNC('month', CURRENT_DATE - '5 months'::interval)::date,
                DATE_TRUNC('month', CURRENT_DATE)::date,
                '1 month'::interval
            ) m
        ),
        s_bookings AS (
            SELECT
                DATE_TRUNC('month', b.booking_date)::date AS m_start,
                COALESCE(SUM(b.final_amount), 0) AS amt
            FROM public.bookings_for_business_transaction b
            WHERE (p_company_id IS NULL OR b.company_id = p_company_id)
              AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
              AND (
                  (NULLIF(TRIM(b.staff_id), '') IS NOT NULL AND b.staff_id = p_staff_id::text)
                  OR (NULLIF(TRIM(b.staff_id), '') IS NULL AND v_s_name IS NOT NULL AND LOWER(TRIM(b.staff_name)) = LOWER(TRIM(v_s_name)))
              )
              AND LOWER(TRIM(COALESCE(b.status, ''))) = 'completed'
              AND b.booking_date >= (CURRENT_DATE - '6 months'::interval)::date
            GROUP BY 1
        ),
        s_sales AS (
            SELECT
                DATE_TRUNC('month', sale.created_at::date)::date AS m_start,
                COALESCE(SUM(sale.final_amount), 0) AS amt
            FROM public.sales_for_business_transactions sale
            WHERE (p_company_id IS NULL OR sale.company_id = p_company_id)
              AND (p_branch_id IS NULL OR sale.branch_id = p_branch_id)
              AND (
                  (sale.staff_id IS NOT NULL AND sale.staff_id = p_staff_id)
                  OR (sale.staff_id IS NULL AND v_s_name IS NOT NULL AND LOWER(TRIM(sale.staff_name)) = LOWER(TRIM(v_s_name)))
              )
              AND sale.created_at >= (CURRENT_DATE - '6 months'::interval)
            GROUP BY 1
        ),
        s_memberships AS (
            SELECT
                DATE_TRUNC('month', mp.purchase_date)::date AS m_start,
                COALESCE(SUM(mp.final_amount), 0) AS amt
            FROM public.membership_purchases mp
            WHERE (p_company_id IS NULL OR mp.company_id = p_company_id)
              AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
              AND (
                  (mp.assigned_by_user_id IS NOT NULL AND mp.assigned_by_user_id = p_staff_id)
                  OR (mp.assigned_by_user_id IS NULL AND v_s_name IS NOT NULL AND LOWER(TRIM(mp.assigned_by_user_name)) = LOWER(TRIM(v_s_name)))
              )
              AND mp.purchase_date >= (CURRENT_DATE - '6 months'::interval)::date
            GROUP BY 1
        )
        SELECT
            COALESCE(jsonb_agg(ms.month_label ORDER BY ms.month_start), '[]'::jsonb),
            COALESCE(jsonb_agg(ROUND(COALESCE(sb.amt, 0)) ORDER BY ms.month_start), '[]'::jsonb),
            COALESCE(jsonb_agg(ROUND(COALESCE(ss.amt, 0)) ORDER BY ms.month_start), '[]'::jsonb),
            COALESCE(jsonb_agg(ROUND(COALESCE(sm.amt, 0)) ORDER BY ms.month_start), '[]'::jsonb)
        INTO
            v_staff_monthly_months,
            v_staff_monthly_bks,
            v_staff_monthly_prods,
            v_staff_monthly_membs
        FROM months_series ms
        LEFT JOIN s_bookings sb ON sb.m_start = ms.month_start
        LEFT JOIN s_sales ss ON ss.m_start = ms.month_start
        LEFT JOIN s_memberships sm ON sm.m_start = ms.month_start;

        SELECT COALESCE(jsonb_agg(br), '[]'::jsonb)
        INTO v_ledger_bookings
        FROM (
            SELECT
                TO_CHAR(b.booking_date, 'DD Mon YYYY') ||
                CASE
                    WHEN b.start_time IS NOT NULL THEN ', ' || TO_CHAR(b.start_time, 'HH12:MI AM')
                    ELSE ''
                END AS col_datetime,
                COALESCE(b.service_name, 'Hair Service') AS col_service,
                COALESCE(b.customer_name, 'Guest') AS col_customer,
                b.total_price AS col_gross,
                CASE
                    WHEN COALESCE(b.discount_amount, 0) > 0 THEN
                        '-₹' || b.discount_amount::text || ' (' || COALESCE(b.discount_name, 'Promo') || ')'
                    ELSE '—'
                END AS col_discount,
                b.final_amount AS col_final,
                COALESCE(b.payment_status, 'Paid') AS col_payment,
                COALESCE(b.status, 'Completed') AS col_status
            FROM public.bookings_for_business_transaction b
            WHERE (p_company_id IS NULL OR b.company_id = p_company_id)
              AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
              AND (
                  (NULLIF(TRIM(b.staff_id), '') IS NOT NULL AND b.staff_id = p_staff_id::text)
                  OR (NULLIF(TRIM(b.staff_id), '') IS NULL AND v_s_name IS NOT NULL AND LOWER(TRIM(b.staff_name)) = LOWER(TRIM(v_s_name)))
              )
            ORDER BY b.booking_date DESC, b.start_time DESC NULLS LAST
            LIMIT 50
        ) br;

        SELECT COALESCE(jsonb_agg(pr), '[]'::jsonb)
        INTO v_ledger_products
        FROM (
            SELECT
                TO_CHAR(sale.created_at, 'DD Mon YYYY') AS col_date,
                SUBSTRING(sale.sale_id::text, 1, 8) AS col_sale_ref,
                COALESCE(sale.customer_name, 'Walk-in Client') AS col_customer,
                array_to_string(sale.product_names, ', ') AS col_products,
                array_to_string(sale.category_names, ', ') AS col_categories,
                COALESCE(sale.total_quantity, 1) AS col_qty,
                sale.total_price AS col_gross,
                CASE
                    WHEN COALESCE(sale.discount_amount, 0) > 0 THEN
                        '-₹' || sale.discount_amount::text || ' (' || COALESCE(sale.discount_name, 'Offer') || ')'
                    ELSE '—'
                END AS col_discount,
                sale.final_amount AS col_final,
                COALESCE(sale.payment_method, 'Cash') AS col_payment
            FROM public.sales_for_business_transactions sale
            WHERE (p_company_id IS NULL OR sale.company_id = p_company_id)
              AND (p_branch_id IS NULL OR sale.branch_id = p_branch_id)
              AND (
                  (sale.staff_id IS NOT NULL AND sale.staff_id = p_staff_id)
                  OR (sale.staff_id IS NULL AND v_s_name IS NOT NULL AND LOWER(TRIM(sale.staff_name)) = LOWER(TRIM(v_s_name)))
              )
            ORDER BY sale.created_at DESC
            LIMIT 50
        ) pr;

        SELECT COALESCE(jsonb_agg(mr), '[]'::jsonb)
        INTO v_ledger_memberships
        FROM (
            SELECT
                TO_CHAR(mp.purchase_date, 'DD Mon YYYY') AS col_purchase_date,
                mp.plan_name AS col_plan,
                COALESCE(mp.customer_name, 'Member') AS col_customer,
                COALESCE(mp.duration::text || ' Months', '12 Months') AS col_duration,
                TO_CHAR(mp.expiry_date, 'DD Mon YYYY') AS col_expiry_date,
                mp.price AS col_plan_price,
                CASE
                    WHEN COALESCE(mp.discount_amount, 0) > 0 THEN
                        '-₹' || mp.discount_amount::text || ' (' || COALESCE(mp.discount_name, 'Promo') || ')'
                    ELSE '—'
                END AS col_discount,
                mp.final_amount AS col_final,
                COALESCE(mp.payment_method, 'UPI') AS col_payment,
                COALESCE(mp.status, 'active') AS col_status
            FROM public.membership_purchases mp
            WHERE (p_company_id IS NULL OR mp.company_id = p_company_id)
              AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
              AND (
                  (mp.assigned_by_user_id IS NOT NULL AND mp.assigned_by_user_id = p_staff_id)
                  OR (mp.assigned_by_user_id IS NULL AND v_s_name IS NOT NULL AND LOWER(TRIM(mp.assigned_by_user_name)) = LOWER(TRIM(v_s_name)))
              )
            ORDER BY mp.purchase_date DESC
            LIMIT 20
        ) mr;

        v_result := jsonb_build_object(
            'sub_report', 'staff-insights',
            'profile', jsonb_build_object(
                'id', p_staff_id,
                'name', v_s_name,
                'role', v_s_role,
                'phone', v_s_phone,
                'email', v_s_email,
                'joined', v_s_joined,
                'status', v_s_status,
                'services_offered', v_s_services,
                'notes', v_s_notes
            ),
            'spend_kpis', jsonb_build_object(
                'total_revenue', v_staff_total_rev,
                'total_revenue_share_pct', v_staff_total_share_pct,
                'bookings_revenue', v_staff_bookings_rev,
                'bookings_staff_pct', v_mix_bookings_pct,
                'bookings_revenue_share_pct', v_staff_bookings_share_pct,
                'products_revenue', v_staff_products_rev,
                'products_staff_pct', v_mix_products_pct,
                'products_revenue_share_pct', v_staff_products_share_pct,
                'memberships_revenue', v_staff_memberships_rev,
                'memberships_staff_pct', v_mix_memberships_pct,
                'memberships_revenue_share_pct', v_staff_memberships_share_pct
            ),
            'monthly_trend', jsonb_build_object(
                'months', v_staff_monthly_months,
                'bookings', v_staff_monthly_bks,
                'products', v_staff_monthly_prods,
                'memberships', v_staff_monthly_membs
            ),
            'revenue_mix', jsonb_build_object(
                'total', v_staff_total_rev,
                'bookings_val', v_staff_bookings_rev,
                'bookings_pct', v_mix_bookings_pct,
                'products_val', v_staff_products_rev,
                'products_pct', v_mix_products_pct,
                'memberships_val', v_staff_memberships_rev,
                'memberships_pct', v_mix_memberships_pct
            ),
            'ledger', jsonb_build_object(
                'bookings', v_ledger_bookings,
                'products', v_ledger_products,
                'memberships', v_ledger_memberships
            ),
            'staff_directory', v_staff_directory
        );

        RETURN v_result;

    END IF;

END;
$function$;

COMMIT;
