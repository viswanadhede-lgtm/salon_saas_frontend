-- =============================================================================
-- Migration: 20261231000001_fix_onboard_company_workspace_schemas.sql
-- Purpose  : Update public.onboard_company_workspace(jsonb) to target the real
--            multi-schema tables (shared.* and platform.*) instead of legacy
--            public.* tables, map branches.manager_user_id -> branches.manager_id,
--            map company_contacts fields into shared.company_settings, use
--            platform.plans.plan_id, and enforce auth.uid() checks inside the
--            SECURITY DEFINER RPC.
-- =============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.onboard_company_workspace(p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    -- Caller Auth Context
    v_uid                  uuid := auth.uid();
    v_role                 text := COALESCE(auth.role(), '');

    -- IDs & Timestamps
    v_company_id           uuid := gen_random_uuid();
    v_branch_id            uuid := gen_random_uuid();
    v_owner_role_id        uuid := gen_random_uuid();
    v_profile_id           uuid := gen_random_uuid();
    v_user_id              uuid;
    v_now                  timestamptz := NOW();

    -- Extracted User Fields
    v_full_name            text;
    v_first_name           text;
    v_last_name            text;
    v_email                text;
    v_phone                text;
    v_password_hash        text;

    -- Extracted Company Fields
    v_company_name         text;
    v_business_category    text;
    v_business_structure   text;
    v_business_phone       text;
    v_plan_id              uuid;
    v_plan_name            text;
    v_resolved_plan_name   text;

    -- Extracted Branch Fields
    v_branch_name          text;
    v_branch_phone         text;
    v_branch_address       text;
    v_city                 text;
    v_state                text;
    v_pin_code             text;
    v_country              text;

    -- Dynamic Permissions Retrieval
    v_raw_features         text;
    v_raw_sub_features     text;
    v_features_json        jsonb := '[]'::jsonb;
    v_sub_feats_json       jsonb := '[]'::jsonb;
    v_permissions_text     text;
BEGIN
    -- ─────────────────────────────────────────────────────────────────────────
    -- 1. INPUT EXTRACTION & AUTH VALIDATION
    -- ─────────────────────────────────────────────────────────────────────────
    v_user_id            := NULLIF(TRIM(p_data->>'user_id'), '')::uuid;
    v_full_name          := NULLIF(TRIM(p_data->>'full_name'), '');
    v_email              := NULLIF(LOWER(TRIM(p_data->>'email')), '');
    v_phone              := NULLIF(TRIM(p_data->>'phone'), '');
    v_password_hash      := p_data->>'password_hash';

    v_company_name       := NULLIF(TRIM(p_data->>'company_name'), '');
    v_business_category  := COALESCE(NULLIF(TRIM(p_data->>'business_category'), ''), 'Salon & Spa');
    v_business_structure := COALESCE(NULLIF(TRIM(p_data->>'business_structure'), ''), 'single_location');
    v_business_phone     := COALESCE(NULLIF(TRIM(p_data->>'business_phone'), ''), v_phone);
    v_plan_id            := NULLIF(TRIM(p_data->>'plan_id'), '')::uuid;
    v_plan_name          := COALESCE(NULLIF(TRIM(p_data->>'plan_name'), ''), 'Growth');

    v_branch_name        := COALESCE(NULLIF(TRIM(p_data->>'branch_name'), ''), 'Main Branch');
    v_branch_phone       := COALESCE(NULLIF(TRIM(p_data->>'branch_phone'), ''), v_business_phone);
    v_branch_address     := NULLIF(TRIM(p_data->>'branch_address'), '');
    v_city               := NULLIF(TRIM(p_data->>'city'), '');
    v_state              := NULLIF(TRIM(p_data->>'state'), '');
    v_pin_code           := NULLIF(TRIM(p_data->>'pin_code'), '');
    v_country            := COALESCE(NULLIF(TRIM(p_data->>'country'), ''), 'India');

    -- Verify caller identity for non-service-role requests
    IF v_role <> 'service_role' THEN
        IF v_uid IS NULL THEN
            RAISE EXCEPTION 'Authentication session missing! Please sign in and try again.';
        END IF;
        IF v_user_id IS NULL THEN
            v_user_id := v_uid;
        ELSIF v_uid <> v_user_id THEN
            RAISE EXCEPTION 'Access denied: user_id does not match authenticated user.';
        END IF;
    END IF;

    IF v_user_id IS NULL THEN
        RAISE EXCEPTION 'user_id is required for workspace onboarding';
    END IF;
    IF v_company_name IS NULL THEN
        RAISE EXCEPTION 'company_name is required';
    END IF;

    -- Resolve canonical plan_id & plan_name from platform.plans
    IF v_plan_id IS NOT NULL THEN
        SELECT p.plan_name
        INTO v_resolved_plan_name
        FROM platform.plans p
        WHERE p.plan_id = v_plan_id
        LIMIT 1;

        IF v_resolved_plan_name IS NOT NULL THEN
            v_plan_name := v_resolved_plan_name;
        ELSE
            v_plan_id := NULL;
        END IF;
    END IF;

    IF v_plan_id IS NULL AND v_plan_name IS NOT NULL THEN
        SELECT p.plan_id, p.plan_name
        INTO v_plan_id, v_resolved_plan_name
        FROM platform.plans p
        WHERE LOWER(p.plan_name) = LOWER(v_plan_name)
        LIMIT 1;

        IF v_resolved_plan_name IS NOT NULL THEN
            v_plan_name := v_resolved_plan_name;
        END IF;
    END IF;

    -- Name split for profile
    v_first_name := NULLIF(split_part(COALESCE(v_full_name, ''), ' ', 1), '');
    v_last_name  := CASE
        WHEN v_first_name IS NOT NULL THEN NULLIF(TRIM(SUBSTRING(v_full_name FROM LENGTH(v_first_name) + 2)), '')
        ELSE NULL
    END;

    -- ─────────────────────────────────────────────────────────────────────────
    -- 2. INSERT COMPANY (shared.companies)
    -- ─────────────────────────────────────────────────────────────────────────
    INSERT INTO shared.companies (
        company_id,
        owner_user_id,
        company_name,
        display_name,
        plan_id,
        plan_name,
        status,
        owner_name,
        owner_email,
        owner_phone,
        business_category,
        created_at,
        updated_at
    ) VALUES (
        v_company_id,
        v_user_id,
        v_company_name,
        v_company_name,
        v_plan_id,
        v_plan_name,
        'active',
        v_full_name,
        v_email,
        v_phone,
        v_business_category,
        v_now,
        v_now
    );

    -- ─────────────────────────────────────────────────────────────────────────
    -- 3. INSERT PRIMARY BRANCH (shared.branches)
    -- ─────────────────────────────────────────────────────────────────────────
    INSERT INTO shared.branches (
        branch_id,
        company_id,
        branch_name,
        branch_phone,
        branch_email,
        branch_address,
        address_line_1,
        city,
        state,
        pin_code,
        country,
        manager_id,
        manager_name,
        status,
        created_at,
        updated_at
    ) VALUES (
        v_branch_id,
        v_company_id,
        v_branch_name,
        v_branch_phone,
        v_email,
        v_branch_address,
        v_branch_address,
        v_city,
        v_state,
        v_pin_code,
        v_country,
        v_user_id,
        v_full_name,
        'active',
        v_now,
        v_now
    );

    -- ─────────────────────────────────────────────────────────────────────────
    -- 4. INSERT COMPANY SETTINGS & PRIMARY CONTACT (shared.company_settings)
    --    (company_contacts columns live in shared.company_settings)
    -- ─────────────────────────────────────────────────────────────────────────
    INSERT INTO shared.company_settings (
        company_id,
        legal_business_name,
        display_name,
        business_category,
        business_structure,
        primary_contact_name,
        primary_contact_email,
        primary_contact_phone,
        registered_address_line1,
        registered_city,
        registered_state,
        registered_pin_code,
        registered_country,
        created_at,
        updated_at
    ) VALUES (
        v_company_id,
        v_company_name,
        v_company_name,
        v_business_category,
        v_business_structure,
        v_full_name,
        v_email,
        v_business_phone,
        v_branch_address,
        v_city,
        v_state,
        v_pin_code,
        v_country,
        v_now,
        v_now
    );

    -- ─────────────────────────────────────────────────────────────────────────
    -- 5. INSERT ROLES: OWNER ROLE (shared.roles)
    -- ─────────────────────────────────────────────────────────────────────────
    INSERT INTO shared.roles (
        role_id,
        company_id,
        branch_id,
        role_name,
        is_default,
        description,
        status,
        created_at,
        updated_at
    ) VALUES (
        v_owner_role_id,
        v_company_id,
        v_branch_id,
        'Owner',
        true,
        'System Owner Role',
        'active',
        v_now,
        v_now
    );

    -- ─────────────────────────────────────────────────────────────────────────
    -- 6. DYNAMICALLY QUERY PLAN FEATURES & SUB-FEATURES (platform.*)
    -- ─────────────────────────────────────────────────────────────────────────
    SELECT pf.feature_key
    INTO v_raw_features
    FROM platform.plan_features pf
    WHERE pf.plan_id = v_plan_id
    LIMIT 1;

    IF (v_raw_features IS NULL OR v_raw_features = '') AND v_plan_name IS NOT NULL THEN
        SELECT pf.feature_key
        INTO v_raw_features
        FROM platform.plan_features pf
        WHERE pf.plan_id IN (
            SELECT p.plan_id FROM platform.plans p WHERE LOWER(p.plan_name) = LOWER(v_plan_name)
        )
        LIMIT 1;
    END IF;

    IF v_raw_features IS NOT NULL AND TRIM(v_raw_features) LIKE '[%]' THEN
        BEGIN
            v_features_json := TRIM(v_raw_features)::jsonb;
        EXCEPTION WHEN OTHERS THEN
            v_features_json := '[]'::jsonb;
        END;
    END IF;

    SELECT psf.sub_feature_key
    INTO v_raw_sub_features
    FROM platform.plan_sub_features psf
    WHERE psf.plan_id = v_plan_id
    LIMIT 1;

    IF (v_raw_sub_features IS NULL OR v_raw_sub_features = '') AND v_plan_name IS NOT NULL THEN
        SELECT psf.sub_feature_key
        INTO v_raw_sub_features
        FROM platform.plan_sub_features psf
        WHERE psf.plan_id IN (
            SELECT p.plan_id FROM platform.plans p WHERE LOWER(p.plan_name) = LOWER(v_plan_name)
        )
        LIMIT 1;
    END IF;

    IF v_raw_sub_features IS NOT NULL AND TRIM(v_raw_sub_features) LIKE '[%]' THEN
        BEGIN
            v_sub_feats_json := TRIM(v_raw_sub_features)::jsonb;
        EXCEPTION WHEN OTHERS THEN
            v_sub_feats_json := '[]'::jsonb;
        END;
    END IF;

    v_permissions_text := (COALESCE(v_features_json, '[]'::jsonb) || COALESCE(v_sub_feats_json, '[]'::jsonb))::text;

    INSERT INTO shared.role_permissions (
        id,
        company_id,
        branch_id,
        role_id,
        role_name,
        permission_key,
        status,
        created_at,
        updated_at
    ) VALUES (
        gen_random_uuid(),
        v_company_id,
        v_branch_id,
        v_owner_role_id,
        'Owner',
        v_permissions_text,
        'active',
        v_now::text,
        v_now::text
    );

    -- ─────────────────────────────────────────────────────────────────────────
    -- 7. INSERT USER (shared.users)
    -- ─────────────────────────────────────────────────────────────────────────
    INSERT INTO shared.users (
        user_id,
        company_id,
        branch_id,
        name,
        email,
        phone,
        password_hash,
        role_id,
        role_name,
        status,
        last_login_at,
        created_at,
        updated_at
    ) VALUES (
        v_user_id,
        v_company_id,
        v_branch_id,
        v_full_name,
        v_email,
        v_phone,
        v_password_hash,
        v_owner_role_id,
        'Owner',
        'active',
        v_now,
        v_now,
        v_now
    );

    -- ─────────────────────────────────────────────────────────────────────────
    -- 8. INSERT PROFILE (shared.profiles)
    -- ─────────────────────────────────────────────────────────────────────────
    INSERT INTO shared.profiles (
        id,
        user_id,
        company_id,
        branch_id,
        first_name,
        last_name,
        phone,
        email,
        role_id,
        role_name,
        joined_on,
        created_at,
        updated_at
    ) VALUES (
        v_profile_id,
        v_user_id,
        v_company_id,
        v_branch_id,
        v_first_name,
        v_last_name,
        v_phone,
        v_email,
        v_owner_role_id,
        'Owner',
        v_now,
        v_now,
        v_now
    );

    -- ─────────────────────────────────────────────────────────────────────────
    -- 9. INITIALIZE USAGE COUNTERS (platform.usage_counters <- platform.plan_limits)
    -- ─────────────────────────────────────────────────────────────────────────
    INSERT INTO platform.usage_counters (
        id,
        company_id,
        branch_id,
        plan_id,
        limit_key,
        current_count,
        max_limit,
        created_at,
        updated_at
    )
    SELECT
        gen_random_uuid(),
        v_company_id,
        v_branch_id,
        COALESCE(v_plan_id, pl.plan_id),
        pl.limit_key,
        CASE
            WHEN pl.limit_key = 'max_branches' THEN 1
            WHEN pl.limit_key = 'max_users'    THEN 1
            ELSE 0
        END AS current_count,
        pl.limit_value AS max_limit,
        v_now,
        v_now
    FROM platform.plan_limits pl
    WHERE (v_plan_id IS NOT NULL AND pl.plan_id = v_plan_id)
       OR (v_plan_id IS NULL AND LOWER(pl.plan_name) = LOWER(v_plan_name));

    -- ─────────────────────────────────────────────────────────────────────────
    -- RETURN SUCCESS PAYLOAD
    -- ─────────────────────────────────────────────────────────────────────────
    RETURN jsonb_build_object(
        'success', true,
        'message', 'Workspace initialized successfully',
        'company_id', v_company_id,
        'branch_id', v_branch_id,
        'role_id', v_owner_role_id,
        'user_id', v_user_id,
        'plan_id', v_plan_id,
        'plan_name', v_plan_name
    );

EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object(
        'success', false,
        'error', SQLERRM,
        'detail', SQLSTATE
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.onboard_company_workspace(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.onboard_company_workspace(jsonb) TO authenticated, postgres, service_role;

COMMIT;
