-- =============================================================================
-- Migration: 20261231000002_usage_counters_sync_and_session_priority.sql
-- Purpose:
--   1. Automatically keep platform.usage_counters (`plan_id`, `max_limit`)
--      synchronized whenever shared.companies.plan_id changes (upgrades/downgrades).
--   2. Backfill any existing companies whose usage_counters drifted from companies.plan_id.
--   3. Prioritize 'active' (and active trial/past_due) subscriptions over future-dated
--      'authenticated' downgrade mandates or abandoned 'created' rows inside
--      shared.get_session_context() and shared.check_subscription(uuid).
-- =============================================================================

-- 1. Usage Counters Sync Helper
CREATE OR REPLACE FUNCTION platform.sync_company_usage_counters(
    p_company_id uuid,
    p_plan_id    uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_main_branch_id uuid;
    v_now            timestamptz := NOW();
BEGIN
    IF p_company_id IS NULL OR p_plan_id IS NULL THEN
        RETURN;
    END IF;

    -- Update existing counters to reflect the new plan_id and its limits
    -- (Preserves current_count; sets max_limit = NULL when the new plan has no ceiling, e.g., PRO unlimited staff)
    UPDATE platform.usage_counters uc
    SET plan_id    = p_plan_id,
        max_limit  = (
            SELECT pl.limit_value
            FROM platform.plan_limits pl
            WHERE pl.plan_id   = p_plan_id
              AND pl.limit_key = uc.limit_key
            LIMIT 1
        ),
        updated_at = v_now
    WHERE uc.company_id = p_company_id
      AND (
          uc.plan_id IS DISTINCT FROM p_plan_id
          OR uc.max_limit IS DISTINCT FROM (
              SELECT pl.limit_value
              FROM platform.plan_limits pl
              WHERE pl.plan_id   = p_plan_id
                AND pl.limit_key = uc.limit_key
              LIMIT 1
          )
      );

    -- Find a representative branch for newly inserted counter rows if needed
    SELECT branch_id INTO v_main_branch_id
    FROM shared.branches
    WHERE company_id = p_company_id
      AND status <> 'deleted'
    ORDER BY created_at ASC
    LIMIT 1;

    -- Ensure every limit_key configured on the target plan exists in usage_counters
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
        p_company_id,
        v_main_branch_id,
        p_plan_id,
        pl.limit_key,
        CASE pl.limit_key
            WHEN 'max_branches' THEN COALESCE((
                SELECT COUNT(*)::bigint FROM shared.branches
                WHERE company_id = p_company_id AND status <> 'deleted'
            ), 1)
            WHEN 'max_users' THEN COALESCE((
                SELECT COUNT(*)::bigint FROM shared.users
                WHERE company_id = p_company_id AND status <> 'deleted'
            ), 1)
            WHEN 'max_staff' THEN COALESCE((
                SELECT COUNT(*)::bigint FROM app.staff
                WHERE company_id = p_company_id AND status <> 'deleted'
            ), 0)
            ELSE 0
        END AS current_count,
        pl.limit_value AS max_limit,
        v_now,
        v_now
    FROM platform.plan_limits pl
    WHERE pl.plan_id = p_plan_id
      AND pl.limit_key IS NOT NULL
      AND NOT EXISTS (
          SELECT 1
          FROM platform.usage_counters uc
          WHERE uc.company_id = p_company_id
            AND uc.limit_key  = pl.limit_key
      );
END;
$function$;

REVOKE ALL ON FUNCTION platform.sync_company_usage_counters(uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION platform.sync_company_usage_counters(uuid, uuid) TO service_role;

-- 2. Trigger Function & Trigger on shared.companies.plan_id
CREATE OR REPLACE FUNCTION platform.trg_fn_companies_sync_usage_counters()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
BEGIN
    IF NEW.plan_id IS NOT NULL AND NEW.plan_id IS DISTINCT FROM OLD.plan_id THEN
        PERFORM platform.sync_company_usage_counters(NEW.company_id, NEW.plan_id);
    END IF;
    RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION platform.trg_fn_companies_sync_usage_counters() FROM PUBLIC;

DROP TRIGGER IF EXISTS trg_companies_sync_usage_counters ON shared.companies;
CREATE TRIGGER trg_companies_sync_usage_counters
AFTER UPDATE OF plan_id ON shared.companies
FOR EACH ROW
WHEN (NEW.plan_id IS NOT NULL AND NEW.plan_id IS DISTINCT FROM OLD.plan_id)
EXECUTE FUNCTION platform.trg_fn_companies_sync_usage_counters();

-- 3. Backfill usage_counters for all existing companies so current plans match
DO $$
DECLARE
    v_comp record;
BEGIN
    FOR v_comp IN
        SELECT company_id, plan_id
        FROM shared.companies
        WHERE plan_id IS NOT NULL
    LOOP
        PERFORM platform.sync_company_usage_counters(v_comp.company_id, v_comp.plan_id);
    END LOOP;
END;
$$;

-- 4. Update shared.check_subscription(uuid) so an active subscription takes precedence
--    over future-dated 'authenticated' downgrade mandates or in-progress 'created' rows.
CREATE OR REPLACE FUNCTION shared.check_subscription(p_company_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_role text := auth.role();
    v_sub  record;
BEGIN
    -- service_role always bypasses subscription gate
    IF v_role = 'service_role' THEN
        RETURN;
    END IF;

    -- Fetch authoritative effective subscription row for this company
    SELECT
        status,
        is_trial,
        current_period_end_at,
        trial_end_at,
        grace_period_end_at
    INTO v_sub
    FROM platform.subscriptions
    WHERE company_id = p_company_id
    ORDER BY
        CASE
            WHEN LOWER(COALESCE(status, '')) = 'active' THEN 0
            WHEN LOWER(COALESCE(status, '')) IN ('trial', 'past_due', 'pending') THEN 1
            WHEN LOWER(COALESCE(status, '')) = 'authenticated'
                 AND COALESCE(metadata->>'flow_type', '') <> 'downgrade_checkout' THEN 2
            WHEN LOWER(COALESCE(status, '')) = 'authenticated' THEN 3
            WHEN LOWER(COALESCE(status, '')) IN ('paused', 'halted') THEN 4
            WHEN LOWER(COALESCE(status, '')) = 'cancelled' THEN 5
            ELSE 6
        END ASC,
        created_at DESC
    LIMIT 1;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'SUBSCRIPTION_EXPIRED: No subscription record found for company.'
            USING ERRCODE = 'P0001';
    END IF;

    IF NOT shared.is_subscription_active(
        v_sub.status,
        v_sub.is_trial,
        v_sub.current_period_end_at,
        v_sub.trial_end_at,
        v_sub.grace_period_end_at
    ) THEN
        RAISE EXCEPTION 'SUBSCRIPTION_EXPIRED: Subscription is not active. Status: %', v_sub.status
            USING ERRCODE = 'P0001';
    END IF;
END;
$function$;

-- 5. Update shared.get_session_context() with the same subscription priority ordering
CREATE OR REPLACE FUNCTION shared.get_session_context()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_uid             uuid := auth.uid();
    v_user            record;
    v_company         record;
    v_sub             record;
    v_has_sub         boolean := false;
    v_perm_text       text;
    v_perm_arr        jsonb;
    v_feature_text    text;
    v_feature_arr     jsonb;
    v_limits          jsonb;
    v_usage           jsonb;
    v_access_level    text;
    v_now             timestamptz := NOW();
    v_effective_end   timestamptz;
    v_days_remaining  integer;
    v_is_expiring     boolean;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'UNAUTHENTICATED: No session found.';
    END IF;

    -- 1. Load user record
    SELECT * INTO v_user
    FROM shared.users
    WHERE user_id = v_uid
      AND status  = 'active'
    LIMIT 1;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'UNAUTHENTICATED: User record not found or inactive.';
    END IF;

    -- 2. Load company record
    SELECT * INTO v_company
    FROM shared.companies
    WHERE company_id = v_user.company_id
    LIMIT 1;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'UNAUTHENTICATED: Company record not found.';
    END IF;

    -- 3. Load effective subscription row (active takes priority over future-dated downgrade mandates)
    SELECT
        status,
        is_trial,
        current_period_end_at,
        trial_end_at,
        grace_period_end_at,
        plan_name,
        billing_cycle,
        auto_renew,
        cancel_at_cycle_end,
        billing_amount_minor,
        next_billing_at,
        razorpay_subscription_id
    INTO v_sub
    FROM platform.subscriptions
    WHERE company_id = v_user.company_id
    ORDER BY
        CASE
            WHEN LOWER(COALESCE(status, '')) = 'active' THEN 0
            WHEN LOWER(COALESCE(status, '')) IN ('trial', 'past_due', 'pending') THEN 1
            WHEN LOWER(COALESCE(status, '')) = 'authenticated'
                 AND COALESCE(metadata->>'flow_type', '') <> 'downgrade_checkout' THEN 2
            WHEN LOWER(COALESCE(status, '')) = 'authenticated' THEN 3
            WHEN LOWER(COALESCE(status, '')) IN ('paused', 'halted') THEN 4
            WHEN LOWER(COALESCE(status, '')) = 'cancelled' THEN 5
            ELSE 6
        END ASC,
        created_at DESC
    LIMIT 1;
    v_has_sub := FOUND;

    -- Compute access_level using Gate 1 logic
    IF NOT v_has_sub THEN
        v_access_level := 'read-only';
    ELSIF shared.is_subscription_active(
        v_sub.status,
        v_sub.is_trial,
        v_sub.current_period_end_at,
        v_sub.trial_end_at,
        v_sub.grace_period_end_at
    ) THEN
        v_access_level := 'full';
    ELSE
        v_access_level := 'read-only';
    END IF;

    -- Compute days remaining
    IF v_has_sub THEN
        IF COALESCE(v_sub.is_trial, false) THEN
            v_effective_end := COALESCE(v_sub.trial_end_at, v_sub.current_period_end_at);
        ELSE
            v_effective_end := COALESCE(v_sub.current_period_end_at, v_sub.trial_end_at);
        END IF;
    END IF;

    IF v_effective_end IS NOT NULL AND v_effective_end > v_now THEN
        v_days_remaining := GREATEST(0, CEIL(EXTRACT(EPOCH FROM (v_effective_end - v_now)) / 86400))::integer;
    ELSE
        v_days_remaining := 0;
    END IF;

    v_is_expiring := (v_days_remaining > 0 AND v_days_remaining <= 5);

    -- 4. Load role permissions
    IF LOWER(COALESCE(v_user.role_name, '')) IN ('owner', 'super_admin') THEN
        v_perm_arr := '["ALL"]'::jsonb;
    ELSE
        SELECT permission_key INTO v_perm_text
        FROM shared.role_permissions
        WHERE role_id    = v_user.role_id
          AND company_id = v_user.company_id
          AND LOWER(COALESCE(status, '')) = 'active'
        LIMIT 1;

        IF v_perm_text IS NOT NULL THEN
            BEGIN
                v_perm_arr := v_perm_text::jsonb;
            EXCEPTION WHEN OTHERS THEN
                v_perm_arr := '[]'::jsonb;
            END;
        ELSE
            v_perm_arr := '[]'::jsonb;
        END IF;
    END IF;

    -- 5. Load plan features
    IF v_company.plan_id IS NOT NULL THEN
        SELECT feature_key INTO v_feature_text
        FROM platform.plan_features
        WHERE plan_id = v_company.plan_id
        LIMIT 1;

        IF v_feature_text IS NOT NULL THEN
            BEGIN
                v_feature_arr := v_feature_text::jsonb;
            EXCEPTION WHEN OTHERS THEN
                v_feature_arr := '[]'::jsonb;
            END;
        ELSE
            v_feature_arr := '[]'::jsonb;
        END IF;
    ELSE
        v_feature_arr := '[]'::jsonb;
    END IF;

    -- 6. Load plan limits
    IF v_company.plan_id IS NOT NULL THEN
        SELECT jsonb_object_agg(limit_key, limit_value) INTO v_limits
        FROM platform.plan_limits
        WHERE plan_id = v_company.plan_id
          AND limit_key IN ('max_branches', 'max_users', 'max_staff');
    END IF;
    v_limits := COALESCE(v_limits, '{}'::jsonb);

    -- 7. Load current usage (column is limit_key, not metric_key)
    SELECT jsonb_object_agg(limit_key, current_count) INTO v_usage
    FROM platform.usage_counters
    WHERE company_id = v_user.company_id
      AND limit_key IN ('max_branches', 'max_users', 'max_staff');
    v_usage := COALESCE(v_usage, '{}'::jsonb);

    -- 8. Build and return the context blob
    RETURN jsonb_build_object(
        'user', jsonb_build_object(
            'user_id',   v_user.user_id,
            'name',      v_user.name,
            'email',     v_user.email,
            'role_name', v_user.role_name,
            'role_id',   v_user.role_id,
            'branch_id', v_user.branch_id,
            'status',    v_user.status
        ),
        'company', jsonb_build_object(
            'company_id',   v_company.company_id,
            'company_name', COALESCE(v_company.display_name, v_company.company_name),
            'plan_id',      v_company.plan_id,
            'plan_name',    COALESCE(v_sub.plan_name, v_company.plan_name, 'Standard'),
            'status',       v_company.status
        ),
        'subscription', CASE WHEN NOT v_has_sub THEN
            jsonb_build_object(
                'access_level', 'read-only',
                'status', 'none',
                'is_trial', false,
                'days_remaining', 0,
                'is_expiring_soon', false
            )
        ELSE
            jsonb_build_object(
                'access_level',             v_access_level,
                'status',                   v_sub.status,
                'is_trial',                 COALESCE(v_sub.is_trial, false),
                'current_period_end_at',    v_sub.current_period_end_at,
                'trial_end_at',             v_sub.trial_end_at,
                'grace_period_end_at',      v_sub.grace_period_end_at,
                'days_remaining',           v_days_remaining,
                'is_expiring_soon',         v_is_expiring,
                'plan_name',                v_sub.plan_name,
                'billing_cycle',            v_sub.billing_cycle,
                'auto_renew',               COALESCE(v_sub.auto_renew, true),
                'cancel_at_cycle_end',      COALESCE(v_sub.cancel_at_cycle_end, false),
                'next_billing_at',          v_sub.next_billing_at,
                'razorpay_subscription_id', v_sub.razorpay_subscription_id
            )
        END,
        'permissions',    v_perm_arr,
        'plan_features',  v_feature_arr,
        'plan_limits',    v_limits,
        'usage',          v_usage
    );
END;
$function$;
