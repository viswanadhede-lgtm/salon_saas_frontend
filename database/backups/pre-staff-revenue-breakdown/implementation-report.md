# Staff Revenue Breakdown — End-to-End Implementation Report

- **Supabase Project Name:** `BharathBots`
- **Supabase Project Reference:** `qxmgyxjwpxkdbgldpdil` (`ap-south-1`, PostgreSQL `17.6.1.104`)
- **Pre-Implementation Baseline:** `database/backups/pre-staff-revenue-breakdown/` (`booking-rpcs-before.sql`, `booking-rpcs-metadata-before.txt`, `booking-transaction-table-before.txt`) — all three files remain completely untouched.

---

## 1. Frontend Files Changed

- **`scripts/global-booking-modal.js`** (`+262 / -13` lines)
  - Reused `calculatePackageStaffRevenue()` (`L62-L233`) without modifying its algorithm, breakdown preview UI modal, CSS (`styles/global-booking-modal.css`), or equal-split package pricing.
  - Added currency parsing and allocation payload builders:
    - `toNonNegativeCents()`
    - `buildStandaloneRevenueBreakdown()` (`direct` 100% allocation on standalone services, supporting `>= 0` selling price)
    - `findMatchingAllocationIndex()` (matches package allocations primarily by `uid` and `serviceId`, falling back cleanly to positional index)
    - `buildPackageRevenueBreakdowns()` (calls `calculatePackageStaffRevenue()` once per package instance, verifies integer-cent reconciliation against `packagePriceCents`, formats `allocation_percentage` to 6 decimal places and monetary figures in exact cents)
    - `prepareBookingStaffRevenueBreakdowns()` (pre-flight validator across all standalone & package items)
  - Updated `openEditModal()` (`L1791-L1800`) to prefer `livePackagesDB` when resolving `pkg.packageName` (keeping parenthetical regex fallback) and to sum reconstructed `row.price` values in integer cents (`Math.round(... * 100) / 100`), preserving historical package selling prices instead of overwriting with current catalogue `final_price`.
  - Updated Create pre-flight check in `#btnConfirmBooking` to run `prepareBookingStaffRevenueBreakdowns()` **before** `create_customer_atomic` so invalid allocations never create orphaned customer rows.
  - Updated `buildPayloads()` and `createBookings()` (`create_booking_atomic` -> `p_services`), and the active `if (editModeBookingId)` submission branch (`update_booking_atomic` -> `p_services`) to attach identical `staff_revenue_breakdown` objects on every service item while preserving every existing field (`price`, `booking_status` vs `status`, durations, times, discounts).
- **Intentionally left unchanged:**
  - `styles/global-booking-modal.css`
  - Existing Staff Revenue Breakdown modal & `calculatePackageStaffRevenue()`
  - `scripts/bookings/booking-edit-modal.js` (delegates active edits to `window.openGlobalEditBookingModal`; unused legacy fallback path left untouched per scope)

---

## 2. Database Migrations Added & Applied

- **`supabase/migrations/20261206000001_add_staff_revenue_breakdown_to_booking_rpcs.sql`** (Applied to `qxmgyxjwpxkdbgldpdil`)
  - Created private helper `app._validate_and_build_staff_revenue_breakdown(p_company_id uuid, p_branch_id uuid, p_services jsonb, p_line_ids uuid[], p_mode text, p_booking_id uuid)` (`SECURITY INVOKER`, restricted to `postgres, service_role` only).
  - Updated `app.create_booking_atomic` and `app.update_booking_atomic` via targeted `CREATE OR REPLACE FUNCTION` (zero drops, zero overloads, zero schema alterations, zero historical backfills).

---

## 3. RPCs Changed & Verification vs `booking-rpcs-before.sql`

### A. `app.create_booking_atomic` (OID `44794`)
- **Changed sections:**
  - Declared `v_line_item_ids uuid[]`, `v_service_idx integer`, and `v_staff_revenue_breakdown jsonb`.
  - Pre-allocated `app.bookings.id` UUIDs per `p_services` element and called `app._validate_and_build_staff_revenue_breakdown(..., p_mode := 'create')` right after customer verification.
  - Used `v_line_item_ids[v_service_idx]` when inserting into `app.bookings`.
  - Added `staff_revenue_breakdown` to the `INSERT INTO app.bookings_for_business_transaction` column/value list.
- **Reason:** Validate client-supplied breakdowns server-side and persist canonical JSONB attribution alongside the booking transaction record.
- **Catalog parity vs `booking-rpcs-before.sql`:**
  - Signature & default arguments: **Unchanged**
  - Return type (`uuid`): **Unchanged**
  - Security mode (`SECURITY DEFINER`): **Unchanged**
  - Owner (`postgres`) & ACLs (`PUBLIC`, `postgres`, `anon`, `authenticated`, `service_role`): **Unchanged**
  - `search_path` (`platform, shared, app, public, pg_temp`), volatility (`v`), strict (`false`), parallel (`u`): **Unchanged**

