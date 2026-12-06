# `get_staff_revenue_stats_across_three_modules` — Step-by-Step Technical Documentation

**Functions:**
- `app.get_staff_revenue_stats_across_three_modules(p_company_id uuid, p_staff_id uuid DEFAULT NULL, p_branch_id uuid DEFAULT NULL, p_start_date date DEFAULT NULL, p_end_date date DEFAULT NULL)` (`OID 45893`)
- `public.get_staff_revenue_stats_across_three_modules(...)` (`OID 45895`, thin `SECURITY DEFINER` wrapper delegating to `app.*`)

**Migration:** `supabase/migrations/20261206000004_upgrade_staff_360_three_modules_engine.sql` + `20261206000005` + `20261206000007`  
**Pre-change backup:** `database/backups/pre-staff360-upgrade/get_staff_revenue_stats_across_three_modules_backup.sql`  
**Frontend caller:** `callStaff360Rpc()` in `scripts/reports/report-modules/staff.js` (`report-detail.html?type=staff-insights&cat=staff`)

---

## 1. Purpose & Design

`get_staff_revenue_stats_across_three_modules` is the single unified analytics engine powering **Staff 360° Insights** while preserving full backward compatibility with multi-module API consumers (`staff_profile`, `bookings_module`, `pos_module`, `memberships_module`, `totals_across_modules`, `ratios`, `staff_leaderboard`).

When called:
- **With `p_staff_id` provided (`section = 'staff_360'`):** computes individual staff performance across **4 operational modules** (Bookings, Retail POS, Memberships, Expenses), salon-wide percentage shares (`spend_kpis`), breakdown cards (`breakdown`), 4-tab itemized ledgers (`ledger`), profile dossier (`profile` / `staff_profile`), and searchable staff list (`staff_directory`).
- **With `p_staff_id IS NULL` (`section = 'staff_overview'`):** returns `profile = null`, populated `staff_directory` (enabling the Staff 360 frontend to auto-select the first active staff member when `?staffId=` is omitted from the URL), salon/branch-scoped module totals, ratios, and the full fleet `staff_leaderboard`.

---

## 2. Step-by-Step Execution Flow Inside the RPC

### Step 0: Date Range Normalization (`Asia/Kolkata`)
- Evaluates `v_ist_today := (NOW() AT TIME ZONE 'Asia/Kolkata')::date`.
- Defaults `v_start_date` to `'2000-01-01'::date` (if `p_start_date IS NULL`) and `v_end_date` to `v_ist_today` (if `p_end_date IS NULL`).
- If `v_start_date > v_end_date`, swaps them automatically so inverted inputs never return empty datasets.

### Step 1: Security Gates (Section 1 — 8 Fail-Fast Checks)
1. **Gate 1.1 (`anon` Block):** Extracts caller JWT role and raises `42501` (`UNAUTHENTICATED`) if `'anon'`.
2. **Gate 1.2 (Mandatory Company ID):** Raises `P0001` (`'company_id is mandatory'`) if `p_company_id IS NULL`.
3. **Gate 1.3 (Tenant Access):** Calls `shared.verify_tenant_access(p_company_id, p_branch_id)` and raises `42501` (`Unauthorized`) on failure.
4. **Gate 1.4 (Branch Ownership):** If `p_branch_id IS NOT NULL`, verifies `(p_branch_id, p_company_id)` exists in `shared.branches`; otherwise raises `42501`.
5. **Gate 1.5 (Subscription):** Calls `shared.check_subscription(p_company_id)`.
6. **Gate 1.6 (Plan Feature Gate):** Calls `shared.check_plan_feature(p_company_id, 'report_staff_performance')`.
7. **Gate 1.7 (RBAC Permission Gate):** Calls `shared.check_permission(p_company_id, 'report_staff_performance_view')`.
8. **Gate 1.8 (Staff Ownership & Soft-Delete Guard):** If `p_staff_id IS NOT NULL`, verifies `app.staff` has a matching row with `staff_id = p_staff_id`, `company_id = p_company_id`, and `LOWER(TRIM(COALESCE(status, ''))) <> 'deleted'`; otherwise raises `42501`.

