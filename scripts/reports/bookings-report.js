// scripts/reports/bookings-report.js
// Single-page Bookings Report — backed by RPC public.get_bookings_report_data.
// Status, Payment, Staff dropdowns & search filter table rows client-side.
// Stat cards are pre-aggregated per Booking Status context in RPC Section 2.

import { supabase } from '../../lib/supabase.js';

// ─── Constants ────────────────────────────────────────────────────────────────
const PAGE_SIZE = 25;

const STATUS_STYLES = {
    booked:    { bg: '#dbeafe', color: '#1e40af' },
    completed: { bg: '#dcfce7', color: '#166534' },
    cancelled: { bg: '#fee2e2', color: '#991b1b' },
    'no-show': { bg: '#fef3c7', color: '#92400e' },
    noshow:    { bg: '#fef3c7', color: '#92400e' },
    no_show:   { bg: '#fef3c7', color: '#92400e' },
};

const PAY_STYLES = {
    paid:     { bg: '#dcfce7', color: '#166534' },
    unpaid:   { bg: '#fee2e2', color: '#991b1b' },
    pending:  { bg: '#fef9c3', color: '#854d0e' },
    partial:  { bg: '#ede9fe', color: '#6d28d9' },
    refunded: { bg: '#fef3c7', color: '#b45309' },
};

const ACCENT = {
    indigo: '#6366f1',
    green:  '#10b981',
    red:    '#ef4444',
    amber:  '#f59e0b',
    sky:    '#0ea5e9',
};

// ─── State ────────────────────────────────────────────────────────────────────
let statCardsData      = {};    // Section 2 pre-aggregated stat cards from RPC
let allRows            = [];    // Raw booking rows from RPC
let filteredRows       = [];    // After status / payment / staff / search filters
let currentPage        = 1;
let activeDatePreset   = 'today';
let appliedCustomStart = '';
let appliedCustomEnd   = '';

const MONTHS_SHORT = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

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
        if (s && e) {
            return s <= e ? { start: s, end: e } : { start: e, end: s };
        }
    }
    // Default: today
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

function normalizeStatus(raw) {
    return (raw || '').toLowerCase().trim().replace(/[\s_]/g, '-');
}

function unwrapRpcResult(data) {
    if (!data) return {};
    let res = data;
    if (typeof res === 'string') {
        try { res = JSON.parse(res); } catch { /* ignore */ }
    }
    if (Array.isArray(res)) {
        res = res[0] || {};
    }
    if (res && typeof res === 'object' && res.get_bookings_report_data) {
        res = res.get_bookings_report_data;
    }
    if (typeof res === 'string') {
        try { res = JSON.parse(res); } catch { /* ignore */ }
    }
    return (res && typeof res === 'object') ? res : {};
}

function statusPill(raw) {
    const key   = normalizeStatus(raw);
    const cfg   = STATUS_STYLES[key] || { bg: '#f1f5f9', color: '#475569' };
    const label = key
        ? key.split('-').map(w => w.charAt(0).toUpperCase() + w.slice(1)).join('-')
        : '—';
    return `<span class="status-pill" style="background:${cfg.bg};color:${cfg.color};">${escHtml(label)}</span>`;
}

function payPill(raw) {
    const key = (raw || '').toLowerCase().trim();
    const cfg = PAY_STYLES[key] || { bg: '#f1f5f9', color: '#475569' };
    const lbl = key ? key.charAt(0).toUpperCase() + key.slice(1) : '—';
    return `<span class="pay-pill" style="background:${cfg.bg};color:${cfg.color};">${escHtml(lbl)}</span>`;
}

function chipCell(str, deduplicate = false) {
    if (!str || str === '-') return '<span style="color:#94a3b8;">—</span>';
    let names = str.split(',').map(s => s.trim()).filter(Boolean);
    if (deduplicate) names = [...new Set(names)];
    if (!names.length) return '<span style="color:#94a3b8;">—</span>';
    const first = `<span class="chip">${escHtml(names[0])}</span>`;
    if (names.length === 1) return first;
    const rest  = names.slice(1).map(n => `<span class="chip">${escHtml(n)}</span>`).join('');
    const count = names.length - 1;
    return `<div class="chip-wrap">
        ${first}
        <span onclick="(function(b){var el=b.nextElementSibling;var h=el.style.display!=='flex';el.style.display=h?'flex':'none';b.textContent=h?'▲':'+${count}';})(this)"
            style="display:inline-block;padding:2px 7px;border-radius:20px;font-size:0.7rem;font-weight:600;background:#e0e7ff;color:#4f46e5;cursor:pointer;">+${count}</span>
        <div style="display:none;flex-wrap:wrap;gap:3px;width:100%;margin-top:3px;">${rest}</div>
    </div>`;
}

