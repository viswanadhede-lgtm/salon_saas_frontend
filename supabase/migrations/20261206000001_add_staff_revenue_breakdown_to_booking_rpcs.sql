-- Migration: 20261206000001_add_staff_revenue_breakdown_to_booking_rpcs
-- Purpose:   Persist validated per-service staff_revenue_breakdown metadata from p_services
--            into app.bookings_for_business_transaction.staff_revenue_breakdown (jsonb array)
--            inside app.create_booking_atomic and app.update_booking_atomic.
-- Notes:     - Preserves exact signatures, return types, SECURITY DEFINER, owners, ACLs,
--              search_path, pricing, discount, payment, and refund rules.
--            - app.process_booking_payment_atomic & app.process_booking_refund_atomic are
--              intentionally untouched because they only update status/method/totals in-place.
--            - Pre-existing historical NULL rows remain untouched.

-- =============================================================================
-- 1. INTERNAL HELPER: Authoritative Server-Side Validation & Normalization
-- =============================================================================
CREATE OR REPLACE FUNCTION app._validate_and_build_staff_revenue_breakdown(
    p_company_id uuid,
    p_branch_id  uuid,
    p_services   jsonb,
    p_line_ids   uuid[],
    p_mode       text DEFAULT 'create'::text,
    p_booking_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_total_cnt        integer := 0;
    v_present_cnt      integer := 0;
    v_rec              record;
    v_pkg              record;
    v_db_svc_price     numeric;
    v_db_svc_status    text;
    v_db_pkg_name      text;
    v_db_pkg_price     numeric;
    v_hist_pkg_cents   bigint;
    v_expected_pct     numeric;
    v_result           jsonb;
BEGIN
    IF p_services IS NULL OR jsonb_typeof(p_services) <> 'array' THEN
        RAISE EXCEPTION 'p_services must be a JSON array.' USING ERRCODE = '22023';
    END IF;

    v_total_cnt := jsonb_array_length(p_services);
    IF v_total_cnt = 0 THEN
        RETURN NULL;
    END IF;

    IF p_line_ids IS NULL OR array_length(p_line_ids, 1) IS DISTINCT FROM v_total_cnt THEN
        RAISE EXCEPTION 'Internal booking line item count mismatch.' USING ERRCODE = 'P0001';
    END IF;

    -- Presence check: either omitted across all entries (legacy payload -> NULL)
    -- or present & valid across every entry in p_services.
    SELECT COUNT(*) FILTER (
        WHERE (elem ? 'staff_revenue_breakdown')
          AND elem->'staff_revenue_breakdown' IS NOT NULL
          AND elem->'staff_revenue_breakdown' <> 'null'::jsonb
    )::integer
    INTO v_present_cnt
    FROM jsonb_array_elements(p_services) AS elem;

    IF v_present_cnt = 0 THEN
        RETURN NULL;
    END IF;

    IF v_present_cnt <> v_total_cnt THEN
        RAISE EXCEPTION 'Partial staff_revenue_breakdown payload rejected: all service entries must include breakdown metadata.'
            USING ERRCODE = '22023';
    END IF;

    -- Step A: Validate row-level schema, tenant entity references, and standalone rules
    FOR v_rec IN
        SELECT
            t.ord::integer AS idx,
            NULLIF(t.elem->>'service_id', '')::uuid AS service_id,
            NULLIF(t.elem->>'package_id', '')::uuid AS package_id,
            NULLIF(t.elem->>'staff_id', '')::uuid AS staff_id,
            COALESCE(NULLIF(TRIM(t.elem->>'service_name'), ''), 'Service') AS service_name,
            COALESCE(NULLIF(TRIM(t.elem->>'staff_name'), ''), 'Unassigned') AS staff_name,
            COALESCE((t.elem->>'price')::numeric, 0) AS item_price,
            t.elem->'staff_revenue_breakdown' AS srb
        FROM jsonb_array_elements(p_services) WITH ORDINALITY AS t(elem, ord)
    LOOP
        IF jsonb_typeof(v_rec.srb) <> 'object' THEN
            RAISE EXCEPTION 'Service entry %: staff_revenue_breakdown must be a JSON object.', v_rec.idx USING ERRCODE = '22023';
        END IF;

        IF jsonb_typeof(v_rec.srb->'schema_version') <> 'number'
           OR (v_rec.srb->>'schema_version')::numeric <> 1 THEN
            RAISE EXCEPTION 'Service entry %: unsupported staff_revenue_breakdown schema_version.', v_rec.idx USING ERRCODE = '22023';
        END IF;

        IF v_rec.item_price < 0 THEN
            RAISE EXCEPTION 'Service entry %: negative service price is invalid.', v_rec.idx USING ERRCODE = '22023';
        END IF;

        IF v_rec.staff_id IS NULL OR NOT EXISTS (
            SELECT 1
            FROM app.staff st
            WHERE st.staff_id = v_rec.staff_id
              AND st.company_id = p_company_id
              AND (p_branch_id IS NULL OR st.branch_id IS NULL OR st.branch_id = p_branch_id)
              AND COALESCE(LOWER(TRIM(st.status)), 'active') <> 'deleted'
        ) THEN
            RAISE EXCEPTION 'Service entry %: valid staff assignment in company/branch is required for revenue attribution.', v_rec.idx
                USING ERRCODE = '22023';
        END IF;

        IF v_rec.service_id IS NULL THEN
            RAISE EXCEPTION 'Service entry %: service_id is required.', v_rec.idx USING ERRCODE = '22023';
        END IF;

        SELECT s.price, s.status
        INTO v_db_svc_price, v_db_svc_status
        FROM app.services s
        WHERE s.service_id = v_rec.service_id
          AND s.company_id = p_company_id
          AND (p_branch_id IS NULL OR s.branch_id IS NULL OR s.branch_id = p_branch_id)
        LIMIT 1;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Service entry %: service % does not belong to company/branch.', v_rec.idx, v_rec.service_id
                USING ERRCODE = '22023';
        END IF;

        IF p_mode = 'create' AND LOWER(COALESCE(NULLIF(TRIM(v_db_svc_status), ''), 'active')) <> 'active' THEN
            RAISE EXCEPTION 'Service entry %: inactive service % cannot be booked.', v_rec.idx, v_rec.service_id
                USING ERRCODE = '22023';
        END IF;

        IF v_rec.package_id IS NULL THEN
            -- Standalone service validation
            IF COALESCE(v_rec.srb->>'source_type', '') <> 'standalone_service'
               OR COALESCE(v_rec.srb->>'allocation_method', '') <> 'direct' THEN
                RAISE EXCEPTION 'Service entry %: standalone service must use direct standalone breakdown metadata.', v_rec.idx
                    USING ERRCODE = '22023';
            END IF;

            IF jsonb_typeof(v_rec.srb->'source_selling_price') <> 'number'
               OR jsonb_typeof(v_rec.srb->'allocation_percentage') <> 'number'
               OR jsonb_typeof(v_rec.srb->'allocated_revenue') <> 'number' THEN
                RAISE EXCEPTION 'Service entry %: standalone breakdown monetary fields must be numbers.', v_rec.idx
                    USING ERRCODE = '22023';
            END IF;

            IF ROUND((v_rec.srb->>'source_selling_price')::numeric * 100)::bigint <> ROUND(v_rec.item_price * 100)::bigint
               OR ROUND((v_rec.srb->>'allocated_revenue')::numeric * 100)::bigint <> ROUND(v_rec.item_price * 100)::bigint
               OR (v_rec.srb->>'allocation_percentage')::numeric <> 100 THEN
                RAISE EXCEPTION 'Service entry %: standalone staff revenue allocation does not reconcile with service price.', v_rec.idx
                    USING ERRCODE = '22023';
            END IF;
        ELSE
            -- Package service validation
            IF COALESCE(v_rec.srb->>'source_type', '') <> 'package_service'
               OR COALESCE(v_rec.srb->>'allocation_method', '') <> 'proportional_original_service_price' THEN
                RAISE EXCEPTION 'Service entry %: package service must use proportional_original_service_price allocation.', v_rec.idx
                    USING ERRCODE = '22023';
            END IF;

            IF NULLIF(TRIM(COALESCE(v_rec.srb->>'package_id', '')), '')::uuid IS DISTINCT FROM v_rec.package_id THEN
                RAISE EXCEPTION 'Service entry %: breakdown package_id does not match row package_id.', v_rec.idx
                    USING ERRCODE = '22023';
            END IF;

            IF NULLIF(TRIM(COALESCE(v_rec.srb->>'package_name', '')), '') IS NULL THEN
                RAISE EXCEPTION 'Service entry %: breakdown package_name is required.', v_rec.idx
                    USING ERRCODE = '22023';
            END IF;

            IF jsonb_typeof(v_rec.srb->'package_selling_price') <> 'number'
               OR jsonb_typeof(v_rec.srb->'original_service_price') <> 'number'
               OR jsonb_typeof(v_rec.srb->'package_original_services_total') <> 'number'
               OR jsonb_typeof(v_rec.srb->'allocation_percentage') <> 'number'
               OR jsonb_typeof(v_rec.srb->'allocated_revenue') <> 'number' THEN
                RAISE EXCEPTION 'Service entry %: package breakdown numeric fields must be numbers.', v_rec.idx
                    USING ERRCODE = '22023';
            END IF;

            IF v_db_svc_price IS NULL OR v_db_svc_price <= 0 THEN
                RAISE EXCEPTION 'Service entry %: original catalogue price is missing or invalid for package allocation.', v_rec.idx
                    USING ERRCODE = '22023';
            END IF;

            IF ROUND((v_rec.srb->>'original_service_price')::numeric * 100)::bigint <> ROUND(v_db_svc_price * 100)::bigint THEN
                RAISE EXCEPTION 'Service entry %: original_service_price does not match service catalogue price.', v_rec.idx
                    USING ERRCODE = '22023';
            END IF;

            IF p_mode = 'create' AND NOT EXISTS (
                SELECT 1
                FROM app.package_services ps
                WHERE ps.package_id = v_rec.package_id
                  AND ps.service_id = v_rec.service_id
            ) THEN
                RAISE EXCEPTION 'Service entry %: service % is not configured under package %.', v_rec.idx, v_rec.service_id, v_rec.package_id
                    USING ERRCODE = '22023';
            END IF;
        END IF;
    END LOOP;

    -- Step B: Package-group authoritative reconciliation & exact largest-remainder verification
    FOR v_pkg IN
        WITH pkg_rows AS (
            SELECT
                t.ord::integer AS idx,
                (t.elem->>'package_id')::uuid AS package_id,
                NULLIF(TRIM(t.elem->'staff_revenue_breakdown'->>'package_name'), '') AS client_pkg_name,
                ROUND(COALESCE((t.elem->>'price')::numeric, 0) * 100)::bigint AS row_price_cents,
                ROUND((t.elem->'staff_revenue_breakdown'->>'package_selling_price')::numeric * 100)::bigint AS pkg_sell_cents,
                ROUND((t.elem->'staff_revenue_breakdown'->>'package_original_services_total')::numeric * 100)::bigint AS client_orig_tot_cents,
                ROUND((t.elem->'staff_revenue_breakdown'->>'allocated_revenue')::numeric * 100)::bigint AS client_alloc_cents,
                (t.elem->'staff_revenue_breakdown'->>'allocation_percentage')::numeric AS client_alloc_pct,
                ROUND(s.price * 100)::bigint AS db_orig_cents
            FROM jsonb_array_elements(p_services) WITH ORDINALITY AS t(elem, ord)
            JOIN app.services s
              ON s.service_id = (t.elem->>'service_id')::uuid
             AND s.company_id = p_company_id
            WHERE NULLIF(t.elem->>'package_id', '') IS NOT NULL
        ),
        pkg_group_agg AS (
            SELECT
                pr.package_id,
                COUNT(*)::integer AS svc_count,
                MIN(pr.pkg_sell_cents) AS min_sell_cents,
                MAX(pr.pkg_sell_cents) AS max_sell_cents,
                MIN(pr.client_orig_tot_cents) AS min_orig_tot_cents,
                MAX(pr.client_orig_tot_cents) AS max_orig_tot_cents,
                SUM(pr.row_price_cents)::bigint AS sum_row_price_cents,
                SUM(pr.db_orig_cents)::bigint AS sum_db_orig_cents,
                SUM(pr.client_alloc_cents)::bigint AS sum_client_alloc_cents
            FROM pkg_rows pr
            GROUP BY pr.package_id
        ),
        pkg_server_alloc AS (
            SELECT
                pr.idx,
                pr.package_id,
                pr.client_alloc_cents,
                pr.client_alloc_pct,
                pr.db_orig_cents,
                pga.min_sell_cents AS pkg_sell_cents,
                pga.sum_db_orig_cents AS pkg_orig_tot_cents,
                TRUNC((pga.min_sell_cents::numeric * pr.db_orig_cents::numeric) / pga.sum_db_orig_cents::numeric)::bigint AS base_cents,
                MOD((pga.min_sell_cents::numeric * pr.db_orig_cents::numeric), pga.sum_db_orig_cents::numeric) AS rem_num,
                ROW_NUMBER() OVER (
                    PARTITION BY pr.package_id
                    ORDER BY MOD((pga.min_sell_cents::numeric * pr.db_orig_cents::numeric), pga.sum_db_orig_cents::numeric) DESC, pr.idx ASC
                ) AS rem_rank
            FROM pkg_rows pr
            JOIN pkg_group_agg pga ON pga.package_id = pr.package_id
            WHERE pga.sum_db_orig_cents > 0
        ),
        pkg_server_final AS (
            SELECT
                psa.*,
                (
                    psa.base_cents + CASE
                        WHEN psa.rem_rank <= (
                            psa.pkg_sell_cents - SUM(psa.base_cents) OVER (PARTITION BY psa.package_id)
                        ) THEN 1
                        ELSE 0
                    END
                )::bigint AS server_alloc_cents
            FROM pkg_server_alloc psa
        )
        SELECT
            pga.*,
            BOOL_AND(psf.client_alloc_cents = psf.server_alloc_cents) AS all_cents_match,
            BOOL_AND(
                ABS(psf.client_alloc_pct - ROUND((psf.db_orig_cents::numeric / pga.sum_db_orig_cents::numeric) * 100, 6)) <= 0.000002
            ) AS all_pcts_match
        FROM pkg_group_agg pga
        LEFT JOIN pkg_server_final psf ON psf.package_id = pga.package_id
        GROUP BY
            pga.package_id, pga.svc_count, pga.min_sell_cents, pga.max_sell_cents,
            pga.min_orig_tot_cents, pga.max_orig_tot_cents,
            pga.sum_row_price_cents, pga.sum_db_orig_cents, pga.sum_client_alloc_cents
    LOOP
        SELECT p.package_name, p.final_price
        INTO v_db_pkg_name, v_db_pkg_price
        FROM app.packages p
        WHERE p.package_id = v_pkg.package_id
          AND p.company_id = p_company_id
          AND (p_branch_id IS NULL OR p.branch_id IS NULL OR p.branch_id = p_branch_id)
        LIMIT 1;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Package % does not belong to company/branch.', v_pkg.package_id USING ERRCODE = '22023';
        END IF;

        IF v_pkg.min_sell_cents <> v_pkg.max_sell_cents OR v_pkg.min_sell_cents < 0 THEN
            RAISE EXCEPTION 'Package % selling price mismatch across included services.', v_pkg.package_id USING ERRCODE = '22023';
        END IF;

        IF v_pkg.min_orig_tot_cents <> v_pkg.max_orig_tot_cents OR v_pkg.sum_db_orig_cents <= 0
           OR v_pkg.min_orig_tot_cents <> v_pkg.sum_db_orig_cents THEN
            RAISE EXCEPTION 'Package % original services total does not match catalogue prices.', v_pkg.package_id USING ERRCODE = '22023';
        END IF;

        IF v_pkg.sum_row_price_cents <> v_pkg.min_sell_cents THEN
            RAISE EXCEPTION 'Package % selling price does not reconcile with booking line item prices.', v_pkg.package_id
                USING ERRCODE = '22023';
        END IF;

        -- Authoritative package selling price verification:
        -- Create mode validates against current catalogue final_price;
        -- Edit mode preserves existing booking's historical package sum (or final_price for newly added packages).
        IF p_mode = 'create' THEN
            IF v_pkg.min_sell_cents <> ROUND(v_db_pkg_price * 100)::bigint THEN
                RAISE EXCEPTION 'Package % selling price does not match package catalogue final_price.', v_pkg.package_id
                    USING ERRCODE = '22023';
            END IF;
        ELSE
            SELECT COALESCE(SUM(ROUND(COALESCE(b.price, 0) * 100)), -1)::bigint
            INTO v_hist_pkg_cents
            FROM app.bookings b
            WHERE b.booking_id = p_booking_id
              AND b.package_id = v_pkg.package_id;

            IF v_hist_pkg_cents >= 0 THEN
                IF v_pkg.min_sell_cents <> v_hist_pkg_cents THEN
                    RAISE EXCEPTION 'Package % selling price does not reconcile with historical booking package amount.', v_pkg.package_id
                        USING ERRCODE = '22023';
                END IF;
            ELSIF v_pkg.min_sell_cents <> ROUND(v_db_pkg_price * 100)::bigint THEN
                RAISE EXCEPTION 'Newly added package % selling price does not match catalogue final_price.', v_pkg.package_id
                    USING ERRCODE = '22023';
            END IF;
        END IF;

        IF v_pkg.sum_client_alloc_cents <> v_pkg.min_sell_cents
           OR COALESCE(v_pkg.all_cents_match, false) IS NOT TRUE
           OR COALESCE(v_pkg.all_pcts_match, false) IS NOT TRUE THEN
            RAISE EXCEPTION 'Package % proportional staff revenue allocation failed server verification.', v_pkg.package_id
                USING ERRCODE = '22023';
        END IF;
    END LOOP;

    -- Step C: Build canonical server-normalized JSONB array for app.bookings_for_business_transaction
    WITH base_rows AS (
        SELECT
            t.ord::integer AS idx,
            p_line_ids[t.ord::integer] AS booking_item_id,
            (t.elem->>'service_id')::uuid AS service_id,
            NULLIF(t.elem->>'package_id', '')::uuid AS package_id,
            COALESCE(NULLIF(TRIM(t.elem->>'service_name'), ''), 'Service') AS service_name,
            (t.elem->>'staff_id')::uuid AS staff_id,
            COALESCE(NULLIF(TRIM(t.elem->>'staff_name'), ''), 'Unassigned') AS staff_name,
            ROUND(COALESCE((t.elem->>'price')::numeric, 0), 2) AS row_price,
            ROUND(COALESCE((t.elem->>'price')::numeric, 0) * 100)::bigint AS row_price_cents,
            t.elem->'staff_revenue_breakdown' AS srb,
            ROUND(COALESCE(s.price, 0) * 100)::bigint AS db_orig_cents,
            pkg.package_name AS db_pkg_name
        FROM jsonb_array_elements(p_services) WITH ORDINALITY AS t(elem, ord)
        JOIN app.services s
          ON s.service_id = (t.elem->>'service_id')::uuid
         AND s.company_id = p_company_id
        LEFT JOIN app.packages pkg
          ON pkg.package_id = NULLIF(t.elem->>'package_id', '')::uuid
         AND pkg.company_id = p_company_id
    ),
    pkg_totals AS (
        SELECT
            package_id,
            MAX(ROUND((srb->>'package_selling_price')::numeric * 100)::bigint) AS pkg_sell_cents,
            SUM(db_orig_cents)::bigint AS pkg_orig_tot_cents
        FROM base_rows
        WHERE package_id IS NOT NULL
        GROUP BY package_id
    ),
    pkg_calc AS (
        SELECT
            br.idx,
            br.package_id,
            TRUNC((pt.pkg_sell_cents::numeric * br.db_orig_cents::numeric) / pt.pkg_orig_tot_cents::numeric)::bigint AS base_cents,
            pt.pkg_sell_cents,
            pt.pkg_orig_tot_cents,
            ROW_NUMBER() OVER (
                PARTITION BY br.package_id
                ORDER BY MOD((pt.pkg_sell_cents::numeric * br.db_orig_cents::numeric), pt.pkg_orig_tot_cents::numeric) DESC, br.idx ASC
            ) AS rem_rank
        FROM base_rows br
        JOIN pkg_totals pt ON pt.package_id = br.package_id
    ),
    pkg_final AS (
        SELECT
            pc.idx,
            pc.pkg_sell_cents,
            pc.pkg_orig_tot_cents,
            (
                pc.base_cents + CASE
                    WHEN pc.rem_rank <= (pc.pkg_sell_cents - SUM(pc.base_cents) OVER (PARTITION BY pc.package_id)) THEN 1
                    ELSE 0
                END
            )::bigint AS alloc_cents
        FROM pkg_calc pc
    )
    SELECT jsonb_agg(
        CASE
            WHEN br.package_id IS NULL THEN
                jsonb_build_object(
                    'booking_item_id',      br.booking_item_id,
                    'service_id',           br.service_id,
                    'package_id',           NULL,
                    'service_name',         br.service_name,
                    'staff_id',             br.staff_id,
                    'staff_name',           br.staff_name,
                    'price',                br.row_price,
                    'schema_version',       1,
                    'source_type',          'standalone_service',
                    'allocation_method',    'direct',
                    'source_selling_price', ROUND(br.row_price_cents / 100.0, 2),
                    'allocation_percentage', 100,
                    'allocated_revenue',    ROUND(br.row_price_cents / 100.0, 2)
                )
            ELSE
                jsonb_build_object(
                    'booking_item_id',                 br.booking_item_id,
                    'service_id',                      br.service_id,
                    'package_id',                      br.package_id,
                    'service_name',                    br.service_name,
                    'staff_id',                        br.staff_id,
                    'staff_name',                      br.staff_name,
                    'price',                           br.row_price,
                    'schema_version',                  1,
                    'source_type',                     'package_service',
                    'allocation_method',               'proportional_original_service_price',
                    'package_name',                    COALESCE(NULLIF(TRIM(br.srb->>'package_name'), ''), br.db_pkg_name, 'Package'),
                    'package_selling_price',           ROUND(pf.pkg_sell_cents / 100.0, 2),
                    'original_service_price',          ROUND(br.db_orig_cents / 100.0, 2),
                    'package_original_services_total', ROUND(pf.pkg_orig_tot_cents / 100.0, 2),
                    'allocation_percentage',           ROUND((br.db_orig_cents::numeric / pf.pkg_orig_tot_cents::numeric) * 100, 6),
                    'allocated_revenue',               ROUND(pf.alloc_cents / 100.0, 2)
                )
        END
        ORDER BY br.idx
    )
    INTO v_result
    FROM base_rows br
    LEFT JOIN pkg_final pf ON pf.idx = br.idx;

    RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION app._validate_and_build_staff_revenue_breakdown(uuid, uuid, jsonb, uuid[], text, uuid)
    FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION app._validate_and_build_staff_revenue_breakdown(uuid, uuid, jsonb, uuid[], text, uuid)
    TO postgres, service_role;


-- =============================================================================
-- 2. SURGICAL UPDATE: app.create_booking_atomic
-- =============================================================================
CREATE OR REPLACE FUNCTION app.create_booking_atomic(
    p_booking_id      uuid    DEFAULT NULL::uuid,
    p_company_id      uuid    DEFAULT NULL::uuid,
    p_branch_id       uuid    DEFAULT NULL::uuid,
    p_customer_id     uuid    DEFAULT NULL::uuid,
    p_customer_name   text    DEFAULT NULL::text,
    p_customer_email  text    DEFAULT NULL::text,
    p_customer_phone  text    DEFAULT NULL::text,
    p_is_new_customer boolean DEFAULT false,
    p_services        jsonb   DEFAULT '[]'::jsonb,
    p_booking_date    date    DEFAULT NULL::date,
    p_notes           text    DEFAULT NULL::text,
    p_booking_type    text    DEFAULT 'walk-in'::text
)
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


-- =============================================================================
-- 3. SURGICAL UPDATE: app.update_booking_atomic
-- =============================================================================
CREATE OR REPLACE FUNCTION app.update_booking_atomic(
    p_booking_id   uuid,
    p_company_id   uuid,
    p_branch_id    uuid,
    p_booking_date date                        DEFAULT NULL::date,
    p_start_time   time without time zone      DEFAULT NULL::time without time zone,
    p_notes        text                        DEFAULT NULL::text,
    p_status       text                        DEFAULT 'booked'::text,
    p_services     jsonb                       DEFAULT '[]'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
DECLARE
    v_booking                  record;
    v_booking_date             date;
    v_booking_time             time;
    v_notes                    text;
    v_norm_status              text;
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

    -- Pre-allocate line IDs & validate/build staff revenue attribution BEFORE deleting old rows
    SELECT COALESCE(array_agg(gen_random_uuid() ORDER BY ord), ARRAY[]::uuid[])
    INTO v_line_item_ids
    FROM jsonb_array_elements(p_services) WITH ORDINALITY AS t(val, ord);

    v_staff_revenue_breakdown := app._validate_and_build_staff_revenue_breakdown(
        p_company_id := p_company_id,
        p_branch_id  := p_branch_id,
        p_services   := p_services,
        p_line_ids   := v_line_item_ids,
        p_mode       := 'edit',
        p_booking_id := p_booking_id
    );

    -- Step 2: Delete existing service rows in app.bookings
    DELETE FROM app.bookings WHERE booking_id = p_booking_id;

    -- Step 3: Insert rebuilt service rows in app.bookings
    FOR v_service IN SELECT value FROM jsonb_array_elements(p_services)
    LOOP
        v_service_idx   := v_service_idx + 1;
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
            v_line_item_ids[v_service_idx], p_booking_id, p_company_id, p_branch_id,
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
        created_at,     updated_at,
        staff_revenue_breakdown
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
        v_booking.created_at,           NOW(),
        v_staff_revenue_breakdown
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
