/**
 * discount-report.js — Discount Usages Report (Phase 1: Mock Data + Live Staff)
 *
 * Phase 1: Table/KPI data is from MOCK_DISCOUNTS array.
 *          Staff dropdown loads live from app.staff (no status filter).
 * Phase 2: Replace loadData() with live supabase.rpc('get_discount_report_data', ...) call.
 *
 * Logic:
 *  - applied row  : status='applied',  reversal_amount=0  → discount given = discount_amount
 *  - reversed row : status='reversed', reversal_amount>0  → discount given = discount_amount,
 *                                                            reversed amount = reversal_amount
 *                   (both columns store absolute values — no arithmetic needed)
 *
 * date filter column : created_at (cast to date)
 * source values      : 'offer' | 'coupon' | 'membership'
 */

import { supabase } from '../../lib/supabase.js';

// ─────────────────────────────────────────────────────────────────────────────
// MOCK DATA
// ─────────────────────────────────────────────────────────────────────────────
const MOCK_DISCOUNTS = [
  // Applied — Membership
  { id: '1', discount_name: 'Diamond',      discount_type: 'membership', discount_amount: 44.85, reversal_amount: 0,     status: 'applied',  created_at: '2026-11-29', staff_name: 'Priya Sharma' },
  { id: '2', discount_name: 'Gold',         discount_type: 'membership', discount_amount: 29.90, reversal_amount: 0,     status: 'applied',  created_at: '2026-11-28', staff_name: 'Ravi Kumar' },
  { id: '3', discount_name: 'Diamond',      discount_type: 'membership', discount_amount: 44.85, reversal_amount: 0,     status: 'applied',  created_at: '2026-11-27', staff_name: 'Priya Sharma' },
  // Reversed — Membership
  { id: '4', discount_name: 'Diamond',      discount_type: 'membership', discount_amount: 44.85, reversal_amount: 19.95, status: 'reversed', created_at: '2026-11-26', staff_name: 'Ravi Kumar' },
  // Applied — Offer
  { id: '5', discount_name: 'Diwali Sale',  discount_type: 'offer',      discount_amount: 150.00, reversal_amount: 0,    status: 'applied',  created_at: '2026-11-25', staff_name: 'Ananya Singh' },
  { id: '6', discount_name: 'Diwali Sale',  discount_type: 'offer',      discount_amount: 150.00, reversal_amount: 0,    status: 'applied',  created_at: '2026-11-24', staff_name: 'Priya Sharma' },
  { id: '7', discount_name: 'Weekend Deal', discount_type: 'offer',      discount_amount: 75.00,  reversal_amount: 0,    status: 'applied',  created_at: '2026-11-23', staff_name: 'Ravi Kumar' },
  // Reversed — Offer
  { id: '8', discount_name: 'Weekend Deal', discount_type: 'offer',      discount_amount: 75.00,  reversal_amount: 75.00, status: 'reversed', created_at: '2026-11-22', staff_name: 'Ananya Singh' },
  // Applied — Coupon
  { id: '9',  discount_name: 'SAVE20',      discount_type: 'coupon',     discount_amount: 60.00,  reversal_amount: 0,    status: 'applied',  created_at: '2026-11-21', staff_name: 'Priya Sharma' },
  { id: '10', discount_name: 'FIRST50',     discount_type: 'coupon',     discount_amount: 50.00,  reversal_amount: 0,    status: 'applied',  created_at: '2026-11-20', staff_name: 'Ravi Kumar' },
  { id: '11', discount_name: 'SAVE20',      discount_type: 'coupon',     discount_amount: 60.00,  reversal_amount: 0,    status: 'applied',  created_at: '2026-11-19', staff_name: 'Ananya Singh' },
  // Reversed — Coupon
  { id: '12', discount_name: 'FIRST50',     discount_type: 'coupon',     discount_amount: 50.00,  reversal_amount: 50.00, status: 'reversed', created_at: '2026-11-18', staff_name: 'Ravi Kumar' },
];

// ─────────────────────────────────────────────────────────────────────────────
// STATE
// ─────────────────────────────────────────────────────────────────────────────
let allRows       = [];   // full dataset after date filter
let filteredRows  = [];   // after source / staff / status filters + search
let currentPage   = 1;
const PAGE_SIZE   = 20;

