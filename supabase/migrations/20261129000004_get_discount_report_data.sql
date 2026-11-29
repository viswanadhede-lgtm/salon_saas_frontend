-- Migration: 20261129000004_get_discount_report_data
-- Purpose:   Create hardened Discount Report RPC (app.get_discount_report_data
--            + public.get_discount_report_data wrapper) with Section 1 security
--            gates and Section 2 Group A (All Sources) + Group B (Selected Source) metrics.
-- Scope:     Non-destructive addition only. Only reads from app.discount_usages.
--            No other tables, RPCs, or existing data are touched.

DROP FUNCTION IF EXISTS public.get_discount_report_data(uuid, uuid, date, date, text, text, text);
DROP FUNCTION IF EXISTS app.get_discount_report_data(uuid, uuid, date, date, text, text, text);

CREATE OR REPLACE FUNCTION app.get_discount_report_data(
    p_company_id  uuid,
    p_branch_id   uuid    DEFAULT NULL::uuid,
    p_start_date  date    DEFAULT NULL::date,
    p_end_date    date    DEFAULT NULL::date,
    p_source      text    DEFAULT NULL::text,   -- NULL/'all' = Group A | 'offer'/'coupon'/'membership' = Group B
    p_staff_name  text    DEFAULT NULL::text,   -- NULL/'all' = no staff filter
    p_status      text    DEFAULT NULL::text    -- NULL/'all' = both | 'applied' | 'reversed'
)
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
  branch_id       - Branch scoping (optional — NULL means all branches)
  discount_type   - Source of the discount: 'offer' | 'coupon' | 'membership'
  discount_name   - Human-readable name of the offer, coupon code, or membership plan
  discount_amount - The gross discount given (absolute value, always positive, stored correctly)
  reversal_amount - The amount reversed (absolute value, always positive if reversed, 0 if not)
  status          - Current state of the row: 'applied' | 'reversed'
  created_at      - Timestamp when the discount row was inserted (used for IST date filtering)
  staff_name      - Name of the staff member who applied the discount
  reference_type  - What the discount was applied to (e.g. 'pos_sale', 'booking') — not used in KPIs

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
Group A — Source = All Sources (p_source IS NULL or 'all')
--------------------------------------------------------------------------------
  Card 1 — Net / Gross Discounts:
    gross_discount_amount = SUM(du.discount_amount)  all scoped rows
    total_reversal_amount = SUM(du.reversal_amount)  all scoped rows (0 for applied rows)
    net_discount_amount   = gross_discount_amount - total_reversal_amount
    NOTE: Net is NOT clamped. Negative net values are preserved if reversals exceed discounts.

  Card 2 — Total Discounts Given & Reversals:
    total_count      = COUNT(*)                                                 within scoped rows
    reversals_count  = COUNT(*) FILTER (WHERE status = 'reversed')              within scoped rows
    reversals_amount = SUM(du.reversal_amount) FILTER (WHERE status = 'reversed') within scoped rows

  Card 3 — Highest Discount Source (by gross discount_amount):
    GROUP BY discount_type within scoped rows
    top_source = the discount_type group with the highest SUM(discount_amount)
    Returns: top_label (formatted source name), top_total, top_count

  Card 4 — Average Discount Given:
    total_count  = COUNT(*)  all scoped rows
    avg_discount = ROUND(gross_discount_amount / total_count, 2) (0 when total_count = 0)
    Returns: avg_discount, total_count, gross_discount_amount

  Card 5 — Top Staff (by gross discount_amount):
    GROUP BY staff_name (non-blank) within scoped rows
    top staff = the staff_name with the highest SUM(discount_amount)
    Returns: staff_name, staff_count, staff_total

--------------------------------------------------------------------------------
Group B — Source = One Specific Source (p_source IN ('offer','coupon','membership'))
--------------------------------------------------------------------------------
  Cards 1, 2, 4, 5: Same formulas as Group A with base dataset already
  filtered to LOWER(TRIM(discount_type)) = LOWER(TRIM(p_source)).

  Card 3 — Top Item within that Source:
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

    -- Gate 1.5: Active SaaS subscription verification
    PERFORM shared.check_subscription(p_company_id);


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
                'top_label', COALESCE((SELECT c3.top_label FROM card3_top c3), '—'),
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
                'staff_name',  COALESCE((SELECT c5.staff_name  FROM card5_top c5), '—'),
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

-- ─────────────────────────────────────────────────────────────────────────────
-- PRIVILEGES: app.get_discount_report_data (internal only — not directly callable by authenticated/anon)
-- ─────────────────────────────────────────────────────────────────────────────
REVOKE ALL PRIVILEGES ON FUNCTION app.get_discount_report_data(uuid, uuid, date, date, text, text, text) FROM PUBLIC;
REVOKE EXECUTE        ON FUNCTION app.get_discount_report_data(uuid, uuid, date, date, text, text, text) FROM anon, authenticated;
GRANT  EXECUTE        ON FUNCTION app.get_discount_report_data(uuid, uuid, date, date, text, text, text) TO postgres, service_role;

-- ─────────────────────────────────────────────────────────────────────────────
-- PUBLIC WRAPPER: public.get_discount_report_data
-- Called by the Supabase JS client via supabase.rpc('get_discount_report_data')
-- ─────────────────────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.get_discount_report_data(
    p_company_id  uuid,
    p_branch_id   uuid    DEFAULT NULL::uuid,
    p_start_date  date    DEFAULT NULL::date,
    p_end_date    date    DEFAULT NULL::date,
    p_source      text    DEFAULT NULL::text,
    p_staff_name  text    DEFAULT NULL::text,
    p_status      text    DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE sql
SECURITY DEFINER
SET search_path TO 'platform', 'shared', 'app', 'public', 'pg_temp'
AS $function$
    SELECT app.get_discount_report_data(
        p_company_id,
        p_branch_id,
        p_start_date,
        p_end_date,
        p_source,
        p_staff_name,
        p_status
    );
$function$;

REVOKE ALL PRIVILEGES ON FUNCTION public.get_discount_report_data(uuid, uuid, date, date, text, text, text) FROM PUBLIC;
REVOKE EXECUTE        ON FUNCTION public.get_discount_report_data(uuid, uuid, date, date, text, text, text) FROM anon;
GRANT  EXECUTE        ON FUNCTION public.get_discount_report_data(uuid, uuid, date, date, text, text, text) TO authenticated, postgres, service_role;
