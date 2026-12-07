# `get_customer_360_report` (Customer 360° Insights) — Full Technical & Column Reference

**Functions:**
- `app.get_customer_360_report(p_company_id uuid, p_customer_id uuid DEFAULT NULL, p_branch_id uuid DEFAULT NULL, p_start_date date DEFAULT NULL, p_end_date date DEFAULT NULL)` (`OID 46852`)
- `public.get_customer_360_report(...)` (`OID 46854`, thin `SECURITY DEFINER` PostgREST wrapper delegating to `app.*`)

**Migration:** [20261207000001_create_customer_360_report_rpc.sql](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/supabase/migrations/20261207000001_create_customer_360_report_rpc.sql)  
**Frontend Caller:** `renderCustInsights()` -> `callCustomer360Rpc()` in [scripts/reports/report-modules/customers.js](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/scripts/reports/report-modules/customers.js) (`report-detail.html?type=cust-insights&cat=customers`)

---

## 1. Purpose & Parameters

`get_customer_360_report` returns a single customer's complete 360° profile dossier, 5 financial & activity stat cards (`a`–`m`), 3 itemized activity ledgers (`n`–`p`), and the company/branch `crm_directory` for customer search.

| Parameter | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `p_company_id` | `uuid` | *(required)* | Tenant company identifier (`P0001` raised if `NULL`) |
| `p_customer_id` | `uuid` | `NULL` | Target customer UUID; if `NULL`, returns `profile = null`, zeroed metrics, and `crm_directory` for UI auto-selection |
| `p_branch_id` | `uuid` | `NULL` | Optional global branch filter (`NULL` = All Branches) |
| `p_start_date` | `date` | `v_ist_today - 29 days` | Start date in `Asia/Kolkata` (auto-swapped if `p_start_date > p_end_date`) |
| `p_end_date` | `date` | `v_ist_today` | End date in `Asia/Kolkata` |

---

## 2. Fail-Fast Security Gates (Section 1 — 8 Checks)

Executed before any data queries run:
1. **Gate 1.1 (`anon` Block):** Reads JWT role (`request.jwt.claim.role` / `auth.role()`); raises `42501` (`UNAUTHENTICATED`) for `'anon'`. *(Wrapper grants are also revoked from `PUBLIC`/`anon`; `app.*` direct execution is revoked from `authenticated`.)*
2. **Gate 1.2 (Mandatory Company ID):** Raises `P0001` if `p_company_id IS NULL`.
3. **Gate 1.3 (Tenant & Branch Access):** Enforces `shared.verify_tenant_access(p_company_id, p_branch_id)` (`42501`).
4. **Gate 1.4 (Branch Ownership):** When `p_branch_id IS NOT NULL`, verifies `(p_branch_id, p_company_id)` in `shared.branches` (`42501`).
5. **Gate 1.5 (Active Subscription):** Calls `shared.check_subscription(p_company_id)`.
6. **Gate 1.6 (Plan Feature):** Calls `shared.check_plan_feature(p_company_id, 'report_customers')`.
7. **Gate 1.7 (RBAC Permission):** Calls `shared.check_permission(p_company_id, 'report_customers_view')`.
8. **Gate 1.8 (Customer Ownership & Non-Deleted Guard):** When `p_customer_id IS NOT NULL`, verifies `(customer_id = p_customer_id AND company_id = p_company_id AND LOWER(TRIM(COALESCE(status, ''))) <> 'deleted')` in `app.customers` (`42501`).

---

## 3. Source Tables & Exact Columns Used

### A. Customer Profile & Directory (`app.customers c`)
- **Columns:** `customer_id`, `company_id`, `branch_id`, `customer_name`, `customer_phone`, `customer_email`, `dob`, `tags`, `notes`, `status`, `created_at`
- **Filters:** `c.company_id = p_company_id`, `(p_branch_id IS NULL OR c.branch_id = p_branch_id)` (for `crm_directory`), `LOWER(TRIM(COALESCE(c.status, ''))) <> 'deleted'`
- **Outputs:** `crm_directory` (sorted alphabetically by `customer_name`) and single-customer `profile` (`dob_formatted`, `joined` in `Asia/Kolkata`, `tags`, etc.).