// ─────────────────────────────────────────────────────────────────────────────
// HELPERS
// ─────────────────────────────────────────────────────────────────────────────
function getAppCtx() {
  try { return JSON.parse(localStorage.getItem('appContext') || '{}'); } catch { return {}; }
}

function resolveCompanyId() {
  const c = localStorage.getItem('company_id');
  if (c && c !== 'null' && c !== 'undefined' && c !== 'all') return c;
  const ctx = getAppCtx();
  return ctx.company?.company_id || ctx.company?.id || null;
}

function resolveBranchId() {
  const s = localStorage.getItem('active_branch_id') || localStorage.getItem('branch_id');
  return (s && s !== 'all' && s !== 'null' && s !== 'undefined') ? s : null;
}

function escHtml(str) {
  return String(str ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

function fmt(n) {
  return '₹' + Number(n || 0).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
}

function fmtDate(d) {
  if (!d) return '—';
  const dt = new Date(d);
  return dt.toLocaleDateString('en-IN', { day: '2-digit', month: 'short', year: 'numeric' });
}

function sourceLabel(type) {
  if (type === 'offer')      return 'Offer';
  if (type === 'coupon')     return 'Coupon Code';
  if (type === 'membership') return 'Membership';
  return type || '—';
}

function dateRangeBounds() {
  const sel = document.getElementById('filterDateRange').value;
  const today = new Date();
  today.setHours(0, 0, 0, 0);
  if (sel === 'today') {
    return { start: today, end: today };
  }
  if (sel === '7days') {
    const s = new Date(today); s.setDate(s.getDate() - 6);
    return { start: s, end: today };
  }
  if (sel === '30days') {
    const s = new Date(today); s.setDate(s.getDate() - 29);
    return { start: s, end: today };
  }
  if (sel === 'custom') {
    const sv = document.getElementById('filterStartDate').value;
    const ev = document.getElementById('filterEndDate').value;
    return {
      start: sv ? new Date(sv) : null,
      end:   ev ? new Date(ev) : null,
    };
  }
  return { start: null, end: null };
}

function showToast(msg, type = 'info') {
  const t = document.getElementById('toastNotification');
  if (!t) return;
  t.textContent = msg;
  t.className = `toast-notification toast-${type} show`;
  setTimeout(() => t.classList.remove('show'), 3200);
}

// ─────────────────────────────────────────────────────────────────────────────
// LOAD DATA (Phase 1 — mock)
// ─────────────────────────────────────────────────────────────────────────────
function loadData() {
  const { start, end } = dateRangeBounds();

  allRows = MOCK_DISCOUNTS.filter(row => {
    const d = new Date(row.created_at);
    if (start && d < start) return false;
    if (end   && d > end)   return false;
    return true;
  });

  populateStaffDropdown(allRows);
  populateStaffDropdown(allRows);
  applyFilters();
}

// ─────────────────────────────────────────────────────────────────────────────
// STAFF DROPDOWN — live from app.staff, all staff irrespective of status
// ─────────────────────────────────────────────────────────────────────────────
async function loadStaffDropdown() {
  const sel       = document.getElementById('filterStaff');
  const companyId = resolveCompanyId();
  const branchId  = resolveBranchId();
  if (!sel || !companyId) return;

  const existing = sel.value || 'all';
  try {
    let query = supabase.schema('app')
      .from('staff')
      .select('staff_id, staff_name')
      .eq('company_id', companyId);  // no status filter — all staff

    if (branchId) query = query.eq('branch_id', branchId);

    const { data, error } = await query;
    if (error) throw error;

    const names = [...new Set(
      (data || []).map(s => (s.staff_name || '').trim()).filter(Boolean)
    )].sort((a, b) => a.localeCompare(b));

    sel.innerHTML = '<option value="all">All Staff</option>' +
      names.map(n => `<option value="${escHtml(n)}">${escHtml(n)}</option>`).join('');

    sel.value = (existing !== 'all' && names.includes(existing)) ? existing : 'all';
  } catch (err) {
    console.warn('[discount-report] Failed to load staff:', err);
    sel.innerHTML = '<option value="all">All Staff</option>';
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// APPLY FILTERS
// ─────────────────────────────────────────────────────────────────────────────
function applyFilters() {
  const source = document.getElementById('filterSource').value;
  const staff  = document.getElementById('filterStaff').value;
  const status = document.getElementById('filterStatus').value;
  const search = (document.getElementById('tableSearch').value || '').trim().toLowerCase();

  filteredRows = allRows.filter(row => {
    if (source !== 'all' && row.discount_type !== source) return false;
    if (staff  !== 'all' && row.staff_name    !== staff)  return false;
    if (status !== 'all' && row.status        !== status) return false;
    if (search) {
      const hay = `${row.discount_name} ${row.staff_name}`.toLowerCase();
      if (!hay.includes(search)) return false;
    }
    return true;
  });

  // Toggle Source column visibility
  const table = document.getElementById('discountTable');
  if (source !== 'all') {
    table.classList.add('source-hidden');
  } else {
    table.classList.remove('source-hidden');
  }

  currentPage = 1;
  updateKPIs(source);
  renderTable();
}

// ─────────────────────────────────────────────────────────────────────────────
// UPDATE KPI CARDS
// ─────────────────────────────────────────────────────────────────────────────
function updateKPIs(source) {
  const rows = filteredRows;

  // ── Card 1: Net / Gross Discounts ──────────────────────────────────────
  const grossDisc    = rows.reduce((s, r) => s + Number(r.discount_amount   || 0), 0);
  const totalRev     = rows.reduce((s, r) => s + Number(r.reversal_amount   || 0), 0);
  const netDisc      = grossDisc - totalRev;

  document.getElementById('kpiLabel1').textContent = 'Net Discounts Given';
  document.getElementById('kpiVal1').textContent   = fmt(netDisc);
  document.getElementById('kpiSub1').textContent   = `Gross: ${fmt(grossDisc)}`;

  // ── Card 2: Reversals ─────────────────────────────────────────────────
  const reversedRows  = rows.filter(r => r.status === 'reversed');
  const reversedCount = reversedRows.length;
  const reversedAmt   = reversedRows.reduce((s, r) => s + Number(r.reversal_amount || 0), 0);

  document.getElementById('kpiLabel2').textContent = 'Discounts Reversed';
  document.getElementById('kpiVal2').textContent   = reversedCount;
  document.getElementById('kpiSub2').textContent   = `Total reversed: ${fmt(reversedAmt)}`;

  // ── Card 3: Adaptive ─────────────────────────────────────────────────
  if (source === 'all') {
    // "Highest Discount Source" — by total discount_amount
    const bySource = {};
    rows.forEach(r => {
      const k = r.discount_type || 'unknown';
      if (!bySource[k]) bySource[k] = { total: 0, count: 0 };
      bySource[k].total += Number(r.discount_amount || 0);
      bySource[k].count += 1;
    });
    const topSrc = Object.entries(bySource).sort((a, b) => b[1].total - a[1].total)[0];
    document.getElementById('kpiLabel3').textContent = 'Highest Discount Source';
    document.getElementById('kpiVal3').textContent   = topSrc ? sourceLabel(topSrc[0]) : '—';
    document.getElementById('kpiSub3').textContent   = topSrc
      ? `${fmt(topSrc[1].total)} total • ${topSrc[1].count} discounts`
      : '₹0 total • 0 discounts';
  } else {
    // "Top [Offer / Coupon Code / Membership Plan]" — by name
    const label = source === 'offer' ? 'Top Offer' : source === 'coupon' ? 'Top Coupon Code' : 'Top Membership Plan';
    const byName = {};
    rows.forEach(r => {
      const k = r.discount_name || 'Unknown';
      if (!byName[k]) byName[k] = { total: 0, count: 0 };
      byName[k].total += Number(r.discount_amount || 0);
      byName[k].count += 1;
    });
    const topName = Object.entries(byName).sort((a, b) => b[1].total - a[1].total)[0];
    document.getElementById('kpiLabel3').textContent = label;
    document.getElementById('kpiVal3').textContent   = topName ? topName[0] : '—';
    document.getElementById('kpiSub3').textContent   = topName
      ? `${fmt(topName[1].total)} total • ${topName[1].count} discounts`
      : '₹0 total • 0 discounts';
  }

  // ── Card 4: Average Discount ─────────────────────────────────────────
  const countAll = rows.length;
  const avg      = countAll > 0 ? grossDisc / countAll : 0;
  document.getElementById('kpiLabel4').textContent = 'Avg Discount Given';
  document.getElementById('kpiVal4').textContent   = fmt(avg);
  document.getElementById('kpiSub4').textContent   = `Gross ${fmt(grossDisc)} ÷ ${countAll} discounts`;

  // ── Card 5: Top Staff ─────────────────────────────────────────────────
  const byStaff = {};
  rows.forEach(r => {
    const k = r.staff_name || 'Unknown';
    if (!byStaff[k]) byStaff[k] = { total: 0, count: 0 };
    byStaff[k].total += Number(r.discount_amount || 0);
    byStaff[k].count += 1;
  });
  const topStaff = Object.entries(byStaff).sort((a, b) => b[1].total - a[1].total)[0];
  document.getElementById('kpiLabel5').textContent = 'Top Staff (Discounts)';
  document.getElementById('kpiVal5').textContent   = topStaff ? topStaff[0] : '—';
  document.getElementById('kpiSub5').textContent   = topStaff
    ? `${topStaff[1].count} discounts • ${fmt(topStaff[1].total)} total`
    : '0 discounts • ₹0 total';
  document.getElementById('kpiVal5').classList.add('kpi-value-text');
  document.getElementById('kpiVal3').classList.add('kpi-value-text');
}

// ─────────────────────────────────────────────────────────────────────────────
// RENDER TABLE
// ─────────────────────────────────────────────────────────────────────────────
function renderTable() {
  const tbody  = document.getElementById('tableBody');
  const badge  = document.getElementById('tableCountBadge');
  const total  = filteredRows.length;
  const pages  = Math.max(1, Math.ceil(total / PAGE_SIZE));
  currentPage  = Math.min(currentPage, pages);

  badge.textContent = `${total} discount${total !== 1 ? 's' : ''}`;
  document.getElementById('paginationInfo').textContent =
    `Showing ${Math.min((currentPage - 1) * PAGE_SIZE + 1, total || 0)}–${Math.min(currentPage * PAGE_SIZE, total)} of ${total} discounts`;

  if (total === 0) {
    tbody.innerHTML = `<tr><td colspan="7" class="empty-state">
      <i data-feather="tag"></i>No discounts found for the selected filters.
    </td></tr>`;
    feather.replace();
    renderPagination(pages);
    return;
  }

  const slice = filteredRows.slice((currentPage - 1) * PAGE_SIZE, currentPage * PAGE_SIZE);

  tbody.innerHTML = slice.map(row => {
    const finalDisc  = Number(row.discount_amount || 0) - Number(row.reversal_amount || 0);
    const revCell    = Number(row.reversal_amount) > 0
      ? `<span style="color:#b91c1c;font-weight:600;">${fmt(row.reversal_amount)}</span>`
      : `<span style="color:#94a3b8;">—</span>`;
    const statusBadge = row.status === 'reversed'
      ? `<span class="badge badge-reversed">Reversed</span>`
      : `<span class="badge badge-applied">Applied</span>`;

    return `<tr>
      <td>${fmtDate(row.created_at)}</td>
      <td class="col-source">${sourceLabel(row.discount_type)}</td>
      <td style="font-weight:600;">${fmt(row.discount_amount)}</td>
      <td>${revCell}</td>
      <td style="font-weight:700;color:${finalDisc < 0 ? '#b91c1c' : '#0f172a'};">${fmt(finalDisc)}</td>
      <td>${statusBadge}</td>
      <td>${row.staff_name || '—'}</td>
    </tr>`;
  }).join('');

  feather.replace();
  renderPagination(pages);
}

// ─────────────────────────────────────────────────────────────────────────────
// PAGINATION
// ─────────────────────────────────────────────────────────────────────────────
function renderPagination(pages) {
  const ctrl = document.getElementById('paginationControls');
  if (pages <= 1) { ctrl.innerHTML = ''; return; }

  let html = `<button class="page-btn" ${currentPage === 1 ? 'disabled' : ''} data-p="${currentPage - 1}">&#8249;</button>`;
  for (let i = 1; i <= pages; i++) {
    html += `<button class="page-btn ${i === currentPage ? 'active' : ''}" data-p="${i}">${i}</button>`;
  }
  html += `<button class="page-btn" ${currentPage === pages ? 'disabled' : ''} data-p="${currentPage + 1}">&#8250;</button>`;
  ctrl.innerHTML = html;

  ctrl.querySelectorAll('.page-btn:not(:disabled)').forEach(btn => {
    btn.addEventListener('click', () => {
      currentPage = Number(btn.dataset.p);
      renderTable();
    });
  });
}

// ─────────────────────────────────────────────────────────────────────────────
// CSV EXPORT
// ─────────────────────────────────────────────────────────────────────────────
function exportCSV() {
  if (!filteredRows.length) { showToast('No data to export.', 'error'); return; }
  const cols = ['Date', 'Discount Type', 'Discount Amount', 'Reversal Amount', 'Final Discount', 'Status', 'Staff'];
  const rows = filteredRows.map(r => [
    r.created_at,
    sourceLabel(r.discount_type),
    Number(r.discount_amount || 0).toFixed(2),
    Number(r.reversal_amount || 0).toFixed(2),
    (Number(r.discount_amount || 0) - Number(r.reversal_amount || 0)).toFixed(2),
    r.status,
    `"${(r.staff_name || '').replace(/"/g, '""')}"`,
  ].join(','));
  const csv  = [cols.join(','), ...rows].join('\n');
  const blob = new Blob([csv], { type: 'text/csv' });
  const url  = URL.createObjectURL(blob);
  const a    = Object.assign(document.createElement('a'), { href: url, download: 'discount-report.csv' });
  document.body.appendChild(a); a.click(); document.body.removeChild(a);
  URL.revokeObjectURL(url);
  showToast('CSV exported.', 'success');
}

// ─────────────────────────────────────────────────────────────────────────────
// DATE POPOVER
// ─────────────────────────────────────────────────────────────────────────────
function initDatePopover() {
  const popover    = document.getElementById('drCustomDatePopover');
  const dateSelect = document.getElementById('filterDateRange');
  const btnIcon    = document.getElementById('drBtnDateIcon');
  const btnClose   = document.getElementById('drCustomDateClose');
  const btnReset   = document.getElementById('drCustomDateReset');
  const btnApply   = document.getElementById('drCustomDateApply');

  function openPop() { popover.style.display = 'block'; }
  function closePop() { popover.style.display = 'none'; }

  btnIcon.addEventListener('click', e => {
    e.stopPropagation();
    popover.style.display === 'none' ? openPop() : closePop();
  });

  dateSelect.addEventListener('change', () => {
    if (dateSelect.value === 'custom') openPop();
    else closePop();
  });

  btnClose.addEventListener('click', closePop);
  btnReset.addEventListener('click', () => {
    document.getElementById('filterStartDate').value = '';
    document.getElementById('filterEndDate').value   = '';
    dateSelect.value = 'today';
    closePop();
    loadData();
  });

  btnApply.addEventListener('click', () => {
    if (!document.getElementById('filterStartDate').value ||
        !document.getElementById('filterEndDate').value) {
      showToast('Please select both From and To dates.', 'error');
      return;
    }
    closePop();
    loadData();
  });

  document.addEventListener('click', e => {
    if (!document.getElementById('drDateControlGroup').contains(e.target)) closePop();
  });
}

// ─────────────────────────────────────────────────────────────────────────────
// BOOT
// ─────────────────────────────────────────────────────────────────────────────
document.addEventListener('DOMContentLoaded', async () => {
  initDatePopover();

  // Load staff dropdown live from app.staff (all staff, no status filter)
  await loadStaffDropdown();

  document.getElementById('btnApplyFilters').addEventListener('click', () => {
    loadData();
  });

  document.getElementById('filterSource').addEventListener('change', applyFilters);
  document.getElementById('filterStaff').addEventListener('change', applyFilters);
  document.getElementById('filterStatus').addEventListener('change', applyFilters);

  document.getElementById('tableSearch').addEventListener('input', () => {
    currentPage = 1;
    applyFilters();
  });

  document.getElementById('btnExportCSV').addEventListener('click', exportCSV);
  document.getElementById('btnPrint').addEventListener('click', () => window.print());

  loadData();
});
