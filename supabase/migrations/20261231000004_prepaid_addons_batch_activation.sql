-- =============================================================================
-- Migration: 20261231000004_prepaid_addons_batch_activation.sql
-- Purpose:
--   1. Support Choice 1 (Prepaid Fixed-Term Add-on Passes) with multi-addon
--      single-order checkout via Razorpay Orders.
--   2. Add platform.addon_orders to store server-verified order carts cleanly
--      without polluting platform.payments with abandoned checkout attempts.
--   3. Add audit/history columns to platform.subscription_add_ons.
--   4. Add base-subscription eligibility gate (>= 1 remaining active day):
--      platform.check_company_addon_eligibility(uuid) and tenant-safe wrapper
--      public.get_company_addon_eligibility(uuid).
--   5. Add atomic idempotent batch activation/extension RPC:
--      platform.activate_prepaid_addons_atomic(...) (service_role only).
--   6. Revoke client execution from stale legacy public.*_subscription_addon RPCs.
-- =============================================================================

-- 1. Create platform.addon_orders table
CREATE TABLE IF NOT EXISTS platform.addon_orders (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id          uuid NOT NULL REFERENCES shared.companies(company_id) ON DELETE RESTRICT,
    subscription_id     uuid NOT NULL REFERENCES platform.subscriptions(id) ON DELETE RESTRICT,
    user_id             uuid NOT NULL,
    razorpay_order_id   text NOT NULL UNIQUE,
    razorpay_payment_id text,
    amount_minor        bigint NOT NULL CHECK (amount_minor > 0),
    currency            text NOT NULL DEFAULT 'INR',
    status              text NOT NULL DEFAULT 'created'
        CHECK (status = ANY (ARRAY['created'::text, 'paid'::text, 'failed'::text])),
    items               jsonb NOT NULL,
    customer_name       text,
    customer_email      text,
    customer_phone      text,
    paid_at             timestamptz,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_addon_orders_company_created
    ON platform.addon_orders (company_id, created_at DESC);

ALTER TABLE platform.addon_orders ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS tenant_select_addon_orders ON platform.addon_orders;
CREATE POLICY tenant_select_addon_orders
    ON platform.addon_orders
    FOR SELECT
    TO authenticated
    USING (shared.verify_tenant_access(company_id, NULL::uuid));

GRANT SELECT ON platform.addon_orders TO authenticated;
GRANT ALL ON platform.addon_orders TO service_role;

-- 2. Extend platform.subscription_add_ons for prepaid pass auditing
ALTER TABLE platform.subscription_add_ons
    ADD COLUMN IF NOT EXISTS last_order_id text,
    ADD COLUMN IF NOT EXISTS last_payment_id text,
    ADD COLUMN IF NOT EXISTS total_duration_days integer,
    ADD COLUMN IF NOT EXISTS pass_history jsonb NOT NULL DEFAULT '[]'::jsonb;

GRANT SELECT ON platform.subscription_add_ons TO authenticated;
GRANT ALL ON platform.subscription_add_ons TO service_role;

-- 3. Canonical Eligibility Helper (>= 1 remaining active day on active/trial base plan)
CREATE OR REPLACE FUNCTION platform.check_company_addon_eligibility(p_company_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_now            timestamptz := NOW();
    v_sub            record;
    v_raw_status     text;
    v_is_trial       boolean;
    v_effective_end  timestamptz;
    v_remaining_secs numeric;
    v_remaining_days integer := 0;
BEGIN
    IF p_company_id IS NULL THEN
        RETURN jsonb_build_object(
            'eligible', false,
            'reason', 'COMPANY_ID_REQUIRED',
            'message', 'company_id is required.',
            'remaining_days', 0
        );
    END IF;

    SELECT
        s.id,
        s.company_id,
        s.plan_id,
        COALESCE(p.plan_name, s.plan_name, 'Subscription') AS plan_name,
        s.status,
        s.is_trial,
        s.billing_cycle,
        s.current_period_end_at,
        s.trial_end_at,
        s.cancel_at_cycle_end,
        s.auto_renew,
        s.metadata
    INTO v_sub
    FROM platform.subscriptions s
    LEFT JOIN platform.plans p ON p.plan_id = s.plan_id
    WHERE s.company_id = p_company_id
    ORDER BY
        CASE
            WHEN LOWER(COALESCE(s.status, '')) = 'active' THEN 0
            WHEN LOWER(COALESCE(s.status, '')) IN ('trial', 'past_due') THEN 1
            WHEN LOWER(COALESCE(s.status, '')) = 'pending' THEN 2
            WHEN LOWER(COALESCE(s.status, '')) = 'authenticated'
                 AND COALESCE(s.metadata->>'flow_type', '') NOT IN ('downgrade_checkout', 'cycle_change_checkout') THEN 3
            WHEN LOWER(COALESCE(s.status, '')) = 'cancelled' THEN 4
            ELSE 5
        END ASC,
        s.created_at DESC
    LIMIT 1;

    IF NOT FOUND THEN
        RETURN jsonb_build_object(
            'eligible', false,
            'reason', 'NO_SUBSCRIPTION',
            'message', 'An active base subscription with at least 1 remaining day is required to purchase add-ons.',
            'remaining_days', 0
        );
    END IF;

    v_raw_status := LOWER(TRIM(COALESCE(v_sub.status, '')));
    v_is_trial := COALESCE(v_sub.is_trial, false) OR v_raw_status = 'trial';

    IF v_is_trial THEN
        v_effective_end := COALESCE(v_sub.trial_end_at, v_sub.current_period_end_at);
    ELSE
        v_effective_end := COALESCE(v_sub.current_period_end_at, v_sub.trial_end_at);
    END IF;

    IF v_effective_end IS NOT NULL AND v_effective_end > v_now THEN
        v_remaining_secs := EXTRACT(EPOCH FROM (v_effective_end - v_now));
        v_remaining_days := FLOOR(v_remaining_secs / 86400)::integer;
    ELSE
        v_remaining_days := 0;
    END IF;

    IF v_raw_status NOT IN ('active', 'trial', 'past_due') THEN
        RETURN jsonb_build_object(
            'eligible', false,
            'reason', 'SUBSCRIPTION_NOT_ACTIVE',
            'message', 'Your base subscription is not active. Please activate or renew a plan first.',
            'subscription_id', v_sub.id,
            'plan_id', v_sub.plan_id,
            'plan_name', v_sub.plan_name,
            'status', v_sub.status,
            'is_trial', v_is_trial,
            'billing_cycle', v_sub.billing_cycle,
            'effective_end_at', v_effective_end,
            'remaining_days', v_remaining_days
        );
    END IF;

    IF v_effective_end IS NULL OR v_effective_end < (v_now + interval '1 day') THEN
        RETURN jsonb_build_object(
            'eligible', false,
            'reason', 'LESS_THAN_ONE_DAY_REMAINING',
            'message', 'At least 1 remaining active day is required on your base subscription to purchase or extend add-ons.',
            'subscription_id', v_sub.id,
            'plan_id', v_sub.plan_id,
            'plan_name', v_sub.plan_name,
            'status', v_sub.status,
            'is_trial', v_is_trial,
            'billing_cycle', v_sub.billing_cycle,
            'effective_end_at', v_effective_end,
            'remaining_days', v_remaining_days
        );
    END IF;

    RETURN jsonb_build_object(
        'eligible', true,
        'reason', 'OK',
        'message', 'Eligible to purchase or extend add-ons.',
        'subscription_id', v_sub.id,
        'plan_id', v_sub.plan_id,
        'plan_name', v_sub.plan_name,
        'status', v_sub.status,
        'is_trial', v_is_trial,
        'billing_cycle', v_sub.billing_cycle,
        'effective_end_at', v_effective_end,
        'remaining_days', v_remaining_days
    );
END;
$function$;

REVOKE ALL ON FUNCTION platform.check_company_addon_eligibility(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION platform.check_company_addon_eligibility(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.get_company_addon_eligibility(p_company_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
BEGIN
    IF NOT shared.verify_tenant_access(p_company_id, NULL) THEN
        RAISE EXCEPTION 'Access denied: Invalid company context.';
    END IF;

    RETURN platform.check_company_addon_eligibility(p_company_id);
END;
$function$;

REVOKE ALL ON FUNCTION public.get_company_addon_eligibility(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_company_addon_eligibility(uuid) TO authenticated, service_role;

-- 4. Atomic Idempotent Multi-Addon Prepaid Activation & Extension RPC
CREATE OR REPLACE FUNCTION platform.activate_prepaid_addons_atomic(
    p_company_id      uuid,
    p_subscription_id uuid,
    p_order_id        text,
    p_payment_id      text,
    p_amount_minor    bigint,
    p_currency        text DEFAULT 'INR',
    p_payment_method  text DEFAULT 'online',
    p_items           jsonb DEFAULT '[]'::jsonb,
    p_customer_name   text DEFAULT NULL,
    p_customer_email  text DEFAULT NULL,
    p_customer_phone  text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_now                timestamptz := NOW();
    v_currency           text := UPPER(COALESCE(NULLIF(TRIM(p_currency), ''), 'INR'));
    v_payment_method     text := COALESCE(NULLIF(TRIM(p_payment_method), ''), 'online');
    v_existing_payment   uuid;
    v_order_paid_status  text;
    v_payment_row_id     uuid;
    v_item               jsonb;
    v_addon_id           uuid;
    v_addon_name         text;
    v_cycle              text;
    v_billing_interval   text;
    v_duration_days      integer;
    v_price_rupees       numeric;
    v_item_amount_minor  bigint;
    v_existing_addon     record;
    v_sub_addon_id       uuid;
    v_prev_end           timestamptz;
    v_new_start          timestamptz;
    v_new_end            timestamptz;
    v_action             text;
    v_history_entry      jsonb;
    v_enriched_items     jsonb := '[]'::jsonb;
BEGIN
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is required.';
    END IF;
    IF p_subscription_id IS NULL THEN
        RAISE EXCEPTION 'subscription_id is required.';
    END IF;
    IF p_order_id IS NULL OR TRIM(p_order_id) = '' THEN
        RAISE EXCEPTION 'order_id is required.';
    END IF;
    IF p_payment_id IS NULL OR TRIM(p_payment_id) = '' THEN
        RAISE EXCEPTION 'payment_id is required.';
    END IF;
    IF p_amount_minor IS NULL OR p_amount_minor <= 0 THEN
        RAISE EXCEPTION 'amount_minor must be positive.';
    END IF;
    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'items array must not be empty.';
    END IF;

    -- Prevent concurrent frontend verify + webhook race for the same payment/order
    PERFORM pg_advisory_xact_lock(hashtext('addon_pay_' || p_payment_id));
    PERFORM pg_advisory_xact_lock(hashtext('addon_ord_' || p_order_id));

    -- Idempotency check 1: Payment already recorded
    SELECT id INTO v_existing_payment
    FROM platform.payments
    WHERE razorpay_payment_id = p_payment_id
    LIMIT 1;

    IF v_existing_payment IS NOT NULL THEN
        UPDATE platform.addon_orders
        SET
            status = 'paid',
            razorpay_payment_id = COALESCE(razorpay_payment_id, p_payment_id),
            paid_at = COALESCE(paid_at, v_now),
            updated_at = v_now
        WHERE razorpay_order_id = p_order_id
          AND status <> 'paid';

        RETURN jsonb_build_object(
            'success', true,
            'already_processed', true,
            'payment_row_id', v_existing_payment,
            'message', 'Payment already processed.'
        );
    END IF;

    -- Idempotency check 2: Order already marked paid
    SELECT status, razorpay_payment_id
    INTO v_order_paid_status, v_existing_payment
    FROM platform.addon_orders
    WHERE razorpay_order_id = p_order_id
    LIMIT 1;

    IF v_order_paid_status = 'paid' THEN
        SELECT id INTO v_payment_row_id
        FROM platform.payments
        WHERE razorpay_order_id = p_order_id
          AND status = 'captured'
        LIMIT 1;

        RETURN jsonb_build_object(
            'success', true,
            'already_processed', true,
            'payment_row_id', v_payment_row_id,
            'message', 'Order already marked paid.'
        );
    END IF;

    -- Activate or extend each add-on in the prepaid batch
    FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
    LOOP
        v_addon_id := (v_item->>'addon_id')::uuid;
        v_addon_name := COALESCE(NULLIF(TRIM(v_item->>'addon_name'), ''), 'Add-on');
        v_cycle := LOWER(COALESCE(NULLIF(TRIM(v_item->>'billing_cycle'), ''), 'monthly'));
        IF v_cycle IN ('annual', 'yearly') THEN
            v_cycle := 'yearly';
            v_billing_interval := 'year';
        ELSE
            v_cycle := 'monthly';
            v_billing_interval := 'month';
        END IF;

        v_duration_days := GREATEST(
            COALESCE((v_item->>'duration_days')::integer, CASE WHEN v_billing_interval = 'year' THEN 365 ELSE 30 END),
            1
        );
        v_item_amount_minor := COALESCE((v_item->>'amount_minor')::bigint, 0);
        v_price_rupees := COALESCE((v_item->>'price_rupees')::numeric, (v_item_amount_minor::numeric / 100.0), 0);

        -- Lock latest active unexpired pass for this add-on if any
        SELECT
            sa.id,
            sa.started_at,
            sa.ended_at,
            sa.current_period_start,
            sa.total_duration_days,
            sa.pass_history
        INTO v_existing_addon
        FROM platform.subscription_add_ons sa
        WHERE sa.company_id = p_company_id
          AND sa.addon_id = v_addon_id
          AND LOWER(COALESCE(sa.status, '')) IN ('active', 'cancelling')
          AND sa.ended_at > v_now
        ORDER BY sa.ended_at DESC, sa.created_at DESC
        LIMIT 1
        FOR UPDATE;

        IF FOUND THEN
            -- Mark any duplicate lower-end active rows superseded cleanly
            UPDATE platform.subscription_add_ons
            SET status = 'superseded', updated_at = v_now
            WHERE company_id = p_company_id
              AND addon_id = v_addon_id
              AND id <> v_existing_addon.id
              AND LOWER(COALESCE(status, '')) IN ('active', 'cancelling');

            v_action := 'extend';
            v_prev_end := v_existing_addon.ended_at;
            v_new_start := COALESCE(v_existing_addon.started_at, v_now);
            v_new_end := v_existing_addon.ended_at + (v_duration_days || ' days')::interval;
            v_sub_addon_id := v_existing_addon.id;

            v_history_entry := jsonb_build_object(
                'action', 'extend',
                'order_id', p_order_id,
                'payment_id', p_payment_id,
                'billing_cycle', v_cycle,
                'duration_days', v_duration_days,
                'price_rupees', v_price_rupees,
                'previous_ended_at', v_prev_end,
                'new_ended_at', v_new_end,
                'purchased_at', v_now
            );

            UPDATE platform.subscription_add_ons
            SET
                subscription_id          = p_subscription_id::text,
                addon_name               = v_addon_name,
                price                    = v_price_rupees,
                status                   = 'active',
                started_at               = v_new_start,
                ended_at                 = v_new_end,
                billing_interval         = v_billing_interval,
                currency                 = v_currency,
                current_period_start     = COALESCE(v_existing_addon.current_period_start, v_new_start),
                current_period_end       = v_new_end,
                next_billing_at          = NULL,
                cancel_at_period_end     = true,
                cancelled_at             = NULL,
                provider_subscription_id = NULL,
                last_order_id            = p_order_id,
                last_payment_id          = p_payment_id,
                total_duration_days      = COALESCE(
                    v_existing_addon.total_duration_days,
                    GREATEST(CEIL(EXTRACT(EPOCH FROM (v_existing_addon.ended_at - v_new_start)) / 86400)::integer, 0)
                ) + v_duration_days,
                pass_history             = COALESCE(v_existing_addon.pass_history, '[]'::jsonb) || jsonb_build_array(v_history_entry),
                updated_at               = v_now
            WHERE id = v_sub_addon_id;
        ELSE
            -- Clean up any already-expired active/cancelling rows for this add-on
            UPDATE platform.subscription_add_ons
            SET status = 'expired', updated_at = v_now
            WHERE company_id = p_company_id
              AND addon_id = v_addon_id
              AND LOWER(COALESCE(status, '')) IN ('active', 'cancelling');

            v_action := 'activate';
            v_prev_end := NULL;
            v_new_start := v_now;
            v_new_end := v_now + (v_duration_days || ' days')::interval;
            v_sub_addon_id := gen_random_uuid();

            v_history_entry := jsonb_build_object(
                'action', 'activate',
                'order_id', p_order_id,
                'payment_id', p_payment_id,
                'billing_cycle', v_cycle,
                'duration_days', v_duration_days,
                'price_rupees', v_price_rupees,
                'previous_ended_at', NULL,
                'new_ended_at', v_new_end,
                'purchased_at', v_now
            );

            INSERT INTO platform.subscription_add_ons (
                id,
                subscription_id,
                company_id,
                addon_id,
                addon_name,
                price,
                status,
                started_at,
                ended_at,
                created_at,
                updated_at,
                billing_interval,
                currency,
                current_period_start,
                current_period_end,
                next_billing_at,
                cancel_at_period_end,
                cancelled_at,
                provider_subscription_id,
                last_order_id,
                last_payment_id,
                total_duration_days,
                pass_history
            ) VALUES (
                v_sub_addon_id,
                p_subscription_id::text,
                p_company_id,
                v_addon_id,
                v_addon_name,
                v_price_rupees,
                'active',
                v_new_start,
                v_new_end,
                v_now,
                v_now,
                v_billing_interval,
                v_currency,
                v_new_start,
                v_new_end,
                NULL,
                true,
                NULL,
                NULL,
                p_order_id,
                p_payment_id,
                v_duration_days,
                jsonb_build_array(v_history_entry)
            );
        END IF;

        v_enriched_items := v_enriched_items || jsonb_build_array(
            jsonb_build_object(
                'addon_id',              v_addon_id,
                'addon_name',            v_addon_name,
                'subscription_addon_id', v_sub_addon_id,
                'billing_cycle',         v_cycle,
                'billing_interval',      v_billing_interval,
                'duration_days',         v_duration_days,
                'price_rupees',          v_price_rupees,
                'amount_minor',          v_item_amount_minor,
                'action',                v_action,
                'previous_ended_at',     v_prev_end,
                'started_at',            v_new_start,
                'new_ended_at',          v_new_end
            )
        );
    END LOOP;

    -- Record single consolidated one-time payment ledger row in platform.payments
    INSERT INTO platform.payments (
        id,
        subscription_id,
        invoice_id,
        company_id,
        plan_id,
        razorpay_payment_id,
        razorpay_order_id,
        razorpay_invoice_id,
        razorpay_subscription_id,
        payment_type,
        attempt_number,
        amount_minor,
        currency,
        status,
        payment_method,
        captured_at,
        refunded_amount_minor,
        refund_status,
        customer_name,
        customer_email,
        customer_phone,
        metadata,
        created_at,
        updated_at
    ) VALUES (
        gen_random_uuid(),
        p_subscription_id,
        NULL,
        p_company_id,
        NULL,
        p_payment_id,
        p_order_id,
        NULL,
        NULL,
        'one_time',
        1,
        p_amount_minor,
        v_currency,
        'captured',
        v_payment_method,
        v_now,
        0,
        'none',
        p_customer_name,
        p_customer_email,
        p_customer_phone,
        jsonb_build_object(
            'type', 'addon_purchase',
            'mode', 'prepaid',
            'order_id', p_order_id,
            'addon_count', jsonb_array_length(v_enriched_items),
            'items', v_enriched_items
        ),
        v_now,
        v_now
    )
    RETURNING id INTO v_payment_row_id;

    -- Finalize platform.addon_orders if present
    UPDATE platform.addon_orders
    SET
        status              = 'paid',
        razorpay_payment_id = p_payment_id,
        paid_at             = v_now,
        updated_at          = v_now
    WHERE razorpay_order_id = p_order_id;

    RETURN jsonb_build_object(
        'success',           true,
        'already_processed', false,
        'payment_row_id',    v_payment_row_id,
        'items',             v_enriched_items
    );
END;
$function$;

REVOKE ALL ON FUNCTION platform.activate_prepaid_addons_atomic(
    uuid, uuid, text, text, bigint, text, text, jsonb, text, text, text
) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION platform.activate_prepaid_addons_atomic(
    uuid, uuid, text, text, bigint, text, text, jsonb, text, text, text
) TO service_role;

-- 5. Lock down broken legacy public.*_subscription_addon RPCs so no client can call them
REVOKE ALL ON FUNCTION public.activate_subscription_addon(
    uuid, text, uuid, text, numeric, bigint, text, text, text, text, text, text
) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.deactivate_subscription_addon(uuid, uuid)
    FROM PUBLIC, anon, authenticated;
