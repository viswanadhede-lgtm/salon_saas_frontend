// scripts/reports/staff-report.js
// Single-page Staff Overview Report — backed by RPC public.get_staff_reports (Section A).
// Uses IST ('Asia/Kolkata') Date Range filter + Apply, 5 summary KPI cards,
// paginated staff performance leaderboard, search, CSV export, Print, and View 360° links.

import { supabase } from '../../lib/supabase.js';

// ─── Constants ────────────────────────────────────────────────────────────────
const PAGE_SIZE    = 25;
const MONTHS_SHORT = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

const ACCENT = {
    indigo: '#6366f1',
    sky:    '#0ea5e9',
    green:  '#10b981',
    amber:  '#f59e0b',
    red:    '#ef4444',
};

const STAFF_STATUS_STYLES = {
    active:     { bg: '#dcfce7', color: '#166534', label: 'Active' },
    'on-leave': { bg: '#fef3c7', color: '#92400e', label: 'On Leave' },
    inactive:   { bg: '#f1f5f9', color: '#475569', label: 'Inactive' },
};

// ─── State ────────────────────────────────────────────────────────────────────
let rpcPayload         = null;
let allRows            = [];
let filteredRows       = [];
let currentPage        = 1;
let activeDatePreset   = 'today';
let appliedCustomStart = '';
let appliedCustomEnd   = '';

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

function toIso(d) {
    return new Date(d.getTime() - d.getTimezoneOffset() * 60000).toISOString().split('T')[0];
}

function fmtShortDate(isoStr) {
    if (!isoStr || !/^\d{4}-\d{2}-\d{2}$/.test(isoStr)) return isoStr || '';
    const [y, m, d] = isoStr.split('-');
    return `${d} ${MONTHS_SHORT[Number(m) - 1] || m} ${y}`;
}

