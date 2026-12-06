# `get_staff_reports` (Staff Overview) — Step-by-Step Technical Documentation

**Functions:**
- `app.get_staff_reports(p_company_id uuid, p_branch_id uuid DEFAULT NULL, p_start_date date DEFAULT NULL, p_end_date date DEFAULT NULL, p_staff_id uuid DEFAULT NULL)` (`OID 45909`)
- `public.get_staff_reports(...)` (`OID 45911`, thin `SECURITY DEFINER` wrapper delegating to `app.*`)

**Migration:** `supabase/migrations/20261206000006_upgrade_staff_reports_overview_engine.sql`  
**Pre-change backup:** `database/backups/pre-staff-overview-upgrade/get_staff_reports_backup.sql`  
**Frontend caller:** `loadData()` in `scripts/reports/staff-report.js` (`staff-report.html`)

---

## 1. Purpose & Architecture

`get_staff_reports` powers the standalone **Staff Overview** leaderboard page ([staff-report.html](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/staff-report.html)) while preserving signature and catalog compatibility on both `app.get_staff_reports` and `public.get_staff_reports`.

- When `p_staff_id IS NULL` (normal Staff Overview mode), it computes accurate team headcount, HR status counts (`active`, `on-leave`, `inactive`), distinct completed bookings, cross-module net revenue, discounts, refunds, logged expenses, top performer share, and the ranked `staff_leaderboard` (`rows`).
- When `p_staff_id IS NOT NULL` (legacy Staff 360 callers), after passing all 7 security gates it delegates directly to `app.get_staff_revenue_stats_across_three_modules` so business math never drifts between the two reports.

---

## 2. Step-by-Step Execution Flow Inside `app.get_staff_reports`

### Step 1 — Section 1: 7 Fail-Fast Security Gates
1. **Gate 1.1 (`anon` Block):** Extracts caller JWT role (`current_setting('request.jwt.claim.role', true)` / `auth.role()`) and raises `42501` (`UNAUTHENTICATED`) if `v_caller_role = 'anon'`.
2. **Gate 1.2 (Mandatory Company ID):** Raises `P0001` (`company_id is mandatory`) if `p_company_id IS NULL`.
3. **Gate 1.3 (Tenant & Branch Access):** Calls `shared.verify_tenant_access(p_company_id, p_branch_id)` and raises `42501` if unauthorized.
4. **Gate 1.4 (Branch Ownership):** If `p_branch_id IS NOT NULL`, verifies `(p_branch_id, p_company_id)` exists in `shared.branches`; otherwise raises `42501`.
5. **Gate 1.5 (Active Subscription):** Calls `shared.check_subscription(p_company_id)`.
6. **Gate 1.6 (Plan Feature Gate):** Calls `shared.check_plan_feature(p_company_id, 'report_staff_performance')`.
7. **Gate 1.7 (RBAC Permission Gate):** Calls `shared.check_permission(p_company_id, 'report_staff_performance_view')`.

### Step 2 — IST Date Window Normalization (`Asia/Kolkata`)
- Evaluates `v_ist_today := (NOW() AT TIME ZONE 'Asia/Kolkata')::date`.
- Defaults `p_start_date` and `p_end_date` to `v_ist_today` (matching the standalone `Today` default in `staff-report.html` and the Financial / Membership reports).
- If `v_start_date > v_end_date`, swaps them automatically.
- If `p_staff_id IS NOT NULL`, delegates immediately to `app.get_staff_revenue_stats_across_three_modules(p_company_id, p_staff_id, p_branch_id, v_start_date, v_end_date)`.

### Step 3 — Fleet Headcount & HR Status (`Section 2.1`)
- Scans `app.staff` for `company_id = p_company_id`, optional `p_branch_id`, and `LOWER(TRIM(COALESCE(status, ''))) <> 'deleted'`.
- Normalizes HR status matching `staff.html`: `'on-leave'`, `'inactive'`, or `'active'`.
- Outputs `total_staff`, `hr_active_staff` (`active_staff`), `on_leave_staff`, and `hr_inactive_staff` (`inactive_staff`).

### Step 4 — Salon-Wide Completed Bookings & Expenses Context (`Sections 2.2 & 2.3`)
- **Bookings KPI (`total_completed_bookings`):** Counts `DISTINCT b.booking_id` in `app.bookings_for_business_transaction` where `booking_date BETWEEN v_start_date AND v_end_date`, `booking_status = 'completed'`, and `payment_status = 'paid'`. Using `COUNT(DISTINCT booking_id)` prevents multi-staff bookings from being counted multiple times in the fleet KPI. Computes `avg_bookings_per_staff = ROUND(total_completed_bookings / total_staff, 1)`.
- **Salon Expenses Context (`salon_total_expenses`, `salon_expense_count`):** Sums all non-deleted rows (`COALESCE(status, 'active') <> 'deleted'`) from `app.expenses` in `(p_company_id, p_branch_id, v_start_date..v_end_date)`.

### Step 5 — Multi-Module Per-Staff Aggregation (`Section 2.4`)
Each staff member in the non-deleted `app.staff` pool is joined cleanly against 4 aggregated CTEs:

