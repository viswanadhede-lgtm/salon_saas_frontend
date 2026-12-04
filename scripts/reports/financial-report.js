/**
 * financial-report.js — Financial Report (Phase 2: Live Supabase RPC)
 *
 * Data source : public.get_financial_report_data (Supabase RPC)
 * Tables read : app.bookings_for_business_transaction, app.sales_for_business_transactions,
 *               app.discount_usages, app.membership_purchases, app.expenses
 *               (Completely bypasses app.business_transactions.)
 *
 * Streams:
 *   'all'         -> Group A: Overview (Net Revenue, Bookings, POS, Memberships, Net Expenses)
 *   'bookings'    -> Group B1: Bookings Revenue (5 cards + 10-col Bookings table)
 *   'products'    -> Group B2: Product Sales (5 cards + 12-col Product Sales table)
 *   'memberships' -> Group B3: Memberships (5 cards + 10-col Membership Purchases table)
 *   'expenses'    -> Group B4: Operating Expenses (5 cards + 5-col Expenses table)
 */

import { supabase } from '../../lib/supabase.js';

// ─────────────────────────────────────────────────────────────────────────────
// CONSTANTS & SEMANTIC ACCENT PALETTE
// ─────────────────────────────────────────────────────────────────────────────
const PAGE_SIZE    = 20;
const MONTHS_SHORT = ['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];

const ACCENT = {
  indigo: '#6366f1',
  green:  '#10b981',
  red:    '#ef4444',
  amber:  '#f59e0b',
  sky:    '#0ea5e9',
  purple: '#8b5cf6',
};

const METHOD_STYLES = {
  upi:   { bg: '#ecfdf5', color: '#047857', border: '#a7f3d0' },
  card:  { bg: '#eff6ff', color: '#1d4ed8', border: '#bfdbfe' },
  cash:  { bg: '#fefce8', color: '#a16207', border: '#fef08a' },
  other: { bg: '#f1f5f9', color: '#475569', border: '#e2e8f0' },
};

const EXP_CAT_CLASSES = {
  rent:        'badge-exp-rent',
  salary:      'badge-exp-salary',
  products:    'badge-exp-products',
  utilities:   'badge-exp-utilities',
  maintenance: 'badge-exp-maintenance',
  marketing:   'badge-exp-marketing',
};

// ─────────────────────────────────────────────────────────────────────────────
// STATE
// ─────────────────────────────────────────────────────────────────────────────
let rpcPayload         = null; // Cached payload { period, stat_cards, daily_pl, transactions }
let tableRows          = [];   // Active filtered + searched rows for rendering/export
let currentColumns     = [];   // Active column descriptors
let currentTotals      = null; // Active footer summary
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
  const b = localStorage.getItem('active_branch_id') || localStorage.getItem('branch_id');
  return (b && b !== 'all' && b !== 'null' && b !== 'undefined') ? b : null;
}

function unwrapRpcResult(data) {
  if (!data) return {};
  let res = data;
  if (typeof res === 'string') {
    try { res = JSON.parse(res); } catch { /* ignore */ }
  }
  if (Array.isArray(res)) res = res[0] || {};
  if (res && typeof res === 'object' && res.get_financial_report_data) {
    res = res.get_financial_report_data;
  }
  if (typeof res === 'string') {
    try { res = JSON.parse(res); } catch { /* ignore */ }
  }
  return (res && typeof res === 'object') ? res : {};
}

// ─────────────────────────────────────────────────────────────────────────────
// FORMAT HELPERS
// ─────────────────────────────────────────────────────────────────────────────
function fmt(n) {
  const num = Number(n || 0);
  const abs = Math.abs(num).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
  return (num < 0 ? '−₹' : '₹') + abs;
}

function fmtShortDate(isoStr) {
  if (!isoStr) return '—';
  const str = String(isoStr).split('T')[0];
  if (!/^\d{4}-\d{2}-\d{2}$/.test(str)) return String(isoStr);
  const [y, m, d] = str.split('-');
  return `${d} ${MONTHS_SHORT[Number(m) - 1] || m} ${y}`;
}

