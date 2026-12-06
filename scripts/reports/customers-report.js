// scripts/reports/customers-report.js
// Single-page Customer Overview Report — backed by RPC public.get_customer_overview_report.
// No page-level filters; syncs with global branch header selector, renders 5 stat cards,
// 8-column customer table, client search, formula-safe CSV export, Print, and pagination.

import { supabase } from '../../lib/supabase.js';

// ─── Constants ────────────────────────────────────────────────────────────────
const PAGE_SIZE = 25;

const ACCENT = {
    indigo: '#6366f1',
    violet: '#8b5cf6',
    amber:  '#f59e0b',
    red:    '#ef4444',
    green:  '#10b981',
};

const TAG_STYLES = {
    vip:     { bg: '#fef3c7', color: '#92400e', label: 'VIP' },
    regular: { bg: '#dbeafe', color: '#1e40af', label: 'Regular' },
    new:     { bg: '#dcfce7', color: '#166534', label: 'New' },
};

const STATUS_STYLES = {
    active:   { bg: '#dcfce7', color: '#166534', label: 'Active' },
    inactive: { bg: '#f1f5f9', color: '#475569', label: 'Inactive' },
    blocked:  { bg: '#fee2e2', color: '#991b1b', label: 'Blocked' },
};

// ─── State ────────────────────────────────────────────────────────────────────
let rpcPayload   = null;
let allRows      = [];
let filteredRows = [];
let currentPage  = 1;

// ─── Context & Format Helpers ─────────────────────────────────────────────────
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

function fmtN(n) {
    return Number(n || 0).toLocaleString('en-IN');
}

function fmtINR(n) {
    const num = Number(n);
    if (isNaN(num)) return '₹0';
    const abs = Math.abs(num);
    const hasFraction = Math.abs(abs - Math.round(abs)) >= 0.005;
    const formatted = abs.toLocaleString('en-IN', {
        minimumFractionDigits: hasFraction ? 2 : 0,
        maximumFractionDigits: hasFraction ? 2 : 0,
    });
    return num < 0 ? `\u2212\u20B9${formatted}` : `₹${formatted}`;
}

