# Payment Discount & Full Refund Correction — Implementation Report

- **Supabase Project:** `BharathBots` (`qxmgyxjwpxkdbgldpdil`, `ap-south-1`)
- **Append-Only Migration:** [`supabase/migrations/20261206000003_fix_payment_discount_and_full_refund_srb.sql`](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/supabase/migrations/20261206000003_fix_payment_discount_and_full_refund_srb.sql) (Applied live to `qxmgyxjwpxkdbgldpdil`)
- **Pre-Existing Baseline & Backups Preserved:**
  - [`database/backups/pre-staff-revenue-breakdown/booking-rpcs-before.sql`](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/database/backups/pre-staff-revenue-breakdown/booking-rpcs-before.sql) (Untouched)
  - [`database/backups/pre-staff-revenue-breakdown/booking-rpcs-metadata-before.txt`](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/database/backups/pre-staff-revenue-breakdown/booking-rpcs-metadata-before.txt) (Untouched)
  - [`database/backups/pre-staff-revenue-breakdown/booking-transaction-table-before.txt`](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/database/backups/pre-staff-revenue-breakdown/booking-transaction-table-before.txt) (Untouched)
  - [`database/backups/pre-staff-revenue-breakdown/implementation-report.md`](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/database/backups/pre-staff-revenue-breakdown/implementation-report.md) (Restored to committed `HEAD` baseline)
  - [`supabase/migrations/20261206000001_add_staff_revenue_breakdown_to_booking_rpcs.sql`](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/supabase/migrations/20261206000001_add_staff_revenue_breakdown_to_booking_rpcs.sql) (Untouched)
  - [`supabase/migrations/20261206000002_update_payment_refund_staff_revenue_breakdown.sql`](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/supabase/migrations/20261206000002_update_payment_refund_staff_revenue_breakdown.sql) (Untouched; superseded append-only by `20261206000003`)

---

## 1. Migration History & Live Database State Verified Before Applying

1. **Migration Tracking Inspection:** `supabase_migrations.schema_migrations` does not exist on `qxmgyxjwpxkdbgldpdil`; migrations in this repository are applied directly via SQL execution and tracked in `supabase/migrations/`. Both `20261206000001` and `20261206000002` were verified present on live DB functions prior to authoring `20261206000003`.
2. **Live `app.bookings_for_business_transaction` Data Check:** Only **1 live row** existed prior to migration 3 (`booking_id = e813ebf6-3f51-4e20-8916-99aa9c9fe343`, `payment_status = 'unpaid'`, `discount_amount = 0`, `final_amount = 1897`), confirming no production row carried deprecated `gross_allocated_revenue` / `discount_allocated` keys or a `NULL`-wiped refund breakdown.

---

## 2. Surgical Fixes Applied in `20261206000003`

### A. `app.process_booking_payment_atomic` (`OID 44827`)
- Unlocked via `protection.unlock_object('process_booking_payment_atomic', ...)`, updated via `CREATE OR REPLACE FUNCTION`, and re-locked cleanly.
- **Lifecycle hardening:** Added `IF LOWER(COALESCE(v_payment_status, '')) = 'refunded'` rejection alongside existing `paid` and `cancelled` guards; keeps `FOR UPDATE` row lock on `app.bookings_for_business_transaction`.
- **Immutable Gross + Canonical Net Structure (Zero-Discount & Discounted Uniformly):**
  - When `staff_revenue_breakdown` is a non-empty JSONB array:
    - Strips any deprecated `gross_allocated_revenue` / `discount_allocated` keys if present.
    - Leaves **`allocated_revenue`** strictly **immutable** as original gross service/package revenue attribution.
    - Computes **`allocated_discount`** in integer paise/cents via largest-remainder weighted by each row's `allocated_revenue` when `v_verified_discount > 0`, and **`0.00`** when `v_verified_discount = 0` (`or v_total_alloc_cents = 0`).
    - Stores **`net_allocated_revenue`** = `allocated_revenue - allocated_discount`.
  - **SQL Post-Calculation Reconciliation Guard:** Explicitly sums the resulting JSONB array and raises an exception if:
    - `SUM(allocated_revenue) <> total_price` (in paise/cents),
    - `SUM(allocated_discount) <> v_verified_discount`, or
    - `SUM(net_allocated_revenue) <> v_final`.

#### Example Element Structure (`₹1,098.00` booking with `₹100.00` manual discount -> `₹998.00` final)
```json
{
  "service_name": "Haircut",
  "price": 299,
  "allocated_revenue": 299,
  "allocated_discount": 27.23,
  "net_allocated_revenue": 271.77
}
```
And on a `₹0` discount settlement:
```json
{
  "service_name": "Haircut",
  "price": 299,
  "allocated_revenue": 299,
  "allocated_discount": 0,
  "net_allocated_revenue": 299
}
```