function escHtml(str) {
  return String(str ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

function normalizeStatus(raw) {
  return String(raw || '').toLowerCase().trim();
}

function listFromField(val) {
  if (Array.isArray(val)) return val.map(v => String(v || '').trim()).filter(Boolean);
  return String(val || '').split(',').map(v => v.trim()).filter(Boolean);
}

function chipCell(val, deduplicate = false) {
  let items = listFromField(val);
  if (deduplicate) items = [...new Set(items)];
  if (!items.length || (items.length === 1 && items[0] === '-')) {
    return '<span style="color:#94a3b8;">—</span>';
  }
  const first = `<span class="chip">${escHtml(items[0])}</span>`;
  if (items.length === 1) return first;
  const rest  = items.slice(1).map(n => `<span class="chip">${escHtml(n)}</span>`).join('');
  const count = items.length - 1;
  return `<div class="chip-wrap">
    ${first}
    <span onclick="(function(b){var el=b.nextElementSibling;var h=el.style.display!=='flex';el.style.display=h?'flex':'none';b.textContent=h?'▲':'+${count}';})(this)"
      style="display:inline-block;padding:2px 7px;border-radius:20px;font-size:0.7rem;font-weight:600;background:#e0e7ff;color:#4f46e5;cursor:pointer;">+${count}</span>
    <div style="display:none;flex-wrap:wrap;gap:3px;width:100%;margin-top:3px;">${rest}</div>
  </div>`;
}

function methodPill(raw) {
  const key = normalizeStatus(raw);
  const cfg = METHOD_STYLES[key] || { bg: '#f1f5f9', color: '#475569', border: '#e2e8f0' };
  const lbl = key === 'upi' ? 'UPI' : key ? key.charAt(0).toUpperCase() + key.slice(1) : '—';
  return `<span style="display:inline-block;padding:2px 9px;border-radius:6px;font-size:0.75rem;font-weight:700;background:${cfg.bg};color:${cfg.color};border:1px solid ${cfg.border};white-space:nowrap;">${escHtml(lbl)}</span>`;
}

function expenseCategoryBadge(raw) {
  const label = raw ? String(raw).trim() : 'Other';
  const cls   = EXP_CAT_CLASSES[label.toLowerCase()] || 'badge-exp-other';
  return `<span class="badge ${cls}">${escHtml(label)}</span>`;
}

function showToast(msg, type = 'info') {
  const t = document.getElementById('toastNotification');
  if (!t) return;
  t.textContent = msg;
  t.style.backgroundColor = type === 'error' ? '#b91c1c' : '#0f172a';
  t.className = 'toast-notification show';
  setTimeout(() => t.classList.remove('show'), 3400);
}

// ─────────────────────────────────────────────────────────────────────────────
// DATE RANGE HELPERS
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
// LIVE RPC FETCH
// ─────────────────────────────────────────────────────────────────────────────
async function loadData() {
  const companyId = resolveCompanyId();
  const branchId  = resolveBranchId();
  const { start, end } = getDateRange(activeDatePreset);

  if (!companyId) {
    const tbody = document.getElementById('tableBody');
    if (tbody) {
      tbody.innerHTML = `<tr><td colspan="8" class="empty-state">No company session found. Please sign in again.</td></tr>`;
    }
    return;
  }

  ['1','2','3','4','5'].forEach(i => {
    const el = document.getElementById(`kpiVal${i}`);
    if (el) el.textContent = '…';
  });

  const tbody = document.getElementById('tableBody');
  if (tbody) {
    const cols = Math.max(1, currentColumns.length || 8);
    tbody.innerHTML = `<tr><td colspan="${cols}" class="empty-state">
      <i data-feather="loader"></i>Loading financial data…
    </td></tr>`;
    if (window.feather) feather.replace();
  }

  try {
    const { data, error } = await supabase.rpc('get_financial_report_data', {
      p_company_id: companyId,
      p_branch_id:  branchId || null,
      p_start_date: start || null,
      p_end_date:   end   || null,
    });

    if (error) throw error;

    rpcPayload = unwrapRpcResult(data);
    applyViewFilters();
  } catch (err) {
    console.error('[financial-report] loadData error:', err);
    showToast(err?.message || 'Failed to load financial report.', 'error');
    rpcPayload    = null;
    tableRows     = [];
    currentTotals = null;
    clearKPIs();
    renderTable(document.getElementById('filterStream')?.value || 'all', { isError: true, errorMessage: err?.message });
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// STREAM FILTERING & DYNAMIC AGGREGATION FOR FILTERED SUB-SLICES
// ─────────────────────────────────────────────────────────────────────────────
function statusMatches(rowStatus, filterStatus) {
  if (filterStatus === 'all') return true;
  const st = normalizeStatus(rowStatus);
  if (filterStatus === 'unpaid') return st === 'unpaid' || st === 'pending' || st === 'pend';
  return st === filterStatus;
}

function bookingMetricsForSlice(row, payMode) {
  const st = normalizeStatus(row.payment_status);
  const g  = Number(row.amount || 0);
  const d  = Number(row.discount || 0);
  const rf = Number(row.final_amount || row.amount || 0);
  const pm = normalizeStatus(row.payment_method);
  const rm = normalizeStatus(row.refund_method) || pm;

  if (payMode === 'all') {
    if (st === 'paid')     return { gross: g, discount: d, refund: 0, net: g - d, match: true };
    if (st === 'refunded') return { gross: g, discount: d, refund: rf, net: g - d - rf, match: true };
    return { gross: 0, discount: 0, refund: 0, net: 0, match: true };
  }

  // Payment mode filtered: split-mode safe when original payment_method != refund_method
  const payMatch = pm === payMode;
  const refMatch = st === 'refunded' && rm === payMode;
  if (!payMatch && !refMatch) return { gross: 0, discount: 0, refund: 0, net: 0, match: false };

  const gross    = (st === 'paid' || st === 'refunded') && payMatch ? g : 0;
  const discount = (st === 'paid' || st === 'refunded') && payMatch ? d : 0;
  const refund   = refMatch ? rf : 0;
  return { gross, discount, refund, net: gross - discount - refund, match: true };
}

function productMetricsForSlice(row) {
  const st = normalizeStatus(row.payment_status);
  if (st === 'paid') {
    const g = Number(row.amount || 0);
    const d = Number(row.discount || 0);
    return { gross: g, discount: d, refund: 0, net: g - d, units: Number(row.signed_qty ?? row.qty ?? 0) };
  }
  if (st === 'refunded') {
    const rf = Number(row.final_amount || 0);
    return { gross: 0, discount: 0, refund: rf, net: -rf, units: Number(row.signed_qty ?? -(Math.abs(row.qty || 0))) };
  }
  return { gross: 0, discount: 0, refund: 0, net: 0, units: 0 };
}

function membershipMetricsForSlice(row) {
  const st = normalizeStatus(row.payment_status);
  const g  = Number(row.amount || 0);
  const d  = (st === 'paid' || st === 'refunded') ? Number(row.discount || 0) : 0;
  const rf = st === 'refunded'
    ? (Number(row.refund_amount || 0) > 0 ? Number(row.refund_amount) : Number(row.final_amount || 0))
    : 0;
  return { gross: g, discount: d, refund: rf, net: g - d - rf };
}

function computeFilteredStats(payMode, statusFilter) {
  const txns = rpcPayload?.transactions || {};
  const bkRaw  = Array.isArray(txns.bookings)    ? txns.bookings    : [];
  const psRaw  = Array.isArray(txns.products)    ? txns.products    : [];
  const memRaw = Array.isArray(txns.memberships) ? txns.memberships : [];

  const bkFiltered = [];
  const bkStats = {
    net_revenue: 0, gross_revenue: 0, discounts_given: 0, refunds_given: 0,
    paid_count: 0, completed_count: 0, cancelled_count: 0, noshow_count: 0,
  };
  bkRaw.forEach(r => {
    if (!statusMatches(r.payment_status, statusFilter)) return;
    const m = bookingMetricsForSlice(r, payMode);
    if (!m.match) return;
    bkFiltered.push({ ...r, _slice: m });
    bkStats.gross_revenue   += m.gross;
    bkStats.discounts_given += m.discount;
    bkStats.refunds_given   += m.refund;
    bkStats.net_revenue     += m.net;

    const pst = normalizeStatus(r.payment_status);
    const bst = normalizeStatus(r.booking_status);
    if (pst === 'paid') bkStats.paid_count += 1;
    if (bst === 'completed') bkStats.completed_count += 1;
    else if (bst === 'cancelled') bkStats.cancelled_count += 1;
    else if (bst === 'no-show' || bst === 'noshow' || bst === 'no_show') bkStats.noshow_count += 1;
  });
  bkStats.discounts_and_refunds = bkStats.discounts_given + bkStats.refunds_given;
  bkStats.total_bookings        = bkStats.completed_count + bkStats.cancelled_count + bkStats.noshow_count;
  bkStats.avg_booking_value     = bkStats.completed_count > 0 ? bkStats.net_revenue / bkStats.completed_count : 0;

  const psFiltered = [];
  const uniqueProds = new Set();
  const psStats = {
    net_revenue: 0, gross_revenue: 0, discounts_given: 0, refunds_given: 0,
    total_units_sold: 0, transactions_count: 0,
  };
  psRaw.forEach(r => {
    if (!statusMatches(r.payment_status, statusFilter)) return;
    if (payMode !== 'all' && normalizeStatus(r.payment_method) !== payMode) return;
    const m = productMetricsForSlice(r);
    psFiltered.push({ ...r, _slice: m });
    psStats.gross_revenue      += m.gross;
    psStats.discounts_given    += m.discount;
    psStats.refunds_given      += m.refund;
    psStats.net_revenue        += m.net;
    psStats.total_units_sold   += m.units;
    psStats.transactions_count += 1;

    if (normalizeStatus(r.payment_status) === 'paid') {
      if (Array.isArray(r.product_ids) && r.product_ids.length) {
        r.product_ids.forEach(id => { if (id) uniqueProds.add(String(id)); });
      } else {
        listFromField(r.products).forEach(p => uniqueProds.add(p.toLowerCase()));
      }
    }
  });
  psStats.discounts_and_refunds = psStats.discounts_given + psStats.refunds_given;
  psStats.unique_products       = uniqueProds.size;
  psStats.avg_sale_value        = psStats.transactions_count > 0 ? psStats.net_revenue / psStats.transactions_count : 0;

  const memFiltered = [];
  const memStats = {
    net_revenue: 0, gross_revenue: 0, discounts_given: 0, refunds_given: 0,
    active_count: 0, expired_count: 0, cancelled_count: 0, valid_sold_count: 0,
  };
  memRaw.forEach(r => {
    if (!statusMatches(r.payment_status, statusFilter)) return;
    if (payMode !== 'all' && normalizeStatus(r.payment_method) !== payMode) return;
    const m = membershipMetricsForSlice(r);
    memFiltered.push({ ...r, _slice: m });
    memStats.gross_revenue   += m.gross;
    memStats.discounts_given += m.discount;
    memStats.refunds_given   += m.refund;
    memStats.net_revenue     += m.net;

    const mst = normalizeStatus(r.status);
    if (mst === 'active') { memStats.active_count += 1; memStats.valid_sold_count += 1; }
    else if (mst === 'expired') { memStats.expired_count += 1; memStats.valid_sold_count += 1; }
    else if (mst === 'cancelled') memStats.cancelled_count += 1;
  });
  memStats.discounts_and_refunds = memStats.discounts_given + memStats.refunds_given;
  memStats.memberships_sold      = memStats.active_count + memStats.expired_count + memStats.cancelled_count;
  memStats.avg_membership_value  = memStats.memberships_sold > 0 ? memStats.net_revenue / memStats.memberships_sold : 0;

  const totalNet   = bkStats.net_revenue + psStats.net_revenue + memStats.net_revenue;
  const totalGross = bkStats.gross_revenue + psStats.gross_revenue + memStats.gross_revenue;
  const totalDisc  = bkStats.discounts_given + psStats.discounts_given + memStats.discounts_given;
  const totalRef   = bkStats.refunds_given + psStats.refunds_given + memStats.refunds_given;
  const shareOf    = (v) => (totalNet > 0 && v > 0) ? Number(((v / totalNet) * 100).toFixed(1)) : 0;

  bkStats.total_net_revenue    = totalNet;
  bkStats.revenue_share_pct    = shareOf(bkStats.net_revenue);
  psStats.total_net_revenue    = totalNet;
  psStats.revenue_share_pct    = shareOf(psStats.net_revenue);
  memStats.total_net_revenue   = totalNet;
  memStats.revenue_share_pct   = shareOf(memStats.net_revenue);

  const expCards = rpcPayload?.stat_cards?.expenses || {};
  const expRaw   = Array.isArray(txns.expenses) ? txns.expenses : [];

  // Rebuild Daily P&L from filtered slices
  const byDate = {};
  const ensureDate = (iso) => {
    if (!iso) return null;
    if (!byDate[iso]) {
      byDate[iso] = {
        raw_date: iso,
        date: fmtShortDate(iso),
        bookings_net: 0,
        products_net: 0,
        memberships_net: 0,
        expenses: 0,
      };
    }
    return byDate[iso];
  };
  bkFiltered.forEach(r => {
    if (!['paid', 'refunded'].includes(normalizeStatus(r.payment_status)) && statusFilter !== 'unpaid') return;
    const d = ensureDate(r.raw_date);
    if (d) d.bookings_net += r._slice.net;
  });
  psFiltered.forEach(r => { const d = ensureDate(r.raw_date); if (d) d.products_net += r._slice.net; });
  memFiltered.forEach(r => { const d = ensureDate(r.raw_date); if (d) d.memberships_net += r._slice.net; });
  expRaw.forEach(e => { const d = ensureDate(e.raw_date); if (d) d.expenses += Number(e.amount || 0); });

  const dailyPl = Object.values(byDate)
    .sort((a, b) => b.raw_date.localeCompare(a.raw_date))
    .map(d => {
      const totalRev  = d.bookings_net + d.products_net + d.memberships_net;
      const netProfit = totalRev - d.expenses;
      const marginPct = totalRev > 0 ? Number(((netProfit / totalRev) * 100).toFixed(1)) : 0;
      return { ...d, total_net_revenue: totalRev, net_profit: netProfit, margin_pct: marginPct };
    });

  return {
    stat_cards: {
      all: {
        net_revenue:            totalNet,
        gross_revenue:          totalGross,
        total_discounts:        totalDisc,
        total_refunds:          totalRef,
        total_deductions:       totalDisc + totalRef,
        bookings_net:           bkStats.net_revenue,
        bookings_share_pct:     bkStats.revenue_share_pct,
        bookings_paid_count:    bkStats.paid_count,
        pos_net:                psStats.net_revenue,
        pos_share_pct:          psStats.revenue_share_pct,
        pos_items_sold:         psStats.total_units_sold,
        membership_net:         memStats.net_revenue,
        membership_share_pct:   memStats.revenue_share_pct,
        memberships_sold_valid: memStats.valid_sold_count,
        net_expenses:           Number(expCards.total_expenses || 0),
        expense_entries:        Number(expCards.total_entries || 0),
        top_expense_category:   expCards.top_category_name || '—',
      },
      bookings:    bkStats,
      products:    psStats,
      memberships: memStats,
      expenses:    expCards,
    },
    daily_pl: dailyPl,
    rows: {
      bookings:    bkFiltered,
      products:    psFiltered,
      memberships: memFiltered,
      expenses:    expRaw,
    },
  };
}

// ─────────────────────────────────────────────────────────────────────────────
// KPI CARDS (5 ADAPTIVE SEMANTIC CARDS)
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
    val.style.fontSize = (isText && String(value || '').length > 15) ? '1.08rem' : '';
  }
  if (sub_) sub_.textContent = sub;

  const card = val?.closest('.kpi-card');
  if (card) card.style.borderLeft = `3px solid ${color || ACCENT.indigo}`;
}

function clearKPIs() {
  for (let i = 1; i <= 5; i++) {
    setCard(i, { label: document.getElementById(`kpiLabel${i}`)?.textContent || `Metric ${i}`, value: '—', sub: '—', color: ACCENT.indigo });
  }
}

function updateKPIs(stream, sc) {
  if (stream === 'all') {
    const a      = sc.all || {};
    const netRev = Number(a.net_revenue || 0);
    const bkNet  = Number(a.bookings_net || 0);
    const psNet  = Number(a.pos_net || 0);
    const memNet = Number(a.membership_net || 0);
    const expNet = Number(a.net_expenses || 0);

    setCard(1, {
      label: 'Net Revenue',
      value: fmt(netRev),
      sub:   `Gross: ${fmt(a.gross_revenue)} • Deductions: ${fmt(a.total_deductions)}`,
      color: netRev < 0 ? ACCENT.red : ACCENT.green,
    });
    setCard(2, {
      label: 'Bookings Net Revenue',
      value: fmt(bkNet),
      sub:   `Revenue Share: ${Number(a.bookings_share_pct || 0).toFixed(1)}% • Bookings: ${Number(a.bookings_paid_count || 0).toLocaleString('en-IN')}`,
      color: bkNet < 0 ? ACCENT.red : ACCENT.sky,
    });
    setCard(3, {
      label: 'POS Net Revenue',
      value: fmt(psNet),
      sub:   `Revenue Share: ${Number(a.pos_share_pct || 0).toFixed(1)}% • Items Sold: ${Number(a.pos_items_sold || 0).toLocaleString('en-IN')}`,
      color: psNet < 0 ? ACCENT.red : ACCENT.purple,
    });
    setCard(4, {
      label: 'Membership Net Revenue',
      value: fmt(memNet),
      sub:   `Revenue Share: ${Number(a.membership_share_pct || 0).toFixed(1)}% • Memberships Sold: ${Number(a.memberships_sold_valid || 0).toLocaleString('en-IN')}`,
      color: memNet < 0 ? ACCENT.red : ACCENT.amber,
    });
    setCard(5, {
      label: 'Net Expenses',
      value: fmt(expNet),
      sub:   `Expense Entries: ${Number(a.expense_entries || 0).toLocaleString('en-IN')} • Top Expense: ${a.top_expense_category || '—'}`,
      color: ACCENT.red,
    });
    return;
  }

  if (stream === 'bookings') {
    const b     = sc.bookings || {};
    const net   = Number(b.net_revenue || 0);
    const tot   = Number(b.total_bookings || 0);
    const comp  = Number(b.completed_count || 0);
    const canc  = Number(b.cancelled_count || 0);
    const nosh  = Number(b.noshow_count || 0);

    setCard(1, {
      label: 'Bookings Net Revenue',
      value: fmt(net),
      sub:   `Gross Revenue: ${fmt(b.gross_revenue)}`,
      color: net < 0 ? ACCENT.red : ACCENT.green,
    });
    setCard(2, {
      label: 'Revenue Share',
      value: `${Number(b.revenue_share_pct || 0).toFixed(1)}%`,
      sub:   `Total Revenue: ${fmt(b.total_net_revenue)} • Bookings Net: ${fmt(net)}`,
      color: ACCENT.purple,
    });
    setCard(3, {
      label: 'Discounts & Refunds',
      value: fmt(b.discounts_and_refunds),
      sub:   `Discounts: ${fmt(b.discounts_given)} • Refunds: ${fmt(b.refunds_given)}`,
      color: ACCENT.amber,
    });
    setCard(4, {
      label: 'Total Bookings',
      value: tot.toLocaleString('en-IN'),
      sub:   `Completed: ${comp} • Cancelled: ${canc} • No-shows: ${nosh}`,
      color: ACCENT.sky,
    });
    setCard(5, {
      label: 'Average Booking Value',
      value: fmt(b.avg_booking_value),
      sub:   `Bookings Net Revenue: ${fmt(net)} • Completed: ${comp}`,
      color: ACCENT.indigo,
    });
    return;
  }

  if (stream === 'products') {
    const p    = sc.products || {};
    const net  = Number(p.net_revenue || 0);
    const txns = Number(p.transactions_count || 0);

    setCard(1, {
      label: 'Products Net Revenue',
      value: fmt(net),
      sub:   `Gross Product Revenue: ${fmt(p.gross_revenue)}`,
      color: net < 0 ? ACCENT.red : ACCENT.green,
    });
    setCard(2, {
      label: 'Revenue Share',
      value: `${Number(p.revenue_share_pct || 0).toFixed(1)}%`,
      sub:   `Total Revenue: ${fmt(p.total_net_revenue)} • Products Net Revenue: ${fmt(net)}`,
      color: ACCENT.purple,
    });
    setCard(3, {
      label: 'Discounts & Refunds',
      value: fmt(p.discounts_and_refunds),
      sub:   `Discounts: ${fmt(p.discounts_given)} • Refunds: ${fmt(p.refunds_given)}`,
      color: ACCENT.amber,
    });
    setCard(4, {
      label: 'Total Units Sold',
      value: Number(p.total_units_sold || 0).toLocaleString('en-IN'),
      sub:   `Transactions: ${txns.toLocaleString('en-IN')} • Products: ${Number(p.unique_products || 0).toLocaleString('en-IN')}`,
      color: ACCENT.sky,
    });
    setCard(5, {
      label: 'Average Sale Value',
      value: fmt(p.avg_sale_value),
      sub:   `Net Revenue: ${fmt(net)} • Transactions: ${txns.toLocaleString('en-IN')}`,
      color: ACCENT.indigo,
    });
    return;
  }

  if (stream === 'memberships') {
    const m    = sc.memberships || {};
    const net  = Number(m.net_revenue || 0);
    const sold = Number(m.memberships_sold || 0);

    setCard(1, {
      label: 'Membership Net Revenue',
      value: fmt(net),
      sub:   `Gross Membership Revenue: ${fmt(m.gross_revenue)}`,
      color: net < 0 ? ACCENT.red : ACCENT.green,
    });
    setCard(2, {
      label: 'Revenue Share',
      value: `${Number(m.revenue_share_pct || 0).toFixed(1)}%`,
      sub:   `Total Revenue: ${fmt(m.total_net_revenue)} • Membership Net Revenue: ${fmt(net)}`,
      color: ACCENT.purple,
    });
    setCard(3, {
      label: 'Discounts & Refunds',
      value: fmt(m.discounts_and_refunds),
      sub:   `Discounts: ${fmt(m.discounts_given)} • Refunds: ${fmt(m.refunds_given)}`,
      color: ACCENT.amber,
    });
    setCard(4, {
      label: 'Memberships Sold',
      value: sold.toLocaleString('en-IN'),
      sub:   `Active: ${Number(m.active_count || 0)} • Expired: ${Number(m.expired_count || 0)} • Cancelled: ${Number(m.cancelled_count || 0)}`,
      color: ACCENT.sky,
    });
    setCard(5, {
      label: 'Average Membership Value',
      value: fmt(m.avg_membership_value),
      sub:   `Net Revenue: ${fmt(net)} • Memberships Sold: ${sold.toLocaleString('en-IN')}`,
      color: ACCENT.indigo,
    });
    return;
  }

  // Group B4: Operating Expenses
  const e        = sc.expenses || {};
  const entries  = Number(e.total_entries || 0);
  const catCount = Number(e.category_count || 0);
  const topName  = e.top_category_name || '—';
  const maxCat   = e.highest_single_category || '—';

  setCard(1, {
    label: 'Total Expenses',
    value: fmt(e.total_expenses),
    sub:   `${Number(e.pct_of_net_revenue || 0).toFixed(1)}% of Net Revenue`,
    color: ACCENT.amber,
  });
  setCard(2, {
    label:  'Top Expense Category',
    value:  topName,
    sub:    topName !== '—' ? `${fmt(e.top_category_amount)} • ${Number(e.top_category_pct || 0).toFixed(1)}% of Total Expenses` : '₹0.00 • 0.0% of Total Expenses',
    color:  ACCENT.purple,
    isText: true,
  });
  setCard(3, {
    label: 'Average Expense Entry',
    value: fmt(e.avg_expense_entry),
    sub:   `${entries.toLocaleString('en-IN')} Expense ${entries === 1 ? 'Entry' : 'Entries'}`,
    color: ACCENT.indigo,
  });
  setCard(4, {
    label: 'Highest Single Expense',
    value: fmt(e.highest_single_amount),
    sub:   `Category: ${maxCat}`,
    color: ACCENT.red,
  });
  setCard(5, {
    label: 'Total Expense Entries',
    value: entries.toLocaleString('en-IN'),
    sub:   `Across ${catCount} Categor${catCount === 1 ? 'y' : 'ies'}`,
    color: ACCENT.sky,
  });
}

// ─────────────────────────────────────────────────────────────────────────────
// BUILD & RENDER TABLE FOR ACTIVE STREAM + FILTERS
// ─────────────────────────────────────────────────────────────────────────────
function applyViewFilters() {
  const stream       = document.getElementById('filterStream')?.value || 'all';
  const payMode      = normalizeStatus(document.getElementById('filterPaymentMode')?.value || 'all') || 'all';
  const statusFilter = normalizeStatus(document.getElementById('filterStatus')?.value || 'all') || 'all';

  const modeWrap   = document.getElementById('filterPaymentModeWrap');
  const statusWrap = document.getElementById('filterStatusWrap');
  const isExpenses = stream === 'expenses';
  if (modeWrap)   modeWrap.style.display   = isExpenses ? 'none' : 'inline-flex';
  if (statusWrap) statusWrap.style.display = isExpenses ? 'none' : 'inline-flex';

  if (!rpcPayload) {
    clearKPIs();
    tableRows     = [];
    currentTotals = null;
    renderTable(stream);
    return;
  }

  const useServerCards = isExpenses || (payMode === 'all' && statusFilter === 'all');
  let activeStats;
  let activeDailyPl;
  let activeRows;

  if (useServerCards) {
    activeStats   = rpcPayload.stat_cards || {};
    activeDailyPl = Array.isArray(rpcPayload.daily_pl) ? rpcPayload.daily_pl : [];
    activeRows    = rpcPayload.transactions || { bookings: [], products: [], memberships: [], expenses: [] };
  } else {
    const sliced  = computeFilteredStats(payMode, statusFilter);
    activeStats   = sliced.stat_cards;
    activeDailyPl = sliced.daily_pl;
    activeRows    = sliced.rows;
  }

  updateKPIs(stream, activeStats);
  buildAndRenderTable(stream, activeDailyPl, activeRows);
}

function buildAndRenderTable(stream, dailyPlSource = null, rowsSource = null) {
  const titleEl  = document.getElementById('tableTitle');
  const searchEl = document.getElementById('tableSearch');
  const query    = (searchEl?.value || '').trim().toLowerCase();

  const payMode      = normalizeStatus(document.getElementById('filterPaymentMode')?.value || 'all') || 'all';
  const statusFilter = normalizeStatus(document.getElementById('filterStatus')?.value || 'all') || 'all';

  if (!rowsSource) {
    const isExpenses = stream === 'expenses';
    if (isExpenses || (payMode === 'all' && statusFilter === 'all')) {
      dailyPlSource = Array.isArray(rpcPayload?.daily_pl) ? rpcPayload.daily_pl : [];
      rowsSource    = rpcPayload?.transactions || { bookings: [], products: [], memberships: [], expenses: [] };
    } else {
      const sliced  = computeFilteredStats(payMode, statusFilter);
      dailyPlSource = sliced.daily_pl;
      rowsSource    = sliced.rows;
    }
  }

  let rawRows = [];

  if (stream === 'all') {
    if (titleEl)  titleEl.textContent  = 'Daily P&L Breakdown';
    if (searchEl) searchEl.placeholder = 'Search date (e.g. 29 Nov)…';

    currentColumns = [
      { key: 'date',        label: 'Date' },
      { key: 'bookings',    label: 'Bookings Net' },
      { key: 'products',    label: 'Products Net' },
      { key: 'memberships', label: 'Memberships Net' },
      { key: 'total_rev',   label: 'Total Net Revenue' },
      { key: 'expenses',    label: 'Expenses' },
      { key: 'net_profit',  label: 'Net Profit / Loss' },
      { key: 'margin',      label: 'Margin %' },
    ];

    rawRows = (dailyPlSource || []).map(d => ({
      raw_date:    d.raw_date || '',
      date:        d.date || fmtShortDate(d.raw_date),
      bookings:    Number(d.bookings_net || 0),
      products:    Number(d.products_net || 0),
      memberships: Number(d.memberships_net || 0),
      total_rev:   Number(d.total_net_revenue || 0),
      expenses:    Number(d.expenses || 0),
      net_profit:  Number(d.net_profit || 0),
      margin:      `${Number(d.margin_pct || 0).toFixed(1)}%`,
    }));

    if (query) {
      rawRows = rawRows.filter(r =>
        `${r.raw_date} ${r.date} ${r.margin}`.toLowerCase().includes(query)
      );
    }

    const sum = rawRows.reduce((a, r) => {
      a.bookings    += r.bookings;
      a.products    += r.products;
      a.memberships += r.memberships;
      a.total_rev   += r.total_rev;
      a.expenses    += r.expenses;
      a.net_profit  += r.net_profit;
      return a;
    }, { bookings: 0, products: 0, memberships: 0, total_rev: 0, expenses: 0, net_profit: 0 });
    const totMargin = sum.total_rev > 0 ? ((sum.net_profit / sum.total_rev) * 100).toFixed(1) : '0.0';
    currentTotals = rawRows.length > 0 ? { mode: 'all', ...sum, margin: `${totMargin}%` } : null;

  } else if (stream === 'expenses') {
    if (titleEl)  titleEl.textContent  = 'Operating Expenses';
    if (searchEl) searchEl.placeholder = 'Search date, category, staff, notes…';

    currentColumns = [
      { key: 'date',     label: 'Date' },
      { key: 'category', label: 'Category' },
      { key: 'amount',   label: 'Amount' },
      { key: 'staff',    label: 'Staff' },
      { key: 'notes',    label: 'Notes' },
    ];

    rawRows = Array.isArray(rowsSource.expenses) ? [...rowsSource.expenses] : [];
    if (query) {
      rawRows = rawRows.filter(e =>
        `${e.raw_date || ''} ${e.date || ''} ${e.category || ''} ${e.staff || ''} ${e.notes || ''}`
          .toLowerCase()
          .includes(query)
      );
    }
    const expSum = rawRows.reduce((s, e) => s + Number(e.amount || 0), 0);
    currentTotals = rawRows.length > 0 ? { mode: 'expenses', amount: expSum } : null;

  } else if (stream === 'bookings') {
    if (titleEl)  titleEl.textContent  = 'Bookings Transactions';
    if (searchEl) searchEl.placeholder = 'Search customer, service, staff, status…';

    currentColumns = [
      { key: 'date',           label: 'Date' },
      { key: 'time',           label: 'Time' },
      { key: 'customer',       label: 'Customer' },
      { key: 'service',        label: 'Service(s)' },
      { key: 'staff',          label: 'Staff' },
      { key: 'amount',         label: 'Amount' },
      { key: 'discount',       label: 'Discount' },
      { key: 'final_amount',   label: 'Final Amount' },
      { key: 'payment',        label: 'Payment' },
      { key: 'booking_status', label: 'Status' },
    ];

    rawRows = Array.isArray(rowsSource.bookings) ? [...rowsSource.bookings] : [];
    if (query) {
      rawRows = rawRows.filter(t =>
        `${t.raw_date || ''} ${t.date || ''} ${t.time || ''} ${t.customer || ''} ${t.service || ''} ${t.staff || ''} ${t.payment_status || ''} ${t.booking_status || ''}`
          .toLowerCase()
          .includes(query)
      );
    }

    const sSum = rawRows.reduce((a, t) => {
      const m = t._slice || bookingMetricsForSlice(t, 'all');
      a.gross    += m.gross;
      a.discount += m.discount;
      a.net      += m.net;
      return a;
    }, { gross: 0, discount: 0, net: 0 });
    currentTotals = rawRows.length > 0 ? { mode: 'bookings', ...sSum } : null;

  } else if (stream === 'products') {
    if (titleEl)  titleEl.textContent  = 'Product Sales Transactions';
    if (searchEl) searchEl.placeholder = 'Search customer, product, category, staff, method…';

    currentColumns = [
      { key: 'date',         label: 'Date' },
      { key: 'time',         label: 'Time' },
      { key: 'customer',     label: 'Customer' },
      { key: 'products',     label: 'Product(s)' },
      { key: 'category',     label: 'Category' },
      { key: 'staff',        label: 'Staff' },
      { key: 'qty',          label: 'Qty' },
      { key: 'amount',       label: 'Amount' },
      { key: 'discount',     label: 'Discount' },
      { key: 'final_amount', label: 'Final Amount' },
      { key: 'method',       label: 'Method' },
      { key: 'status',       label: 'Status' },
    ];

    rawRows = Array.isArray(rowsSource.products) ? [...rowsSource.products] : [];
    if (query) {
      rawRows = rawRows.filter(t =>
        `${t.raw_date || ''} ${t.date || ''} ${t.time || ''} ${t.customer || ''} ${listFromField(t.products).join(' ')} ${listFromField(t.categories).join(' ')} ${t.staff || ''} ${t.payment_method || ''} ${t.payment_status || ''}`
          .toLowerCase()
          .includes(query)
      );
    }

    const sSum = rawRows.reduce((a, t) => {
      const m = t._slice || productMetricsForSlice(t);
      a.gross    += m.gross;
      a.discount += m.discount;
      a.net      += m.net;
      a.netUnits += m.units;
      return a;
    }, { gross: 0, discount: 0, net: 0, netUnits: 0 });
    currentTotals = rawRows.length > 0 ? { mode: 'products', ...sSum } : null;

  } else {
    if (titleEl)  titleEl.textContent  = 'Membership Purchases';
    if (searchEl) searchEl.placeholder = 'Search customer, plan, staff, status…';

    currentColumns = [
      { key: 'purchase_date',  label: 'Purchase Date' },
      { key: 'customer',       label: 'Customer' },
      { key: 'plan',           label: 'Plan' },
      { key: 'duration',       label: 'Duration' },
      { key: 'amount',         label: 'Amount' },
      { key: 'discount',       label: 'Discount' },
      { key: 'final_amount',   label: 'Final Amount' },
      { key: 'staff',          label: 'Staff' },
      { key: 'payment_status', label: 'Payment Status' },
      { key: 'status',         label: 'Status' },
    ];

    rawRows = Array.isArray(rowsSource.memberships) ? [...rowsSource.memberships] : [];
    if (query) {
      rawRows = rawRows.filter(t =>
        `${t.raw_date || ''} ${t.date || ''} ${t.customer || ''} ${t.plan_name || ''} ${t.staff || ''} ${t.payment_status || ''} ${t.status || ''}`
          .toLowerCase()
          .includes(query)
      );
    }

    const sSum = rawRows.reduce((a, t) => {
      const m = t._slice || membershipMetricsForSlice(t);
      a.gross    += m.gross;
      a.discount += m.discount;
      a.net      += m.net;
      return a;
    }, { gross: 0, discount: 0, net: 0 });
    currentTotals = rawRows.length > 0 ? { mode: 'memberships', ...sSum } : null;
  }

  tableRows   = rawRows;
  currentPage = 1;
  renderTable(stream);
}

function renderTable(stream = document.getElementById('filterStream')?.value || 'all', opts = {}) {
  const thead = document.getElementById('tableHead');
  const tbody = document.getElementById('tableBody');
  const tfoot = document.getElementById('tableFoot');
  const badge = document.getElementById('tableCountBadge');
  const info  = document.getElementById('paginationInfo');

  const unit  = stream === 'all' ? 'day' : stream === 'bookings' ? 'booking' : stream === 'products' ? 'sale' : stream === 'memberships' ? 'purchase' : stream === 'expenses' ? 'entr' : 'record';
  const total = tableRows.length;
  const pages = Math.max(1, Math.ceil(total / PAGE_SIZE));
  currentPage = Math.min(Math.max(1, currentPage), pages);

  const countLabel = stream === 'expenses'
    ? `${total} ${total === 1 ? 'entry' : 'entries'}`
    : `${total} ${unit}${total !== 1 ? 's' : ''}`;
  if (badge) badge.textContent = countLabel;

  if (thead) {
    thead.innerHTML = `<tr>${currentColumns.map(c => `<th>${escHtml(c.label)}</th>`).join('')}</tr>`;
  }

  if (opts.isError) {
    if (info)  info.textContent = 'Showing 0 records';
    if (tfoot) { tfoot.style.display = 'none'; tfoot.innerHTML = ''; }
    if (tbody) {
      tbody.innerHTML = `<tr><td colspan="${Math.max(1, currentColumns.length)}" class="empty-state" style="color:#b91c1c;">
        <i data-feather="alert-circle"></i>${escHtml(opts.errorMessage || 'Failed to load financial report.')}
      </td></tr>`;
    }
    if (window.feather) feather.replace();
    renderPagination(1, stream);
    return;
  }

  if (total === 0) {
    if (info)  info.textContent = 'Showing 0 records';
    if (tfoot) { tfoot.style.display = 'none'; tfoot.innerHTML = ''; }
    if (tbody) {
      tbody.innerHTML = `<tr><td colspan="${Math.max(1, currentColumns.length)}" class="empty-state">
        <i data-feather="dollar-sign"></i>No financial records match the selected filters.
      </td></tr>`;
    }
    if (window.feather) feather.replace();
    renderPagination(pages, stream);
    return;
  }

  const startIdx = (currentPage - 1) * PAGE_SIZE;
  const endIdx   = Math.min(startIdx + PAGE_SIZE, total);
  if (info) info.textContent = `Showing ${startIdx + 1}–${endIdx} of ${total.toLocaleString('en-IN')} ${stream === 'expenses' ? 'entries' : unit + 's'}`;

  const slice = tableRows.slice(startIdx, endIdx);

  if (stream === 'all') {
    tbody.innerHTML = slice.map(r => {
      const profitColor = r.net_profit < 0 ? '#b91c1c' : '#059669';
      return `<tr>
        <td><strong style="color:#0f172a;white-space:nowrap;">${escHtml(r.date)}</strong></td>
        <td>${fmt(r.bookings)}</td>
        <td>${fmt(r.products)}</td>
        <td>${fmt(r.memberships)}</td>
        <td style="font-weight:700;color:#0f172a;">${fmt(r.total_rev)}</td>
        <td style="color:#dc2626;font-weight:600;">${r.expenses > 0 ? fmt(r.expenses) : '<span style="color:#94a3b8;">—</span>'}</td>
        <td style="font-weight:700;color:${profitColor};">${fmt(r.net_profit)}</td>
        <td><span style="font-weight:600;color:${r.net_profit < 0 ? '#b91c1c' : '#475569'};">${escHtml(r.margin)}</span></td>
      </tr>`;
    }).join('');

  } else if (stream === 'expenses') {
    tbody.innerHTML = slice.map(e => {
      const notesHtml = e.notes && String(e.notes).trim()
        ? `<span style="color:#475569;">${escHtml(e.notes)}</span>`
        : '<span style="color:#94a3b8;font-size:0.8rem;">N/A</span>';
      return `<tr>
        <td><strong style="color:#0f172a;font-size:0.85rem;white-space:nowrap;">${escHtml(e.date || fmtShortDate(e.raw_date))}</strong></td>
        <td>${expenseCategoryBadge(e.category)}</td>
        <td style="font-weight:700;color:#dc2626;white-space:nowrap;">${fmt(e.amount)}</td>
        <td><span class="chip">${escHtml(e.staff || 'Admin')}</span></td>
        <td>${notesHtml}</td>
      </tr>`;
    }).join('');

  } else if (stream === 'bookings') {
    tbody.innerHTML = slice.map(t => {
      const paySt    = normalizeStatus(t.payment_status);
      const bkSt     = normalizeStatus(t.booking_status || 'completed');
      const finalAmt = Number(t.final_amount ?? Math.max(0, Number(t.amount || 0) - Number(t.discount || 0)));

      const amtColor = bkSt === 'completed' ? '#059669'
                     : bkSt === 'cancelled' ? '#dc2626'
                     : (bkSt === 'no-show' || bkSt === 'noshow' || bkSt === 'no_show') ? '#d97706'
                     : '#1d4ed8';

      const discHtml = Number(t.discount || 0) > 0
        ? `−${fmt(t.discount)}`
        : '<span style="color:#94a3b8;font-size:0.8rem;">N/A</span>';

      const payBadge = paySt === 'paid'
        ? '<span class="badge badge-paid">Paid</span>'
        : paySt === 'refunded'
        ? '<span class="badge badge-refunded">Refunded</span>'
        : '<span class="badge badge-unpaid">Unpaid</span>';

      const bkLabel = (bkSt === 'no-show' || bkSt === 'noshow' || bkSt === 'no_show')
        ? 'No-Show'
        : bkSt.charAt(0).toUpperCase() + bkSt.slice(1);
      const bkBadgeClass = bkSt === 'completed' ? 'badge-completed'
                         : bkSt === 'cancelled' ? 'badge-cancelled'
                         : (bkSt === 'no-show' || bkSt === 'noshow' || bkSt === 'no_show') ? 'badge-noshow'
                         : 'badge-booked';

      return `<tr>
        <td><strong style="color:#0f172a;font-size:0.85rem;white-space:nowrap;">${escHtml(t.date || fmtShortDate(t.raw_date))}</strong></td>
        <td style="color:#64748b;font-size:0.84rem;white-space:nowrap;">${escHtml(t.time || '—')}</td>
        <td style="font-weight:600;color:#0f172a;">${escHtml(t.customer || 'Walk-in')}</td>
        <td style="max-width:200px;">${chipCell(t.service)}</td>
        <td style="max-width:170px;">${chipCell(t.staff, true)}</td>
        <td style="font-weight:700;color:${amtColor};">${fmt(t.amount)}</td>
        <td style="color:#ef4444;font-weight:600;">${discHtml}</td>
        <td style="font-weight:700;color:${amtColor};">${fmt(finalAmt)}</td>
        <td>${payBadge}</td>
        <td><span class="badge ${bkBadgeClass}">${escHtml(bkLabel)}</span></td>
      </tr>`;
    }).join('');

  } else if (stream === 'products') {
    tbody.innerHTML = slice.map(t => {
      const isRefunded = normalizeStatus(t.payment_status) === 'refunded';
      const amtColor   = isRefunded ? '#dc2626' : '#059669';
      const discHtml   = Number(t.discount || 0) > 0
        ? `−${fmt(t.discount)}`
        : '<span style="color:#94a3b8;font-size:0.8rem;">N/A</span>';
      const signedQty  = Number(t.signed_qty ?? (isRefunded ? -Math.abs(t.qty || 0) : (t.qty || 0)));
      const finalAmt   = isRefunded
        ? -Math.abs(Number(t.final_amount || 0))
        : Number(t.final_amount ?? Math.max(0, Number(t.amount || 0) - Number(t.discount || 0)));
      const payBadge   = isRefunded
        ? '<span class="badge badge-refunded">Refunded</span>'
        : '<span class="badge badge-paid">Paid</span>';

      return `<tr>
        <td><strong style="color:#0f172a;font-size:0.85rem;white-space:nowrap;">${escHtml(t.date || fmtShortDate(t.raw_date))}</strong></td>
        <td style="color:#64748b;font-size:0.84rem;white-space:nowrap;">${escHtml(t.time || '—')}</td>
        <td style="font-weight:600;color:#0f172a;">${escHtml(t.customer || 'Walk-in')}</td>
        <td style="max-width:210px;">${chipCell(t.products)}</td>
        <td style="max-width:160px;">${chipCell(t.categories, true)}</td>
        <td style="max-width:150px;">${chipCell(t.staff, true)}</td>
        <td style="font-weight:600;color:${signedQty < 0 ? '#dc2626' : '#0f172a'};">${signedQty.toLocaleString('en-IN')}</td>
        <td style="font-weight:700;color:${amtColor};">${fmt(t.amount)}</td>
        <td style="color:#ef4444;font-weight:600;">${discHtml}</td>
        <td style="font-weight:700;color:${amtColor};">${fmt(finalAmt)}</td>
        <td>${methodPill(t.payment_method)}</td>
        <td>${payBadge}</td>
      </tr>`;
    }).join('');

  } else {
    tbody.innerHTML = slice.map(t => {
      const paySt    = normalizeStatus(t.payment_status || 'paid');
      const memSt    = normalizeStatus(t.status || 'active');
      const finalAmt = Number(t.final_amount ?? Math.max(0, Number(t.amount || 0) - Number(t.discount || 0)));
      const amtColor = memSt === 'active' ? '#059669'
                     : memSt === 'expired' ? '#64748b'
                     : memSt === 'cancelled' ? '#d97706'
                     : '#dc2626';
      const discHtml = Number(t.discount || 0) > 0
        ? `−${fmt(t.discount)}`
        : '<span style="color:#94a3b8;font-size:0.8rem;">N/A</span>';
      const durText  = t.duration ? `${t.duration} Month${Number(t.duration) !== 1 ? 's' : ''}` : '—';
      const payBadge = paySt === 'paid'
        ? '<span class="badge badge-paid">Paid</span>'
        : paySt === 'refunded'
        ? '<span class="badge badge-refunded">Refunded</span>'
        : '<span class="badge badge-unpaid">Unpaid</span>';
      const memLabel = memSt ? memSt.charAt(0).toUpperCase() + memSt.slice(1) : '—';
      const memClass = memSt === 'active' ? 'badge-mem-active'
                     : memSt === 'expired' ? 'badge-mem-expired'
                     : memSt === 'cancelled' ? 'badge-mem-cancelled'
                     : 'badge-mem-refunded';

      return `<tr>
        <td><strong style="color:#0f172a;font-size:0.85rem;white-space:nowrap;">${escHtml(t.date || fmtShortDate(t.raw_date))}</strong></td>
        <td style="font-weight:600;color:#0f172a;">${escHtml(t.customer || 'Walk-in')}</td>
        <td><span style="font-weight:600;color:#4f46e5;">${escHtml(t.plan_name || '—')}</span></td>
        <td style="color:#64748b;white-space:nowrap;">${escHtml(durText)}</td>
        <td style="font-weight:600;color:#0f172a;">${fmt(t.amount)}</td>
        <td style="color:#ef4444;font-weight:600;">${discHtml}</td>
        <td style="font-weight:700;color:${amtColor};">${fmt(finalAmt)}</td>
        <td style="color:#334155;font-weight:500;white-space:nowrap;">${escHtml(t.staff || '—')}</td>
        <td>${payBadge}</td>
        <td><span class="badge ${memClass}">${escHtml(memLabel)}</span></td>
      </tr>`;
    }).join('');
  }

  // Footer totals row
  if (tfoot && currentTotals) {
    tfoot.style.display = 'table-footer-group';
    if (currentTotals.mode === 'all') {
      const pColor = currentTotals.net_profit < 0 ? '#b91c1c' : '#059669';
      tfoot.innerHTML = `<tr>
        <td>Period Total</td>
        <td>${fmt(currentTotals.bookings)}</td>
        <td>${fmt(currentTotals.products)}</td>
        <td>${fmt(currentTotals.memberships)}</td>
        <td>${fmt(currentTotals.total_rev)}</td>
        <td style="color:#dc2626;">${fmt(currentTotals.expenses)}</td>
        <td style="color:${pColor};">${fmt(currentTotals.net_profit)}</td>
        <td>${escHtml(currentTotals.margin)}</td>
      </tr>`;
    } else if (currentTotals.mode === 'expenses') {
      tfoot.innerHTML = `<tr>
        <td colspan="2">Total Operating Expenses</td>
        <td style="color:#dc2626;">${fmt(currentTotals.amount)}</td>
        <td colspan="2"></td>
      </tr>`;
    } else if (currentTotals.mode === 'bookings') {
      const nColor = currentTotals.net < 0 ? '#b91c1c' : '#059669';
      tfoot.innerHTML = `<tr>
        <td colspan="5">Bookings Net Revenue (Realised)</td>
        <td>${fmt(currentTotals.gross)}</td>
        <td style="color:#ef4444;">${currentTotals.discount > 0 ? '−' + fmt(currentTotals.discount) : '₹0.00'}</td>
        <td style="color:${nColor};">${fmt(currentTotals.net)}</td>
        <td colspan="2"></td>
      </tr>`;
    } else if (currentTotals.mode === 'products') {
      const nColor = currentTotals.net < 0 ? '#b91c1c' : '#059669';
      tfoot.innerHTML = `<tr>
        <td colspan="6">Products Net Revenue (Realised)</td>
        <td style="color:${currentTotals.netUnits < 0 ? '#b91c1c' : '#0f172a'};">${currentTotals.netUnits.toLocaleString('en-IN')}</td>
        <td>${fmt(currentTotals.gross)}</td>
        <td style="color:#ef4444;">${currentTotals.discount > 0 ? '−' + fmt(currentTotals.discount) : '₹0.00'}</td>
        <td style="color:${nColor};">${fmt(currentTotals.net)}</td>
        <td colspan="2"></td>
      </tr>`;
    } else {
      const nColor = currentTotals.net < 0 ? '#b91c1c' : '#059669';
      tfoot.innerHTML = `<tr>
        <td colspan="4">Memberships Net Revenue (Realised)</td>
        <td>${fmt(currentTotals.gross)}</td>
        <td style="color:#ef4444;">${currentTotals.discount > 0 ? '−' + fmt(currentTotals.discount) : '₹0.00'}</td>
        <td style="color:${nColor};">${fmt(currentTotals.net)}</td>
        <td colspan="3"></td>
      </tr>`;
    }
  } else if (tfoot) {
    tfoot.style.display = 'none';
    tfoot.innerHTML = '';
  }

  if (window.feather) feather.replace();
  renderPagination(pages, stream);
}

// ─────────────────────────────────────────────────────────────────────────────
// PAGINATION
// ─────────────────────────────────────────────────────────────────────────────
function renderPagination(pages, stream) {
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
      renderTable(stream);
    });
  });
}

