/**
 * financial-report.js — Financial Report (Phase 1: Pure Frontend / Mock Data)
 *
 * Strictly Phase 1 frontend prototype — zero backend/Supabase queries yet.
 * Once UI, filters, 5 dynamic stat cards, and table modes are approved,
 * Phase 2 will wire this page to a hardened Supabase RPC (`get_financial_report_data`).
 *
 * Streams:
 *   'all'         -> Group A: Overview (Net Revenue, Bookings, POS, Memberships, Net Expenses)
 *   'bookings'    -> Group B1: Bookings Revenue (approved 5 cards + 10-col Bookings table)
 *   'products'    -> Group B2: Product Sales breakdown + transaction ledger
 *   'memberships' -> Group B3: Memberships breakdown + transaction ledger
 *   'expenses'    -> Group B4: Operating Expenses breakdown + expense register
 */

// ─────────────────────────────────────────────────────────────────────────────
// CONSTANTS & SEMANTIC ACCENT PALETTE (matches sibling report pages)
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
  upi:  { bg: '#ecfdf5', color: '#047857', border: '#a7f3d0' },
  card: { bg: '#eff6ff', color: '#1d4ed8', border: '#bfdbfe' },
  cash: { bg: '#fefce8', color: '#a16207', border: '#fef08a' },
};

// ─────────────────────────────────────────────────────────────────────────────
// DYNAMIC MOCK DATA GENERATOR (relative to Today so Today/7d/30d always populate)
// ─────────────────────────────────────────────────────────────────────────────
function daysAgoIso(days) {
  const now = new Date();
  const d   = new Date(now.getFullYear(), now.getMonth(), now.getDate() - days);
  return new Date(d.getTime() - d.getTimezoneOffset() * 60000).toISOString().split('T')[0];
}