---

### B. `app.process_booking_refund_atomic` (`OID 44845`)
- Unlocked via `protection.unlock_object('process_booking_refund_atomic', ...)`, updated via `CREATE OR REPLACE FUNCTION`, and re-locked cleanly.
- **History Preservation:** Removed `staff_revenue_breakdown = NULL` from Step 2 (`UPDATE app.bookings_for_business_transaction`). Refunded bookings retain full historical `allocated_revenue`, `allocated_discount`, and `net_allocated_revenue`.
- **Zero Retained Staff Revenue Rule:** Retained staff revenue is determined by authoritative database refund status:
  ```sql
  CASE
      WHEN LOWER(TRIM(COALESCE(bfbt.payment_status, ''))) = 'refunded' THEN 0
      ELSE COALESCE(
          (el->>'net_allocated_revenue')::numeric,
          (el->>'allocated_revenue')::numeric,
          0
      )
  END
  ```
- **Authoritative Captured/Refundable Amount Calculation:**
  - Scans `app.business_transactions` (`reference_id = p_booking_id AND reference_type = 'booking'`) and aggregates net captured paid amounts using `COALESCE(bt.final_amount, CASE WHEN bt.amount IS NOT NULL THEN GREATEST(0, bt.amount - COALESCE(bt.discount_amount, 0)) ELSE NULL END, 0)` minus prior `'refunded'` transactions (`v_total_refunded_tx`), falling back safely to discounted `bfbt.final_amount` (or `GREATEST(0, total_price - COALESCE(discount_amount, 0))`) only when legacy paid bookings lack a `bt` paid row. Never blindly refunds original gross booking price when discounts were applied.
- **Strict No-Partial / Excessive / Duplicate DB Enforcement:**
  - **Duplicate refund guards:** Rejects if `LOWER(COALESCE(v_booking.payment_status, '')) = 'refunded'` **or** if `v_refunded_tx_count > 0 OR v_total_refunded_tx > 0` in `app.business_transactions` (catching diverged table state as well).
  - **Paid status guard:** Rejects unpaid/non-paid bookings (`LOWER(COALESCE(v_booking.payment_status, '')) <> 'paid'`, or missing paid transaction + non-paid `bfbt`).
  - **Zero refundable balance guard:** Rejects if `v_refundable_cents <= 0` (`No refundable payment balance remains for booking ...`).
  - **Full-refund equality check when `p_refund_amount IS NOT NULL` (paise/cents `BIGINT` comparison):**
    - Rejects `<= 0` (`Refund amount must be greater than zero.`)
    - Rejects `< v_refundable_cents` (`Partial refunds are not allowed: requested amount (...) is less than full refundable amount (...).`)
    - Rejects `> v_refundable_cents` (`Refund amount (...) exceeds full refundable amount (...).`)
    - Only an exact full match (`= v_refundable_cents`) or omitted `p_refund_amount` (`NULL`, used by `scripts/rebook-refund/refund-workflow.js`) proceeds, settling exact `v_refundable_amount`.

---

## 3. Catalog Parity, Wrappers & Protection Locks Verified

All pre-existing signatures, default arguments, return types (`jsonb` for payment/refund; `uuid` for create; `jsonb` for update), `SECURITY DEFINER`, owners (`postgres`), `search_path` (`platform, shared, app, public, pg_temp`), volatility (`v`), strict (`false`), parallel (`u`), and ACLs match [`booking-rpcs-metadata-before.txt`](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/database/backups/pre-staff-revenue-breakdown/booking-rpcs-metadata-before.txt) identically, with zero duplicate overloads:

- `app.create_booking_atomic` (`OID 44794`) — Unchanged since `20261206000001`
- `app.update_booking_atomic` (`OID 44812`) — Unchanged since `20261206000001`
- `app.process_booking_payment_atomic` (`OID 44827`) — Updated cleanly by `20261206000003`
- `app.process_booking_refund_atomic` (`OID 44845`) — Updated cleanly by `20261206000003`
- `app._validate_and_build_staff_revenue_breakdown` (`OID 46754`) — Unchanged since `20261206000001`
- Companion `public.*` wrappers (`44796`, `44814`, `44829`, `44847`) — Untouched (`bodyChanged = false`)
- All 7 checked rows in `protection.protected_objects` (`bookings`, `bookings_for_business_transaction`, `business_transactions`, `create_booking_atomic`, `update_booking_atomic`, `process_booking_payment_atomic`, `process_booking_refund_atomic`) verified `status = "LOCKED"`.