// ─────────────────────────────────────────────────────────────────────────────
// CSV EXPORT
// ─────────────────────────────────────────────────────────────────────────────
function csvCell(val) {
  return `"${String(val ?? '').replace(/"/g, '""')}"`;
}

function exportCSV() {
  if (!tableRows.length) { showToast('No data to export.', 'error'); return; }
  const stream = document.getElementById('filterStream')?.value || 'all';
  const { start, end } = getDateRange(activeDatePreset);

  const headers = currentColumns.map(c => c.label);
  let csvRows = [];

  if (stream === 'all') {
    csvRows = tableRows.map(r => [
      csvCell(r.raw_date || r.date),
      Number(r.bookings).toFixed(2),
      Number(r.products).toFixed(2),
      Number(r.memberships).toFixed(2),
      Number(r.total_rev).toFixed(2),
      Number(r.expenses).toFixed(2),
      Number(r.net_profit).toFixed(2),
      csvCell(r.margin),
    ].join(','));
  } else if (stream === 'expenses') {
    csvRows = tableRows.map(e => [
      csvCell(e.raw_date || e.date),
      csvCell(e.category || 'Other'),
      Number(e.amount || 0).toFixed(2),
      csvCell(e.staff || 'Admin'),
      csvCell(e.notes || ''),
    ].join(','));
  } else if (stream === 'bookings') {
    csvRows = tableRows.map(t => [
      csvCell(t.raw_date || t.date),
      csvCell(t.time || ''),
      csvCell(t.customer || 'Walk-in'),
      csvCell(listFromField(t.service).join('; ')),
      csvCell(listFromField(t.staff).join('; ')),
      Number(t.amount || 0).toFixed(2),
      Number(t.discount || 0).toFixed(2),
      Number(t.final_amount || 0).toFixed(2),
      csvCell(t.payment_status || ''),
      csvCell(t.booking_status || ''),
    ].join(','));
  } else if (stream === 'products') {
    csvRows = tableRows.map(t => {
      const isRefunded = normalizeStatus(t.payment_status) === 'refunded';
      const signedQty  = Number(t.signed_qty ?? (isRefunded ? -Math.abs(t.qty || 0) : (t.qty || 0)));
      const finalAmt   = isRefunded
        ? -Math.abs(Number(t.final_amount || 0))
        : Number(t.final_amount ?? 0);
      return [
        csvCell(t.raw_date || t.date),
        csvCell(t.time || ''),
        csvCell(t.customer || 'Walk-in'),
        csvCell(listFromField(t.products).join('; ')),
        csvCell(listFromField(t.categories).join('; ')),
        csvCell(listFromField(t.staff).join('; ')),
        signedQty,
        Number(t.amount || 0).toFixed(2),
        Number(t.discount || 0).toFixed(2),
        finalAmt.toFixed(2),
        csvCell((t.payment_method || '').toUpperCase()),
        csvCell(t.payment_status || ''),
      ].join(',');
    });
  } else {
    csvRows = tableRows.map(t => {
      const durText = t.duration ? `${t.duration} Month${Number(t.duration) !== 1 ? 's' : ''}` : '';
      return [
        csvCell(t.raw_date || t.date),
        csvCell(t.customer || 'Walk-in'),
        csvCell(t.plan_name || ''),
        csvCell(durText),
        Number(t.amount || 0).toFixed(2),
        Number(t.discount || 0).toFixed(2),
        Number(t.final_amount || 0).toFixed(2),
        csvCell(t.staff || ''),
        csvCell(t.payment_status || ''),
        csvCell(t.status || ''),
      ].join(',');
    });
  }

  const csv  = [headers.join(','), ...csvRows].join('\n');
  const blob = new Blob([csv], { type: 'text/csv;charset=utf-8;' });
  const url  = URL.createObjectURL(blob);
  const tag  = stream === 'all' ? 'Daily_PL' : stream.charAt(0).toUpperCase() + stream.slice(1);
  const a    = Object.assign(document.createElement('a'), {
    href: url,
    download: `Financial_${tag}_Report_${start || 'all'}_to_${end || 'all'}.csv`,
  });
  document.body.appendChild(a); a.click(); document.body.removeChild(a);
  URL.revokeObjectURL(url);
  showToast('CSV exported.', 'success');
}