### Step 2: Staff Profile & Directory (Section 2)
1. When `p_staff_id IS NOT NULL`, builds both:
   - `v_staff_profile` (`staff_id`, `staff_name`, `role_name`, `phone`, `email`, `status`, `joined_at`, `services_offered`)
   - `v_profile` (`staff_id`, `name`, `role`, `phone`, `email`, `joined`, `status`, `services_offered`)
   - Uses `TO_CHAR(COALESCE(s.joined_at, s.created_at), 'DD Mon YYYY')` so null `joined_at` never produces null dates.
2. Always builds `v_staff_directory` from non-deleted rows in `app.staff` matching `p_company_id` and optional `p_branch_id`, ordered alphabetically by `staff_name ASC`.

### Step 3: Module 1 — Bookings Revenue & Ledger (Section 3)
Source tables: `app.bookings_for_business_transaction b` (plus `app.business_transactions` lateral fallback for legacy rows missing `b.payment_method`).

1. **Staff Attribution (`booking_alloc_raw` CTE):**
   - **Primary path:** Unnests `b.staff_revenue_breakdown` (`jsonb` array). Each item supplies:
     - `alloc_gross = allocated_revenue` (immutable pre-discount allocation across standalone & package services)
     - `alloc_disc = allocated_discount`
     - `alloc_net = COALESCE(net_allocated_revenue, GREATEST(0, alloc_gross - alloc_disc))`
     - `item_service_name = service_name`
   - **Legacy fallback path:** If `b.staff_revenue_breakdown` is `NULL` or empty `[]`, unnests valid UUIDs from `b.staff_id` and divides `total_price`, `discount_amount`, and `final_amount` equally across the `n` attributed staff members.
2. **Scoped Metric Aggregation (`scoped_agg`):**
   - **Completed & Paid:** `booking_status = 'completed' AND payment_status = 'paid'` -> `completed_count` (`COUNT(DISTINCT booking_id)`), `completed_revenue` (`SUM(alloc_net)`), `completed_gross_revenue` (`SUM(alloc_gross)`).
   - **Cancelled Missed Revenue:** `booking_status IN ('cancelled', 'cancel')` -> `cancelled_count`, `cancelled_missed_revenue` (`SUM(alloc_gross)`).
   - **No-Show Missed Revenue:** `booking_status IN ('no-show', 'noshow', 'no_show')` -> `noshow_count`, `noshow_missed_revenue` (`SUM(alloc_gross)`).
   - **Refunded:** `payment_status = 'refunded'` -> `refunded_count`, `refunded_amount` (`SUM(alloc_net)`).
   - **Discounts Given:** `booking_status = 'completed' AND payment_status = 'paid' AND alloc_disc > 0` -> `discounted_count`, `discounted_amount` (`SUM(alloc_disc)`).
   - **Gross Bookings Count:** `COUNT(DISTINCT booking_id)` across all statuses in range.
3. **No Double-Subtraction Fix:**
   - Full refunds update `payment_status` in-place to `'refunded'`, so refunded bookings are already excluded from `completed + paid`.
   - Therefore `v_net_service_revenue := v_completed_bookings_revenue` (it is **not** reduced again by `v_refunded_bookings_amount`).
   - `v_bookings_card_gross_revenue := v_completed_bookings_revenue + v_discounted_bookings_total_amount + v_refunded_bookings_amount`, preserving the accounting identity `gross - discounts - refunds = net`.
4. **Salon-Wide Benchmark (`salon_bk` CTE):** Computes `v_salon_bk_net_revenue` across all staff in `(p_company_id, p_branch_id, v_start_date..v_end_date)` for `%` share calculations.
5. **Bookings Ledger (`v_ledger_bookings`):** Groups by `booking_id` (`booking_per_row` CTE) so multi-service bookings produce one clean row per booking showing this staff member's assigned services (`STRING_AGG`) and their attributed `col_gross`, `col_discount`, and `col_final`. Resolves `col_payment` using `refund_method`/`payment_method` on `bfbt` with lateral fallback to `app.business_transactions`, and normalizes `col_status` (`Refunded`, `No-Show`, `Cancelled`, or `Completed`/`Pending`/`Confirmed`).

### Step 4: Module 2 — Retail POS Sales & Ledger (Section 4)
Source tables: `app.sales_for_business_transactions` and `app.discount_usages`.