export function getDateRange(preset = activeDatePreset) {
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

function syncDateSelectWidth() {
    const sel = document.getElementById('filterDateRange');
    if (!sel) return;
    const selectedText = sel.options[sel.selectedIndex]?.textContent || '';
    let textWidth = selectedText.length * 7.5 + 8;

    try {
        const style = window.getComputedStyle(sel);
        const canvas = syncDateSelectWidth._canvas || (syncDateSelectWidth._canvas = document.createElement('canvas'));
        const ctx = canvas.getContext?.('2d');
        if (ctx) {
            ctx.font = `${style.fontWeight} ${style.fontSize} ${style.fontFamily}`;
            textWidth = Math.ceil(ctx.measureText(selectedText).width);
        }
    } catch { /* non-DOM test environment */ }

    sel.style.width = `${textWidth + 34}px`;
}

export function getSelectedFilters() {
    const range = getDateRange(activeDatePreset);
    return {
        preset: activeDatePreset,
        startDate: range.start,
        endDate: range.end
    };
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
    if (res && typeof res === 'object' && res.get_staff_reports) {
        res = res.get_staff_reports;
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
function setCard(idx, { label, value, sub, color }) {
    const lbl  = document.getElementById(`kpiLabel${idx}`);
    const val  = document.getElementById(`kpiVal${idx}`);
    const subE = document.getElementById(`kpiSub${idx}`);
    const card = document.getElementById(`kpiCard${idx}`);
    if (lbl)  lbl.textContent  = label;
    if (val)  val.textContent  = value;
    if (subE) subE.textContent = sub;
    if (card) card.style.borderLeft = `3px solid ${color || ACCENT.indigo}`;
}

function clearKPIs() {
    setCard(1, { label: 'Total Staff',        value: '—', sub: '0 Active • 0 On Leave • 0 Inactive', color: ACCENT.indigo });
    setCard(2, { label: 'Completed Bookings', value: '—', sub: 'Avg 0.0 / staff • 0 performing',     color: ACCENT.sky    });
    setCard(3, { label: 'Net Staff Revenue',  value: '—', sub: 'Avg/Staff: ₹0 • Disc: ₹0',           color: ACCENT.green  });
    setCard(4, { label: 'Top Performer',      value: '—', sub: 'No sales in period',                 color: ACCENT.amber  });
    setCard(5, { label: 'Logged Expenses',    value: '—', sub: '0 staff entries • Salon: ₹0',        color: ACCENT.red    });
}

function updateKPIs() {
    const c = rpcPayload?.stat_cards || rpcPayload?.overview_kpis || {};
    const hrActive   = c.hr_active_staff ?? c.active_staff ?? 0;
    const onLeave    = c.on_leave_staff ?? 0;
    const hrInactive = c.hr_inactive_staff ?? c.inactive_staff ?? 0;

    setCard(1, {
        label: 'Total Staff',
        value: fmtN(c.total_staff),
        sub:   `${fmtN(hrActive)} Active • ${fmtN(onLeave)} On Leave • ${fmtN(hrInactive)} Inactive`,
        color: ACCENT.indigo,
    });

    setCard(2, {
        label: 'Completed Bookings',
        value: fmtN(c.total_completed_bookings),
        sub:   `Avg ${Number(c.avg_bookings_per_staff || 0).toFixed(1)} / staff • ${fmtN(c.performing_staff)} performing`,
        color: ACCENT.sky,
    });

    setCard(3, {
        label: 'Net Staff Revenue',
        value: fmtINR(c.net_total_revenue ?? c.gross_total_revenue),
        sub:   `Avg/Staff: ${fmtINR(c.avg_revenue_per_staff)} • Disc: ${fmtINR(c.total_discounts)}`,
        color: ACCENT.green,
    });

    const topRev = Number(c.top_performer_revenue || 0);
    setCard(4, {
        label: 'Top Performer',
        value: topRev > 0 ? (c.top_performer_name || '—') : '—',
        sub:   topRev > 0
            ? `${fmtINR(topRev)} (${Number(c.top_performer_pct || 0).toFixed(1)}% share)`
            : 'No sales in period',
        color: ACCENT.amber,
    });

    setCard(5, {
        label: 'Logged Expenses',
        value: fmtINR(c.staff_total_expenses),
        sub:   `${fmtN(c.staff_expense_count)} staff entries • Salon: ${fmtINR(c.salon_total_expenses)}`,
        color: ACCENT.red,
    });
}

// ─── Table Rendering & Pagination ─────────────────────────────────────────────
function statusPill(rawStatus) {
    const key = String(rawStatus || 'active').toLowerCase().trim();
    const cfg = STAFF_STATUS_STYLES[key] || STAFF_STATUS_STYLES.active;
    return `<span class="status-pill" style="background:${cfg.bg};color:${cfg.color};">${cfg.label}</span>`;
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
    if (badge) badge.textContent = `${total.toLocaleString('en-IN')} staff`;

    if (opts.isError) {
        tbody.innerHTML = `<tr><td colspan="10" class="empty-state" style="color:#dc2626;">
            <i data-feather="alert-circle"></i>
            ${escHtml(opts.errorMessage || 'Failed to load staff performance report.')}
        </td></tr>`;
        if (typeof feather !== 'undefined') feather.replace();
        const info = document.getElementById('paginationInfo');
        if (info) info.textContent = 'Showing 0 staff';
        renderPagination(0, 1, 1);
        return;
    }

    if (pageRows.length === 0) {
        tbody.innerHTML = `<tr><td colspan="10" class="empty-state">
            <i data-feather="users"></i>
            No staff members match your filter criteria.
        </td></tr>`;
        if (typeof feather !== 'undefined') feather.replace();
        const info = document.getElementById('paginationInfo');
        if (info) info.textContent = 'Showing 0 staff';
        renderPagination(0, 1, 1);
        return;
    }

    tbody.innerHTML = pageRows.map(r => {
        const name     = r.name || 'Staff Member';
        const initial  = escHtml(name.charAt(0).toUpperCase());
        const contact  = [r.phone, r.email].filter(v => v && v !== '—').join(' • ');
        const staffId  = r.staff_id || r.id || '';
        const retailUnits = Number(r.retail_units || 0);
        const memCount    = Number(r.memberships_count || 0);
        const expAmt      = Number(r.total_expenses || 0);
        const avgTicket   = Number(r.avg_ticket || 0);
        const netRev      = Number(r.net_revenue || 0);

        return `<tr>
            <td>
                <div style="display:flex; align-items:center; gap:9px;">
                    <span style="width:32px; height:32px; border-radius:50%; background:#e0e7ff; color:#3730a3; display:inline-flex; align-items:center; justify-content:center; font-weight:700; font-size:0.82rem; flex-shrink:0;">${initial}</span>
                    <div>
                        <strong style="color:#0f172a; display:block;">${escHtml(name)}</strong>
                        ${contact ? `<span style="font-size:0.74rem; color:#64748b;">${escHtml(contact)}</span>` : ''}
                    </div>
                </div>
            </td>
            <td><span style="font-size:0.82rem; font-weight:600; color:#475569;">${escHtml(r.role || 'Staff')}</span></td>
            <td>${statusPill(r.status)}</td>
            <td>
                <strong style="color:#0f172a;">${fmtN(r.completed_bookings)}</strong>
                ${avgTicket > 0 ? `<div style="font-size:0.72rem; color:#64748b;">Avg ${fmtINR(avgTicket)}</div>` : ''}
            </td>
            <td style="font-weight:600; color:#0f172a;">${fmtINR(r.service_revenue)}</td>
            <td style="font-weight:600; color:#0f172a;">
                ${fmtINR(r.retail_sales)}
                ${retailUnits > 0 ? `<div style="font-size:0.72rem; color:#64748b;">${fmtN(retailUnits)} units</div>` : ''}
            </td>
            <td style="font-weight:600; color:#0f172a;">
                ${fmtINR(r.membership_sales)}
                ${memCount > 0 ? `<div style="font-size:0.72rem; color:#64748b;">${fmtN(memCount)} sold</div>` : ''}
            </td>
            <td style="font-weight:600; color:${expAmt > 0 ? '#dc2626' : '#64748b'};">${fmtINR(expAmt)}</td>
            <td style="font-weight:800; color:${netRev > 0 ? '#059669' : '#0f172a'};">${fmtINR(netRev)}</td>
            <td style="text-align:center;">
                <a href="report-detail.html?type=staff-insights&staffId=${encodeURIComponent(staffId)}&cat=staff" class="btn-view-360">
                    View 360° <i data-feather="arrow-right"></i>
                </a>
            </td>
        </tr>`;
    }).join('');

    if (typeof feather !== 'undefined') feather.replace();

    const info = document.getElementById('paginationInfo');
    if (info) info.textContent = `Showing ${start + 1}–${end} of ${total.toLocaleString('en-IN')} staff`;

    renderPagination(total, currentPage, totalPages);
}

function applyClientSearch() {
    const q = (document.getElementById('tableSearch')?.value || '').trim().toLowerCase();
    if (!q) {
        filteredRows = [...allRows];
    } else {
        filteredRows = allRows.filter(r =>
            (r.name || '').toLowerCase().includes(q) ||
            (r.role || '').toLowerCase().includes(q) ||
            (r.phone || '').toLowerCase().includes(q) ||
            (r.email || '').toLowerCase().includes(q) ||
            (r.status || '').toLowerCase().includes(q)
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
        showToast('No staff records to export.', 'error');
        return;
    }

    const headers = [
        'Staff Member', 'Role', 'Phone', 'Email', 'Status',
        'Completed Bookings', 'Service Revenue', 'Retail Units', 'Retail Sales',
        'Memberships Count', 'Membership Sales', 'Discounts', 'Refunds',
        'Expenses', 'Net Revenue', 'Avg Ticket'
    ];
    const lines = [headers.map(csvCell).join(',')];

    filteredRows.forEach(r => {
        lines.push([
            r.name || '',
            r.role || 'Staff',
            r.phone || '',
            r.email || '',
            r.status || 'active',
            r.completed_bookings ?? 0,
            r.service_revenue ?? 0,
            r.retail_units ?? 0,
            r.retail_sales ?? 0,
            r.memberships_count ?? 0,
            r.membership_sales ?? 0,
            r.total_discounts ?? 0,
            r.total_refunds ?? 0,
            r.total_expenses ?? 0,
            r.net_revenue ?? 0,
            r.avg_ticket ?? 0,
        ].map(csvCell).join(','));
    });

    const { start, end } = getDateRange(activeDatePreset);
    const blob = new Blob([lines.join('\n')], { type: 'text/csv;charset=utf-8;' });
    const link = document.createElement('a');
    link.href = URL.createObjectURL(blob);
    link.download = `Staff_Overview_${start}_to_${end}.csv`;
    link.click();
    setTimeout(() => URL.revokeObjectURL(link.href), 1000);
}

// ─── Live RPC Data Loader ─────────────────────────────────────────────────────
export async function loadData() {
    const companyId = resolveCompanyId();
    const branchId  = resolveBranchId();
    const { start, end } = getDateRange(activeDatePreset);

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
        tbody.innerHTML = `<tr><td colspan="10" class="empty-state">
            <i data-feather="loader"></i>
            Loading staff performance…
        </td></tr>`;
        if (typeof feather !== 'undefined') feather.replace();
    }

    try {
        const { data, error } = await supabase.rpc('get_staff_reports', {
            p_company_id: companyId,
            p_branch_id:  branchId || null,
            p_start_date: start || null,
            p_end_date:   end   || null,
        });

        if (error) throw error;

        rpcPayload   = unwrapRpcResult(data);
        allRows      = Array.isArray(rpcPayload.rows) ? rpcPayload.rows
            : (Array.isArray(rpcPayload.staff_leaderboard) ? rpcPayload.staff_leaderboard : []);
        updateKPIs();
        applyClientSearch();
        return rpcPayload;
    } catch (err) {
        console.error('[staff-report] loadData error:', err);
        showToast(err?.message || 'Failed to load staff report.', 'error');
        rpcPayload   = null;
        allRows      = [];
        filteredRows = [];
        clearKPIs();
        renderTable([], 1, { isError: true, errorMessage: err?.message || 'Unable to load staff report.' });
        return null;
    }
}

// ─── Date Filter Controls ─────────────────────────────────────────────────────
function initDateFilterControls() {
    const dateSelect   = document.getElementById('filterDateRange');
    const customOption = document.getElementById('srCustomDateOption');
    const popover      = document.getElementById('srCustomDatePopover');
    const controlGroup = document.getElementById('srDateControlGroup');
    const btnDateIcon  = document.getElementById('srBtnDateIcon');
    const startInput   = document.getElementById('filterStartDate');
    const endInput     = document.getElementById('filterEndDate');
    const applyBtn     = document.getElementById('srCustomDateApply');
    const resetBtn     = document.getElementById('srCustomDateReset');
    const closeBtn     = document.getElementById('srCustomDateClose');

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

    dateSelect.onchange = () => {
        if (dateSelect.value === 'custom') {
            syncDateSelectWidth();
            openPopover();
        } else {
            activeDatePreset   = dateSelect.value;
            appliedCustomStart = '';
            appliedCustomEnd   = '';
            if (customOption) customOption.textContent = 'Custom Date Range';
            const range = getDateRange(activeDatePreset);
            syncDateInputs(range.start, range.end);
            syncDateSelectWidth();
            closePopover(false);
            loadData();
        }
    };

    if (btnDateIcon) {
        btnDateIcon.onclick = (e) => {
            e.preventDefault();
            e.stopPropagation();
            if (popover.style.display === 'block') {
                closePopover(true);
            } else {
                openPopover();
            }
        };
    }

    if (applyBtn) {
        applyBtn.onclick = (e) => {
            e.stopPropagation();
            let s     = startInput?.value?.trim() || '';
            let eDate = endInput?.value?.trim()   || '';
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
        };
    }

    if (resetBtn) {
        resetBtn.onclick = (e) => {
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
        };
    }

    if (closeBtn) {
        closeBtn.onclick = (e) => {
            e.stopPropagation();
            closePopover(true);
        };
    }

    if (!document.__staffReportPopoverOutsideClickBound) {
        document.__staffReportPopoverOutsideClickBound = true;
        document.addEventListener('click', (e) => {
            const p = document.getElementById('srCustomDatePopover');
            const g = document.getElementById('srDateControlGroup');
            if (p && p.style.display === 'block' && g && !g.contains(e.target)) {
                closePopover(true);
            }
        });
    }
}

// ─── Boot ─────────────────────────────────────────────────────────────────────
export async function initStaffReportPage(options = {}) {
    setDefaultDates();
    initDateFilterControls();

    const btnApply = document.getElementById('btnApplyFilters');
    if (btnApply) btnApply.onclick = loadData;

    const searchInput = document.getElementById('tableSearch');
    if (searchInput) searchInput.oninput = applyClientSearch;

    const btnExport = document.getElementById('btnExportCSV');
    if (btnExport) btnExport.onclick = exportCSV;

    const btnPrint = document.getElementById('btnPrint');
    if (btnPrint) btnPrint.onclick = () => window.print();

    if (!window.__staffReportBranchListenersBound) {
        window.__staffReportBranchListenersBound = true;
        window.addEventListener('branchChanged', loadData);
        window.addEventListener('branch:changed', loadData);
    }

    if (options.autoLoad !== false) {
        await loadData();
    }
}

if (typeof document !== 'undefined') {
    document.addEventListener('DOMContentLoaded', () => initStaffReportPage());
}
