// scripts/reports/membership-report.js
// Single-page Membership Report — Phase 1 Frontend UI Design.
// Live plans are fetched client-side from app.memberships.
// Transaction rows currently use mock data for UI review until Phase 2 RPC integration.

import { supabase } from '../../lib/supabase.js';

// ─── Constants ────────────────────────────────────────────────────────────────
const PAGE_SIZE = 25;

// Membership status → final amount colour
const STATUS_AMOUNT_COLOR = {
    active:    '#059669',  // green
    expired:   '#64748b',  // slate
    cancelled: '#d97706',  // amber
    refunded:  '#dc2626',  // red
};

// Payment status badge styles
const PAYMENT_STATUS_STYLE = {
    paid:      { bg: '#dcfce7', color: '#15803d', label: 'Paid' },
    unpaid:    { bg: '#fef9c3', color: '#a16207', label: 'Unpaid' },
    refunded:  { bg: '#fee2e2', color: '#b91c1c', label: 'Refunded' },
};

// Membership status badge styles
const MEMBERSHIP_STATUS_STYLE = {
    active:    { bg: '#ede9fe', color: '#6d28d9', label: 'Active' },
    expired:   { bg: '#f1f5f9', color: '#475569', label: 'Expired' },
    cancelled: { bg: '#fff7ed', color: '#c2410c', label: 'Cancelled' },
    refunded:  { bg: '#fee2e2', color: '#b91c1c', label: 'Refunded' },
};

const ACCENT = {
    indigo: '#6366f1',
    green:  '#10b981',
    red:    '#ef4444',
    amber:  '#f59e0b',
    sky:    '#0ea5e9',
    purple: '#8b5cf6',
};