// ─────────────────────────────────────────────────────────────────────────────
// DATE POPOVER CONTROLLER (matches sibling reports parity)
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
  const customOption = document.getElementById('frCustomDateOption');
  const popover      = document.getElementById('frCustomDatePopover');
  const controlGroup = document.getElementById('frDateControlGroup');
  const btnIcon      = document.getElementById('frBtnDateIcon');
  const startInput   = document.getElementById('filterStartDate');
  const endInput     = document.getElementById('filterEndDate');
  const btnApply     = document.getElementById('frCustomDateApply');
  const btnReset     = document.getElementById('frCustomDateReset');
  const btnClose     = document.getElementById('frCustomDateClose');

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

  document.getElementById('btnApplyFilters')?.addEventListener('click', loadData);
  window.addEventListener('branchChanged', loadData);
  window.addEventListener('branch:changed', loadData);

  document.getElementById('filterStream')?.addEventListener('change', () => {
    const searchEl = document.getElementById('tableSearch');
    if (searchEl) searchEl.value = '';
    applyViewFilters();
  });
  document.getElementById('filterPaymentMode')?.addEventListener('change', applyViewFilters);
  document.getElementById('filterStatus')?.addEventListener('change', applyViewFilters);

  document.getElementById('tableSearch')?.addEventListener('input', () => {
    buildAndRenderTable(document.getElementById('filterStream')?.value || 'all');
  });

  document.getElementById('btnExportCSV')?.addEventListener('click', exportCSV);
  document.getElementById('btnPrint')?.addEventListener('click', () => window.print());

  await loadData();
});