1. **Bookings (`booking_alloc` + `bk_agg`):**
   - Primary path unnests `b.staff_revenue_breakdown` reading `allocated_discount` and `net_allocated_revenue` (`COALESCE(net_allocated_revenue, GREATEST(0, allocated_revenue - allocated_discount))`), eliminating the previous triple-counting bug on multi-service bookings.
   - Legacy fallback when `staff_revenue_breakdown` is `NULL` or empty `[]`: splits `total_price`, `discount_amount`, and `final_amount` equally across valid UUIDs in `b.staff_id`.
   - Outputs per staff:
     - `completed_bookings` = `COUNT(DISTINCT booking_id)` for `completed + paid`
     - `service_revenue` = `SUM(alloc_net)` for `completed + paid`
     - `disc_amt` = `SUM(alloc_disc)` for `completed + paid AND alloc_disc > 0`
     - `refund_amt` = `SUM(alloc_net)` for `payment_status = 'refunded'` (never subtracted again from valid paid bookings!)

2. **Retail POS (`ps_agg` from `app.sales_for_business_transactions`):**
   - Filters sale timestamp in IST: `(sale.created_at AT TIME ZONE 'Asia/Kolkata')::date BETWEEN v_start_date AND v_end_date`.
   - Separate `'paid'` and `'refunded'` rows: `retail_units` (paid qty), `retail_refunded_units`, `retail_sales = GREATEST(0, paid_final - refunded_final)`, `disc_amt` on `'paid'` rows, and `refund_amt` on `'refunded'` rows.

3. **Memberships (`ms_agg` from `app.membership_purchases`):**
   - Attributed to `COALESCE(mp.assigned_by_user_id, mp.refunded_by_user_id)`.
   - Retained `membership_sales` sums `GREATEST(0, COALESCE(mp.final_amount, 0) - COALESCE(mp.refund_amount, 0))` across `'paid'` / `'partially_refunded'` rows (never subtracting full in-place refunds twice), while tracking `disc_amt` and `refund_amt`.

4. **Expenses (`ex_agg` from `app.expenses`):**
   - Sums non-deleted expenses (`COALESCE(status, 'active') <> 'deleted'`) grouped by `e.staff_id` within `e.date BETWEEN v_start_date AND v_end_date`.

5. **Per-Staff Totals & Activity Flag:**
   - `net_revenue` (`total_revenue`) = `service_revenue + retail_sales + membership_sales`
   - `gross_revenue` = `net_revenue + total_discounts + total_refunds`
   - `avg_ticket` = `ROUND(service_revenue / completed_bookings)` (when `completed_bookings > 0`, else `0`)
   - `has_activity` = `true` when staff had >= 1 booking, POS unit, membership sale, or refund in period.
   - Ordered by `net_revenue DESC, completed_bookings DESC, staff_name ASC`.

### Step 6 — Fleet Totals, Top Performer & Unified Payload (`Sections 2.5 & 3`)
- Aggregates `gross_total_revenue`, `net_total_revenue`, `total_discounts`, `total_refunds`, `staff_total_expenses`, `staff_expense_count`, and `performing_staff` across `v_staff_leaderboard`.
- Computes `avg_revenue_per_staff` (`ROUND(net_total_revenue / total_staff)`).
- Selects top performer only when `net_revenue > 0` (sets `top_performer_name = '—'` and `top_performer_pct = 0` otherwise).
- Returns:
  - `section`: `'staff_overview'`
  - `period`: `{ start_date, end_date }`
  - `overview_kpis` & `stat_cards` (supporting both legacy and standardized keys)
  - `staff_leaderboard` & `rows` (the same sorted per-staff array)

---

## 3. Standalone Frontend Architecture (`staff-report.html` + `staff-report.js`)
- **Direct Entry:** [reports.html](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/reports.html#L137) Staff Performance card opens [staff-report.html](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/staff-report.html) directly.
- **Top-Right Switcher Pills (`#subReportNavStrip`):** Seamlessly switches between `Staff Overview` (`staff-report.html`) and `Staff 360° Insights` (`report-detail.html?type=staff-insights&cat=staff`, configured in both [staff-report.html](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/staff-report.html#L703-L712) and [report-builder.js](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/scripts/reports/report-builder.js#L912-L1005)).
- **Option A Filters:** Only **Date Range** (`Today` default, `Last 7 Days`, `Last 30 Days`, `Custom Date Range` popover) + **Apply**, synced automatically with global header `branchChanged` / `branch:changed` events.
- **5 KPI Cards:**
  1. `Total Staff` (HR Active • On Leave • Inactive)
  2. `Completed Bookings` (Avg/staff • Performing count)
  3. `Net Staff Revenue` (Avg/Staff • Discounts)
  4. `Top Performer` (Top share revenue & %)
  5. `Logged Expenses` (Staff entries • Salon total expenses)
- **10-Column Leaderboard Table:** `Staff Member`, `Role`, `Status`, `Bookings`, `Service Rev`, `Retail Sales`, `Memberships`, `Expenses`, `Net Revenue`, `Action` (`View 360° ->` for each staff member), with 25-row pagination, client search across name/role/phone/email/status, formula-safe CSV export, and Print.