const MONTHS_SHORT = ['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];

// Mock plans used for Phase 1 dropdown + data generation
const MOCK_PLANS = [
    { name: 'Diamond', price: 5000, duration: 6 },
    { name: 'Gold',    price: 3000, duration: 3 },
    { name: 'Silver',  price: 1500, duration: 1 },
];

// Mock staff used for Phase 1 data generation
const MOCK_STAFF = [
    'Preethi', 'Kavitha', 'Ravi Kumar', 'Sundar', 'Meena', 'Anbu',
];

// ─── State ────────────────────────────────────────────────────────────────────
let livePlans          = [];   // Fetched from app.memberships
let allRows            = [];   // All rows for active period (mock until Phase 2)
let filteredRows       = [];   // After plan / status / search filters
let currentPage        = 1;
let activeDatePreset   = 'today';
let appliedCustomStart = '';
let appliedCustomEnd   = '';

// ─── Helpers ──────────────────────────────────────────────────────────────────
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

function toIso(d) {
    return new Date(d.getTime() - d.getTimezoneOffset() * 60000).toISOString().split('T')[0];
}

function fmtShortDate(isoStr) {
    if (!isoStr || !/^\d{4}-\d{2}-\d{2}$/.test(isoStr)) return isoStr || '';
    const [y, m, d] = isoStr.split('-');
    return `${d} ${MONTHS_SHORT[Number(m) - 1] || m} ${y}`;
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

function fmtN(n) {
    return Number(n || 0).toLocaleString('en-IN');
}

function fmtINR(n) {
    const num = Number(n);
    if (isNaN(num)) return '₹0';
    if (num < 0) return '\u2212\u20B9' + Math.round(-num).toLocaleString('en-IN');
    return '₹' + Math.round(num).toLocaleString('en-IN');
}

function fmtRate(n) {
    const num = Number(n || 0);
    return num === 0 ? '0%' : num.toFixed(1) + '%';
}

function escHtml(str) {
    return String(str ?? '')
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;')
        .replace(/'/g, '&#39;');
}

// ─── Live Plans Dropdown (client-side from app.memberships) ───────────────────
async function loadPlansDropdown() {
    const sel       = document.getElementById('filterPlan');
    const companyId = resolveCompanyId();
    const branchId  = resolveBranchId();
    if (!sel || !companyId) return;

    const existing = sel.value || 'all';
    try {
        let query = supabase.schema('app')
            .from('memberships')
            .select('membership_id, name, duration, price')
            .eq('company_id', companyId);  // no status filter — show all plans

        if (branchId) query = query.eq('branch_id', branchId);

        const { data, error } = await query;
        if (error) throw error;

        const plans = (data || []).filter(p => p.name).sort((a, b) => a.name.localeCompare(b.name));
        livePlans = plans;

        sel.innerHTML = '<option value="all">All Plans</option>' +
            plans.map(p => `<option value="${escHtml(p.name)}">${escHtml(p.name)}</option>`).join('');

        const names = new Set(plans.map(p => p.name));
        sel.value = (existing !== 'all' && names.has(existing)) ? existing : 'all';
    } catch (err) {
        console.warn('[membership-report] Failed to load memberships plans:', err);
        // Phase 1 fallback: populate from mock
        livePlans = MOCK_PLANS;
        sel.innerHTML = '<option value="all">All Plans</option>' +
            MOCK_PLANS.map(p => `<option value="${escHtml(p.name)}">${escHtml(p.name)}</option>`).join('');
    }
}

// ─── Staff Dropdown (live from app.staff, irrespective of status) ─────────────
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
            .eq('company_id', companyId);  // no status filter — show all staff

        if (branchId) query = query.eq('branch_id', branchId);

        const { data, error } = await query;
        if (error) throw error;

        const names = (data || [])
            .map(s => s.staff_name)
            .filter(Boolean)
            .sort((a, b) => a.localeCompare(b));

        sel.innerHTML = '<option value="all">All Staff</option>' +
            names.map(n => `<option value="${escHtml(n)}">${escHtml(n)}</option>`).join('');

        sel.value = (existing !== 'all' && names.includes(existing)) ? existing : 'all';
    } catch (err) {
        console.warn('[membership-report] Failed to load staff:', err);
        // Phase 1 fallback: populate from mock names
        const names = MOCK_STAFF.slice().sort();
        sel.innerHTML = '<option value="all">All Staff</option>' +
            names.map(n => `<option value="${escHtml(n)}">${escHtml(n)}</option>`).join('');
    }
}

// ─── Fetch Data (Phase 1 Mock Data for UI Preview) ────────────────────────────
async function fetchData(companyId, branchId, startDate, endDate) {
    // ── PHASE 1 MOCK DATA (Frontend UI design preview) ───────────────────────
    // Phase 2 will wire this cleanly to the new hardened backend RPC.

    const plans    = livePlans.length ? livePlans : MOCK_PLANS;
    const customers = [
        'Priya Sharma', 'Rahul Mehta', 'Ananya Roy', 'Vikram Joshi',
        'Deepika Sen', 'Rohan Nambiar', 'Sunita Menon', 'Arjun Das',
        'Megha Rao', 'Karthik M', 'Walk-in',
    ];

    const rows  = [];
    const start = new Date((startDate || toIso(new Date())) + 'T00:00:00');
    const end   = new Date((endDate   || toIso(new Date())) + 'T00:00:00');
    let d       = new Date(start);
    let idx     = 1;
    const todayIso = toIso(new Date());

    while (d <= end) {
        const dayIso = toIso(d);
        const count  = dayIso === endDate
            ? Math.max(1, Math.floor(Math.random() * 4))
            : Math.floor(Math.random() * 3);

        for (let i = 0; i < count; i++) {
            const plan       = plans[(idx + i) % plans.length];
            const hasDisc    = Math.random() > 0.6;
            const discPct    = hasDisc ? [0.10, 0.15, 0.20][Math.floor(Math.random() * 3)] : 0;
            const discount   = hasDisc ? Math.round(plan.price * discPct) : 0;
            const finalAmt   = plan.price - discount;
            const duration   = plan.duration || 1;

            // Calculate expiry
            const purchaseDt = new Date(dayIso);
            const expiryDt   = new Date(purchaseDt);
            expiryDt.setMonth(expiryDt.getMonth() + duration);
            const expiryIso  = toIso(expiryDt);

            // Determine membership lifecycle status
            let status;
            const r = Math.random();
            if      (r < 0.08)                       status = 'refunded';
            else if (r < 0.14)                       status = 'cancelled';
            else if (expiryIso < todayIso)            status = 'expired';
            else                                      status = 'active';

            // Derive payment_status from membership status
            const payment_status = status === 'refunded'
                ? 'refunded'
                : (Math.random() < 0.08 ? 'unpaid' : 'paid');

            rows.push({
                purchase_id:   `PUR-${String(idx++).padStart(4, '0')}`,
                purchase_date: fmtShortDate(dayIso),
                raw_date:      dayIso,
                customer:      customers[Math.floor(Math.random() * customers.length)],
                customer_id:   '',
                plan_name:     plan.name,
                duration,
                expiry_date:   fmtShortDate(expiryIso),
                price:         plan.price,
                discount,
                final_amount:  finalAmt,
                status,
                payment_status,
                staff:         MOCK_STAFF[Math.floor(Math.random() * MOCK_STAFF.length)],
            });
        }
        d.setDate(d.getDate() + 1);
    }

    return rows.sort((a, b) => (b.raw_date || '').localeCompare(a.raw_date || ''));
}

// ─── KPI Helpers ──────────────────────────────────────────────────────────────
function summarizeRows(rows) {
    const nonRefunded = rows.filter(r => r.status !== 'refunded');
    const refunded    = rows.filter(r => r.status === 'refunded');

    const gross        = nonRefunded.reduce((s, r) => s + Number(r.price        || 0), 0);
    const totalDisc    = nonRefunded.reduce((s, r) => s + Number(r.discount     || 0), 0);
    const totalRefunds = refunded.reduce(   (s, r) => s + Number(r.final_amount || 0), 0);
    const net          = gross - totalDisc - totalRefunds;
    const deductions   = totalDisc + totalRefunds;

    const active    = rows.filter(r => r.status === 'active').length;
    const expired   = rows.filter(r => r.status === 'expired').length;
    const cancelled = rows.filter(r => r.status === 'cancelled').length;
    const total     = rows.length;
    const avgValue  = total > 0 ? net / total : 0;

    return { gross, totalDisc, totalRefunds, net, deductions, active, expired, cancelled, total, avgValue };
}

function getTopPlan(rows) {
    const countMap   = {};
    const revenueMap = {};

    rows.forEach(r => {
        const p = r.plan_name || '—';
        countMap[p]   = (countMap[p]   || 0) + 1;
        revenueMap[p] = (revenueMap[p] || 0) + (r.status !== 'refunded' ? Number(r.final_amount || 0) : 0);
    });

    let topName  = '—';
    let topCount = 0;
    let topRev   = 0;
    Object.entries(countMap).forEach(([name, count]) => {
        const rev = revenueMap[name] || 0;
        if (count > topCount || (count === topCount && rev > topRev)) {
            topName  = name;
            topCount = count;
            topRev   = rev;
        }
    });
    return { topName, topCount, topRev };
}

// ─── Adaptive KPI Cards (driven by Plan filter) ───────────────────────────────
function setCard(n, { label, value, sub, color, isText = false }) {
    const lbl  = document.getElementById('kpiLabel' + n);
    const val  = document.getElementById('kpiVal'   + n);
    const sub_ = document.getElementById('kpiSub'   + n);
    if (lbl) { lbl.textContent = label; lbl.title = label || ''; }
    if (val) {
        val.textContent = value;
        val.title       = isText ? String(value || '') : '';
        val.style.color = color || '#0f172a';
        val.classList.toggle('kpi-value-text', Boolean(isText));
    }
    if (sub_) sub_.textContent = sub;
    const card = val?.closest('.kpi-card');
    if (card) card.style.borderLeft = `3px solid ${color || ACCENT.indigo}`;
}

function updateKPIs() {
    const selectedPlan = document.getElementById('filterPlan')?.value || 'all';
    const allStats     = summarizeRows(allRows);

    if (selectedPlan === 'all') {
        const topPlan = getTopPlan(allRows);

        setCard(1, {
            label: 'Net Membership Revenue',
            value: fmtINR(allStats.net),
            sub:   `Gross: ${fmtINR(allStats.gross)}`,
            color: allStats.net < 0 ? ACCENT.red : ACCENT.green,
        });
        setCard(2, {
            label: 'Active Members',
            value: fmtN(allStats.active),
            sub:   `${fmtN(allStats.expired)} expired • ${fmtN(allStats.cancelled)} cancelled`,
            color: ACCENT.sky,
        });
        setCard(3, {
            label: 'Discounts & Refunds',
            value: fmtINR(allStats.deductions),
            sub:   `Disc: ${fmtINR(allStats.totalDisc)} • Ref: ${fmtINR(allStats.totalRefunds)}`,
            color: ACCENT.red,
        });
        setCard(4, {
            label: 'Top Selling Plan',
            value: topPlan.topName,
            sub:   topPlan.topCount > 0
                ? `${fmtN(topPlan.topCount)} purchases • ${fmtINR(topPlan.topRev)} revenue`
                : '0 purchases • ₹0 revenue',
            color: ACCENT.purple,
            isText: true,
        });
        setCard(5, {
            label: 'Avg Plan Value',
            value: fmtINR(allStats.avgValue),
            sub:   `Across ${fmtN(allStats.total)} purchase${allStats.total !== 1 ? 's' : ''}`,
            color: ACCENT.amber,
        });
    } else {
        // Specific plan selected
        const planRows  = allRows.filter(r => (r.plan_name || '').toLowerCase() === selectedPlan.toLowerCase());
        const planStats = summarizeRows(planRows);

        // Get plan duration from live plans or mock
        const planMeta    = [...livePlans, ...MOCK_PLANS].find(p => p.name.toLowerCase() === selectedPlan.toLowerCase());
        const planDuration = planMeta ? `${planMeta.duration} Month${planMeta.duration !== 1 ? 's' : ''}` : '—';
        const perMonth     = planMeta && planMeta.duration > 0
            ? Math.round((planMeta.price || 0) / planMeta.duration)
            : 0;

        const totalNet  = allStats.net;
        const contribPct = totalNet > 0 ? (planStats.net / totalNet) * 100 : 0;

        setCard(1, {
            label: 'Plan Net Revenue',
            value: fmtINR(planStats.net),
            sub:   `Gross: ${fmtINR(planStats.gross)}`,
            color: planStats.net < 0 ? ACCENT.red : ACCENT.green,
        });
        setCard(2, {
            label: 'Active Members',
            value: fmtN(planStats.active),
            sub:   `${fmtN(planStats.expired)} expired • ${fmtN(planStats.cancelled)} cancelled`,
            color: ACCENT.sky,
        });
        setCard(3, {
            label: 'Discounts & Refunds',
            value: fmtINR(planStats.deductions),
            sub:   `Disc: ${fmtINR(planStats.totalDisc)} • Ref: ${fmtINR(planStats.totalRefunds)}`,
            color: ACCENT.red,
        });
        setCard(4, {
            label: 'Plan Duration',
            value: planDuration,
            sub:   perMonth > 0 ? `${fmtINR(perMonth)} / month effective` : '—',
            color: ACCENT.purple,
            isText: true,
        });
        setCard(5, {
            label: 'Sales Contribution',
            value: fmtRate(contribPct),
            sub:   `Total: ${fmtINR(totalNet)} • Plan: ${fmtINR(planStats.net)}`,
            color: ACCENT.amber,
        });
    }
}

// ─── Table ────────────────────────────────────────────────────────────────────
function renderTable(rows, page) {
    const tbody = document.getElementById('tableBody');
    if (!tbody) return;

    const total      = rows.length;
    const totalPages = Math.ceil(total / PAGE_SIZE) || 1;
    currentPage      = Math.max(1, Math.min(page, totalPages));
    const start      = (currentPage - 1) * PAGE_SIZE;
    const end        = Math.min(start + PAGE_SIZE, total);
    const pageRows   = rows.slice(start, end);

    const badge = document.getElementById('tableCountBadge');
    if (badge) badge.textContent = `${total.toLocaleString('en-IN')} purchase${total !== 1 ? 's' : ''}`;

    if (pageRows.length === 0) {
        tbody.innerHTML = `<tr><td colspan="11" class="empty-state">
            <i data-feather="credit-card"></i>
            No membership purchases match your filter criteria.
        </td></tr>`;
        if (typeof feather !== 'undefined') feather.replace();
        const info = document.getElementById('paginationInfo');
        if (info) info.textContent = 'Showing 0 purchases';
        renderPagination(0, 1, 1);
        return;
    }

    tbody.innerHTML = pageRows.map(r => {
        const custId   = (r.customer_id || '').replace(/'/g, "\\'");
        const custName = (r.customer    || 'Walk-in').replace(/'/g, "\\'");
        const custCell = (r.customer && r.customer !== 'Walk-in')
            ? `<span class="customer-link" onclick="if(window.viewCustomerProfile) window.viewCustomerProfile('${escHtml(custId)}', '${escHtml(custName)}')">${escHtml(r.customer)}</span>`
            : `<span style="color:#475569;font-weight:500;">${escHtml(r.customer || 'Walk-in')}</span>`;

        const amtColor     = STATUS_AMOUNT_COLOR[(r.status || '').toLowerCase()] || '#334155';
        const discountVal  = Number(r.discount || 0);
        const discountHtml = discountVal > 0
            ? '−' + fmtINR(discountVal)
            : '<span style="color:#94a3b8;font-size:0.8rem;">N/A</span>';

        // Payment status badge
        const pKey  = (r.payment_status || 'paid').toLowerCase();
        const pStyle = PAYMENT_STATUS_STYLE[pKey] || PAYMENT_STATUS_STYLE.paid;
        const paymentBadge = `<span style="
            display:inline-block;padding:3px 10px;border-radius:20px;
            font-size:0.72rem;font-weight:700;white-space:nowrap;
            background:${pStyle.bg};color:${pStyle.color};">${pStyle.label}</span>`;

        // Membership status badge
        const mKey   = (r.status || 'active').toLowerCase();
        const mStyle = MEMBERSHIP_STATUS_STYLE[mKey] || MEMBERSHIP_STATUS_STYLE.active;
        const statusBadge = `<span style="
            display:inline-block;padding:3px 10px;border-radius:20px;
            font-size:0.72rem;font-weight:700;white-space:nowrap;
            background:${mStyle.bg};color:${mStyle.color};">${mStyle.label}</span>`;

        return `<tr>
            <td><strong style="color:#0f172a;font-size:0.85rem;white-space:nowrap;">${escHtml(r.purchase_date || '—')}</strong></td>
            <td>${custCell}</td>
            <td><span style="font-weight:600;color:#4f46e5;">${escHtml(r.plan_name || '—')}</span></td>
            <td style="color:#64748b;white-space:nowrap;">${escHtml(r.duration ? r.duration + ' Month' + (r.duration !== 1 ? 's' : '') : '—')}</td>
            <td style="color:#64748b;white-space:nowrap;">${escHtml(r.expiry_date || '—')}</td>
            <td style="font-weight:600;color:#0f172a;">${fmtINR(r.price)}</td>
            <td style="color:#ef4444;font-weight:600;">${discountHtml}</td>
            <td style="font-weight:700;color:${amtColor};">${fmtINR(r.final_amount)}</td>
            <td style="color:#334155;font-weight:500;white-space:nowrap;">${escHtml(r.staff || '—')}</td>
            <td>${paymentBadge}</td>
            <td>${statusBadge}</td>
        </tr>`;
    }).join('');

    if (typeof feather !== 'undefined') feather.replace();

    const info = document.getElementById('paginationInfo');
    if (info) info.textContent = `Showing ${start + 1}–${end} of ${total.toLocaleString('en-IN')} purchases`;

    renderPagination(total, currentPage, totalPages);
}

function renderPagination(total, page, totalPages) {
    const ctrl = document.getElementById('paginationControls');
    if (!ctrl) return;

    if (totalPages <= 1) { ctrl.innerHTML = ''; return; }

    let html = `<button class="page-btn" id="pagePrev" ${page === 1 ? 'disabled' : ''}>&larr;</button>`;
    for (let p = 1; p <= totalPages; p++) {
        if (p === 1 || p === totalPages || (p >= page - 2 && p <= page + 2)) {
            html += `<button class="page-btn ${p === page ? 'active' : ''}" data-page="${p}">${p}</button>`;
        } else if (p === page - 3 || p === page + 3) {
            html += `<span style="padding:0 4px;color:#94a3b8;">…</span>`;
        }
    }
    html += `<button class="page-btn" id="pageNext" ${page === totalPages ? 'disabled' : ''}>&rarr;</button>`;
    ctrl.innerHTML = html;

    ctrl.querySelectorAll('[data-page]').forEach(btn => {
        btn.onclick = () => renderTable(filteredRows, Number(btn.dataset.page));
    });
    const prev = document.getElementById('pagePrev');
    const next = document.getElementById('pageNext');
    if (prev) prev.onclick = () => renderTable(filteredRows, currentPage - 1);
    if (next) next.onclick = () => renderTable(filteredRows, currentPage + 1);
}

// ─── Client-side Filters (plan, status, search) ───────────────────────────────
function applyClientFilters() {
    const planVal          = document.getElementById('filterPlan')?.value          || 'all';
    const statusVal        = document.getElementById('filterStatus')?.value        || 'all';
    const staffVal         = document.getElementById('filterStaff')?.value         || 'all';
    const paymentStatusVal = document.getElementById('filterPaymentStatus')?.value || 'all';
    const search           = (document.getElementById('tableSearch')?.value || '').toLowerCase().trim();

    filteredRows = allRows.filter(r => {
        if (planVal !== 'all') {
            if ((r.plan_name || '').toLowerCase() !== planVal.toLowerCase()) return false;
        }
        if (statusVal !== 'all') {
            if ((r.status || '').toLowerCase() !== statusVal.toLowerCase()) return false;
        }
        if (staffVal !== 'all') {
            if ((r.staff || '').toLowerCase() !== staffVal.toLowerCase()) return false;
        }
        if (paymentStatusVal !== 'all') {
            if ((r.payment_status || '').toLowerCase() !== paymentStatusVal.toLowerCase()) return false;
        }
        if (search) {
            const haystack = [
                r.customer,
                r.plan_name,
                r.purchase_date,
                r.expiry_date,
                r.status,
                r.payment_status,
                r.staff,
            ].map(x => (x || '').toLowerCase()).join(' ');
            if (!haystack.includes(search)) return false;
        }
        return true;
    });

    updateKPIs();
    renderTable(filteredRows, 1);
}

// ─── CSV Export ───────────────────────────────────────────────────────────────
function exportCSV() {
    if (!filteredRows.length) { alert('No membership purchases to export.'); return; }
    const headers = ['Purchase Date','Customer','Plan','Duration','Valid Until','Amount','Discount','Final Amount','Staff','Payment Status','Status'];
    const lines   = [headers.join(',')];
    filteredRows.forEach(r => {
        const discountVal = Number(r.discount || 0);
        lines.push([
            `"${r.purchase_date || ''}"`,
            `"${(r.customer || '').replace(/"/g, '""')}"`,
            `"${(r.plan_name || '').replace(/"/g, '""')}"`,
            `"${r.duration ? r.duration + ' Months' : ''}"`,
            `"${r.expiry_date || ''}"`,
            `"${Number(r.price || 0)}"`,
            `"${discountVal > 0 ? discountVal : 'N/A'}"`,
            `"${Number(r.final_amount ?? 0)}"`,
            `"${(r.staff || '').replace(/"/g, '""')}"`,
            `"${r.payment_status || 'paid'}"`,
            `"${r.status || ''}"`,
        ].join(','));
    });

    const blob = new Blob([lines.join('\n')], { type: 'text/csv;charset=utf-8;' });
    const url  = URL.createObjectURL(blob);
    const a    = document.createElement('a');
    a.href     = url;
    const { start: s, end: e } = getDateRange(activeDatePreset);
    a.download = `Membership_Report_${s || 'all'}_to_${e || 'all'}.csv`;
    document.body.appendChild(a);
    a.click();
    document.body.removeChild(a);
    URL.revokeObjectURL(url);
}

// ─── Load Data ────────────────────────────────────────────────────────────────
async function loadData() {
    const companyId = resolveCompanyId();
    const { start: startDate, end: endDate } = getDateRange(activeDatePreset);
    const branchId  = resolveBranchId();

    const tbody = document.getElementById('tableBody');
    if (tbody) tbody.innerHTML = `<tr><td colspan="11" class="empty-state" style="color:#6366f1;">
        Loading membership data…
    </td></tr>`;

    ['kpiVal1','kpiVal2','kpiVal3','kpiVal4','kpiVal5'].forEach(id => {
        const el = document.getElementById(id); if (el) el.textContent = '…';
    });

    try {
        allRows = await fetchData(companyId, branchId, startDate, endDate);
        applyClientFilters();
    } catch (err) {
        console.error('[membership-report] loadData error:', err);
        allRows      = [];
        filteredRows = [];
        if (tbody) tbody.innerHTML = `<tr><td colspan="11" class="empty-state" style="color:#ef4444;">
            Failed to load data. Please try again.
        </td></tr>`;
    }
}

// ─── Date Filter & Custom Popover Controller ──────────────────────────────────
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

function initDateFilterControls() {
    const dateSelect    = document.getElementById('filterDateRange');
    const customOption  = document.getElementById('mrCustomDateOption');
    const popover       = document.getElementById('mrCustomDatePopover');
    const controlGroup  = document.getElementById('mrDateControlGroup');
    const btnDateIcon   = document.getElementById('mrBtnDateIcon');
    const startInput    = document.getElementById('filterStartDate');
    const endInput      = document.getElementById('filterEndDate');
    const applyBtn      = document.getElementById('mrCustomDateApply');
    const resetBtn      = document.getElementById('mrCustomDateReset');
    const closeBtn      = document.getElementById('mrCustomDateClose');

    if (!dateSelect || !popover) return;

    syncDateSelectWidth();
    if (document.fonts && document.fonts.ready) document.fonts.ready.then(syncDateSelectWidth);

    function openPopover() {
        const range = getDateRange(activeDatePreset);
        syncDateInputs(range.start, range.end);
        popover.style.display = 'block';
        if (typeof feather !== 'undefined') feather.replace();
    }

    function closePopover(revert) {
        popover.style.display = 'none';
        if (!revert) return;
        if (activeDatePreset !== 'custom') {
            dateSelect.value = activeDatePreset;
            syncDateInputs(...Object.values(getDateRange(activeDatePreset)));
        } else if (appliedCustomStart && appliedCustomEnd) {
            syncDateInputs(appliedCustomStart, appliedCustomEnd);
        }
        syncDateSelectWidth();
    }

    dateSelect.addEventListener('change', () => {
        if (dateSelect.value === 'custom') {
            syncDateSelectWidth();
            openPopover();
        } else {
            activeDatePreset   = dateSelect.value;
            appliedCustomStart = '';
            appliedCustomEnd   = '';
            if (customOption) customOption.textContent = 'Custom Date Range';
            syncDateInputs(...Object.values(getDateRange(activeDatePreset)));
            syncDateSelectWidth();
            closePopover(false);
            loadData();
        }
    });

    if (btnDateIcon) {
        btnDateIcon.addEventListener('click', e => {
            e.preventDefault();
            e.stopPropagation();
            popover.style.display === 'block' ? closePopover(true) : openPopover();
        });
    }

    if (applyBtn) {
        applyBtn.addEventListener('click', e => {
            e.stopPropagation();
            let s     = startInput?.value?.trim() || '';
            let eDate = endInput?.value?.trim()   || '';
            if (!s || !eDate) { alert('Please select both From and To dates.'); return; }
            if (s > eDate) [s, eDate] = [eDate, s];
            activeDatePreset   = 'custom';
            appliedCustomStart = s;
            appliedCustomEnd   = eDate;
            syncDateInputs(s, eDate);
            dateSelect.value = 'custom';
            if (customOption) customOption.textContent = `${fmtShortDate(s)} → ${fmtShortDate(eDate)}`;
            syncDateSelectWidth();
            closePopover(false);
            loadData();
        });
    }

    if (resetBtn) {
        resetBtn.addEventListener('click', e => {
            e.stopPropagation();
            activeDatePreset   = 'today';
            appliedCustomStart = '';
            appliedCustomEnd   = '';
            dateSelect.value   = 'today';
            if (customOption) customOption.textContent = 'Custom Date Range';
            syncDateInputs(...Object.values(getDateRange('today')));
            syncDateSelectWidth();
            closePopover(false);
            loadData();
        });
    }

    if (closeBtn) closeBtn.addEventListener('click', e => { e.stopPropagation(); closePopover(true); });

    document.addEventListener('click', e => {
        if (popover.style.display === 'block' && controlGroup && !controlGroup.contains(e.target)) {
            closePopover(true);
        }
    });
}

// ─── Boot ─────────────────────────────────────────────────────────────────────
document.addEventListener('DOMContentLoaded', async () => {
    setDefaultDates();
    initDateFilterControls();

    const btnApply = document.getElementById('btnApplyFilters');
    if (btnApply) btnApply.onclick = loadData;

    const handleBranchReload = async () => {
        await loadPlansDropdown();
        await loadStaffDropdown();
        await loadData();
    };
    window.addEventListener('branchChanged', handleBranchReload);
    window.addEventListener('branch:changed', handleBranchReload);

    const searchInput = document.getElementById('tableSearch');
    if (searchInput) searchInput.oninput = applyClientFilters;

    ['filterPlan', 'filterStatus', 'filterStaff', 'filterPaymentStatus'].forEach(id => {
        const el = document.getElementById(id);
        if (el) el.onchange = applyClientFilters;
    });

    const btnExport = document.getElementById('btnExportCSV2');
    if (btnExport) btnExport.onclick = exportCSV;

    const btnPrint = document.getElementById('btnPrint2');
    if (btnPrint) btnPrint.onclick = () => window.print();

    // Load live plans + staff, then data
    await loadPlansDropdown();
    await loadStaffDropdown();
    await loadData();
});