const MOCK_REVENUE_TXNS = [
  // ── Today (day 0) ──
  { id: 'BK-9041', date: daysAgoIso(0), time: '10:30 AM', stream: 'bookings',    customer: 'Aarav Mehta',    service_or_item: 'Haircut & Spa Combo',     payment_mode: 'upi',  gross: 1800, discount: 150, refund: 0,    status: 'paid',     booking_status: 'completed', staff: 'Priya Sharma' },
  { id: 'BK-9042', date: daysAgoIso(0), time: '01:00 PM', stream: 'bookings',    customer: 'Neha Kapoor',    service_or_item: 'Bridal Glow Facial',      payment_mode: 'card', gross: 2400, discount: 0,   refund: 0,    status: 'paid',     booking_status: 'completed', staff: 'Ananya Singh' },
  { id: 'BK-9043', date: daysAgoIso(0), time: '04:30 PM', stream: 'bookings',    customer: 'Rohan Verma',    service_or_item: 'Beard Trim & Styling',    payment_mode: '',     gross: 650,  discount: 0,   refund: 0,    status: 'unpaid',   booking_status: 'no-show',   staff: 'Ravi Kumar'   },
  { id: 'PS-3018', date: daysAgoIso(0), time: '05:15 PM', stream: 'products',    customer: 'Savitri Nair',   service_or_item: 'Keratin Serum (2x)',      category: 'Hair Care', payment_mode: 'cash', gross: 1450, discount: 50,  refund: 0,    status: 'paid',     staff: 'Priya Sharma', units: 2 },
  { id: 'MM-5109', date: daysAgoIso(0), time: '06:00 PM', stream: 'memberships', customer: 'Kavya Iyer',     service_or_item: 'Diamond',                 duration: 12,          payment_mode: 'upi',  gross: 2999, discount: 100, refund: 0,    status: 'paid',     staff: 'Ananya Singh', membership_status: 'active' },

  // ── Yesterday (day 1) ──
  { id: 'BK-9035', date: daysAgoIso(1), time: '11:00 AM', stream: 'bookings',    customer: 'Vikram Joshi',   service_or_item: 'Keratin Treatment',       payment_mode: 'card', gross: 3200, discount: 200, refund: 0,    status: 'paid',     booking_status: 'completed', staff: 'Priya Sharma' },
  { id: 'BK-9036', date: daysAgoIso(1), time: '03:15 PM', stream: 'bookings',    customer: 'Pooja Desai',    service_or_item: 'Manicure & Pedicure',     payment_mode: 'upi',  gross: 900,  discount: 0,   refund: 900,  status: 'refunded', booking_status: 'cancelled', staff: 'Ravi Kumar'   },
  { id: 'PS-3012', date: daysAgoIso(1), time: '04:00 PM', stream: 'products',    customer: 'Meera Rao',      service_or_item: 'Argan Shampoo, Hair Mask', category: 'Hair Care', payment_mode: 'cash', gross: 1850, discount: 0,   refund: 0,    status: 'paid',     staff: 'Ananya Singh', units: 2 },
  { id: 'PS-3013', date: daysAgoIso(1), time: '06:30 PM', stream: 'products',    customer: 'Siddharth Sen',  service_or_item: 'Hair Wax Return',         category: 'Styling',   payment_mode: 'cash', gross: 399,  discount: 0,   refund: 399,  status: 'refunded', staff: 'Ravi Kumar',   units: -1 },

  // ── 3 Days Ago ──
  { id: 'BK-9028', date: daysAgoIso(3), time: '12:00 PM', stream: 'bookings',    customer: 'Divya Krishnan', service_or_item: 'Root Touch-Up & Wash',    payment_mode: 'cash', gross: 1550, discount: 100, refund: 0,    status: 'paid',     booking_status: 'completed', staff: 'Priya Sharma' },
  { id: 'MM-5104', date: daysAgoIso(3), time: '02:30 PM', stream: 'memberships', customer: 'Arjun Malhotra', service_or_item: 'Gold',                    duration: 6,           payment_mode: 'card', gross: 1999, discount: 0,   refund: 0,    status: 'paid',     staff: 'Ananya Singh', membership_status: 'active' },
  { id: 'PS-3007', date: daysAgoIso(3), time: '05:00 PM', stream: 'products',    customer: 'Walk-in Client', service_or_item: 'Vitamin C Cleanser',      category: 'Skin Care', payment_mode: 'upi',  gross: 799,  discount: 0,   refund: 0,    status: 'paid',     staff: 'Ravi Kumar',   units: 1 },

  // ── 5 Days Ago ──
  { id: 'BK-9019', date: daysAgoIso(5), time: '02:00 PM', stream: 'bookings',    customer: 'Tanya Bose',     service_or_item: 'Smoothening Session',     payment_mode: 'upi',  gross: 4200, discount: 300, refund: 0,    status: 'paid',     booking_status: 'completed', staff: 'Ananya Singh' },
  { id: 'BK-9020', date: daysAgoIso(5), time: '05:30 PM', stream: 'bookings',    customer: 'Karan Gill',     service_or_item: 'Anti-Dandruff Therapy',   payment_mode: '',     gross: 1100, discount: 0,   refund: 0,    status: 'unpaid',   booking_status: 'booked',    staff: 'Priya Sharma' },
  { id: 'MM-5103', date: daysAgoIso(5), time: '06:15 PM', stream: 'memberships', customer: 'Aditi Sharma',   service_or_item: 'Silver',                  duration: 3,           payment_mode: 'upi',  gross: 1199, discount: 0,   refund: 0,    status: 'paid',     staff: 'Priya Sharma', membership_status: 'cancelled' },
  { id: 'MM-5101', date: daysAgoIso(5), time: '06:45 PM', stream: 'memberships', customer: 'Sneha Kulkarni', service_or_item: 'Diamond',                 duration: 12,          payment_mode: 'cash', gross: 2999, discount: 120, refund: 2879, status: 'refunded', staff: 'Ravi Kumar',   membership_status: 'refunded' },

  // ── 11 Days Ago (visible in 30 Days) ──
  { id: 'BK-8994', date: daysAgoIso(11), time: '11:30 AM', stream: 'bookings',    customer: 'Nikhil Sharma', service_or_item: 'Global Hair Color',       payment_mode: 'card', gross: 3600, discount: 250, refund: 0,    status: 'paid',     booking_status: 'completed', staff: 'Priya Sharma' },
  { id: 'PS-2988', date: daysAgoIso(11), time: '01:45 PM', stream: 'products',    customer: 'Ritu Agarwal',  service_or_item: 'Skin Care Combo',         category: 'Skin Care', payment_mode: 'upi',  gross: 2499, discount: 199, refund: 0,    status: 'paid',     staff: 'Ananya Singh', units: 3 },
  { id: 'MM-5092', date: daysAgoIso(11), time: '04:20 PM', stream: 'memberships', customer: 'Harsh Patel',   service_or_item: 'Diamond',                 duration: 12,          payment_mode: 'upi',  gross: 2999, discount: 0,   refund: 0,    status: 'paid',     staff: 'Priya Sharma', membership_status: 'active' },

  // ── 18 Days Ago (visible in 30 Days) ──
  { id: 'BK-8971', date: daysAgoIso(18), time: '04:00 PM', stream: 'bookings',    customer: 'Simran Kaur',   service_or_item: 'De-Tan & Cleanup',        payment_mode: 'cash', gross: 1250, discount: 0,   refund: 0,    status: 'paid',     booking_status: 'completed', staff: 'Ravi Kumar'   },
  { id: 'MM-5085', date: daysAgoIso(18), time: '05:10 PM', stream: 'memberships', customer: 'Deepak Jain',   service_or_item: 'Silver',                  duration: 3,           payment_mode: 'cash', gross: 1199, discount: 50,  refund: 0,    status: 'paid',     staff: 'Ananya Singh', membership_status: 'expired' },
  { id: 'PS-2972', date: daysAgoIso(18), time: '07:00 PM', stream: 'products',    customer: 'Anjali Menon',  service_or_item: 'Scalp Tonic Bottle',      category: 'Hair Care', payment_mode: 'card', gross: 950,  discount: 0,   refund: 0,    status: 'paid',     staff: 'Priya Sharma', units: 1 },
];

const MOCK_EXPENSES = [
  { id: 'EXP-109', date: daysAgoIso(0),  category: 'Utilities',   notes: 'Monthly Electricity & AC Bill',    amount: 3200,  staff: 'Admin Desk',   status: 'active' },
  { id: 'EXP-108', date: daysAgoIso(1),  category: 'Products',    notes: 'Loreal Color Developer Restock',   amount: 4800,  staff: 'Ravi Kumar',   status: 'active' },
  { id: 'EXP-107', date: daysAgoIso(3),  category: 'Marketing',   notes: 'Instagram Festive Promo Boost',    amount: 1500,  staff: 'Admin Desk',   status: 'active' },
  { id: 'EXP-106', date: daysAgoIso(5),  category: 'Maintenance', notes: 'Steam Machine Servicing',          amount: 1250,  staff: 'Priya Sharma', status: 'active' },
  { id: 'EXP-104', date: daysAgoIso(11), category: 'Salary',      notes: 'Mid-Month Staff Advance Payouts',  amount: 18500, staff: 'Admin Desk',   status: 'active' },
  { id: 'EXP-101', date: daysAgoIso(18), category: 'Rent',        notes: 'Salon Floor Monthly Lease',        amount: 22000, staff: 'Admin Desk',   status: 'active' },
];

