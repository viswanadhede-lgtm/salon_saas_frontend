-- Migration: 20261129000001_fix_pos_refund_positive_amounts
-- Purpose:   Remove negative sign (-1 *) from refund amount columns in
--            process_pos_refund_atomic. All amounts are now stored as POSITIVE
--            values. Refund rows are distinguished by:
--              • app.sales_for_business_transactions: refund_reference_id IS NOT NULL
--                AND payment_status = 'refunded'
--              • app.business_transactions: status = 'refunded'
--                AND reference_type = 'product'
-- Affected columns (previously stored as negative, now positive):
--   sales_for_business_transactions: total_quantity, total_price,
--                                    discount_amount, final_amount
--   business_transactions:           amount, discount_amount, final_amount
-- Impact audit: get_analytics_overview already uses ABS() on refund rows — safe.
--               get_product_sales_report queries app.sales status column — unaffected.
--               All frontend consumers display values or use CASE WHEN status checks.

-- Unlock, replace, re-lock
SELECT protection.unlock_object(
    'process_pos_refund_atomic',
    'Fix: store refund amounts as positive values, distinguish by payment_status/refund_reference_id'
);

CREATE OR REPLACE FUNCTION app.process_pos_refund_atomic(
    p_original_sale_id uuid,
    p_refund_sale_id   uuid,
    p_company_id       uuid,
    p_branch_id        uuid,
    p_customer_id      uuid    DEFAULT NULL::uuid,
    p_customer_name    text    DEFAULT 'Walk-in'::text,
    p_customer_phone   text    DEFAULT NULL::text,
    p_payment_method   text    DEFAULT 'cash'::text,
    p_staff_id         uuid    DEFAULT NULL::uuid,
    p_staff_name       text    DEFAULT 'System'::text,
    p_refund_reason    text    DEFAULT ''::text,
    p_items            jsonb   DEFAULT '[]'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_val_result            jsonb;
    v_total_returned_gross  numeric := 0;
    v_discount_to_reverse   numeric := 0;
    v_final_refund_payable  numeric := 0;
    v_total_quantity        bigint  := 0;
    v_target_branch_id      uuid;
    v_customer_id           uuid;
    v_customer_name         text;
    v_customer_phone        text;
    v_discount_type         text;
    v_discount_name         text;
    v_resolved_staff_id     uuid;
    v_resolved_staff_name   text    := 'System';
    v_item                  jsonb;
    v_product_ids           uuid[]  := ARRAY[]::uuid[];
    v_product_names         text[]  := ARRAY[]::text[];
    v_category_ids          uuid[]  := ARRAY[]::uuid[];
    v_category_names        text[]  := ARRAY[]::text[];
BEGIN
    -- =========================================================================
    -- SECTION 1: SECURITY, TENANT BOUNDARY & AUTHORIZATION GATES
    -- =========================================================================

    IF p_company_id IS NULL THEN RAISE EXCEPTION 'company_id is mandatory'; END IF;
    IF p_original_sale_id IS NULL THEN RAISE EXCEPTION 'Original sale ID is required'; END IF;
    IF p_refund_sale_id IS NULL THEN RAISE EXCEPTION 'Refund reference ID is required'; END IF;
    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
        RAISE EXCEPTION 'At least one refund item is required';
    END IF;

    -- Duplicate refund reference check
    IF EXISTS (SELECT 1 FROM app.sales WHERE refund_reference_id = p_refund_sale_id)
    OR EXISTS (SELECT 1 FROM app.sales_for_business_transactions WHERE refund_reference_id = p_refund_sale_id)
    OR EXISTS (SELECT 1 FROM app.business_transactions WHERE reference_id = p_refund_sale_id AND reference_type = 'product')
    THEN
        RAISE EXCEPTION 'This refund reference has already been used: %', p_refund_sale_id;
    END IF;

    -- Strict Payment Method Validation
    p_payment_method := LOWER(COALESCE(TRIM(p_payment_method), ''));
    IF p_payment_method NOT IN ('cash', 'upi', 'card') THEN
        RAISE EXCEPTION 'Invalid payment method: "%". Supported methods are cash, upi, card.', p_payment_method;
    END IF;

    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Caller does not have permission to access company % or branch %',
            p_company_id, p_branch_id;
    END IF;

    PERFORM shared.check_subscription(p_company_id);
    PERFORM shared.check_permission(p_company_id, 'pos_issue_refund');
    PERFORM shared.check_plan_feature(p_company_id, 'pos_system');

    -- =========================================================================
    -- SECTION 2: CORE POS REFUND SETTLEMENT (The 5 Steps)
    -- =========================================================================

    -- Staff Identity Resolution
    IF auth.uid() IS NOT NULL THEN v_resolved_staff_id := auth.uid();
    ELSE v_resolved_staff_id := p_staff_id; END IF;

    IF v_resolved_staff_id IS NOT NULL THEN
        SELECT staff_name INTO v_resolved_staff_name FROM app.staff
        WHERE staff_id = v_resolved_staff_id AND company_id = p_company_id
          AND (p_branch_id IS NULL OR branch_id IS NULL OR branch_id = p_branch_id)
          AND LOWER(COALESCE(status, 'active')) = 'active';

        IF v_resolved_staff_name IS NULL THEN
            SELECT name INTO v_resolved_staff_name FROM shared.users
            WHERE user_id = v_resolved_staff_id AND company_id = p_company_id
              AND (p_branch_id IS NULL OR branch_id IS NULL OR branch_id = p_branch_id)
              AND LOWER(COALESCE(status, 'active')) = 'active';
        END IF;

        IF v_resolved_staff_name IS NULL THEN
            RAISE EXCEPTION 'Staff % is not authorized or active for branch % in company %',
                v_resolved_staff_id, p_branch_id, p_company_id;
        END IF;
    ELSE
        v_resolved_staff_name := 'System';
    END IF;

    -- ── Step 1: Validate refund via app.validate_pos_refund ──────────────────
    v_val_result := app.validate_pos_refund(
        p_company_id       => p_company_id,
        p_branch_id        => p_branch_id,
        p_original_sale_id => p_original_sale_id,
        p_items            => p_items
    );

    IF NOT COALESCE((v_val_result->>'valid')::boolean, false) THEN
        RAISE EXCEPTION 'Refund validation failed: %',
            COALESCE(v_val_result->>'reason', 'Invalid refund request');
    END IF;

    v_total_returned_gross := (v_val_result->>'gross_returned')::numeric;
    v_discount_to_reverse  := (v_val_result->>'discount_reversed')::numeric;
    v_final_refund_payable := (v_val_result->>'final_refund_payable')::numeric;
    v_total_quantity       := (v_val_result->>'total_quantity')::bigint;
    v_target_branch_id     := COALESCE(p_branch_id, NULLIF(v_val_result->'original_summary'->>'branch_id', '')::uuid);
    v_customer_id          := COALESCE(p_customer_id, NULLIF(v_val_result->'original_summary'->>'customer_id', '')::uuid);
    v_customer_name        := COALESCE(NULLIF(TRIM(p_customer_name), ''), v_val_result->'original_summary'->>'customer_name', 'Walk-in');
    v_customer_phone       := COALESCE(p_customer_phone, v_val_result->'original_summary'->>'customer_phone');
    v_discount_type        := v_val_result->'original_summary'->>'discount_type';
    v_discount_name        := v_val_result->'original_summary'->>'discount_name';

    -- ── Step 2: Insert refund line items into app.sales + restore stock ──────
    FOR v_item IN SELECT value FROM jsonb_array_elements(v_val_result->'validated_items')
    LOOP
        INSERT INTO app.sales (
            sale_id, branch_id, company_id, product_id, product_name,
            category_id, category_name, customer_id, customer_name, customer_phone,
            quantity, price, total_amount, payment_method, status,
            staff_id, staff_name, return_reason, refund_reference_id, original_item_id,
            created_at, updated_at
        ) VALUES (
            p_original_sale_id, v_target_branch_id, p_company_id,
            (v_item->>'product_id')::uuid, v_item->>'product_name',
            NULLIF(v_item->>'category_id', '')::uuid, v_item->>'category_name',
            v_customer_id, v_customer_name, v_customer_phone,
            (v_item->>'return_qty')::bigint,
            (v_item->>'price')::numeric,
            (v_item->>'line_total')::numeric,
            p_payment_method, 'refunded',
            v_resolved_staff_id, v_resolved_staff_name,
            NULLIF(TRIM(p_refund_reason), ''),
            p_refund_sale_id,
            (v_item->>'item_id')::uuid,
            NOW(), NOW()
        );

        -- Restore inventory stock
        UPDATE app.products
        SET stock_quantity = stock_quantity + (v_item->>'return_qty')::bigint,
            updated_at = NOW()
        WHERE product_id = (v_item->>'product_id')::uuid AND company_id = p_company_id;

        v_product_ids   := array_append(v_product_ids, (v_item->>'product_id')::uuid);
        v_product_names := array_append(v_product_names, v_item->>'product_name');
        IF NULLIF(v_item->>'category_id', '') IS NOT NULL THEN
            v_category_ids := array_append(v_category_ids, (v_item->>'category_id')::uuid);
        END IF;
        IF NULLIF(v_item->>'category_name', '') IS NOT NULL THEN
            v_category_names := array_append(v_category_names, v_item->>'category_name');
        END IF;
    END LOOP;

    -- ── Step 3: Insert summary row into app.sales_for_business_transactions ──
    -- All amounts stored as POSITIVE. Refund identity: refund_reference_id IS NOT NULL
    --                                                   AND payment_status = 'refunded'
    INSERT INTO app.sales_for_business_transactions (
        company_id, branch_id, sale_id, refund_reference_id,
        product_ids, product_names, category_ids, category_names,
        customer_id, customer_name, customer_phone,
        total_quantity, total_price, payment_method, payment_status,
        staff_id, staff_name, discount_type, discount_name,
        discount_amount, final_amount, created_at, updated_at
    ) VALUES (
        p_company_id, v_target_branch_id,
        p_original_sale_id, p_refund_sale_id,
        v_product_ids, v_product_names, v_category_ids, v_category_names,
        v_customer_id, v_customer_name, v_customer_phone,
        v_total_quantity,         -- positive
        v_total_returned_gross,   -- positive
        p_payment_method, 'refunded',
        v_resolved_staff_id, v_resolved_staff_name,
        NULLIF(v_discount_type, ''), NULLIF(v_discount_name, ''),
        v_discount_to_reverse,    -- positive
        v_final_refund_payable,   -- positive
        NOW(), NOW()
    );

    -- ── Step 4: Insert ledger row into app.business_transactions ─────────────
    -- All amounts stored as POSITIVE. Refund identity: status = 'refunded'
    --                                                   AND reference_type = 'product'
    INSERT INTO app.business_transactions (
        company_id, branch_id, reference_id, reference_type,
        amount, currency, payment_method, status, notes,
        created_by, created_by_user_name, paid_at, created_at,
        discount_type, discount_name, discount_amount, final_amount
    ) VALUES (
        p_company_id, v_target_branch_id,
        p_refund_sale_id, 'product',
        v_final_refund_payable,   -- positive
        'INR', p_payment_method, 'refunded',
        format('POS Refund against Sale %s (%s items returned)', p_original_sale_id, v_total_quantity),
        v_resolved_staff_id, v_resolved_staff_name,
        NOW(), NOW(),
        NULLIF(v_discount_type, ''), NULLIF(v_discount_name, ''),
        v_discount_to_reverse,    -- positive
        v_final_refund_payable    -- positive
    );

    -- ── Step 5: Update discount_usages reversal audit ─────────────────────────
    IF v_discount_to_reverse > 0 THEN
        UPDATE app.discount_usages
        SET reversal_amount = COALESCE(reversal_amount, 0) + v_discount_to_reverse,
            status          = 'reversed',
            updated_at      = NOW()
        WHERE reference_id = p_original_sale_id AND company_id = p_company_id;
    END IF;

    RETURN jsonb_build_object(
        'success',             true,
        'refund_sale_id',      p_refund_sale_id,
        'original_sale_id',    p_original_sale_id,
        'gross_refund_amount', v_total_returned_gross,
        'discount_reversed',   v_discount_to_reverse,
        'net_refund_payable',  v_final_refund_payable,
        'total_quantity',      v_total_quantity,
        'payment_method',      p_payment_method,
        'staff_id',            v_resolved_staff_id,
        'staff_name',          v_resolved_staff_name
    );
END;
$function$;

SELECT protection.lock_object('process_pos_refund_atomic');