### B. `app.update_booking_atomic` (OID `44812`)
- **Changed sections:**
  - Declared `v_line_item_ids uuid[]`, `v_service_idx integer`, and `v_staff_revenue_breakdown jsonb`.
  - Pre-allocated `app.bookings.id` UUIDs and called `app._validate_and_build_staff_revenue_breakdown(..., p_mode := 'edit', p_booking_id := p_booking_id)` **after** lifecycle/payment guards and **before** `DELETE FROM app.bookings` so historical booking package totals can be verified against `app.bookings` before replacement.
  - Used `v_line_item_ids[v_service_idx]` when reinserting `app.bookings`.
  - Added `staff_revenue_breakdown` to the recreated `INSERT INTO app.bookings_for_business_transaction` row (writing `NULL` cleanly when legacy payloads omit the key, preventing stale attribution reuse).
- **Reason:** Keep attribution synchronized when services, packages, or staff assignments change during booking edits.
- **Catalog parity vs `booking-rpcs-before.sql`:**
  - Signature & default arguments: **Unchanged**
  - Return type (`jsonb`): **Unchanged**
  - Security mode (`SECURITY DEFINER`): **Unchanged**
  - Owner (`postgres`) & ACLs (`PUBLIC`, `postgres`, `anon`, `authenticated`, `service_role`): **Unchanged**
  - `search_path` (`platform, shared, app, public, pg_temp`), volatility (`v`), strict (`false`), parallel (`u`): **Unchanged**

### Backward Compatibility & Security Validation (`app._validate_and_build_staff_revenue_breakdown`)
- If `staff_revenue_breakdown` is omitted / `NULL` on **all** `p_services` entries (legacy caller): stores `NULL` cleanly (and resets stale attribution on Edit).
- Rejects mixed/partial payloads (`22023`), invalid JSONB types, wrong `schema_version`, missing/deleted `staff_id`, cross-tenant/branch `service_id`/`package_id`, tampered `original_service_price` (checked against `app.services.price`), `package_selling_price` mismatches (`app.packages.final_price` on Create; existing `app.bookings` package sum or `final_price` for newly added packages on Edit), and server-recomputed largest-remainder allocation discrepancies.

---

## 4. RPCs Inspected & Intentionally Left Unchanged

- **`app.process_booking_payment_atomic` (OID `44827`):** `bodyChanged = false`. Updates only `payment_status`, `payment_method`, `discount_*`, `final_amount`, and `updated_at` in place; never deletes/recreates `app.bookings_for_business_transaction` rows and leaves `staff_revenue_breakdown` intact.
- **`app.process_booking_refund_atomic` (OID `44845`):** `bodyChanged = false`. Updates only `payment_status`, `payment_method`, `refund_method`, and `updated_at` in place; leaves the original `staff_revenue_breakdown` attribution completely untouched.
- **Companion `public.*` wrappers** (`public.create_booking_atomic` OID `44796`, `public.update_booking_atomic` OID `44814`, `public.process_booking_payment_atomic` OID `44829`, `public.process_booking_refund_atomic` OID `44847`): All 4 `bodyChanged = false`, unchanged OIDs, signatures, and delegation to `app.*`.

---

## 5. JSONB Structures Implemented

### A. Outgoing `p_services[].staff_revenue_breakdown` (Per-Service Request Payload)
- **Standalone service (`package_id: null`):**
  ```json
  {
    "schema_version": 1,
    "source_type": "standalone_service",
    "allocation_method": "direct",
    "source_selling_price": 500,
    "allocation_percentage": 100,
    "allocated_revenue": 500
  }
  ```
- **Package service (`package_id != null`):**
  ```json
  {
    "schema_version": 1,
    "source_type": "package_service",
    "allocation_method": "proportional_original_service_price",
    "package_id": "package-001",
    "package_name": "Premium Package",
    "package_selling_price": 1199,
    "original_service_price": 1000,
    "package_original_services_total": 1500,
    "allocation_percentage": 66.666667,
    "allocated_revenue": 799.33
  }
  ```

### B. Persisted Storage in `app.bookings_for_business_transaction.staff_revenue_breakdown`
Because `app.bookings_for_business_transaction` maintains **one consolidated row per `booking_id`** (while `app.bookings` maintains one row per service), per confirmed design decision no new database column was added; instead, `app.bookings_for_business_transaction.staff_revenue_breakdown` stores a consolidated **JSONB array** ordered 1:1 with `app.bookings` rows, where each element contains its linked `booking_item_id` (`app.bookings.id`), `service_id`, `package_id`, `service_name`, `staff_id`, `staff_name`, `price`, and all canonical breakdown fields (`schema_version`, `source_type`, `allocation_method`, ..., `allocated_revenue`).

---

## 6. Tests Executed & Results