// ─────────────────────────────────────────────────────────────────────────────
// STATE
// ─────────────────────────────────────────────────────────────────────────────
let scopedTxns         = [];
let scopedExpenses     = [];
let tableRows          = [];   // rendered rows (after search)
let currentColumns     = [];   // active column definitions for CSV/rendering
let currentTotals      = null; // footer totals object when applicable
let currentPage        = 1;
let activeDatePreset   = 'today';
let appliedCustomStart = '';
let appliedCustomEnd   = '';

// ─────────────────────────────────────────────────────────────────────────────
// FORMAT HELPERS
// ─────────────────────────────────────────────────────────────────────────────
function fmt(n) {
  const num = Number(n || 0);
  const abs = Math.abs(num).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
  return (num < 0 ? '-₹' : '₹') + abs;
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

function streamLabel(s) {
  if (s === 'bookings')    return 'Bookings';
  if (s === 'products')    return 'Product Sales';
  if (s === 'memberships') return 'Memberships';
  if (s === 'expenses')    return 'Operating Expenses';
  return 'All Streams (P&L)';
}

function methodPill(raw) {
  const key = (raw || '').toLowerCase().trim();
  const cfg = METHOD_STYLES[key] || { bg: '#f1f5f9', color: '#475569', border: '#e2e8f0' };
  const lbl = key === 'upi' ? 'UPI' : key ? key.charAt(0).toUpperCase() + key.slice(1) : '—';
  return `<span style="display:inline-block;padding:2px 9px;border-radius:6px;font-size:0.75rem;font-weight:700;background:${cfg.bg};color:${cfg.color};border:1px solid ${cfg.border};white-space:nowrap;">${escHtml(lbl)}</span>`;
}

const EXP_CAT_CLASSES = {
  rent:        'badge-exp-rent',
  salary:      'badge-exp-salary',
  products:    'badge-exp-products',
  utilities:   'badge-exp-utilities',
  maintenance: 'badge-exp-maintenance',
  marketing:   'badge-exp-marketing',
};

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
  setTimeout(() => t.classList.remove('show'), 3200);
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
// TRANSACTION NET MATH HELPER
// ─────────────────────────────────────────────────────────────────────────────
function txnMetrics(t) {
  const st = (t.status || '').toLowerCase();
  if (st === 'paid') {
    const gross = Number(t.gross || 0);
    const disc  = Number(t.discount || 0);
    return { gross, discount: disc, refund: 0, net: gross - disc, due: 0 };
  }
  if (st === 'refunded') {
    const ref = Number(t.refund || 0);
    // In-place membership refund retains original catalog gross & discount (so net = 0 when fully refunded)
    if (t.stream === 'memberships') {
      const gross = Number(t.gross || 0);
      const disc  = Number(t.discount || 0);
      return { gross, discount: disc, refund: ref, net: gross - disc - ref, due: 0 };
    }
    return { gross: 0, discount: 0, refund: ref, net: -ref, due: 0 };
  }
  // unpaid / pending — excluded from realised net, counted in dues
  const dueAmt = Math.max(0, Number(t.gross || 0) - Number(t.discount || 0));
  return { gross: 0, discount: 0, refund: 0, net: 0, due: dueAmt };
}

// ─────────────────────────────────────────────────────────────────────────────
// LOAD & FILTER MOCK DATA (Phase 1)
// ─────────────────────────────────────────────────────────────────────────────
function applyFilters() {
  const { start, end } = getDateRange(activeDatePreset);
  const stream         = document.getElementById('filterStream')?.value || 'all';
  const payMode        = document.getElementById('filterPaymentMode')?.value || 'all';
  const statusFilter   = document.getElementById('filterStatus')?.value || 'all';

  // Toggle Payment Mode / Status dropdown visibility cleanly when viewing Expenses
  const modeWrap   = document.getElementById('filterPaymentModeWrap');
  const statusWrap = document.getElementById('filterStatusWrap');
  const isExpenses = stream === 'expenses';
  if (modeWrap)   modeWrap.style.display   = isExpenses ? 'none' : 'inline-flex';
  if (statusWrap) statusWrap.style.display = isExpenses ? 'none' : 'inline-flex';

  // Scope revenue transactions by date (ignore hidden mode/status filters when viewing Expenses)
  scopedTxns = MOCK_REVENUE_TXNS.filter(t => {
    if (start && t.date < start) return false;
    if (end   && t.date > end)   return false;
    if (!isExpenses && payMode !== 'all' && (t.payment_mode || '').toLowerCase() !== payMode) return false;
    if (!isExpenses && statusFilter !== 'all' && (t.status || '').toLowerCase() !== statusFilter) return false;
    return true;
  });

  // Scope operating expenses by date
  scopedExpenses = MOCK_EXPENSES.filter(e => {
    if (start && e.date < start) return false;
    if (end   && e.date > end)   return false;
    if ((e.status || '').toLowerCase() === 'deleted') return false;
    return true;
  });

  updateKPIs(stream);
  buildAndRenderTable(stream);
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

function summarizeStream(txns) {
  return txns.reduce((acc, t) => {
    const m     = txnMetrics(t);
    const st    = (t.status || '').toLowerCase();
    const bkSt  = (t.booking_status || '').toLowerCase();
    const memSt = (t.membership_status || '').toLowerCase();
    acc.gross    += m.gross;
    acc.discount += m.discount;
    acc.refund   += m.refund;
    acc.net      += m.net;
    acc.due      += m.due;
    if (st === 'paid')     acc.paidCount += 1;
    if (st === 'refunded') acc.refCount  += 1;
    if (st === 'unpaid')   acc.dueCount  += 1;
    if (t.stream === 'bookings') {
      if (bkSt === 'completed') acc.completedCount += 1;
      else if (bkSt === 'cancelled') acc.cancelledCount += 1;
      else if (bkSt === 'no-show' || bkSt === 'noshow' || bkSt === 'no_show') acc.noshowCount += 1;
    }
    if (t.stream === 'products' && (st === 'paid' || st === 'refunded')) {
      acc.netUnits += Number(t.units || 0);
    }
    if (t.stream === 'memberships') {
      if (memSt === 'active')    acc.activeCount    += 1;
      else if (memSt === 'expired')   acc.expiredCount   += 1;
      else if (memSt === 'cancelled') acc.cancelledCount += 1;
      if (memSt === 'active' || memSt === 'expired') {
        acc.validMemberships += 1;
      }
    }
    return acc;
  }, {
    gross: 0, discount: 0, refund: 0, net: 0, due: 0,
    paidCount: 0, refCount: 0, dueCount: 0, netUnits: 0, validMemberships: 0,
    completedCount: 0, cancelledCount: 0, noshowCount: 0,
    activeCount: 0, expiredCount: 0,
  });
}

function updateKPIs(stream) {
  const bk  = summarizeStream(scopedTxns.filter(t => t.stream === 'bookings'));
  const ps  = summarizeStream(scopedTxns.filter(t => t.stream === 'products'));
  const mem = summarizeStream(scopedTxns.filter(t => t.stream === 'memberships'));
  const all = summarizeStream(scopedTxns);

  const totalNetRev = all.net;
  const totalExp    = scopedExpenses.reduce((s, e) => s + Number(e.amount || 0), 0);
  const expCount    = scopedExpenses.length;

  // Group expenses by category
  const expByCat = {};
  scopedExpenses.forEach(e => {
    const cat = e.category || 'Other';
    expByCat[cat] = (expByCat[cat] || 0) + Number(e.amount || 0);
  });
  const topExpCat = Object.entries(expByCat).sort((a, b) => b[1] - a[1])[0];

  // ── GROUP A: ALL STREAMS ─────────────────────────────────────────────────
  if (stream === 'all') {
    const deductions = all.discount + all.refund;
    const shareOf = (netVal) =>
      (totalNetRev > 0 && netVal > 0) ? ((netVal / totalNetRev) * 100).toFixed(1) : '0.0';

    setCard(1, {
      label: 'Net Revenue',
      value: fmt(totalNetRev),
      sub:   `Gross: ${fmt(all.gross)} • Deductions: ${fmt(deductions)}`,
      color: totalNetRev < 0 ? ACCENT.red : ACCENT.green,
    });
    setCard(2, {
      label: 'Bookings Net Revenue',
      value: fmt(bk.net),
      sub:   `Revenue Share: ${shareOf(bk.net)}% • Bookings: ${bk.paidCount.toLocaleString('en-IN')}`,
      color: bk.net < 0 ? ACCENT.red : ACCENT.sky,
    });
    setCard(3, {
      label: 'POS Net Revenue',
      value: fmt(ps.net),
      sub:   `Revenue Share: ${shareOf(ps.net)}% • Items Sold: ${ps.netUnits.toLocaleString('en-IN')}`,
      color: ps.net < 0 ? ACCENT.red : ACCENT.purple,
    });
    setCard(4, {
      label: 'Membership Net Revenue',
      value: fmt(mem.net),
      sub:   `Revenue Share: ${shareOf(mem.net)}% • Memberships Sold: ${mem.validMemberships.toLocaleString('en-IN')}`,
      color: mem.net < 0 ? ACCENT.red : ACCENT.amber,
    });
    setCard(5, {
      label: 'Net Expenses',
      value: fmt(totalExp),
      sub:   `Expense Entries: ${expCount.toLocaleString('en-IN')} • Top Expense: ${topExpCat ? topExpCat[0] : '—'}`,
      color: ACCENT.red,
    });
    return;
  }

  // ── GROUP B1: BOOKINGS REVENUE ───────────────────────────────────────────
  if (stream === 'bookings') {
    const bkShare      = (totalNetRev > 0 && bk.net > 0) ? ((bk.net / totalNetRev) * 100).toFixed(1) : '0.0';
    const bkDeductions = bk.discount + bk.refund;
    const totalPerf    = bk.completedCount + bk.cancelledCount + bk.noshowCount;
    const avgBooking   = bk.completedCount > 0 ? bk.net / bk.completedCount : 0;

    setCard(1, {
      label: 'Bookings Net Revenue',
      value: fmt(bk.net),
      sub:   `Gross Revenue: ${fmt(bk.gross)}`,
      color: bk.net < 0 ? ACCENT.red : ACCENT.green,
    });
    setCard(2, {
      label: 'Revenue Share',
      value: `${bkShare}%`,
      sub:   `Total Revenue: ${fmt(totalNetRev)} • Bookings Net: ${fmt(bk.net)}`,
      color: ACCENT.purple,
    });
    setCard(3, {
      label: 'Discounts & Refunds',
      value: fmt(bkDeductions),
      sub:   `Discounts: ${fmt(bk.discount)} • Refunds: ${fmt(bk.refund)}`,
      color: ACCENT.amber,
    });
    setCard(4, {
      label: 'Total Bookings',
      value: totalPerf.toLocaleString('en-IN'),
      sub:   `Completed: ${bk.completedCount} • Cancelled: ${bk.cancelledCount} • No-shows: ${bk.noshowCount}`,
      color: ACCENT.sky,
    });
    setCard(5, {
      label: 'Average Booking Value',
      value: fmt(avgBooking),
      sub:   `Bookings Net Revenue: ${fmt(bk.net)} • Completed: ${bk.completedCount}`,
      color: ACCENT.indigo,
    });
    return;
  }

  // ── GROUP B4: OPERATING EXPENSES (approved 5 cards from screenshot) ──────
  if (stream === 'expenses') {
    const expPct   = totalNetRev > 0 ? ((totalExp / totalNetRev) * 100).toFixed(1) : '0.0';
    const avgExp   = expCount > 0 ? totalExp / expCount : 0;
    const catCount = Object.keys(expByCat).length;
    const topPct   = totalExp > 0 && topExpCat ? ((topExpCat[1] / totalExp) * 100).toFixed(1) : '0.0';
    const maxExp   = [...scopedExpenses].sort((a, b) => Number(b.amount || 0) - Number(a.amount || 0))[0];

    setCard(1, {
      label: 'Total Expenses',
      value: fmt(totalExp),
      sub:   `${expPct}% of Net Revenue`,
      color: ACCENT.amber,
    });
    setCard(2, {
      label:  'Top Expense Category',
      value:  topExpCat ? topExpCat[0] : '—',
      sub:    topExpCat ? `${fmt(topExpCat[1])} • ${topPct}% of Total Expenses` : '₹0.00 • 0.0% of Total Expenses',
      color:  ACCENT.purple,
      isText: true,
    });
    setCard(3, {
      label: 'Average Expense Entry',
      value: fmt(avgExp),
      sub:   `${expCount.toLocaleString('en-IN')} Expense ${expCount === 1 ? 'Entry' : 'Entries'}`,
      color: ACCENT.indigo,
    });
    setCard(4, {
      label: 'Highest Single Expense',
      value: maxExp ? fmt(maxExp.amount) : '₹0.00',
      sub:   maxExp ? `Category: ${maxExp.category || 'Other'}` : 'Category: —',
      color: ACCENT.red,
    });
    setCard(5, {
      label: 'Total Expense Entries',
      value: expCount.toLocaleString('en-IN'),
      sub:   `Across ${catCount} Categor${catCount === 1 ? 'y' : 'ies'}`,
      color: ACCENT.sky,
    });
    return;
  }

  // ── GROUP B2: PRODUCT SALES (approved 5 cards from screenshot) ───────────
  if (stream === 'products') {
    const psTxns       = scopedTxns.filter(t => t.stream === 'products');
    const psTxnCount   = ps.paidCount + ps.refCount;
    const psShare      = (totalNetRev > 0 && ps.net > 0) ? ((ps.net / totalNetRev) * 100).toFixed(1) : '0.0';
    const psDeductions = ps.discount + ps.refund;
    const avgSale      = psTxnCount > 0 ? ps.net / psTxnCount : 0;

    // Distinct product names sold across scoped POS transactions
    const uniqueProds = new Set();
    psTxns.forEach(t => {
      String(t.service_or_item || '').split(',').forEach(p => {
        const clean = p.replace(/\(\d+x\)/i, '').replace(/\s+Return$/i, '').trim().toLowerCase();
        if (clean) uniqueProds.add(clean);
      });
    });

    setCard(1, {
      label: 'Products Net Revenue',
      value: fmt(ps.net),
      sub:   `Gross Product Revenue: ${fmt(ps.gross)}`,
      color: ps.net < 0 ? ACCENT.red : ACCENT.green,
    });
    setCard(2, {
      label: 'Revenue Share',
      value: `${psShare}%`,
      sub:   `Total Revenue: ${fmt(totalNetRev)} • Products Net Revenue: ${fmt(ps.net)}`,
      color: ACCENT.purple,
    });
    setCard(3, {
      label: 'Discounts & Refunds',
      value: fmt(psDeductions),
      sub:   `Discounts: ${fmt(ps.discount)} • Refunds: ${fmt(ps.refund)}`,
      color: ACCENT.amber,
    });
    setCard(4, {
      label: 'Total Units Sold',
      value: ps.netUnits.toLocaleString('en-IN'),
      sub:   `Transactions: ${psTxnCount.toLocaleString('en-IN')} • Products: ${uniqueProds.size.toLocaleString('en-IN')}`,
      color: ACCENT.sky,
    });
    setCard(5, {
      label: 'Average Sale Value',
      value: fmt(avgSale),
      sub:   `Net Revenue: ${fmt(ps.net)} • Transactions: ${psTxnCount.toLocaleString('en-IN')}`,
      color: ACCENT.indigo,
    });
    return;
  }

  // ── GROUP B3: MEMBERSHIPS (approved 5 cards from screenshot) ─────────────
  const memShare      = (totalNetRev > 0 && mem.net > 0) ? ((mem.net / totalNetRev) * 100).toFixed(1) : '0.0';
  const memDeductions = mem.discount + mem.refund;
  const memSoldTotal  = mem.activeCount + mem.expiredCount + mem.cancelledCount;
  const avgMemVal     = memSoldTotal > 0 ? mem.net / memSoldTotal : 0;

  setCard(1, {
    label: 'Membership Net Revenue',
    value: fmt(mem.net),
    sub:   `Gross Membership Revenue: ${fmt(mem.gross)}`,
    color: mem.net < 0 ? ACCENT.red : ACCENT.green,
  });
  setCard(2, {
    label: 'Revenue Share',
    value: `${memShare}%`,
    sub:   `Total Revenue: ${fmt(totalNetRev)} • Membership Net Revenue: ${fmt(mem.net)}`,
    color: ACCENT.purple,
  });
  setCard(3, {
    label: 'Discounts & Refunds',
    value: fmt(memDeductions),
    sub:   `Discounts: ${fmt(mem.discount)} • Refunds: ${fmt(mem.refund)}`,
    color: ACCENT.amber,
  });
  setCard(4, {
    label: 'Memberships Sold',
    value: memSoldTotal.toLocaleString('en-IN'),
    sub:   `Active: ${mem.activeCount} • Expired: ${mem.expiredCount} • Cancelled: ${mem.cancelledCount}`,
    color: ACCENT.sky,
  });
  setCard(5, {
    label: 'Average Membership Value',
    value: fmt(avgMemVal),
    sub:   `Net Revenue: ${fmt(mem.net)} • Memberships Sold: ${memSoldTotal.toLocaleString('en-IN')}`,
    color: ACCENT.indigo,
  });
}

// ─────────────────────────────────────────────────────────────────────────────
// BUILD & RENDER DYNAMIC TABLE
// ─────────────────────────────────────────────────────────────────────────────
function buildAndRenderTable(stream) {
  const titleEl  = document.getElementById('tableTitle');
  const searchEl = document.getElementById('tableSearch');
  const query    = (searchEl?.value || '').trim().toLowerCase();

  let rawRows = [];

  if (stream === 'all') {
    if (titleEl)  titleEl.textContent  = 'Daily P&L Breakdown';
    if (searchEl) searchEl.placeholder = 'Search date (e.g. 03 Dec)…';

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

    const byDate = {};
    scopedTxns.forEach(t => {
      if (!byDate[t.date]) byDate[t.date] = { date: t.date, bookings: 0, products: 0, memberships: 0, expenses: 0 };
      const m = txnMetrics(t);
      byDate[t.date][t.stream] += m.net;
    });
    scopedExpenses.forEach(e => {
      if (!byDate[e.date]) byDate[e.date] = { date: e.date, bookings: 0, products: 0, memberships: 0, expenses: 0 };
      byDate[e.date].expenses += Number(e.amount || 0);
    });

    rawRows = Object.values(byDate)
      .sort((a, b) => b.date.localeCompare(a.date))
      .map(d => {
        const totalRev  = d.bookings + d.products + d.memberships;
        const netProfit = totalRev - d.expenses;
        const marginPct = totalRev > 0 ? ((netProfit / totalRev) * 100).toFixed(1) : '0.0';
        return { ...d, total_rev: totalRev, net_profit: netProfit, margin: `${marginPct}%` };
      });

    if (query) {
      rawRows = rawRows.filter(r =>
        `${r.date} ${fmtShortDate(r.date)} ${r.margin}`.toLowerCase().includes(query)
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

    rawRows = [...scopedExpenses].sort((a, b) => b.date.localeCompare(a.date));
    if (query) {
      rawRows = rawRows.filter(e =>
        `${e.date} ${fmtShortDate(e.date)} ${e.category || ''} ${e.staff || ''} ${e.notes || ''}`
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

    rawRows = scopedTxns
      .filter(t => t.stream === 'bookings')
      .sort((a, b) => b.date.localeCompare(a.date));

    if (query) {
      rawRows = rawRows.filter(t =>
        `${t.date} ${fmtShortDate(t.date)} ${t.time || ''} ${t.customer} ${t.service_or_item} ${t.staff} ${t.status} ${t.booking_status || ''}`
          .toLowerCase()
          .includes(query)
      );
    }

    const sSum = summarizeStream(rawRows);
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

    rawRows = scopedTxns
      .filter(t => t.stream === 'products')
      .sort((a, b) => b.date.localeCompare(a.date));

    if (query) {
      rawRows = rawRows.filter(t =>
        `${t.date} ${fmtShortDate(t.date)} ${t.time || ''} ${t.customer} ${t.service_or_item} ${t.category || ''} ${t.staff} ${t.payment_mode} ${t.status}`
          .toLowerCase()
          .includes(query)
      );
    }

    const sSum = summarizeStream(rawRows);
    currentTotals = rawRows.length > 0 ? { mode: 'products', ...sSum } : null;

  } else {
    // ── MEMBERSHIPS TABLE (10 columns matching membership-report.html) ──────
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

    rawRows = scopedTxns
      .filter(t => t.stream === 'memberships')
      .sort((a, b) => b.date.localeCompare(a.date));

    if (query) {
      rawRows = rawRows.filter(t =>
        `${t.date} ${fmtShortDate(t.date)} ${t.customer} ${t.service_or_item} ${t.staff} ${t.status} ${t.membership_status || ''}`
          .toLowerCase()
          .includes(query)
      );
    }

    const sSum = summarizeStream(rawRows);
    currentTotals = rawRows.length > 0 ? { mode: 'memberships', ...sSum } : null;
  }

  tableRows   = rawRows;
  currentPage = 1;
  renderTable(stream);
}

function renderTable(stream = document.getElementById('filterStream')?.value || 'all') {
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

  if (total === 0) {
    if (info)  info.textContent = 'Showing 0 records';
    if (tfoot) { tfoot.style.display = 'none'; tfoot.innerHTML = ''; }
    if (tbody) {
      tbody.innerHTML = `<tr><td colspan="${currentColumns.length}" class="empty-state">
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
        <td><strong style="color:#0f172a;white-space:nowrap;">${escHtml(fmtShortDate(r.date))}</strong></td>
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
        <td><strong style="color:#0f172a;font-size:0.85rem;white-space:nowrap;">${escHtml(fmtShortDate(e.date))}</strong></td>
        <td>${expenseCategoryBadge(e.category)}</td>
        <td style="font-weight:700;color:#dc2626;white-space:nowrap;">${fmt(e.amount)}</td>
        <td><span class="chip">${escHtml(e.staff || 'Admin')}</span></td>
        <td>${notesHtml}</td>
      </tr>`;
    }).join('');

  } else if (stream === 'bookings') {
    tbody.innerHTML = slice.map(t => {
      const paySt    = (t.status || '').toLowerCase();
      const bkSt     = (t.booking_status || 'completed').toLowerCase();
      const finalAmt = Math.max(0, Number(t.gross || 0) - Number(t.discount || 0));

      const amtColor = bkSt === 'completed' ? '#059669'
                     : bkSt === 'cancelled' ? '#dc2626'
                     : (bkSt === 'no-show' || bkSt === 'noshow') ? '#d97706'
                     : '#1d4ed8';

      const discHtml = Number(t.discount || 0) > 0
        ? `−${fmt(t.discount)}`
        : '<span style="color:#94a3b8;font-size:0.8rem;">N/A</span>';

      const payBadge = paySt === 'paid'
        ? '<span class="badge badge-paid">Paid</span>'
        : paySt === 'refunded'
        ? '<span class="badge badge-refunded">Refunded</span>'
        : '<span class="badge badge-unpaid">Unpaid</span>';

      const bkLabel = (bkSt === 'no-show' || bkSt === 'noshow')
        ? 'No-Show'
        : bkSt.charAt(0).toUpperCase() + bkSt.slice(1);
      const bkBadgeClass = bkSt === 'completed' ? 'badge-completed'
                         : bkSt === 'cancelled' ? 'badge-cancelled'
                         : (bkSt === 'no-show' || bkSt === 'noshow') ? 'badge-noshow'
                         : 'badge-booked';

      return `<tr>
        <td><strong style="color:#0f172a;font-size:0.85rem;white-space:nowrap;">${escHtml(fmtShortDate(t.date))}</strong></td>
        <td style="color:#64748b;font-size:0.84rem;white-space:nowrap;">${escHtml(t.time || '—')}</td>
        <td style="font-weight:600;color:#0f172a;">${escHtml(t.customer)}</td>
        <td><span class="chip">${escHtml(t.service_or_item)}</span></td>
        <td><span class="chip">${escHtml(t.staff || '—')}</span></td>
        <td style="font-weight:700;color:${amtColor};">${fmt(t.gross)}</td>
        <td style="color:#ef4444;font-weight:600;">${discHtml}</td>
        <td style="font-weight:700;color:${amtColor};">${fmt(finalAmt)}</td>
        <td>${payBadge}</td>
        <td><span class="badge ${bkBadgeClass}">${escHtml(bkLabel)}</span></td>
      </tr>`;
    }).join('');

  } else if (stream === 'products') {
    tbody.innerHTML = slice.map(t => {
      const m          = txnMetrics(t);
      const isRefunded = (t.status || '').toLowerCase() === 'refunded';
      const amtColor   = isRefunded ? '#dc2626' : '#059669';
      const discHtml   = Number(t.discount || 0) > 0
        ? `−${fmt(t.discount)}`
        : '<span style="color:#94a3b8;font-size:0.8rem;">N/A</span>';
      const finalAmt   = isRefunded
        ? -Number(t.refund || 0)
        : Math.max(0, Number(t.gross || 0) - Number(t.discount || 0));
      const payBadge   = isRefunded
        ? '<span class="badge badge-refunded">Refunded</span>'
        : '<span class="badge badge-paid">Paid</span>';

      return `<tr>
        <td><strong style="color:#0f172a;font-size:0.85rem;white-space:nowrap;">${escHtml(fmtShortDate(t.date))}</strong></td>
        <td style="color:#64748b;font-size:0.84rem;white-space:nowrap;">${escHtml(t.time || '—')}</td>
        <td style="font-weight:600;color:#0f172a;">${escHtml(t.customer || 'Walk-in')}</td>
        <td><span class="chip">${escHtml(t.service_or_item)}</span></td>
        <td><span class="chip">${escHtml(t.category || '—')}</span></td>
        <td><span class="chip">${escHtml(t.staff || '—')}</span></td>
        <td style="font-weight:600;color:${Number(t.units || 0) < 0 ? '#dc2626' : '#0f172a'};">${Number(t.units || 0).toLocaleString('en-IN')}</td>
        <td style="font-weight:700;color:${amtColor};">${fmt(t.gross)}</td>
        <td style="color:#ef4444;font-weight:600;">${discHtml}</td>
        <td style="font-weight:700;color:${amtColor};">${fmt(finalAmt)}</td>
        <td>${methodPill(t.payment_mode)}</td>
        <td>${payBadge}</td>
      </tr>`;
    }).join('');

  } else {
    // ── MEMBERSHIPS ROWS (10 columns matching membership-report.js) ──────────
    tbody.innerHTML = slice.map(t => {
      const paySt      = (t.status || 'paid').toLowerCase();
      const memSt      = (t.membership_status || 'active').toLowerCase();
      const finalAmt   = Math.max(0, Number(t.gross || 0) - Number(t.discount || 0));
      const amtColor   = memSt === 'active' ? '#059669'
                       : memSt === 'expired' ? '#64748b'
                       : memSt === 'cancelled' ? '#d97706'
                       : '#dc2626';
      const discHtml   = Number(t.discount || 0) > 0
        ? `−${fmt(t.discount)}`
        : '<span style="color:#94a3b8;font-size:0.8rem;">N/A</span>';
      const durText    = t.duration ? `${t.duration} Month${t.duration !== 1 ? 's' : ''}` : '—';
      const payBadge   = paySt === 'paid'
        ? '<span class="badge badge-paid">Paid</span>'
        : paySt === 'refunded'
        ? '<span class="badge badge-refunded">Refunded</span>'
        : '<span class="badge badge-unpaid">Unpaid</span>';
      const memLabel   = memSt.charAt(0).toUpperCase() + memSt.slice(1);
      const memClass   = memSt === 'active' ? 'badge-mem-active'
                       : memSt === 'expired' ? 'badge-mem-expired'
                       : memSt === 'cancelled' ? 'badge-mem-cancelled'
                       : 'badge-mem-refunded';

      return `<tr>
        <td><strong style="color:#0f172a;font-size:0.85rem;white-space:nowrap;">${escHtml(fmtShortDate(t.date))}</strong></td>
        <td style="font-weight:600;color:#0f172a;">${escHtml(t.customer)}</td>
        <td><span style="font-weight:600;color:#4f46e5;">${escHtml(t.service_or_item)}</span></td>
        <td style="color:#64748b;white-space:nowrap;">${escHtml(durText)}</td>
        <td style="font-weight:600;color:#0f172a;">${fmt(t.gross)}</td>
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
// CSV EXPORT (Adapts cleanly to active stream view)
// ─────────────────────────────────────────────────────────────────────────────
function exportCSV() {
  if (!tableRows.length) { showToast('No data to export.', 'error'); return; }
  const stream = document.getElementById('filterStream')?.value || 'all';
  const { start, end } = getDateRange(activeDatePreset);

  const headers = currentColumns.map(c => c.label);
  let csvRows = [];

  if (stream === 'all') {
    csvRows = tableRows.map(r => [
      `"${r.date}"`,
      Number(r.bookings).toFixed(2),
      Number(r.products).toFixed(2),
      Number(r.memberships).toFixed(2),
      Number(r.total_rev).toFixed(2),
      Number(r.expenses).toFixed(2),
      Number(r.net_profit).toFixed(2),
      `"${r.margin}"`,
    ].join(','));
  } else if (stream === 'expenses') {
    csvRows = tableRows.map(e => [
      `"${e.date}"`,
      `"${(e.category || '').replace(/"/g, '""')}"`,
      Number(e.amount || 0).toFixed(2),
      `"${(e.staff || 'Admin').replace(/"/g, '""')}"`,
      `"${(e.notes || '').replace(/"/g, '""')}"`,
    ].join(','));
  } else if (stream === 'bookings') {
    csvRows = tableRows.map(t => {
      const finalAmt = Math.max(0, Number(t.gross || 0) - Number(t.discount || 0));
      return [
        `"${t.date}"`,
        `"${t.time || ''}"`,
        `"${(t.customer || '').replace(/"/g, '""')}"`,
        `"${(t.service_or_item || '').replace(/"/g, '""')}"`,
        `"${(t.staff || '').replace(/"/g, '""')}"`,
        Number(t.gross || 0).toFixed(2),
        Number(t.discount || 0).toFixed(2),
        finalAmt.toFixed(2),
        `"${t.status || ''}"`,
        `"${t.booking_status || ''}"`,
      ].join(',');
    });
  } else if (stream === 'products') {
    csvRows = tableRows.map(t => {
      const isRefunded = (t.status || '').toLowerCase() === 'refunded';
      const finalAmt   = isRefunded
        ? -Number(t.refund || 0)
        : Math.max(0, Number(t.gross || 0) - Number(t.discount || 0));
      return [
        `"${t.date}"`,
        `"${t.time || ''}"`,
        `"${(t.customer || 'Walk-in').replace(/"/g, '""')}"`,
        `"${(t.service_or_item || '').replace(/"/g, '""')}"`,
        `"${(t.category || '').replace(/"/g, '""')}"`,
        `"${(t.staff || '').replace(/"/g, '""')}"`,
        Number(t.units || 0),
        Number(t.gross || 0).toFixed(2),
        Number(t.discount || 0).toFixed(2),
        finalAmt.toFixed(2),
        `"${(t.payment_mode || '').toUpperCase()}"`,
        `"${t.status || ''}"`,
      ].join(',');
    });
  } else {
    csvRows = tableRows.map(t => {
      const finalAmt = Math.max(0, Number(t.gross || 0) - Number(t.discount || 0));
      const durText  = t.duration ? `${t.duration} Month${t.duration !== 1 ? 's' : ''}` : '';
      return [
        `"${t.date}"`,
        `"${(t.customer || '').replace(/"/g, '""')}"`,
        `"${(t.service_or_item || '').replace(/"/g, '""')}"`,
        `"${durText}"`,
        Number(t.gross || 0).toFixed(2),
        Number(t.discount || 0).toFixed(2),
        finalAmt.toFixed(2),
        `"${(t.staff || '').replace(/"/g, '""')}"`,
        `"${t.status || ''}"`,
        `"${t.membership_status || ''}"`,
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
      applyFilters();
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
      applyFilters();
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
      applyFilters();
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
document.addEventListener('DOMContentLoaded', () => {
  setDefaultDates();
  initDatePopover();

  document.getElementById('btnApplyFilters')?.addEventListener('click', applyFilters);
  document.getElementById('filterStream')?.addEventListener('change', () => {
    const searchEl = document.getElementById('tableSearch');
    if (searchEl) searchEl.value = '';
    applyFilters();
  });
  document.getElementById('filterPaymentMode')?.addEventListener('change', applyFilters);
  document.getElementById('filterStatus')?.addEventListener('change', applyFilters);

  document.getElementById('tableSearch')?.addEventListener('input', () => {
    buildAndRenderTable(document.getElementById('filterStream')?.value || 'all');
  });

  document.getElementById('btnExportCSV')?.addEventListener('click', exportCSV);
  document.getElementById('btnPrint')?.addEventListener('click', () => window.print());

  // Initial load (mock data)
  applyFilters();
});