### B. Bookings Module (`app.bookings_for_business_transaction b`)
- **Columns:** `booking_id`, `company_id`, `branch_id`, `customer_id`, `customer_name`, `service_name`, `staff_name`, `booking_date`, `start_time`, `total_price`, `discount_amount`, `discount_name`, `final_amount`, `booking_status`, `payment_status`, `created_at`, `updated_at`
- **Filters & Deduplication:** `DISTINCT ON (b.booking_id)` ordered by `updated_at DESC NULLS LAST, created_at DESC NULLS LAST`, filtered by `b.company_id = p_company_id`, `(p_branch_id IS NULL OR b.branch_id = p_branch_id)`, `b.customer_id = p_customer_id`, and `b.booking_date BETWEEN v_start_date AND v_end_date`.
- **Calculations:**
  - **`b. Net Bookings Revenue (`net_bookings_revenue`):** `SUM(COALESCE(final_amount, total_price, 0))` where `booking_status = 'completed' AND payment_status = 'paid'`
  - **`f1. Booking Refunds (`bookings_refunds`):** `SUM(ABS(COALESCE(final_amount, total_price, 0)))` where `payment_status = 'refunded'`
  - **`g. Completed Bookings (`completed_bookings`):** `COUNT(*)` where `booking_status = 'completed' AND payment_status = 'paid'`
  - **`h. Cancelled Bookings (`cancelled_bookings`):** `COUNT(*)` where `booking_status = 'cancelled'`
  - **`i. No-Show Bookings (`noshow_bookings`):** `COUNT(*)` where `booking_status IN ('no-show', 'noshow', 'no_show')`
  - **`n. Bookings Ledger Tab (`ledger.bookings`):** All booking statuses in date range (`customer_name`, `datetime`, `services`, `staff`, `price`, `discount`, `discount_name`, `final_amount`, `booking_status`, `payment_status`).

### C. POS Product Sales Module (`app.sales_for_business_transactions s`)
- **Columns:** `id`, `sale_id`, `company_id`, `branch_id`, `customer_id`, `customer_name`, `product_names`, `total_quantity`, `staff_name`, `total_price`, `discount_amount`, `discount_name`, `final_amount`, `payment_status`, `created_at`
- **Filters:** `s.company_id = p_company_id`, `(p_branch_id IS NULL OR s.branch_id = p_branch_id)`, `s.customer_id = p_customer_id`, and `(s.created_at AT TIME ZONE 'Asia/Kolkata')::date BETWEEN v_start_date AND v_end_date`.
- **Sale-ID Bounded Aggregation (`pos_by_sale` CTE grouped by `sale_id`):**
  - Each `sale_id` has one `'paid'` row (`final_amount`, `total_quantity`) and zero or more partial/full `'refunded'` rows (`ABS(final_amount)`, `ABS(total_quantity)`).
  - **`j. Units Bought (`units_bought`):** `SUM(total_quantity)` where `payment_status = 'paid'`
  - **`k. Units Returned (`units_returned`):** `SUM(ABS(total_quantity))` where `payment_status = 'refunded'`
  - **`f2. POS Refunds (`pos_refunds`):** `SUM(ABS(final_amount))` where `payment_status = 'refunded'`
  - **`c. Net POS Revenue (`net_pos_revenue`):** `SUM(sale_paid_amount - sale_refund_amount)` across all `sale_id` groups
  - **`o. Product Sales Ledger Tab (`ledger.products`):** All payment statuses (`customer_name`, `datetime`, `products`, `qty`, `staff`, `price`, `discount`, `discount_name`, `final_amount`, `payment_status`).

### D. Memberships Module (`app.membership_purchases mp`)
- **Columns:** `purchase_id`, `company_id`, `branch_id`, `customer_id`, `customer_name`, `plan_name`, `duration`, `assigned_by_user_name`, `price`, `discount_amount`, `discount_name`, `final_amount`, `refund_amount`, `payment_status`, `status`, `purchase_date`, `created_at`
- **Filters:** `mp.company_id = p_company_id`, `(p_branch_id IS NULL OR mp.branch_id = p_branch_id)`, `mp.customer_id = p_customer_id`, and `mp.purchase_date BETWEEN v_start_date AND v_end_date`.
- **Calculations (`payment_status` is final authority):**
  - **`l. Memberships Purchased (`memberships_purchases`):** `COUNT(*)` where `payment_status IN ('paid', 'partially_refunded')`
  - **`m. Memberships Cancelled (`memberships_cancelled`):** `COUNT(*)` where `status = 'cancelled'`
  - **`d. Net Membership Revenue (`net_membership_revenue`):** `SUM(final_amount)` where `payment_status = 'paid'` + `SUM(GREATEST(0, final_amount - COALESCE(refund_amount, 0)))` where `payment_status = 'partially_refunded'`
  - **`f3. Membership Refunds (`membership_refunds`):** `SUM(COALESCE(NULLIF(refund_amount, 0), ABS(final_amount), 0))` where `payment_status = 'refunded'` + `SUM(COALESCE(refund_amount, 0))` where `payment_status = 'partially_refunded'`
  - **`p. Memberships Ledger Tab (`ledger.memberships`):** All rows (`customer_name`, `datetime`, `membership_name`, `duration`, `staff`, `price`, `discount`, `discount_name`, `final_amount`, `payment_status`, `status`).