function escHtml(str) {
    return String(str ?? '')
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;')
        .replace(/'/g, '&#39;');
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
    if (res && typeof res === 'object' && res.get_customer_overview_report) {
        res = res.get_customer_overview_report;
    }
    if (typeof res === 'string') {
        try { res = JSON.parse(res); } catch { /* ignore */ }
    }
    return (res && typeof res === 'object') ? res : {};
}

function showToast(msg, type = 'info') {
    const el = document.getElementById('toastNotification');
    if (!el) return;
    el.textContent = msg;
    el.className = `toast-notification show${type === 'error' ? ' error' : ''}`;
    clearTimeout(showToast._timer);
    showToast._timer = setTimeout(() => { el.className = 'toast-notification'; }, 3500);
}

// ─── KPI Cards ────────────────────────────────────────────────────────────────
function setCard(idx, { label, value, sub, color, title }) {
    const lbl  = document.getElementById(`kpiLabel${idx}`);
    const val  = document.getElementById(`kpiVal${idx}`);
    const subE = document.getElementById(`kpiSub${idx}`);
    const card = document.getElementById(`kpiCard${idx}`);
    if (lbl)  lbl.textContent  = label;
    if (val) {
        val.textContent = value;
        if (title) val.setAttribute('title', title);
        else val.removeAttribute('title');
    }
    if (subE) subE.textContent = sub;
    if (card) card.style.borderLeft = `3px solid ${color || ACCENT.indigo}`;
}

function clearKPIs() {
    setCard(1, { label: 'Total Customers',      value: '—', sub: 'Active non-deleted customers',    color: ACCENT.indigo });
    setCard(2, { label: 'VIP Customers',        value: '—', sub: '0.0% of total customers',         color: ACCENT.violet });
    setCard(3, { label: 'Top Spender',          value: '—', sub: 'No spend recorded',               color: ACCENT.amber  });
    setCard(4, { label: 'Inactive Customers',   value: '—', sub: 'Last visit > 90 days or never',   color: ACCENT.red    });
    setCard(5, { label: 'Avg Spent / Customer', value: '—', sub: 'Total Revenue: ₹0',               color: ACCENT.green  });
}

function updateKPIs() {
    const k = rpcPayload?.overview_kpis || {};
    const totalCust     = Number(k.total_customers || 0);
    const vipCust       = Number(k.vip_customers || 0);
    const vipPct        = Number(k.vip_pct || 0);
    const topAmt        = Number(k.top_spender_amount || 0);
    const topName       = k.top_spender_name || '—';
    const inactiveCust  = Number(k.inactive_customers || 0);
    const inactivePct   = Number(k.inactive_pct || 0);
    const avgSpent      = Number(k.avg_spent_per_customer || 0);
    const totalRevenue  = Number(k.total_revenue || 0);
    const activeIn90d   = Math.max(0, totalCust - inactiveCust);

    setCard(1, {
        label: 'Total Customers',
        value: fmtN(totalCust),
        sub:   `${fmtN(activeIn90d)} active in last 90d`,
        color: ACCENT.indigo,
    });

    setCard(2, {
        label: 'VIP Customers',
        value: fmtN(vipCust),
        sub:   `${vipPct.toFixed(1)}% of total customers`,
        color: ACCENT.violet,
    });

    setCard(3, {
        label: 'Top Spender',
        value: topAmt > 0 ? topName : '—',
        title: topAmt > 0 ? `${topName} (${fmtINR(topAmt)})` : '',
        sub:   topAmt > 0 ? `${fmtINR(topAmt)} total spent` : 'No spend recorded',
        color: ACCENT.amber,
    });

    setCard(4, {
        label: 'Inactive Customers',
        value: fmtN(inactiveCust),
        sub:   `${inactivePct.toFixed(1)}% • No visit > 90d / never`,
        color: ACCENT.red,
    });

    setCard(5, {
        label: 'Avg Spent / Customer',
        value: fmtINR(avgSpent),
        sub:   `Total Revenue: ${fmtINR(totalRevenue)}`,
        color: ACCENT.green,
    });
}

// ─── Table Helpers & Rendering ────────────────────────────────────────────────
function tagBadge(rawTag) {
    const clean = String(rawTag ?? '').trim();
    if (!clean) {
        return '<span style="color:#94a3b8;">—</span>';
    }
    const lower = clean.toLowerCase();
    const cfg = lower.includes('vip')
        ? TAG_STYLES.vip
        : (TAG_STYLES[lower] || { bg: '#f1f5f9', color: '#475569', label: clean.charAt(0).toUpperCase() + clean.slice(1) });
    return `<span class="tag-pill" style="background:${cfg.bg};color:${cfg.color};">${escHtml(cfg.label)}</span>`;
}

function statusPill(rawStatus) {
    const key = String(rawStatus || 'active').toLowerCase().trim();
    const cfg = STATUS_STYLES[key] || { bg: '#f1f5f9', color: '#475569', label: key.charAt(0).toUpperCase() + key.slice(1) };
    return `<span class="status-pill" style="background:${cfg.bg};color:${cfg.color};">${escHtml(cfg.label)}</span>`;
}

function formatLastVisitCell(r) {
    if (!r.last_visit) {
        return `<span style="color:#94a3b8;font-weight:500;">Never</span>
                <div style="font-size:0.72rem;color:#ef4444;">Inactive</div>`;
    }
    const days = r.days_since_visit;
    const daysLabel = days === 0
        ? 'Today'
        : days === 1
            ? '1 day ago'
            : (typeof days === 'number' ? `${fmtN(days)} days ago` : '');
    const subColor = r.is_inactive ? '#ef4444' : '#64748b';
    return `<span style="color:#0f172a;font-weight:500;white-space:nowrap;">${escHtml(r.last_visit_formatted || r.last_visit)}</span>
            ${daysLabel ? `<div style="font-size:0.72rem;color:${subColor};">${escHtml(daysLabel)}</div>` : ''}`;
}

function renderPagination(total, page, totalPages) {
    const container = document.getElementById('paginationControls');
    if (!container) return;
    if (totalPages <= 1) {
        container.innerHTML = '';
        return;
    }

    let html = `<button type="button" class="page-btn" ${page === 1 ? 'disabled' : ''} data-page="${page - 1}">Previous</button>`;
    for (let p = 1; p <= totalPages; p++) {
        if (p === 1 || p === totalPages || (p >= page - 1 && p <= page + 1)) {
            html += `<button type="button" class="page-btn ${p === page ? 'active' : ''}" data-page="${p}">${p}</button>`;
        } else if (p === page - 2 || p === page + 2) {
            html += `<span style="color:#94a3b8;padding:0 4px;font-size:0.82rem;">…</span>`;
        }
    }
    html += `<button type="button" class="page-btn" ${page === totalPages ? 'disabled' : ''} data-page="${page + 1}">Next</button>`;
    container.innerHTML = html;

    container.querySelectorAll('.page-btn:not([disabled])').forEach(btn => {
        btn.onclick = () => {
            const target = Number(btn.getAttribute('data-page'));
            if (!isNaN(target)) renderTable(filteredRows, target);
        };
    });
}

function renderTable(rows, page = 1, opts = {}) {
    const tbody = document.getElementById('tableBody');
    if (!tbody) return;

    const total      = rows.length;
    const totalPages = Math.max(1, Math.ceil(total / PAGE_SIZE));
    currentPage      = Math.max(1, Math.min(page, totalPages));
    const start      = (currentPage - 1) * PAGE_SIZE;
    const end        = Math.min(start + PAGE_SIZE, total);
    const pageRows   = rows.slice(start, end);

    const badge = document.getElementById('tableCountBadge');
    if (badge) badge.textContent = `${fmtN(total)} customer${total === 1 ? '' : 's'}`;

    if (opts.isError) {
        tbody.innerHTML = `<tr><td colspan="8" class="empty-state" style="color:#dc2626;">
            <i data-feather="alert-circle"></i>
            ${escHtml(opts.errorMessage || 'Failed to load customer overview report.')}
        </td></tr>`;
        if (typeof feather !== 'undefined') feather.replace();
        const info = document.getElementById('paginationInfo');
        if (info) info.textContent = 'Showing 0 customers';
        renderPagination(0, 1, 1);
        return;
    }

    if (pageRows.length === 0) {
        tbody.innerHTML = `<tr><td colspan="8" class="empty-state">
            <i data-feather="users"></i>
            No customers match your search criteria.
        </td></tr>`;
        if (typeof feather !== 'undefined') feather.replace();
        const info = document.getElementById('paginationInfo');
        if (info) info.textContent = 'Showing 0 customers';
        renderPagination(0, 1, 1);
        return;
    }

    tbody.innerHTML = pageRows.map(r => {
        const name    = r.customer_name || '—';
        const initial = escHtml(name.charAt(0).toUpperCase());
        const cid     = r.customer_id || '';
        const href360 = `report-detail.html?type=cust-insights&customerId=${encodeURIComponent(cid)}&cat=customers`;
        const spent   = Number(r.total_spent || 0);

        return `<tr>
            <td>
                <div style="display:flex;align-items:center;gap:9px;">
                    <span style="width:30px;height:30px;border-radius:50%;background:#ede9fe;color:#6d28d9;display:inline-flex;align-items:center;justify-content:center;font-weight:700;font-size:0.8rem;flex-shrink:0;">${initial}</span>
                    <a href="${href360}" class="cust-name-link" title="View Customer 360° Insights">${escHtml(name)}</a>
                </div>
            </td>
            <td style="white-space:nowrap;">${escHtml(r.customer_phone || '—')}</td>
            <td>${escHtml(r.customer_email || '—')}</td>
            <td style="white-space:nowrap;">${escHtml(r.dob_formatted || '—')}</td>
            <td>${tagBadge(r.tags)}</td>
            <td style="font-weight:700;color:${spent > 0 ? '#059669' : '#0f172a'};white-space:nowrap;">${fmtINR(spent)}</td>
            <td>${formatLastVisitCell(r)}</td>
            <td>${statusPill(r.status)}</td>
        </tr>`;
    }).join('');

    if (typeof feather !== 'undefined') feather.replace();

    const info = document.getElementById('paginationInfo');
    if (info) info.textContent = `Showing ${fmtN(start + 1)}–${fmtN(end)} of ${fmtN(total)} customers`;

    renderPagination(total, currentPage, totalPages);
}

function applyClientSearch() {
    const q = (document.getElementById('tableSearch')?.value || '').trim().toLowerCase();
    if (!q) {
        filteredRows = [...allRows];
    } else {
        filteredRows = allRows.filter(r =>
            (r.customer_name || '').toLowerCase().includes(q) ||
            (r.customer_phone || '').toLowerCase().includes(q) ||
            (r.customer_email || '').toLowerCase().includes(q) ||
            (r.tags || '').toLowerCase().includes(q) ||
            (r.status || '').toLowerCase().includes(q) ||
            (r.dob_formatted || '').toLowerCase().includes(q) ||
            (r.last_visit_formatted || '').toLowerCase().includes(q)
        );
    }
    renderTable(filteredRows, 1);
}

// ─── CSV Export ───────────────────────────────────────────────────────────────
function csvCell(val) {
    let str = String(val ?? '');
    if (/^[=+\-@\t\r]/.test(str)) {
        str = `'${str}`;
    }
    return `"${str.replace(/"/g, '""')}"`;
}

function exportCSV() {
    if (!filteredRows || filteredRows.length === 0) {
        showToast('No customer records to export.', 'error');
        return;
    }

    const headers = [
        'Customer Name',
        'Customer Phone',
        'Customer Email',
        'DOB',
        'Tag',
        'Total Spent',
        'Last Visit',
        'Status',
    ];
    const lines = [headers.map(csvCell).join(',')];

    filteredRows.forEach(r => {
        lines.push([
            r.customer_name || '',
            r.customer_phone || '',
            r.customer_email || '',
            r.dob_formatted || r.dob || '',
            r.tags || '',
            r.total_spent ?? 0,
            r.last_visit_formatted || r.last_visit || 'Never',
            r.status || 'active',
        ].map(csvCell).join(','));
    });

    const todayStr = rpcPayload?.as_of_date || new Date().toISOString().split('T')[0];
    const blob = new Blob([lines.join('\n')], { type: 'text/csv;charset=utf-8;' });
    const link = document.createElement('a');
    link.href = URL.createObjectURL(blob);
    link.download = `Customer_Overview_${todayStr}.csv`;
    link.click();
    setTimeout(() => URL.revokeObjectURL(link.href), 1000);
}

// ─── Live RPC Data Loader ─────────────────────────────────────────────────────
export async function loadData() {
    const companyId = resolveCompanyId();
    const branchId  = resolveBranchId();

    if (!companyId) {
        clearKPIs();
        renderTable([], 1, { isError: true, errorMessage: 'No active company session found. Please sign in again.' });
        return null;
    }

    ['1', '2', '3', '4', '5'].forEach(i => {
        const el = document.getElementById(`kpiVal${i}`);
        if (el) el.textContent = '…';
    });

    const tbody = document.getElementById('tableBody');
    if (tbody) {
        tbody.innerHTML = `<tr><td colspan="8" class="empty-state">
            <i data-feather="loader"></i>
            Loading customer overview…
        </td></tr>`;
        if (typeof feather !== 'undefined') feather.replace();
    }

    try {
        const { data, error } = await supabase.rpc('get_customer_overview_report', {
            p_company_id: companyId,
            p_branch_id:  branchId || null,
        });

        if (error) throw error;

        rpcPayload = unwrapRpcResult(data);
        allRows    = Array.isArray(rpcPayload.rows) ? rpcPayload.rows : [];
        updateKPIs();
        applyClientSearch();
        return rpcPayload;
    } catch (err) {
        console.error('[customers-report] loadData error:', err);
        showToast(err?.message || 'Failed to load customer overview report.', 'error');
        rpcPayload   = null;
        allRows      = [];
        filteredRows = [];
        clearKPIs();
        renderTable([], 1, { isError: true, errorMessage: err?.message || 'Unable to load customer overview report.' });
        return null;
    }
}

// ─── Boot ─────────────────────────────────────────────────────────────────────
export async function initCustomersReportPage(options = {}) {
    const searchInput = document.getElementById('tableSearch');
    if (searchInput) searchInput.oninput = applyClientSearch;

    const btnExport = document.getElementById('btnExportCSV');
    if (btnExport) btnExport.onclick = exportCSV;

    const btnPrint = document.getElementById('btnPrint');
    if (btnPrint) btnPrint.onclick = () => window.print();

    if (!window.__customersReportBranchListenersBound) {
        window.__customersReportBranchListenersBound = true;
        window.addEventListener('branchChanged', loadData);
        window.addEventListener('branch:changed', loadData);
    }

    if (options.autoLoad !== false) {
        await loadData();
    }
}

if (typeof document !== 'undefined') {
    document.addEventListener('DOMContentLoaded', () => initCustomersReportPage());
}
