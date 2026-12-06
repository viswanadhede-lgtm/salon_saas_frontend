# `get_customer_overview_report` (Customer Overview) — Step-by-Step Technical Documentation

**Functions:**
- `app.get_customer_overview_report(p_company_id uuid, p_branch_id uuid DEFAULT NULL)` (`OID 46839`)
- `public.get_customer_overview_report(...)` (`OID 46841`, thin `SECURITY DEFINER` wrapper delegating to `app.*`)

**Migration:** `supabase/migrations/20261206000008_create_customer_overview_report_rpc.sql`  
**Frontend caller:** `loadData()` in [scripts/reports/customers-report.js](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/scripts/reports/customers-report.js) ([customers-report.html](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/customers-report.html))

---

## 1. Purpose & Design

`get_customer_overview_report` powers the standalone **Customer Overview** report page ([customers-report.html](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/customers-report.html)) directly from `app.customers` (`total_spent` and `last_visit` are maintained on `app.customers` by `customers_table_update_total_spent_and_last_visit`).

- Leaves legacy `public.get_customers_report` intact for **Customer 360° Insights** until the 360° upgrade step.
- Requires no date/tag/status parameters — only `p_company_id` and optional `p_branch_id` (driven by the global branch selector).

---

## 2. Step-by-Step Execution Flow Inside `app.get_customer_overview_report`

### Step 1 — Fail-Fast Security & Tenant Isolation Gates (7 Checks)
1. **Gate 1.1 (`anon` Block):** Extracts caller JWT role (`current_setting('request.jwt.claim.role', true)` / `auth.role()`) and raises `42501` (`UNAUTHENTICATED`) if `'anon'`. *(Also revoked from `PUBLIC` and `anon` on the `public` wrapper; direct execution of `app.*` revoked from `authenticated`.)*
2. **Gate 1.2 (Mandatory Company ID):** Raises `P0001` (`company_id is mandatory`) if `p_company_id IS NULL`.
3. **Gate 1.3 (Tenant Access):** Calls `shared.verify_tenant_access(p_company_id, p_branch_id)` and raises `42501` on failure.
4. **Gate 1.4 (Branch Ownership):** If `p_branch_id IS NOT NULL`, verifies `(p_branch_id, p_company_id)` exists in `shared.branches`; otherwise raises `42501`.
5. **Gate 1.5 (Subscription):** Calls `shared.check_subscription(p_company_id)`.
6. **Gate 1.6 (Plan Feature Gate):** Calls `shared.check_plan_feature(p_company_id, 'report_customers')`.
7. **Gate 1.7 (RBAC Permission Gate):** Calls `shared.check_permission(p_company_id, 'report_customers_view')`.

### Step 2 — IST Cutoff & Non-Deleted Pool (`Section 2.1`)
- Evaluates `v_ist_today := (NOW() AT TIME ZONE 'Asia/Kolkata')::date`.
- Evaluates `v_inactive_cutoff := (v_ist_today - INTERVAL '90 days')::date`.
- Filters `app.customers c` by:
  - `c.company_id = p_company_id`
  - `(p_branch_id IS NULL OR c.branch_id = p_branch_id)`
  - `LOWER(TRIM(COALESCE(c.status, ''))) <> 'deleted'`

### Step 3 — 5 Overview Stat Cards (`Sections 2.1 & 2.2`)
1. **Total Customers (`total_customers`):** `COUNT(*)` of non-deleted customers in scope.
2. **VIP Customers (`vip_customers`, `vip_pct`):** `COUNT(*) FILTER (WHERE LOWER(TRIM(COALESCE(c.tags, ''))) LIKE '%vip%')` and `%` share of `total_customers`.
3. **Top Spender (`top_spender_id`, `top_spender_name`, `top_spender_amount`):** Selects the non-deleted customer with highest `COALESCE(total_spent, 0) > 0`, deterministically tie-broken by `last_visit DESC NULLS LAST, created_at ASC, customer_id ASC` (defaults to `'—'` and `0` if no positive spend exists).
4. **Inactive Customers (`inactive_customers`, `inactive_pct`):** Counts non-deleted customers where `last_visit IS NULL OR last_visit < v_inactive_cutoff` (i.e., never visited or last visit is strictly more than 90 days ago in IST).
5. **Avg Spent / Customer (`avg_spent_per_customer`, `total_revenue`):** Computes `ROUND(SUM(COALESCE(total_spent, 0)) / total_customers, 2)` (`0` when `total_customers = 0`).

### Step 4 — 8-Column Customer Table Payload (`Section 2.3`)
Aggregates all non-deleted rows ordered by `COALESCE(total_spent, 0) DESC, last_visit DESC NULLS LAST, LOWER(customer_name) ASC, customer_id ASC`, projecting:
- `customer_id`
- `customer_name`
- `customer_phone`
- `customer_email`
- `dob` (`YYYY-MM-DD`) & `dob_formatted` (`DD Mon YYYY` or `'—'`)
- `tags` (`text` or `null`) & `is_vip`
- `total_spent` (`ROUND(COALESCE(total_spent, 0), 2)`)
- `last_visit` (`YYYY-MM-DD`) & `last_visit_formatted` (`DD Mon YYYY` or `'Never'`), `days_since_visit`, `is_inactive`
- `status` (lowercased DB status, defaulting to `'active'`)

---

## 3. Standalone Frontend Architecture
- **Direct Entry:** [reports.html](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/reports.html#L116) opens [customers-report.html](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/customers-report.html) directly.
- **Navigation Sync:** [report-category.js](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/scripts/reports/report-category.js) links `cust-metrics` to `customers-report.html`, and [report-builder.js](file:///c:/Users/viswa/OneDrive/Desktop/salon-saas-frontend/scripts/reports/report-builder.js) redirects legacy `?type=cust-metrics` / `?type=customers` URLs to `customers-report.html` while keeping the top-right switcher pills (`Customer Overview` <-> `Customer 360° Insights`) active on both pages.
- **UI Layout:** No page filters, no trend line/bar graph, no donut chart — renders only the 5 Stat Cards and the 8-column paginated Customer Registry table (`Customer Name`, `Customer Phone`, `Customer Email`, `DOB`, `Tag`, `Total Spent`, `Last Visit`, `Status`) with search, formula-safe CSV export, Print, and global branch-change reload (`branchChanged` / `branch:changed`).