// ─── Staff Dropdown (client-side, built from RPC row data) ───────────────────
function populateStaffDropdown(rows) {
    const sel = document.getElementById('filterStaff');
    if (!sel) return;
    const names = new Set();
    rows.forEach(r => {
        (r.staff || '').split(',').forEach(n => {
            const t = n.trim();
            if (t && t !== '-') names.add(t);
        });
    });
    const existing = sel.value;
    sel.innerHTML = '<option value="all">All Staff</option>' +
        [...names].sort().map(n => `<option value="${escHtml(n)}">${escHtml(n)}</option>`).join('');
    sel.value = (existing && existing !== 'all' && names.has(existing)) ? existing : 'all';
}

// ─── Fetch Data (RPC: public.get_bookings_report_data) ────────────────────────
async function fetchData(companyId, branchId, startDate, endDate) {
    if (!companyId) {
        throw new Error('Company context is missing. Please sign in again.');
    }

    const { data, error } = await supabase.rpc('get_bookings_report_data', {
        p_company_id: companyId,
        p_branch_id:  branchId  || null,
        p_start_date: startDate || null,
        p_end_date:   endDate   || null,
    });

    if (error) throw error;

    const payload = unwrapRpcResult(data);
    return {
        statCards: payload.stat_cards || {},
        rows:      Array.isArray(payload.rows) ? payload.rows : [],
    };
}

// ─── Adaptive KPI Cards (driven by RPC Section 2 stat_cards) ──────────────────
function setCard(n, { label, value, sub, color }) {
    const lbl  = document.getElementById('kpiLabel' + n);
    const val  = document.getElementById('kpiVal'   + n);
    const sub_ = document.getElementById('kpiSub'   + n);
    if (lbl)  lbl.textContent  = label;
    if (val)  { val.textContent = value; val.style.color = color || '#0f172a'; }
    if (sub_) sub_.textContent = sub;

    const card = val?.closest('.kpi-card');
    if (card) card.style.borderLeft = `3px solid ${color || ACCENT.indigo}`;
}

