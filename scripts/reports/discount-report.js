/**
 * discount-report.js — Discount Usages Report (Phase 2: Live RPC)
 *
 * Data source : public.get_discount_report_data (Supabase RPC)
 * Table       : app.discount_usages
 * Staff       : app.staff (live dropdown, all staff irrespective of status)
 *
 * RPC Groups:
 *   Group A — p_source = NULL/'all'                    → all discount sources combined
 *   Group B — p_source = 'offer'|'coupon'|'membership' → one source filtered
 *
 * Row logic:
 *   applied row  : status='applied',  reversal_amount=0  → discount given = discount_amount
 *   reversed row : status='reversed', reversal_amount>0  → discount given = discount_amount,
 *                                                          reversed = reversal_amount
 *                  (both are absolute values in the DB — no subtraction needed by JS)
 *   final_discount (per row) = discount_amount - reversal_amount (computed by RPC)
 *
 * Date filter column: (created_at AT TIME ZONE 'Asia/Kolkata')::date inside the RPC
 */

import { supabase } from '../../lib/supabase.js';

// ─────────────────────────────────────────────────────────────────────────────
// CONSTANTS & STATE
// ─────────────────────────────────────────────────────────────────────────────
const PAGE_SIZE    = 20;
const MONTHS_SHORT = ['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];

// Same 6-color semantic palette used across Membership / Product Sales / Bookings reports
const ACCENT = {
  indigo: '#6366f1',
  green:  '#10b981',
  red:    '#ef4444',
  amber:  '#f59e0b',
  sky:    '#0ea5e9',
  purple: '#8b5cf6',
};

let rpcPayload         = null;   // full RPC response cache
let allRows            = [];     // rows from RPC for current filters
let filteredRows       = [];     // after client-side search
let currentPage        = 1;
let activeDatePreset   = 'today';
let appliedCustomStart = '';
let appliedCustomEnd   = '';

// ─────────────────────────────────────────────────────────────────────────────
// CONTEXT HELPERS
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

// ─────────────────────────────────────────────────────────────────────────────
// FORMAT HELPERS
// ─────────────────────────────────────────────────────────────────────────────
function fmt(n) {
  return '₹' + Number(n || 0).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
}

function fmtShortDate(isoStr) {
  if (!isoStr) return '—';
  const str = String(isoStr).split('T')[0];
  if (!/^\d{4}-\d{2}-\d{2}$/.test(str)) return String(isoStr);
  const [y, m, d] = str.split('-');
  return `${d} ${MONTHS_SHORT[Number(m) - 1] || m} ${y}`;
}

function fmtDate(d) {
  return fmtShortDate(d);
}

function sourceLabel(type) {
  const t = (type || '').toLowerCase().trim();
  if (t === 'offer')      return 'Offer';
  if (t === 'coupon')     return 'Coupon Code';
  if (t === 'membership') return 'Membership';
  return type || '—';
}

function showToast(msg, type = 'info') {
  const t = document.getElementById('toastNotification');
  if (!t) return;
  t.textContent = msg;
  t.style.backgroundColor = type === 'error' ? '#b91c1c' : '#0f172a';
  t.className = 'toast-notification show';
  setTimeout(() => t.classList.remove('show'), 3200);
}

// ─────────────────────────────────────────────────────────────────────────────
// DATE RANGE HELPERS (matches membership-report.js parity)
// ─────────────────────────────────────────────────────────────────────────────
function toIso(d) {
  return new Date(d.getTime() - d.getTimezoneOffset() * 60000).toISOString().split('T')[0];
}

function getDateRange(preset) {
  const now   = new Date();
  const today = new Date(now.getFullYear(), now.getMonth(), now.getDate());

  if (preset === '7days') {
    const from = new Date(today);
    from.setDate(today.getDate() - 6);
    return { start: toIso(from), end: toIso(today) };
  }
  if (preset === '30days') {
    const from = new Date(today);
    from.setDate(today.getDate() - 29);
    return { start: toIso(from), end: toIso(today) };
  }
  if (preset === 'custom') {
    const s = appliedCustomStart || document.getElementById('filterStartDate')?.value || '';
    const e = appliedCustomEnd   || document.getElementById('filterEndDate')?.value   || '';
    if (s && e) return s <= e ? { start: s, end: e } : { start: e, end: s };
  }
  return { start: toIso(today), end: toIso(today) };
}

function syncDateInputs(start, end) {
  const s = document.getElementById('filterStartDate');
  const e = document.getElementById('filterEndDate');
  if (s) s.value = start;
  if (e) e.value = end;
}

function setDefaultDates() {
  activeDatePreset = 'today';
  const { start, end } = getDateRange('today');
  syncDateInputs(start, end);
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
// LOAD DATA — calls RPC with all current filter values
// ─────────────────────────────────────────────────────────────────────────────
async function loadData() {
  const companyId = resolveCompanyId();
  const branchId  = resolveBranchId();

  if (!companyId) {
    showToast('Company context not found. Please reload.', 'error');
    return;
  }

  const { start, end } = getDateRange(activeDatePreset);
  const source     = document.getElementById('filterSource')?.value || 'all';
  const staffName  = document.getElementById('filterStaff')?.value  || 'all';
  const status     = document.getElementById('filterStatus')?.value || 'all';

  // Loading state
  const tbody = document.getElementById('tableBody');
  if (tbody) {
    tbody.innerHTML = `<tr><td colspan="7" class="empty-state" style="color:#e11d48;">Loading discount data…</td></tr>`;
  }
  ['1','2','3','4','5'].forEach(i => {
    const el = document.getElementById(`kpiVal${i}`);
    if (el) el.textContent = '…';
  });

  try {
    const { data, error } = await supabase.rpc('get_discount_report_data', {
      p_company_id:  companyId,
      p_branch_id:   branchId  || null,
      p_start_date:  start,
      p_end_date:    end,
      p_source:      (source    === 'all' ? null : source)    || null,
      p_staff_name:  (staffName === 'all' ? null : staffName) || null,
      p_status:      (status    === 'all' ? null : status)    || null,
    });

    if (error) throw error;

    rpcPayload  = data;
    allRows     = data?.rows || [];
    currentPage = 1;

    updateKPIs(data);
    applySearch();

  } catch (err) {
    console.error('[discount-report] RPC error:', err);
    showToast('Failed to load discount data. Please try again.', 'error');
    rpcPayload   = null;
    allRows      = [];
    filteredRows = [];
    clearKPIs();
    renderTable({ isError: true });
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// UPDATE KPI CARDS — reads directly from RPC stat_cards + applies ACCENT colors
// ─────────────────────────────────────────────────────────────────────────────
function setCard(n, { label, value, sub, color, isText = false }) {
  const lbl  = document.getElementById(`kpiLabel${n}`);
  const val  = document.getElementById(`kpiVal${n}`);
  const sub_ = document.getElementById(`kpiSub${n}`);
  if (lbl) {
    lbl.textContent = label;
    lbl.title       = label || '';
  }
  if (val) {
    val.textContent = value;
    val.title       = isText ? String(value || '') : '';
    val.style.color = color || '#0f172a';
    val.classList.toggle('kpi-value-text', Boolean(isText));
    // Auto-fit longer text labels (e.g. "Membership Discounts") cleanly without truncation
    val.style.fontSize = (isText && String(value || '').length > 15) ? '1.08rem' : '';
  }
  if (sub_) sub_.textContent = sub;

  const card = val?.closest('.kpi-card');
  if (card) card.style.borderLeft = `3px solid ${color || ACCENT.indigo}`;
}

function updateKPIs(payload) {
  const sc       = payload?.stat_cards || {};
  const source   = payload?.source || null;
  const isGroupB = payload?.group === 'B';

  // ── Card 1: Net / Gross Discounts (Green, or Red if negative) ──────────────
  const c1      = sc.card1 || {};
  const netDisc = Number(c1.net_discount_amount || 0);
  setCard(1, {
    label: 'Net Discounts Given',
    value: fmt(netDisc),
    sub:   `Gross: ${fmt(c1.gross_discount_amount)}`,
    color: netDisc < 0 ? ACCENT.red : ACCENT.green,
  });

  // ── Card 2: Total Discounts Given & Reversals (Sky) ───────────────────────
  const c2       = sc.card2 || {};
  const revCount = Number(c2.reversals_count ?? 0);
  const allCount = Number(c2.total_count ?? payload?.total_rows ?? sc.card4?.total_count ?? 0);
  setCard(2, {
    label: 'Total Discounts Given',
    value: allCount.toLocaleString('en-IN'),
    sub:   `${revCount.toLocaleString('en-IN')} reversed • ${fmt(c2.reversals_amount)} total`,
    color: ACCENT.sky,
  });

  // ── Card 3: Adaptive Top Source / Top Item (Purple) ───────────────────────
  const c3 = sc.card3 || {};
  let card3Label = 'Highest Discount Source';
  if (isGroupB) {
    card3Label = source === 'offer'  ? 'Top Offer'
               : source === 'coupon' ? 'Top Coupon Code'
               : 'Top Membership Plan';
  }
  const topCount = c3.top_count ?? 0;
  setCard(3, {
    label:  card3Label,
    value:  c3.top_label || '—',
    sub:    `${fmt(c3.top_total)} total • ${topCount} discount${topCount !== 1 ? 's' : ''}`,
    color:  ACCENT.purple,
    isText: true,
  });

  // ── Card 4: Average Discount (Amber) ──────────────────────────────────────
  const c4         = sc.card4 || {};
  const totalCount = c4.total_count ?? 0;
  setCard(4, {
    label: 'Avg Discount Given',
    value: fmt(c4.avg_discount),
    sub:   `Gross ${fmt(c4.gross_amount)} ÷ ${totalCount} discount${totalCount !== 1 ? 's' : ''}`,
    color: ACCENT.amber,
  });

  // ── Card 5: Top Staff (Indigo) ────────────────────────────────────────────
  const c5         = sc.card5 || {};
  const staffCount = c5.staff_count ?? 0;
  setCard(5, {
    label:  'Top Staff (Discounts)',
    value:  c5.staff_name || '—',
    sub:    `${staffCount} discount${staffCount !== 1 ? 's' : ''} • ${fmt(c5.staff_total)} total`,
    color:  ACCENT.indigo,
    isText: true,
  });
}

function clearKPIs() {
  ['1','2','3','4','5'].forEach(i => {
    const v = document.getElementById(`kpiVal${i}`);
    const s = document.getElementById(`kpiSub${i}`);
    if (v) v.textContent = '—';
    if (s) s.textContent = '';
  });
}

// ─────────────────────────────────────────────────────────────────────────────
// APPLY SEARCH — client-side search on top of RPC rows
// ─────────────────────────────────────────────────────────────────────────────
function applySearch() {
  const source = document.getElementById('filterSource')?.value || 'all';
  const search = (document.getElementById('tableSearch')?.value || '').trim().toLowerCase();

  // Toggle Discount Type column visibility (hidden when a specific source is chosen)
  const table = document.getElementById('discountTable');
  if (table) {
    if (source !== 'all') table.classList.add('source-hidden');
    else table.classList.remove('source-hidden');
  }

  if (!search) {
    filteredRows = [...allRows];
  } else {
    filteredRows = allRows.filter(row => {
      const hay = [
        row.created_at,
        fmtDate(row.created_at),
        sourceLabel(row.discount_type),
        row.discount_type,
        row.discount_name,
        row.status,
        row.staff_name,
      ].map(x => (x || '').toLowerCase()).join(' ');
      return hay.includes(search);
    });
  }

  currentPage = 1;
  renderTable();
}

// ─────────────────────────────────────────────────────────────────────────────
// RENDER TABLE
// ─────────────────────────────────────────────────────────────────────────────
function renderTable({ isError = false } = {}) {
  const tbody  = document.getElementById('tableBody');
  const badge  = document.getElementById('tableCountBadge');
  const info   = document.getElementById('paginationInfo');
  const total  = filteredRows.length;
  const pages  = Math.max(1, Math.ceil(total / PAGE_SIZE));
  currentPage  = Math.min(Math.max(1, currentPage), pages);

  if (badge) badge.textContent = `${total} discount${total !== 1 ? 's' : ''}`;

  if (total === 0) {
    if (info) info.textContent = 'Showing 0 discounts';
    if (tbody) {
      tbody.innerHTML = isError
        ? `<tr><td colspan="7" class="empty-state" style="color:#ef4444;">Failed to load discount data. Please try again.</td></tr>`
        : `<tr><td colspan="7" class="empty-state"><i data-feather="tag"></i>No discounts found for the selected filters.</td></tr>`;
    }
    if (window.feather) feather.replace();
    renderPagination(pages);
    return;
  }

  const startIdx = (currentPage - 1) * PAGE_SIZE;
  const endIdx   = Math.min(startIdx + PAGE_SIZE, total);
  if (info) info.textContent = `Showing ${startIdx + 1}–${endIdx} of ${total.toLocaleString('en-IN')} discounts`;

  const slice = filteredRows.slice(startIdx, endIdx);

  tbody.innerHTML = slice.map(row => {
    const finalDisc   = Number(row.final_discount ?? (Number(row.discount_amount || 0) - Number(row.reversal_amount || 0)));
    const revNum      = Number(row.reversal_amount || 0);
    const revCell     = revNum > 0
      ? `<span style="color:#b91c1c;font-weight:600;">${fmt(revNum)}</span>`
      : `<span style="color:#94a3b8;">—</span>`;
    const statusBadge = (row.status || '').toLowerCase() === 'reversed'
      ? `<span class="badge badge-reversed">Reversed</span>`
      : `<span class="badge badge-applied">Applied</span>`;

    return `<tr>
      <td><strong style="color:#0f172a;font-size:0.85rem;white-space:nowrap;">${escHtml(fmtDate(row.created_at))}</strong></td>
      <td class="col-source">${escHtml(sourceLabel(row.discount_type))}</td>
      <td style="font-weight:600;color:#0f172a;">${fmt(row.discount_amount)}</td>
      <td>${revCell}</td>
      <td style="font-weight:700;color:${finalDisc < 0 ? '#b91c1c' : '#0f172a'};">${fmt(finalDisc)}</td>
      <td>${statusBadge}</td>
      <td>${escHtml(row.staff_name || '—')}</td>
    </tr>`;
  }).join('');

  if (window.feather) feather.replace();
  renderPagination(pages);
}

// ─────────────────────────────────────────────────────────────────────────────
// PAGINATION (compact ellipsis layout matching membership-report.js)
// ─────────────────────────────────────────────────────────────────────────────
function renderPagination(pages) {
  const ctrl = document.getElementById('paginationControls');
  if (!ctrl) return;
  if (pages <= 1) { ctrl.innerHTML = ''; return; }

  let html = `<button class="page-btn" ${currentPage === 1 ? 'disabled' : ''} data-p="${currentPage - 1}">&#8249;</button>`;
  for (let p = 1; p <= pages; p++) {
    if (p === 1 || p === pages || (p >= currentPage - 2 && p <= currentPage + 2)) {
      html += `<button class="page-btn ${p === currentPage ? 'active' : ''}" data-p="${p}">${p}</button>`;
    } else if (p === currentPage - 3 || p === currentPage + 3) {
      html += `<span style="padding:0 4px;color:#94a3b8;">…</span>`;
    }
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
    `"${r.created_at || ''}"`,
    `"${sourceLabel(r.discount_type)}"`,
    Number(r.discount_amount || 0).toFixed(2),
    Number(r.reversal_amount || 0).toFixed(2),
    Number(r.final_discount  ?? (Number(r.discount_amount || 0) - Number(r.reversal_amount || 0))).toFixed(2),
    `"${r.status || ''}"`,
    `"${(r.staff_name || '').replace(/"/g, '""')}"`,
  ].join(','));
  const csv  = [cols.join(','), ...rows].join('\n');
  const blob = new Blob([csv], { type: 'text/csv;charset=utf-8;' });
  const url  = URL.createObjectURL(blob);
  const { start, end } = getDateRange(activeDatePreset);
  const a    = Object.assign(document.createElement('a'), {
    href: url,
    download: `Discount_Report_${start || 'all'}_to_${end || 'all'}.csv`,
  });
  document.body.appendChild(a); a.click(); document.body.removeChild(a);
  URL.revokeObjectURL(url);
  showToast('CSV exported.', 'success');
}

// ─────────────────────────────────────────────────────────────────────────────
// DATE POPOVER CONTROLLER (matches membership-report.js parity)
// ─────────────────────────────────────────────────────────────────────────────
function syncDateSelectWidth() {
  const sel = document.getElementById('filterDateRange');
  if (!sel) return;
  const selectedOpt = sel.options[sel.selectedIndex];
  if (!selectedOpt) return;
  if (sel.value === 'custom') { sel.style.width = ''; return; }

  const cs    = window.getComputedStyle(sel);
  const probe = document.createElement('span');
  probe.style.cssText = 'position:fixed;left:-9999px;top:-9999px;visibility:hidden;white-space:nowrap;pointer-events:none;';
  probe.style.fontFamily    = cs.fontFamily;
  probe.style.fontSize      = cs.fontSize;
  probe.style.fontWeight    = cs.fontWeight;
  probe.style.letterSpacing = cs.letterSpacing;
  probe.textContent         = selectedOpt.textContent;
  document.body.appendChild(probe);
  const textWidth = Math.ceil(probe.getBoundingClientRect().width);
  document.body.removeChild(probe);
  sel.style.width = `${textWidth + 34}px`;
}

function initDatePopover() {
  const dateSelect   = document.getElementById('filterDateRange');
  const customOption = document.getElementById('drCustomDateOption');
  const popover      = document.getElementById('drCustomDatePopover');
  const controlGroup = document.getElementById('drDateControlGroup');
  const btnIcon      = document.getElementById('drBtnDateIcon');
  const startInput   = document.getElementById('filterStartDate');
  const endInput     = document.getElementById('filterEndDate');
  const btnApply     = document.getElementById('drCustomDateApply');
  const btnReset     = document.getElementById('drCustomDateReset');
  const btnClose     = document.getElementById('drCustomDateClose');

  if (!dateSelect || !popover) return;

  syncDateSelectWidth();
  if (document.fonts && document.fonts.ready) document.fonts.ready.then(syncDateSelectWidth);

  function openPop() {
    const range = getDateRange(activeDatePreset);
    syncDateInputs(range.start, range.end);
    popover.style.display = 'block';
    if (window.feather) feather.replace();
  }

  function closePop(revert = false) {
    popover.style.display = 'none';
    if (!revert) return;
    if (activeDatePreset !== 'custom') {
      dateSelect.value = activeDatePreset;
      const r = getDateRange(activeDatePreset);
      syncDateInputs(r.start, r.end);
    } else if (appliedCustomStart && appliedCustomEnd) {
      syncDateInputs(appliedCustomStart, appliedCustomEnd);
    }
    syncDateSelectWidth();
  }

  dateSelect.addEventListener('change', () => {
    if (dateSelect.value === 'custom') {
      syncDateSelectWidth();
      openPop();
    } else {
      activeDatePreset   = dateSelect.value;
      appliedCustomStart = '';
      appliedCustomEnd   = '';
      if (customOption) customOption.textContent = 'Custom Date Range';
      const r = getDateRange(activeDatePreset);
      syncDateInputs(r.start, r.end);
      syncDateSelectWidth();
      closePop(false);
      loadData();
    }
  });

  if (btnIcon) {
    btnIcon.addEventListener('click', e => {
      e.preventDefault();
      e.stopPropagation();
      popover.style.display === 'block' ? closePop(true) : openPop();
    });
  }

  if (btnApply) {
    btnApply.addEventListener('click', e => {
      e.stopPropagation();
      let s     = startInput?.value?.trim() || '';
      let eDate = endInput?.value?.trim()   || '';
      if (!s || !eDate) {
        showToast('Please select both From and To dates.', 'error');
        return;
      }
      if (s > eDate) [s, eDate] = [eDate, s];
      activeDatePreset   = 'custom';
      appliedCustomStart = s;
      appliedCustomEnd   = eDate;
      syncDateInputs(s, eDate);
      dateSelect.value = 'custom';
      if (customOption) customOption.textContent = `${fmtShortDate(s)} → ${fmtShortDate(eDate)}`;
      syncDateSelectWidth();
      closePop(false);
      loadData();
    });
  }

  if (btnReset) {
    btnReset.addEventListener('click', e => {
      e.stopPropagation();
      activeDatePreset   = 'today';
      appliedCustomStart = '';
      appliedCustomEnd   = '';
      dateSelect.value   = 'today';
      if (customOption) customOption.textContent = 'Custom Date Range';
      const r = getDateRange('today');
      syncDateInputs(r.start, r.end);
      syncDateSelectWidth();
      closePop(false);
      loadData();
    });
  }

  if (btnClose) btnClose.addEventListener('click', e => { e.stopPropagation(); closePop(true); });

  document.addEventListener('click', e => {
    if (popover.style.display === 'block' && controlGroup && !controlGroup.contains(e.target)) {
      closePop(true);
    }
  });
}

// ─────────────────────────────────────────────────────────────────────────────
// BOOT
// ─────────────────────────────────────────────────────────────────────────────
document.addEventListener('DOMContentLoaded', async () => {
  setDefaultDates();
  initDatePopover();

  // Apply button fires RPC
  document.getElementById('btnApplyFilters')?.addEventListener('click', loadData);

  // Branch switch reloads staff list + report data
  const handleBranchReload = async () => {
    await loadStaffDropdown();
    await loadData();
  };
  window.addEventListener('branchChanged',  handleBranchReload);
  window.addEventListener('branch:changed', handleBranchReload);

  // Source / Staff / Status dropdowns re-fire RPC cleanly
  document.getElementById('filterSource')?.addEventListener('change', loadData);
  document.getElementById('filterStaff')?.addEventListener('change', loadData);
  document.getElementById('filterStatus')?.addEventListener('change', loadData);

  // Search filters cached RPC rows client-side
  document.getElementById('tableSearch')?.addEventListener('input', applySearch);

  document.getElementById('btnExportCSV')?.addEventListener('click', exportCSV);
  document.getElementById('btnPrint')?.addEventListener('click', () => window.print());

  // Initial load: live staff dropdown first, then RPC
  await loadStaffDropdown();
  await loadData();
});