### E. Discounts Given (`app.discount_usages du`)
- **Columns:** `company_id`, `branch_id`, `customer_id`, `discount_amount`, `created_at`
- **Filters:** `du.company_id = p_company_id`, `(p_branch_id IS NULL OR du.branch_id = p_branch_id)`, `du.customer_id = p_customer_id`, `(du.created_at AT TIME ZONE 'Asia/Kolkata')::date BETWEEN v_start_date AND v_end_date`.
- **Calculation (`e`):** `SUM(COALESCE(du.discount_amount, 0))` *(authoritative column directly, including any in-place reversal updates)*.

### F. Consolidated Stat Card Metrics
- **`a. Total Spent (`total_spent`):** `net_bookings_revenue + net_pos_revenue + net_membership_revenue`
- **`f. Refunds Given (`refunds_given`):** `bookings_refunds + pos_refunds + membership_refunds`
- **`discounts_and_refunds`:** `discounts_given + refunds_given` *(headline of Card 5; subtext displays `Disc. ₹{discounts_given} • Ref. ₹{refunds_given}`)*

---

## 4. Return Payload Structure

```json
{
  "section": "customer_360",
  "period": { "start_date": "YYYY-MM-DD", "end_date": "YYYY-MM-DD" },
  "profile": {
    "customer_id": "uuid",
    "customer_name": "text",
    "customer_phone": "text",
    "customer_email": "text",
    "dob": "YYYY-MM-DD | null",
    "dob_formatted": "text",
    "joined": "DD Mon YYYY",
    "tags": "text | null",
    "notes": "text",
    "status": "active | inactive | ..."
  },
  "spend_kpis": {
    "total_spent": 0,
    "net_bookings_revenue": 0,
    "net_pos_revenue": 0,
    "net_membership_revenue": 0,
    "discounts_given": 0,
    "refunds_given": 0,
    "discounts_and_refunds": 0,
    "bookings_refunds": 0,
    "pos_refunds": 0,
    "membership_refunds": 0,
    "completed_bookings": 0,
    "cancelled_bookings": 0,
    "noshow_bookings": 0,
    "units_bought": 0,
    "units_returned": 0,
    "memberships_purchases": 0,
    "memberships_cancelled": 0
  },
  "ledger": {
    "bookings": [],
    "products": [],
    "memberships": []
  },
  "crm_directory": []
}
```

---

## 5. Frontend Wiring Summary ([customers.js](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/scripts/reports/report-modules/customers.js))
- Calls `supabase.rpc('get_customer_360_report', { p_company_id, p_customer_id, p_branch_id, p_start_date, p_end_date })`.
- Hides local `#branchFilterPill` and `.charts-grid`; removes Staff filter and all dummy data.
- Syncs automatically with Date Range filter + Apply button and global header branch switch events (`branchChanged`, `branch:changed`).
- Renders Dossier Card, 5 Stat Cards (using `fmtINR` preserving 2 decimals when fractional), and 3 Activity Tabs (`Bookings`, `Product Sales`, `Memberships`) with 9 exact columns per tab, live search, pagination, Print, and formula-safe CSV export.