1. **Syntax Check:** `node --check scripts/global-booking-modal.js` — **Passed**.
2. **Frontend Unit & Mocked RPC Payload Capture Suite (`scratch/test_frontend_breakdown.js`):** **Passed (`ALL_FRONTEND_UNIT_AND_PAYLOAD_TESTS_PASSED (9 suites)`)**:
   - Single standalone service (`direct`, 100%).
   - Multiple standalone services (same staff & different staff).
   - Single package with all services assigned to one staff (proportional allocation across all rows).
   - Single package with multiple staff & odd-cent rounding (`₹1,199` / `₹1,500` original -> `₹799.33` + `₹399.67` = `₹1,199.00`).
   - Two packages with different/mixed staff in one booking (each reconciles independently).
   - Duplicate `service_id` inside package + overlapping standalone service (exact `uid` matching).
   - Mixed 9-entry booking (`create_booking_atomic` payload spy: `p_services.length === 9`, `SUM(price) === 2699`, `SUM(allocated_revenue) === 2699.00`, staff totals: Staff A `500`, B `500`, C `1000`, D `419.40`, E `279.60`).
   - Zero-priced standalone service allowed (`0` revenue, `100%`).
   - Negative validation gates blocked cleanly (missing staff, invalid/missing original catalogue price, negative package price, negative standalone price, empty package services) — and verified new-customer creation (`create_customer_atomic`) is blocked before execution when validation fails.
   - Edit flow with changed catalogue package price (`1199 -> 1400` in catalog) preserved historical `1199` sale price and recalculated allocations on `update_booking_atomic` after staff reassignment (`stf-a` -> `stf-e`).
3. **Database E2E & Security Verification (`scratch/verify_db_and_phase7.js`):** **Passed inside rolled-back `DO $$` transaction (`ZERO` live rows persisted or altered)**:
   - Tested `public.create_booking_atomic` with live fixtures (`Haircut` ₹299 standalone + `"Hair package"` ₹799 [`Haircolor` ₹600 + `Haircut` ₹299]):
     - Stored column type confirmed `jsonb` (`array`, length `3`), `booking_item_id` mapped to `app.bookings.id`, `allocated_revenue` = `[299.00, 533.26, 265.74]` summing to exact `1098.00 == total_price`.
   - Tested `public.update_booking_atomic` with staff change -> breakdown recalculated for new staff.
   - Tested `public.update_booking_atomic` omitting breakdown -> `staff_revenue_breakdown` cleanly reset to `NULL`.
   - Tested `public.process_booking_payment_atomic` (with ₹50 manual discount) & `public.process_booking_refund_atomic` -> verified `staff_revenue_breakdown` remained byte-for-byte identical (`payment_preserved = true`, `refund_preserved = true`).
   - Tested tampered `allocated_revenue` and partial payload -> both rejected with `SQLSTATE 22023`.
   - Verified live pre/post row counts untouched: `app.bookings = 23`, `app.bookings_for_business_transaction = 9` (`0` non-null historical breakdown rows), `app.business_transactions = 56`.
   - Verified `app.bookings_for_business_transaction` remains `LOCKED`, 32 columns, `#32 staff_revenue_breakdown jsonb`, zero duplicate overloads.

---

## 7. Limitations & Notes

1. **Repeated Purchases of the Same `package_id`:** As noted in Phase 3.6, `openEditModal()` groups `app.bookings` rows by `row.package_id` (since neither `app.bookings` nor `app.bookings_for_business_transaction` has a separate package-instance UUID), and step-level SQL group validation (`GROUP BY package_id`) matches this 1:1. Repeated distinct purchases of the *same* `package_id` in one booking are therefore combined into one package group on edit/validation; the Picker UI already treats each `package_id` as a toggleable selection in create mode.
2. **Inactive/Deleted Catalogue Service on Historical Edit:** `liveServicesDB` filters out inactive/deleted services; if an old booking containing an inactive service inside a package is edited, allocation pre-flight will refuse partial calculation and block submission cleanly rather than guessing weights.
3. **Legacy Fallback Modal:** `scripts/bookings/booking-edit-modal.js`'s unused fallback form (when `window.openGlobalEditBookingModal` is absent) does not generate `staff_revenue_breakdown`; in `app-layout.js` / `global-auth-guard.js`, active edits route through `global-booking-modal.js`.
4. **Historical Data & Reporting Queries:** Existing `9` bookings keep `staff_revenue_breakdown = NULL` (no backfill performed per instructions). Downstream reporting RPCs (`app.get_staff_reports`, `app.get_staff_revenue_stats_across_three_modules`) were not modified in this task and will consume `bfbt.staff_revenue_breakdown` in a future reporting enhancement.

---

## 8. Final Project Confirmation

- All verification and migration steps ran strictly against Supabase project **`BharathBots`** (`qxmgyxjwpxkdbgldpdil`).