---

## 4. Reporting RPCs — Current Limitations Reported Separately

Per scope, reporting RPCs were **not** modified:
- **`app.get_staff_reports` (`OID 45909`)** and **`app.get_staff_revenue_stats_across_three_modules` (`OID 45893`)** currently unnest comma-separated `app.bookings_for_business_transaction.staff_id` and credit `b.final_amount` (when `booking_status = 'completed' AND payment_status = 'paid'`), `ABS(b.final_amount)` on `payment_status = 'refunded'`, and `b.discount_amount` without reading `bfbt.staff_revenue_breakdown`.
- Consequently, until a future reporting migration is requested, multi-staff bookings (including package + standalone combinations) in staff reports do not yet allocate revenue per staff via `(el->>'net_allocated_revenue')` or exclude refunded items directly from `bfbt.staff_revenue_breakdown` via `payment_status = 'refunded'`.

---

## 5. Rolled-Back Verification Test Results (`verify_discount_refund_v3.js`)

All tests executed inside a single rolled-back `DO $$` block on `qxmgyxjwpxkdbgldpdil` against live company/branch/catalogue/staff fixtures (`Haircut` ₹299 standalone + `"Hair package"` ₹799 [`Haircolor` ₹600 + `Haircut` ₹299]; `total_price = 1098`):

1. **Test 1 — Zero-Discount Payment (`p_discount_amount = 0`, `p_final_amount = 1098`):**
   - `gross_immutable = true` (`allocated_revenue`: `[299, 533.26, 265.74]`)
   - `allocated_discount`: `[0, 0, 0]` (`SUM = 0`)
   - `net_allocated_revenue`: `[299, 533.26, 265.74]` (`SUM = 1098`)
   - Retained staff revenue: `1098`
2. **Test 2 — Discounted Payment (`₹100` manual discount, `p_final_amount = 998`) + Explicit Full Net Refund (`998`):**
   - `gross_immutable = true` (`allocated_revenue` unchanged: `[299, 533.26, 265.74]`, `SUM = 1098`)
   - `allocated_discount` via largest-remainder: `[27.23, 48.57, 24.20]`, **`sum_allocated_discount = 100`**
   - `net_allocated_revenue`: `[271.77, 484.69, 241.54]`, **`sum_net_allocated_revenue = 998`**
   - Deprecated keys (`gross_allocated_revenue`, `discount_allocated`) verified absent
   - `retained_before_refund = 998`
   - Explicit full net refund (`p_refund_amount => 998`) succeeded: `refund_amount_settled = 998`, **`refund_preserved_exact_jsonb = true`** (`allocated_revenue`, `allocated_discount`, `net_allocated_revenue` unchanged), **`retained_after_refund = 0`**
3. **Test 2 Negative / Guard Rejections (all rejected as expected):**
   - Partial refund (`500 < 998`): `Partial refunds are not allowed: requested amount (500) is less than full refundable amount (998).`
   - Zero refund (`0`): `Refund amount must be greater than zero.`
   - Excessive / gross-price refund (`1098 > 998` after ₹100 discount): `Refund amount (1098) exceeds full refundable amount (998).`
   - Duplicate refund (`bfbt.payment_status = 'refunded'`): `Booking ... has already been refunded.`
   - Diverged-status duplicate refund (`bfbt.payment_status` manually flipped back to `'paid'` while `'refunded'` row exists in `app.business_transactions`): `Booking ... has already been refunded.`
   - Unpaid booking refund attempt: `No paid transaction found for booking: .... Only paid bookings can be refunded.`
4. **Test 3 — Default `p_refund_amount = NULL` Full Refund (`refund-workflow.js` caller path):**
   - On a ₹1,098 booking with ₹100 discount (`₹998` paid): settled exact **`refund_amount_settled = 998`** (captured net amount, NOT gross `1098`), **`preserved_jsonb = true`**, **`retained_after_refund = 0`**.
5. **Test 4 — 100% Discount (`1098` discount, `0` final):**
   - `sum_allocated_revenue = 1098`, `sum_allocated_discount = 1098`, `sum_net_allocated_revenue = 0`.
   - Refund attempt rejected cleanly: `No refundable payment balance remains for booking ....`
6. **Pre/Post Live Row Counts Verified Identical:**
   - Pre-test: `{"bk_cnt":28,"bfbt_cnt":1,"bfbt_non_null_srb":1,"bt_cnt":57}`
   - Post-test: `{"bk_cnt":28,"bfbt_cnt":1,"bfbt_non_null_srb":1,"bt_cnt":57}`