1. **Paid Sales (`payment_status = 'paid'`):** Sums `total_quantity` (`gross_products_sold_quantity`), `COALESCE(total_price, final_amount)` (`gross_products_sales_revenue`), and `final_amount` (`paid_pos_final_amount`).
2. **Refund Transactions (`payment_status = 'refunded'`):** Unlike bookings/memberships, POS refunds insert separate `'refunded'` rows while keeping the original `'paid'` row as `'paid'`. Aggregates `COUNT(DISTINCT sale_id)` (`refunded_sales_count`), `SUM(ABS(total_quantity))` (`refunded_products_units`), and `SUM(ABS(final_amount))` (`total_refunded_sales_amount`).
3. **Discounts (`paid_sales` + `discount_by_sale` CTEs):** Counts distinct discounted paid sales and sums net discount (`discount_usages.discount_amount - reversal_amount`, falling back to `sales_for_business_transactions.discount_amount`).
4. **Net & Gross Formulas:**
   - `v_net_products_sales_revenue := GREATEST(0, v_paid_pos_final_amount - v_total_refunded_sales_amount)`
   - `v_pos_card_gross_revenue := v_paid_pos_final_amount + v_discounted_sales_total_amount`
5. **Salon Benchmark & Products Ledger:** Computes `v_salon_ps_net_revenue` across the company/branch and builds `v_ledger_products` ordered by `created_at DESC`.

### Step 5: Module 3 — Membership Purchases & Ledger (Section 5)
Source table: `app.membership_purchases mp` (`assigned_by_user_id`, fallback `refunded_by_user_id` if null).

1. **Paid / Retained Memberships:** Matches `LOWER(TRIM(COALESCE(mp.payment_status, ''))) IN ('paid', 'partially_refunded')`. Computes `sold_count`, `sold_revenue` using `GREATEST(0, COALESCE(mp.final_amount, 0) - COALESCE(mp.refund_amount, 0))`, and `sold_gross` from `COALESCE(mp.price, mp.final_amount, 0)`.
2. **Cancelled:** Matches `status IN ('cancelled', 'canceled')` for cancellation count and lost amount tracking.
3. **Refunded:** Matches `payment_status = 'refunded' OR COALESCE(refund_amount, 0) > 0` for `refunded_count` and `refunded_amount`.
4. **No Double-Subtraction Fix:** Because full refunds update `payment_status` to `'refunded'` in-place, they are already excluded from `paid` rows, and partial refunds are handled per-row via `GREATEST(0, final_amount - refund_amount)`. Therefore `v_net_membership_revenue := v_memberships_sold_revenue` directly (never subtracted a second time), and `v_memberships_card_gross_revenue := v_memberships_sold_revenue + v_discounted_memberships_total_amt + v_refunded_memberships_amount`.
5. **Salon Benchmark & Memberships Ledger:** Computes `v_salon_ms_net_revenue` and builds `v_ledger_memberships` ordered by `purchase_date DESC, created_at DESC`.

### Step 6: Module 4 — Expenses & Ledger (Section 6)
Source table: `app.expenses e`.

1. Filters by `company_id = p_company_id`, optional `branch_id`, `date BETWEEN v_start_date AND v_end_date`, and excludes soft-deleted expenses (`COALESCE(LOWER(TRIM(e.status)), 'active') <> 'deleted'`).
2. Computes:
   - `v_total_expenses` and `v_expense_count` filtered to `e.staff_id = p_staff_id` (or all in scope when `p_staff_id IS NULL`)
   - `v_salon_total_expenses` across all non-deleted expenses in the company/branch/period for `expenses_staff_pct`
3. Builds `v_ledger_expenses` ordered by `e.date DESC, e.created_at DESC` (`expense_id`, `date`, `col_date`, `category`, `col_category`, `notes`, `col_notes`, `amount`, `col_amount`, `col_payment = '—'`, `status`, `col_status`).

