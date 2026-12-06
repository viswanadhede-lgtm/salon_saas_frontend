-- OID: 45893 | app.get_staff_revenue_stats_across_three_modules(p_company_id uuid, p_staff_id uuid, p_branch_id uuid, p_start_date date, p_end_date date)
-- Owner: postgres | SECURITY DEFINER: true | Config: ["search_path=app, shared, public, pg_temp"] | ACL: null
CREATE OR REPLACE FUNCTION app.get_staff_revenue_stats_across_three_modules(p_company_id uuid, p_staff_id uuid DEFAULT NULL::uuid, p_branch_id uuid DEFAULT NULL::uuid, p_start_date date DEFAULT NULL::date, p_end_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'app', 'shared', 'public', 'pg_temp'
AS $function$
DECLARE
    v_start_date                        date := COALESCE(p_start_date, '2000-01-01'::date);
    v_end_date                          date := COALESCE(p_end_date, CURRENT_DATE);
    v_temp_date                         date;

    -- Staff Profile (if p_staff_id provided)
    v_staff_profile                     jsonb := NULL;

    -- Module 1: Bookings variables
    v_completed_bookings_count          bigint := 0;
    v_completed_bookings_revenue        numeric := 0;
    v_cancelled_bookings_count          bigint := 0;
    v_cancelled_bookings_missed_rev     numeric := 0;
    v_noshow_bookings_count             bigint := 0;
    v_noshow_bookings_missed_rev        numeric := 0;
    v_refunded_bookings_count           bigint := 0;
    v_refunded_bookings_amount          numeric := 0;
    v_discounted_bookings_count         bigint := 0;
    v_discounted_bookings_total_amount  numeric := 0;
    v_gross_total_bookings_count        bigint := 0;
    v_net_service_revenue               numeric := 0;

    -- Module 2: POS Product Sales variables
    v_gross_products_sold_quantity      bigint := 0;
    v_gross_products_sales_revenue      numeric := 0;
    v_refunded_sales_count              bigint := 0;
    v_total_refunded_sales_amount       numeric := 0;
    v_discounted_sales_count            bigint := 0;
    v_discounted_sales_total_amount     numeric := 0;
    v_net_products_sales_revenue        numeric := 0;
    v_paid_pos_final_amount             numeric := 0;

    -- Module 3: Membership Purchases variables
    v_memberships_sold_count            bigint := 0;
    v_memberships_sold_revenue          numeric := 0;
    v_cancelled_memberships_count       bigint := 0;
    v_cancelled_memberships_lost_rev    numeric := 0;
    v_refunded_memberships_count        bigint := 0;
    v_refunded_memberships_amount       numeric := 0;
    v_discounted_memberships_count      bigint := 0;
    v_discounted_memberships_total_amt  numeric := 0;
    v_net_membership_revenue            numeric := 0;

    -- Combined Totals
    v_gross_total_revenue               numeric := 0;
    v_total_refunds_amount              numeric := 0;
    v_total_discounts_amount            numeric := 0;
    v_net_total_revenue                 numeric := 0;
    v_total_activities_count            bigint := 0;

    -- Staff Leaderboard array
    v_staff_leaderboard                 jsonb := '[]'::jsonb;
BEGIN
    -- Normalize inverted dates
    IF v_start_date > v_end_date THEN
        v_temp_date  := v_start_date;
        v_start_date := v_end_date;
        v_end_date   := v_temp_date;
    END IF;

    -- =========================================================================
    -- SECTION 1: SECURITY GATES
    -- =========================================================================
    -- Gate 1.1: Mandatory company identification
    IF p_company_id IS NULL THEN
        RAISE EXCEPTION 'company_id is mandatory' USING ERRCODE = 'P0001';
    END IF;

    -- Gate 1.2: Tenant access verification
    IF NOT shared.verify_tenant_access(p_company_id, p_branch_id) THEN
        RAISE EXCEPTION 'Unauthorized: Caller does not have permission to access company % or branch %',
            p_company_id, p_branch_id USING ERRCODE = '42501';
    END IF;

    -- Gate 1.3: Branch ownership check (if branch_id provided)
    IF p_branch_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM shared.branches WHERE branch_id = p_branch_id AND company_id = p_company_id
    ) THEN
        RAISE EXCEPTION 'Unauthorized: branch % does not belong to company %',
            p_branch_id, p_company_id USING ERRCODE = '42501';
    END IF;

    -- Gate 1.4: Active subscription check
    PERFORM shared.check_subscription(p_company_id);

    -- =========================================================================
    -- SECTION 2: CORE LOGIC IMPLEMENTATION (THREE REVENUE MODULES ENGINE)
    -- =========================================================================

    -- -------------------------------------------------------------------------
    -- 2.1 STAFF PROFILE LOOKUP (if p_staff_id provided)
    -- -------------------------------------------------------------------------
    IF p_staff_id IS NOT NULL THEN
        SELECT jsonb_build_object(
            'staff_id',   s.staff_id,
            'staff_name', s.staff_name,
            'role_name',  COALESCE(s.role_name, 'Staff'),
            'phone',      COALESCE(s.phone, '—'),
            'email',      COALESCE(s.email, '—'),
            'status',     COALESCE(s.status, 'active'),
            'joined_at',  TO_CHAR(COALESCE(s.joined_at, s.created_at), 'DD Mon YYYY')
        ) INTO v_staff_profile
        FROM app.staff s
        WHERE s.staff_id = p_staff_id
          AND s.company_id = p_company_id;
    END IF;

    -- -------------------------------------------------------------------------
    -- 2.2 MODULE 1: STAFF REVENUE FROM BOOKINGS
    -- Staff attribution is sourced from staff_revenue_breakdown JSONB.
    WITH booking_staff AS (
        SELECT b.booking_id, b.booking_status, b.payment_status, b.booking_date,
               elem.value AS allocation
        FROM app.bookings_for_business_transaction b
        CROSS JOIN LATERAL jsonb_array_elements(COALESCE(b.staff_revenue_breakdown, '[]'::jsonb)) AS elem(value)
        WHERE b.company_id = p_company_id
          AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
          AND b.booking_date BETWEEN v_start_date AND v_end_date
          AND (p_staff_id IS NULL OR elem.value->>'staff_id' = p_staff_id::text)
    ),
    booking_per_staff AS (
        SELECT booking_id, LOWER(TRIM(booking_status)) AS booking_status,
               LOWER(TRIM(payment_status)) AS payment_status,
               COALESCE((allocation->>'allocated_revenue')::numeric, 0) AS allocated_revenue,
               COALESCE((allocation->>'net_allocated_revenue')::numeric, 0) AS net_allocated_revenue,
               COALESCE((allocation->>'allocated_discount')::numeric, 0) AS allocated_discount
        FROM booking_staff
    )
    SELECT
        COUNT(DISTINCT booking_id) FILTER (WHERE booking_status = 'completed' AND payment_status = 'paid'),
        COALESCE(SUM(net_allocated_revenue) FILTER (WHERE booking_status = 'completed' AND payment_status = 'paid'), 0),
        COUNT(DISTINCT booking_id) FILTER (WHERE booking_status = 'cancelled'),
        COALESCE(SUM(allocated_revenue) FILTER (WHERE booking_status = 'cancelled'), 0),
        COUNT(DISTINCT booking_id) FILTER (WHERE booking_status IN ('no-show', 'no_show', 'noshow')),
        COALESCE(SUM(allocated_revenue) FILTER (WHERE booking_status IN ('no-show', 'no_show', 'noshow')), 0),
        COUNT(DISTINCT booking_id) FILTER (WHERE payment_status = 'refunded'),
        COALESCE(SUM(net_allocated_revenue) FILTER (WHERE payment_status = 'refunded'), 0),
        COUNT(DISTINCT booking_id) FILTER (WHERE allocated_discount > 0),
        COALESCE(SUM(allocated_discount), 0)
    INTO
        v_completed_bookings_count, v_completed_bookings_revenue,
        v_cancelled_bookings_count, v_cancelled_bookings_missed_rev,
        v_noshow_bookings_count, v_noshow_bookings_missed_rev,
        v_refunded_bookings_count, v_refunded_bookings_amount,
        v_discounted_bookings_count, v_discounted_bookings_total_amount
    FROM booking_per_staff;

    SELECT COUNT(DISTINCT b.booking_id)
    INTO v_gross_total_bookings_count
    FROM app.bookings_for_business_transaction b
    CROSS JOIN LATERAL jsonb_array_elements(COALESCE(b.staff_revenue_breakdown, '[]'::jsonb)) AS elem(value)
    WHERE b.company_id = p_company_id
      AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
      AND b.booking_date BETWEEN v_start_date AND v_end_date
      AND (p_staff_id IS NULL OR elem.value->>'staff_id' = p_staff_id::text);

    v_net_service_revenue := GREATEST(0, v_completed_bookings_revenue - v_refunded_bookings_amount);

    -- 2.3 MODULE 2: STAFF REVENUE FROM POS (sales_for_business_transactions)
    -- -------------------------------------------------------------------------
    -- Paid row is the original sale; refunded rows are individual refund transactions.
    -- Gross is total_price. final_amount is already net of applicable discounts.
    SELECT
        COALESCE(SUM(s.total_quantity), 0)::bigint,
        COALESCE(SUM(s.total_price), 0),
        COALESCE(SUM(s.final_amount), 0)
    INTO v_gross_products_sold_quantity, v_gross_products_sales_revenue, v_paid_pos_final_amount
    FROM app.sales_for_business_transactions s
    WHERE s.company_id = p_company_id
      AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
      AND s.created_at::date BETWEEN v_start_date AND v_end_date
      AND LOWER(TRIM(s.payment_status)) = 'paid'
      AND (p_staff_id IS NULL OR s.staff_id = p_staff_id);

    -- Refunds are individual transaction rows; count distinct sale_ids.
    -- Attribution is to staff_id on the refund row (the staff processing it).
    SELECT
        COUNT(DISTINCT r.sale_id),
        COALESCE(SUM(ABS(r.final_amount)), 0)
    INTO v_refunded_sales_count, v_total_refunded_sales_amount
    FROM app.sales_for_business_transactions r
    WHERE r.company_id = p_company_id
      AND (p_branch_id IS NULL OR r.branch_id = p_branch_id)
      AND r.created_at::date BETWEEN v_start_date AND v_end_date
      AND LOWER(TRIM(r.payment_status)) = 'refunded'
      AND (p_staff_id IS NULL OR r.staff_id = p_staff_id);

    -- Discounts: distinct original paid sales; discount_usages is the audit source.
    -- Fall back to the sale's discount_amount when no usage aggregate is available.
    WITH paid_sales AS (
        SELECT DISTINCT ON (s.sale_id)
               s.sale_id, s.discount_amount
        FROM app.sales_for_business_transactions s
        WHERE s.company_id = p_company_id
          AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
          AND s.created_at::date BETWEEN v_start_date AND v_end_date
          AND LOWER(TRIM(s.payment_status)) = 'paid'
          AND COALESCE(s.discount_amount, 0) > 0
          AND (p_staff_id IS NULL OR s.staff_id = p_staff_id)
        ORDER BY s.sale_id, s.created_at
    ),
    discount_by_sale AS (
        SELECT du.reference_id,
               GREATEST(0, SUM(du.discount_amount - COALESCE(du.reversal_amount, 0))) AS net_discount
        FROM app.discount_usages du
        WHERE du.company_id = p_company_id
          AND (p_branch_id IS NULL OR du.branch_id = p_branch_id)
          AND COALESCE(du.status, '') <> 'reversed'
        GROUP BY du.reference_id
    )
    SELECT COUNT(*),
           COALESCE(SUM(COALESCE(d.net_discount, ps.discount_amount)), 0)
    INTO v_discounted_sales_count, v_discounted_sales_total_amount
    FROM paid_sales ps
    LEFT JOIN discount_by_sale d ON d.reference_id = ps.sale_id;

    -- Net POS revenue uses paid-row final_amount (discounts already applied),
    -- minus refund transaction amounts. Do not subtract discounts again.
    v_net_products_sales_revenue :=
        GREATEST(0, v_paid_pos_final_amount - v_total_refunded_sales_amount);

    -- -------------------------------------------------------------------------
    -- 2.4 MODULE 3: STAFF REVENUE FROM MEMBERSHIP SALES (membership_purchases)
    -- -------------------------------------------------------------------------
    SELECT
        COUNT(*) FILTER (WHERE (p_staff_id IS NULL OR assigned_by_user_id = p_staff_id)
                         AND LOWER(TRIM(payment_status)) = 'paid'),
        COALESCE(SUM(final_amount) FILTER (WHERE (p_staff_id IS NULL OR assigned_by_user_id = p_staff_id)
                         AND LOWER(TRIM(payment_status)) = 'paid'), 0),

        COUNT(*) FILTER (WHERE (p_staff_id IS NULL OR cancelled_by_user_id = p_staff_id)
                         AND LOWER(TRIM(status)) = 'cancelled'),
        COALESCE(SUM(final_amount) FILTER (WHERE (p_staff_id IS NULL OR cancelled_by_user_id = p_staff_id)
                         AND LOWER(TRIM(status)) = 'cancelled'), 0),

        COUNT(*) FILTER (WHERE (p_staff_id IS NULL OR refunded_by_user_id = p_staff_id)
                         AND (LOWER(TRIM(payment_status)) = 'refunded' OR COALESCE(refund_amount, 0) > 0)),
        COALESCE(SUM(COALESCE(refund_amount, ABS(final_amount))) FILTER
                         (WHERE (p_staff_id IS NULL OR refunded_by_user_id = p_staff_id)
                         AND (LOWER(TRIM(payment_status)) = 'refunded' OR COALESCE(refund_amount, 0) > 0)), 0),

        COUNT(*) FILTER (WHERE (p_staff_id IS NULL OR assigned_by_user_id = p_staff_id)
                         AND LOWER(TRIM(payment_status)) = 'paid' AND COALESCE(discount_amount, 0) > 0),
        COALESCE(SUM(discount_amount) FILTER (WHERE (p_staff_id IS NULL OR assigned_by_user_id = p_staff_id)
                         AND LOWER(TRIM(payment_status)) = 'paid' AND COALESCE(discount_amount, 0) > 0), 0)
    INTO
        v_memberships_sold_count,
        v_memberships_sold_revenue,
        v_cancelled_memberships_count,
        v_cancelled_memberships_lost_rev,
        v_refunded_memberships_count,
        v_refunded_memberships_amount,
        v_discounted_memberships_count,
        v_discounted_memberships_total_amt
    FROM app.membership_purchases mp
    WHERE mp.company_id = p_company_id
      AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
      AND mp.purchase_date BETWEEN v_start_date AND v_end_date;

    -- final_amount is the paid net amount; refunds are full and separately attributed.
    v_net_membership_revenue :=
        GREATEST(0, v_memberships_sold_revenue - v_refunded_memberships_amount);

    -- -------------------------------------------------------------------------
    -- 2.5 TOTALS ACROSS ALL THREE REVENUE GENERATION MODULES
    -- -------------------------------------------------------------------------
    v_gross_total_revenue    := v_completed_bookings_revenue + v_gross_products_sales_revenue + v_memberships_sold_revenue;
    v_total_refunds_amount   := v_refunded_bookings_amount + v_total_refunded_sales_amount + v_refunded_memberships_amount;
    v_total_discounts_amount := v_discounted_bookings_total_amount + v_discounted_sales_total_amount + v_discounted_memberships_total_amt;
    v_net_total_revenue      := GREATEST(0, v_net_service_revenue + v_net_products_sales_revenue + v_net_membership_revenue);
    v_total_activities_count := v_completed_bookings_count + v_gross_products_sold_quantity + v_memberships_sold_count;

    -- -------------------------------------------------------------------------
    -- 2.6 STAFF PERFORMANCE LEADERBOARD (FLEET-WIDE SUMMARY)
    -- -------------------------------------------------------------------------
    SELECT COALESCE(jsonb_agg(
        jsonb_build_object(
            'id',                  st.staff_id,
            'name',                st.staff_name,
            'role',                COALESCE(st.role_name, 'Staff'),
            'phone',               COALESCE(st.phone, '—'),
            'email',               COALESCE(st.email, '—'),
            'status',              COALESCE(st.status, 'active'),
            'completed_bookings',  st.completed_bookings,
            'service_revenue',     st.service_revenue,
            'retail_sales',        st.retail_sales,
            'retail_units',        st.retail_units,
            'membership_sales',    st.membership_sales,
            'memberships_count',   st.memberships_count,
            'total_revenue',       st.total_revenue,
            'total_discounts',     st.total_discounts,
            'total_refunds',       st.total_refunds,
            'net_revenue',         st.net_revenue,
            'avg_ticket',          CASE WHEN st.completed_bookings > 0
                                        THEN ROUND(st.service_revenue / st.completed_bookings)
                                        ELSE 0 END
        )
    ORDER BY st.total_revenue DESC, st.staff_name ASC), '[]'::jsonb)
    INTO v_staff_leaderboard
    FROM (
        SELECT
            s.staff_id,
            s.staff_name,
            s.role_name,
            s.phone,
            s.email,
            s.status,

            -- Bookings
            COALESCE(bk.completed_cnt, 0)::bigint AS completed_bookings,
            COALESCE(bk.serv_rev, 0)              AS service_revenue,

            -- Retail POS
            COALESCE(ps.retail_units, 0)::bigint  AS retail_units,
            COALESCE(ps.retail_rev, 0)            AS retail_sales,

            -- Memberships
            COALESCE(ms.mem_cnt, 0)::bigint       AS memberships_count,
            COALESCE(ms.mem_rev, 0)               AS membership_sales,

            -- Combined Total
            (COALESCE(bk.serv_rev, 0) + COALESCE(ps.retail_rev, 0) + COALESCE(ms.mem_rev, 0)) AS total_revenue,

            -- Combined Discounts
            (COALESCE(bk.disc_amt, 0) + COALESCE(ps.disc_amt, 0) + COALESCE(ms.disc_amt, 0)) AS total_discounts,

            -- Combined Refunds
            (COALESCE(bk.refund_amt, 0) + COALESCE(ps.refund_amt, 0) + COALESCE(ms.refund_amt, 0)) AS total_refunds,

            -- Net Revenue
            GREATEST(0,
                         (COALESCE(bk.serv_rev, 0) - COALESCE(bk.refund_amt, 0) - COALESCE(bk.disc_amt, 0))
                         + (COALESCE(ps.retail_rev, 0) - COALESCE(ps.refund_amt, 0))
                         + (COALESCE(ms.mem_rev, 0) - COALESCE(ms.refund_amt, 0))) AS net_revenue
        FROM app.staff s

        -- Bookings aggregate (staff attribution from JSONB breakdown)
        LEFT JOIN (
            SELECT
                elem.value->>'staff_id' AS staff_id_text,
                COUNT(DISTINCT b.booking_id) FILTER (
                    WHERE LOWER(TRIM(b.booking_status)) = 'completed'
                      AND LOWER(TRIM(b.payment_status)) = 'paid'
                ) AS completed_cnt,
                COALESCE(SUM((elem.value->>'net_allocated_revenue')::numeric) FILTER (
                    WHERE LOWER(TRIM(b.booking_status)) = 'completed'
                      AND LOWER(TRIM(b.payment_status)) = 'paid'
                ), 0) AS serv_rev,
                COALESCE(SUM((elem.value->>'allocated_discount')::numeric) FILTER (
                    WHERE LOWER(TRIM(b.booking_status)) = 'completed'
                      AND LOWER(TRIM(b.payment_status)) = 'paid'
                ), 0) AS disc_amt,
                COALESCE(SUM((elem.value->>'net_allocated_revenue')::numeric) FILTER (
                    WHERE LOWER(TRIM(b.payment_status)) = 'refunded'
                ), 0) AS refund_amt
            FROM app.bookings_for_business_transaction b
            CROSS JOIN LATERAL jsonb_array_elements(
                COALESCE(b.staff_revenue_breakdown, '[]'::jsonb)
            ) AS elem(value)
            WHERE b.company_id = p_company_id
              AND (p_branch_id IS NULL OR b.branch_id = p_branch_id)
              AND b.booking_date BETWEEN v_start_date AND v_end_date
              AND elem.value->>'staff_id' IS NOT NULL
            GROUP BY elem.value->>'staff_id'
        ) bk ON bk.staff_id_text = s.staff_id::text

        -- Retail POS aggregate
        LEFT JOIN (
            SELECT
                sale.staff_id,
                COALESCE(SUM(sale.total_quantity) FILTER (WHERE LOWER(TRIM(sale.payment_status)) = 'paid'), 0) AS retail_units,
                COALESCE(SUM(sale.final_amount) FILTER (WHERE LOWER(TRIM(sale.payment_status)) = 'paid'), 0)   AS retail_rev,
                COALESCE(SUM(sale.discount_amount) FILTER (WHERE LOWER(TRIM(sale.payment_status)) = 'paid'), 0) AS disc_amt,
                COALESCE(SUM(ABS(sale.final_amount)) FILTER (WHERE LOWER(TRIM(sale.payment_status)) = 'refunded'), 0) AS refund_amt
            FROM app.sales_for_business_transactions sale
            WHERE sale.company_id = p_company_id
              AND (p_branch_id IS NULL OR sale.branch_id = p_branch_id)
              AND sale.created_at::date BETWEEN v_start_date AND v_end_date
              AND sale.staff_id IS NOT NULL
            GROUP BY sale.staff_id
        ) ps ON ps.staff_id = s.staff_id

        -- Membership aggregate: sales/discounts attributed to seller;
        -- full refunds attributed to refunded_by_user_id.
        LEFT JOIN (
            SELECT
                staff_id,
                SUM(mem_cnt)::bigint AS mem_cnt,
                SUM(mem_rev) AS mem_rev,
                SUM(disc_amt) AS disc_amt,
                SUM(refund_amt) AS refund_amt
            FROM (
                SELECT
                    mp.assigned_by_user_id AS staff_id,
                    COUNT(*) FILTER (WHERE LOWER(TRIM(mp.payment_status)) = 'paid') AS mem_cnt,
                    COALESCE(SUM(mp.final_amount) FILTER (WHERE LOWER(TRIM(mp.payment_status)) = 'paid'), 0) AS mem_rev,
                    COALESCE(SUM(mp.discount_amount) FILTER (WHERE LOWER(TRIM(mp.payment_status)) = 'paid'), 0) AS disc_amt,
                    0::numeric AS refund_amt
                FROM app.membership_purchases mp
                WHERE mp.company_id = p_company_id
                  AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
                  AND mp.purchase_date BETWEEN v_start_date AND v_end_date
                  AND mp.assigned_by_user_id IS NOT NULL
                GROUP BY mp.assigned_by_user_id

                UNION ALL

                SELECT
                    mp.refunded_by_user_id AS staff_id,
                    0::bigint AS mem_cnt,
                    0::numeric AS mem_rev,
                    0::numeric AS disc_amt,
                    COALESCE(SUM(COALESCE(mp.refund_amount, ABS(mp.final_amount))), 0) AS refund_amt
                FROM app.membership_purchases mp
                WHERE mp.company_id = p_company_id
                  AND (p_branch_id IS NULL OR mp.branch_id = p_branch_id)
                  AND mp.purchase_date BETWEEN v_start_date AND v_end_date
                  AND mp.refunded_by_user_id IS NOT NULL
                  AND (LOWER(TRIM(mp.payment_status)) = 'refunded' OR COALESCE(mp.refund_amount, 0) > 0)
                GROUP BY mp.refunded_by_user_id
            ) mem_rows
            WHERE staff_id IS NOT NULL
            GROUP BY staff_id
        ) ms ON ms.staff_id = s.staff_id

        WHERE s.company_id = p_company_id
          AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
          AND LOWER(TRIM(COALESCE(s.status, ''))) != 'deleted'
    ) st;

    -- -------------------------------------------------------------------------
    -- 2.7 RETURN COMPLETE 3-MODULE PAYLOAD
    -- -------------------------------------------------------------------------
    RETURN jsonb_build_object(
        'staff_profile', v_staff_profile,
        'bookings_module', jsonb_build_object(
            'case_1_completed', jsonb_build_object(
                'completed_bookings_count',   v_completed_bookings_count,
                'completed_bookings_revenue', v_completed_bookings_revenue
            ),
            'case_2_cancelled', jsonb_build_object(
                'cancelled_bookings_count',          v_cancelled_bookings_count,
                'cancelled_bookings_missed_revenue', v_cancelled_bookings_missed_rev
            ),
            'case_3_noshow', jsonb_build_object(
                'noshow_bookings_count',          v_noshow_bookings_count,
                'noshow_bookings_missed_revenue', v_noshow_bookings_missed_rev
            ),
            'case_4_refunded', jsonb_build_object(
                'refunded_bookings_count',  v_refunded_bookings_count,
                'refunded_bookings_amount', v_refunded_bookings_amount
            ),
            'case_5_discounts', jsonb_build_object(
                'discounted_bookings_count',        v_discounted_bookings_count,
                'discounted_bookings_total_amount', v_discounted_bookings_total_amount
            ),
            'case_6_gross', jsonb_build_object(
                'gross_total_bookings_count', v_gross_total_bookings_count
            ),
            'net_service_revenue', v_net_service_revenue
        ),
        'pos_module', jsonb_build_object(
            'case_1_gross_sales', jsonb_build_object(
                'gross_products_sold_quantity', v_gross_products_sold_quantity,
                'gross_products_sales_revenue', v_gross_products_sales_revenue
            ),
            'case_2_refunds', jsonb_build_object(
                'refunded_sales_count',        v_refunded_sales_count,
                'total_refunded_sales_amount', v_total_refunded_sales_amount
            ),
            'case_3_discounts', jsonb_build_object(
                'discounted_sales_count',        v_discounted_sales_count,
                'discounted_sales_total_amount', v_discounted_sales_total_amount
            ),
            'case_4_net_revenue', jsonb_build_object(
                'net_products_sales_revenue', v_net_products_sales_revenue
            )
        ),
        'memberships_module', jsonb_build_object(
            'case_1_assigned', jsonb_build_object(
                'memberships_sold_count',   v_memberships_sold_count,
                'memberships_sold_revenue', v_memberships_sold_revenue
            ),
            'case_2_cancelled', jsonb_build_object(
                'cancelled_memberships_count',        v_cancelled_memberships_count,
                'cancelled_memberships_lost_revenue', v_cancelled_memberships_lost_rev
            ),
            'case_3_refunded', jsonb_build_object(
                'refunded_memberships_count',  v_refunded_memberships_count,
                'refunded_memberships_amount', v_refunded_memberships_amount
            ),
            'case_4_discounts', jsonb_build_object(
                'discounted_memberships_count',       v_discounted_memberships_count,
                'discounted_memberships_total_amount', v_discounted_memberships_total_amt
            ),
            'net_membership_revenue', v_net_membership_revenue
        ),
        'totals_across_modules', jsonb_build_object(
            'gross_total_revenue',    v_gross_total_revenue,
            'total_refunds_amount',   v_total_refunds_amount,
            'total_discounts_amount', v_total_discounts_amount,
            'net_total_revenue',      v_net_total_revenue,
            'total_activities_count', v_total_activities_count
        ),
        'ratios', jsonb_build_object(
            'appointment_fulfillment_rate', CASE WHEN v_gross_total_bookings_count > 0
                                                 THEN ROUND((v_completed_bookings_count::numeric / v_gross_total_bookings_count) * 100, 1)::text || '%'
                                                 ELSE '0%' END,
            'retail_multiplier',            CASE WHEN v_completed_bookings_count > 0
                                                 THEN ROUND(v_gross_products_sold_quantity::numeric / v_completed_bookings_count, 2)
                                                 ELSE 0 END,
            'membership_conversion_rate',   CASE WHEN v_completed_bookings_count > 0
                                                 THEN ROUND((v_memberships_sold_count::numeric / v_completed_bookings_count) * 100, 1)::text || '%'
                                                 ELSE '0%' END,
            'avg_service_ticket',           CASE WHEN v_completed_bookings_count > 0
                                                 THEN ROUND(v_completed_bookings_revenue / v_completed_bookings_count)
                                                 ELSE 0 END,
            'discount_margin_erosion_pct',  CASE WHEN v_gross_total_revenue > 0
                                                 THEN ROUND((v_total_discounts_amount / v_gross_total_revenue) * 100, 1)::text || '%'
                                                 ELSE '0%' END
        ),
        'staff_leaderboard', v_staff_leaderboard
    );
END;
$function$
;


-- OID: 45895 | public.get_staff_revenue_stats_across_three_modules(p_company_id uuid, p_staff_id uuid, p_branch_id uuid, p_start_date date, p_end_date date)
-- Owner: postgres | SECURITY DEFINER: true | Config: ["search_path=app, shared, public, pg_temp"] | ACL: {postgres=X/postgres,anon=X/postgres,authenticated=X/postgres,service_role=X/postgres}
CREATE OR REPLACE FUNCTION public.get_staff_revenue_stats_across_three_modules(p_company_id uuid, p_staff_id uuid DEFAULT NULL::uuid, p_branch_id uuid DEFAULT NULL::uuid, p_start_date date DEFAULT NULL::date, p_end_date date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'app', 'shared', 'public', 'pg_temp'
AS $function$
BEGIN
    RETURN app.get_staff_revenue_stats_across_three_modules(
        p_company_id,
        p_staff_id,
        p_branch_id,
        p_start_date,
        p_end_date
    );
END;
$function$
;