function updateKPIs() {
    const statusFilter = normalizeStatus(document.getElementById('filterStatus')?.value || 'all');

    if (statusFilter === 'booked') {
        const c = statCardsData.booked || {};
        setCard(1, { label: 'Booked Appointments', value: fmtN(c.booked_appointments),    sub: 'in selected period',           color: ACCENT.sky    });
        setCard(2, { label: 'Est. Total Value',    value: fmtINR(c.estimated_total_value),sub: 'expected booking revenue',     color: ACCENT.sky    });
        setCard(3, { label: 'Avg Booking Value',   value: fmtINR(c.average_booking_value),sub: 'average per booking',          color: ACCENT.indigo });
        setCard(4, { label: 'Booking Rate',        value: fmtRate(c.booking_rate),        sub: 'vs all bookings in period',    color: ACCENT.sky    });
        setCard(5, { label: 'Action Needed',       value: fmtN(c.action_needed),          sub: 'confirm or complete bookings', color: ACCENT.amber  });

    } else if (statusFilter === 'completed') {
        const c = statCardsData.completed || {};
        setCard(1, { label: 'Completed Bookings', value: fmtN(c.completed_bookings),    sub: 'in selected period',                               color: ACCENT.green  });
        setCard(2, { label: 'Revenue Collected',  value: fmtINR(c.revenue_collected),   sub: `from ${fmtN(c.completed_bookings)} paid bookings`, color: ACCENT.sky    });
        setCard(3, { label: 'Avg per Booking',    value: fmtINR(c.avg_per_booking),     sub: 'average booking value',                            color: ACCENT.indigo });
        setCard(4, { label: 'Completion Rate',    value: fmtRate(c.completion_rate),    sub: 'vs all bookings in period',                        color: ACCENT.green  });
        setCard(5, { label: 'Pending Payments',   value: fmtN(c.pending_payments),      sub: `${fmtINR(c.pending_payments_amount)} yet to collect`, color: ACCENT.amber });

    } else if (statusFilter === 'cancelled') {
        const c = statCardsData.cancelled || {};
        setCard(1, { label: 'Cancelled Bookings',  value: fmtN(c.cancelled_bookings),    sub: 'in selected period',               color: ACCENT.red    });
        setCard(2, { label: 'Est. Value Lost',     value: fmtINR(c.estimated_value_lost),sub: 'potential revenue missed',         color: ACCENT.red    });
        setCard(3, { label: 'Avg Lost per Booking',value: fmtINR(c.avg_lost_per_booking),sub: 'average booking value',            color: ACCENT.amber  });
        setCard(4, { label: 'Cancellation Rate',   value: fmtRate(c.cancellation_rate),  sub: 'vs all bookings in period',        color: ACCENT.red    });
        setCard(5, { label: 'Recoverable',         value: fmtN(c.recoverable),           sub: 'consider follow-up / rescheduling',color: ACCENT.indigo });

    } else if (statusFilter === 'no-show' || statusFilter === 'noshow') {
        const c = statCardsData.no_show || {};
        setCard(1, { label: 'No-Show Bookings',    value: fmtN(c.noshow_bookings),       sub: 'in selected period',              color: ACCENT.amber  });
        setCard(2, { label: 'Est. Missed Revenue', value: fmtINR(c.est_missed_revenue),  sub: 'potential revenue not realised',  color: ACCENT.amber  });
        setCard(3, { label: 'Avg Missed Value',    value: fmtINR(c.avg_missed_value),    sub: 'per no-show appointment',         color: ACCENT.amber  });
        setCard(4, { label: 'No-Show Rate',        value: fmtRate(c.noshow_rate),        sub: 'vs all bookings in period',       color: ACCENT.red    });
        setCard(5, { label: 'Follow-up Needed',    value: fmtN(c.follow_up_needed),      sub: 'consider reminder policy',        color: ACCENT.indigo });

    } else {
        // ── All Statuses ────────────────────────────────────────────────────
        const c = statCardsData.all || {};
        setCard(1, { label: 'Total Bookings',    value: fmtN(c.total_bookings),      sub: 'in selected period',                                     color: ACCENT.indigo });
        setCard(2, { label: 'Completed',         value: fmtN(c.completed_bookings),  sub: `${fmtRate(c.completion_rate)} completion rate`,          color: ACCENT.green  });
        setCard(3, { label: 'Cancelled',         value: fmtN(c.cancelled_bookings),  sub: `${fmtRate(c.cancellation_rate)} cancellation rate`,      color: ACCENT.red    });
        setCard(4, { label: 'No-Shows',          value: fmtN(c.noshow_bookings),     sub: `${fmtRate(c.noshow_rate)} no-show rate`,                 color: ACCENT.amber  });
        setCard(5, { label: 'Revenue Collected', value: fmtINR(c.revenue_collected), sub: `from ${fmtN(c.completed_bookings)} completed bookings`,  color: ACCENT.sky    });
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
    if (badge) badge.textContent = `${total.toLocaleString('en-IN')} booking${total !== 1 ? 's' : ''}`;

    if (pageRows.length === 0) {
        tbody.innerHTML = `<tr><td colspan="10" class="empty-state">
            <i data-feather="inbox"></i>
            No bookings match your filter criteria.
        </td></tr>`;
        if (typeof feather !== 'undefined') feather.replace();
        const info = document.getElementById('paginationInfo');
        if (info) info.textContent = 'Showing 0 bookings';
        renderPagination(0, 1, 1);
        return;
    }

    tbody.innerHTML = pageRows.map(r => {
        const custId   = (r.customer_id || '').replace(/'/g, "\\'");
        const custName = (r.customer || '—').replace(/'/g, "\\'");
        const custCell = r.customer
            ? `<span class="customer-link" onclick="if(window.viewCustomerProfile) window.viewCustomerProfile('${escHtml(custId)}', '${escHtml(custName)}')">${escHtml(r.customer)}</span>`
            : '<span style="color:#94a3b8;">—</span>';

        const normStatus = normalizeStatus(r.status);
        const amtColor = {
            'completed': '#059669',
            'booked':    '#1d4ed8',
            'cancelled': '#dc2626',
            'no-show':   '#d97706',
            'noshow':    '#d97706',
        }[normStatus] || '#0f172a';

        const discountVal = Number(r.discount || 0);
        const discountHtml = discountVal > 0
            ? '−' + fmtINR(discountVal)
            : '<span style="color:#94a3b8;font-size:0.8rem;">N/A</span>';

        return `<tr>
            <td><strong style="color:#0f172a;font-size:0.85rem;">${escHtml(r.date || '—')}</strong></td>
            <td style="color:#64748b;font-size:0.84rem;">${escHtml(r.time || '—')}</td>
            <td>${custCell}</td>
            <td style="max-width:200px;">${chipCell(r.service)}</td>
            <td style="max-width:170px;">${chipCell(r.staff, true)}</td>
            <td style="font-weight:700;color:${amtColor};">${fmtINR(r.amount)}</td>
            <td style="color:#ef4444;font-weight:600;">${discountHtml}</td>
            <td style="font-weight:700;color:${amtColor};">${fmtINR(r.final_amount)}</td>
            <td>${payPill(r.payment_status)}</td>
            <td style="text-align:center;">${statusPill(r.status)}</td>
        </tr>`;
    }).join('');

    if (typeof feather !== 'undefined') feather.replace();

    const info = document.getElementById('paginationInfo');
    if (info) info.textContent = `Showing ${start + 1}–${end} of ${total.toLocaleString('en-IN')} bookings`;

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

// ─── Client-side Filter (status, payment, staff, search) ─────────────────────
function applyClientFilters() {
    const statusVal  = document.getElementById('filterStatus')?.value  || 'all';
    const paymentVal = document.getElementById('filterPayment')?.value || 'all';
    const staffVal   = document.getElementById('filterStaff')?.value   || 'all';
    const search     = (document.getElementById('tableSearch')?.value || '').toLowerCase().trim();

    filteredRows = allRows.filter(r => {
        const st  = normalizeStatus(r.status);
        const pay = (r.payment_status || '').toLowerCase().trim();

        if (statusVal !== 'all') {
            const sv = normalizeStatus(statusVal);
            if (sv === 'no-show') {
                if (!['no-show', 'noshow'].includes(st)) return false;
            } else if (st !== sv) {
                return false;
            }
        }

        if (paymentVal !== 'all' && pay !== paymentVal) return false;

        if (staffVal !== 'all') {
            const staffNames = (r.staff || '').split(',').map(s => s.trim());
            if (!staffNames.includes(staffVal)) return false;
        }

        if (search) {
            const haystack = [r.customer, r.service, r.staff, r.date, r.status, r.payment_status]
                .map(x => (x || '').toLowerCase()).join(' ');
            if (!haystack.includes(search)) return false;
        }

        return true;
    });

    updateKPIs();
    renderTable(filteredRows, 1);
}

// ─── CSV Export ───────────────────────────────────────────────────────────────
function exportCSV() {
    if (!filteredRows.length) { alert('No bookings to export.'); return; }
    const headers = ['Date', 'Time', 'Customer', 'Service', 'Staff', 'Amount', 'Discount', 'Final Amount', 'Payment Status', 'Booking Status'];
    const lines   = [headers.join(',')];
    filteredRows.forEach(r => {
        const discountVal = Number(r.discount || 0);
        const finalAmt    = Number(r.final_amount ?? 0);
        lines.push([
            `"${r.date || ''}"`,
            `"${r.time || ''}"`,
            `"${(r.customer || '').replace(/"/g,'""')}"`,
            `"${(r.service || '').replace(/"/g,'""')}"`,
            `"${(r.staff || '').replace(/"/g,'""')}"`,
            `"${Number(r.amount || 0)}"`,
            `"${discountVal > 0 ? discountVal : 'N/A'}"`,
            `"${finalAmt}"`,
            `"${r.payment_status || ''}"`,
            `"${r.status || ''}"`,
        ].join(','));
    });

    const blob = new Blob([lines.join('\n')], { type: 'text/csv;charset=utf-8;' });
    const url  = URL.createObjectURL(blob);
    const a    = document.createElement('a');
    a.href     = url;
    const { start: s, end: e } = getDateRange(activeDatePreset);
    a.download = `Bookings_Report_${s || 'all'}_to_${e || 'all'}.csv`;
    document.body.appendChild(a);
    a.click();
    document.body.removeChild(a);
    URL.revokeObjectURL(url);
}

// ─── Load Data (fetch from RPC + render) ─────────────────────────────────────
async function loadData() {
    const companyId = resolveCompanyId();
    const { start: startDate, end: endDate } = getDateRange(activeDatePreset);
    const branchId  = resolveBranchId();

    const tbody = document.getElementById('tableBody');
    if (tbody) tbody.innerHTML = `<tr><td colspan="10" class="empty-state" style="color:#6366f1;">
        Loading bookings…
    </td></tr>`;

    ['kpiVal1','kpiVal2','kpiVal3','kpiVal4','kpiVal5'].forEach(id => {
        const el = document.getElementById(id); if (el) el.textContent = '…';
    });

    try {
        const result = await fetchData(companyId, branchId, startDate, endDate);
        statCardsData = result.statCards || {};
        allRows       = result.rows || [];
        populateStaffDropdown(allRows);
        applyClientFilters();
    } catch (err) {
        console.error('[bookings-report] loadData error:', err);
        statCardsData = {};
        allRows       = [];
        filteredRows  = [];
        if (tbody) tbody.innerHTML = `<tr><td colspan="10" class="empty-state" style="color:#ef4444;">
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

    // For Custom Date Range, let the browser auto-size naturally (longest option = full date range)
    if (sel.value === 'custom') {
        sel.style.width = '';
        return;
    }

    // For compact presets (Today / Last 7 Days / Last 30 Days), hug only the active label
    const cs = window.getComputedStyle(sel);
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

    // Text + 10px breathing space + ~24px native dropdown chevron
    sel.style.width = `${textWidth + 34}px`;
}

function initDateFilterControls() {
    const dateSelect   = document.getElementById('filterDateRange');
    const customOption = document.getElementById('customDateOption');
    const popover      = document.getElementById('brCustomDatePopover');
    const controlGroup = document.getElementById('dateControlGroup');
    const btnDateIcon  = document.getElementById('btnDateIcon');
    const startInput   = document.getElementById('filterStartDate');
    const endInput     = document.getElementById('filterEndDate');
    const applyBtn     = document.getElementById('brCustomDateApply');
    const resetBtn     = document.getElementById('brCustomDateReset');
    const closeBtn     = document.getElementById('brCustomDateClose');

    if (!dateSelect || !popover) return;

    syncDateSelectWidth();
    if (document.fonts && document.fonts.ready) {
        document.fonts.ready.then(syncDateSelectWidth);
    }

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
            const range = getDateRange(activeDatePreset);
            syncDateInputs(range.start, range.end);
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
            activeDatePreset = dateSelect.value;
            appliedCustomStart = '';
            appliedCustomEnd   = '';
            if (customOption) customOption.textContent = 'Custom Date Range';
            const range = getDateRange(activeDatePreset);
            syncDateInputs(range.start, range.end);
            syncDateSelectWidth();
            closePopover(false);
            loadData();
        }
    });

    if (btnDateIcon) {
        btnDateIcon.addEventListener('click', (e) => {
            e.preventDefault();
            e.stopPropagation();
            if (popover.style.display === 'block') {
                closePopover(true);
            } else {
                openPopover();
            }
        });
    }

    if (applyBtn) {
        applyBtn.addEventListener('click', (e) => {
            e.stopPropagation();
            let s = startInput?.value?.trim() || '';
            let eDate = endInput?.value?.trim() || '';
            if (!s || !eDate) {
                alert('Please select both From and To dates.');
                return;
            }
            if (s > eDate) {
                [s, eDate] = [eDate, s];
            }
            activeDatePreset   = 'custom';
            appliedCustomStart = s;
            appliedCustomEnd   = eDate;
            syncDateInputs(s, eDate);

            dateSelect.value = 'custom';
            if (customOption) {
                customOption.textContent = `${fmtShortDate(s)} → ${fmtShortDate(eDate)}`;
            }
            syncDateSelectWidth();
            closePopover(false);
            loadData();
        });
    }

    if (resetBtn) {
        resetBtn.addEventListener('click', (e) => {
            e.stopPropagation();
            activeDatePreset   = 'today';
            appliedCustomStart = '';
            appliedCustomEnd   = '';
            dateSelect.value   = 'today';
            if (customOption) customOption.textContent = 'Custom Date Range';
            const range = getDateRange('today');
            syncDateInputs(range.start, range.end);
            syncDateSelectWidth();
            closePopover(false);
            loadData();
        });
    }

    if (closeBtn) {
        closeBtn.addEventListener('click', (e) => {
            e.stopPropagation();
            closePopover(true);
        });
    }

    document.addEventListener('click', (e) => {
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

    window.addEventListener('branchChanged', loadData);
    window.addEventListener('branch:changed', loadData);

    const searchInput = document.getElementById('tableSearch');
    if (searchInput) searchInput.oninput = applyClientFilters;

    ['filterStatus','filterPayment','filterStaff'].forEach(id => {
        const el = document.getElementById(id);
        if (el) el.onchange = applyClientFilters;
    });

    const btnExport = document.getElementById('btnExportCSV2');
    if (btnExport) btnExport.onclick = exportCSV;

    const btnPrint = document.getElementById('btnPrint2');
    if (btnPrint) btnPrint.onclick = () => window.print();

    await loadData();
});