### Step 7: Combined Totals Across Modules (Section 7)
- `v_salon_total_net_revenue = v_salon_bk_net_revenue + v_salon_ps_net_revenue + v_salon_ms_net_revenue`
- `v_gross_total_revenue = v_bookings_card_gross_revenue + v_pos_card_gross_revenue + v_memberships_card_gross_revenue`
- `v_total_refunds_amount = v_refunded_bookings_amount + v_total_refunded_sales_amount + v_refunded_memberships_amount`
- `v_total_discounts_amount = v_discounted_bookings_total_amount + v_discounted_sales_total_amount + v_discounted_memberships_total_amt`
- `v_net_total_revenue = GREATEST(0, v_net_service_revenue + v_net_products_sales_revenue + v_net_membership_revenue)`
- `net_after_expenses = v_net_total_revenue - v_total_expenses`
- Algebraic identity holds across all modules and totals: `gross_total_revenue - total_discounts_amount - total_refunds_amount = net_total_revenue`.

### Step 8: Fleet-Wide Staff Leaderboard (Section 8)
Aggregates per non-deleted staff member in `app.staff`:
- Bookings (`bk_agg` via `staff_revenue_breakdown` + `staff_id` fallback, without subtracting discounts or refunds twice)
- Retail POS (`ps_agg`: paid minus refunded rows)
- Memberships (`ms_agg`: paid retained without subtracting full refunds twice)
- Expenses (`ex_agg`: non-deleted expenses by `staff_id`)
Returns `staff_leaderboard` sorted by `net_revenue DESC, staff_name ASC`.

### Step 9: Unified Response JSONB Contract (Section 9)
Top-level keys returned by `get_staff_revenue_stats_across_three_modules`:

| Top-Level Key | Purpose |
| :--- | :--- |
| `section` | `'staff_360'` when `p_staff_id IS NOT NULL`; `'staff_overview'` when `NULL` |
| `profile` / `staff_profile` | Staff dossier metadata including `services_offered` (`NULL` when `p_staff_id IS NULL`) |
| `spend_kpis` | 5 Staff 360 KPI cards (`total_revenue`, `bookings_revenue`, `products_revenue`, `memberships_revenue`, `total_expenses`, plus `%` shares & counts) |
| `breakdown` | Bookings, Products, Memberships, and Expenses card metrics (`gross`, `net`, counts, missed/refunded/discounted totals) |
| `revenue_mix` | Share breakdown of `net_total_revenue` across Bookings, Products, Memberships |
| `ledger` | `{ bookings, products, memberships, expenses }` formatted arrays for all 4 UI tabs |
| `staff_directory` | Non-deleted staff list (`staff_id`, `id`, `name`, `role`, `phone`, `email`, `status`) for search & auto-selection |
| `bookings_module`, `pos_module`, `memberships_module` | Preserved backward-compatible 3-module structures |
| `expenses_module` | `{ total_expenses, expense_count }` |
| `totals_across_modules` | Combined gross, refunds, discounts, net, activity count, expenses, and `net_after_expenses` |
| `ratios` | `appointment_fulfillment_rate`, `retail_multiplier`, `membership_conversion_rate`, `avg_service_ticket`, `discount_margin_erosion_pct` |
| `staff_leaderboard` | Per-staff summary across all 4 modules ordered by `net_revenue DESC` |

---

## 3. Frontend Wiring Summary
- `scripts/reports/report-modules/staff.js`:
  - `callStaff360Rpc()` now invokes `supabase.rpc('get_staff_revenue_stats_across_three_modules', { p_company_id, p_staff_id, p_branch_id, p_start_date, p_end_date })`.
  - When `?staffId=` is omitted from the URL, `loadStaffProfile()` receives `profile: null` and `staff_directory: [...]`, automatically selects the first staff member (`staff_directory[0].staff_id`), and reloads the 360° profile cleanly.
  - All 5 KPI cards (`Total Revenue`, `Bookings Revenue`, `Products Revenue`, `Memberships Revenue`, `Total Expenses`), 3 breakdown cards, dossier header, and 4 ledger tabs (`Booking Sales`, `Product Sales`, `Membership Sales`, `Expenses`) read directly from this single RPC response.
  - `Staff Overview` (`callStaffOverviewRpc`) remains separate and continues to use `get_staff_reports`.
- `scripts/reports/report-builder.js`: cache-busting query string bumped to `?v=8` for `./report-modules/staff.js?v=8`, and legacy `?type=staff-overview` / `?type=staff` bookmarks redirect automatically to `staff-report.html`.
