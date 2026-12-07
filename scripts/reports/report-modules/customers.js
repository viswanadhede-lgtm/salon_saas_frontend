// scripts/reports/report-modules/customers.js
// Sub-Report 2: Customer 360° Insights — Live Supabase RPC Integration
// RPC: public.get_customer_360_report(p_company_id, p_customer_id, p_branch_id, p_start_date, p_end_date)
// Features:
//   - Single selected customer at a time (CRM Search autocomplete + Dossier card)
//   - Date Range Filter (report-detail modal + Apply) + Global header branch sync (local branch pill & charts hidden)
//   - No Staff Filter, No Streams Filter, No Charts
//   - 5 Stat Cards + 3 Activity Tabs (Bookings, Product Sales, Memberships) with exact 9 columns each

import { updateKPIs, updateTable } from './shared.js';

let trendChartInstance = null;
let distChartInstance  = null;

function destroyChart(instance) {
    if (instance && typeof instance.destroy === 'function') {
        try { instance.destroy(); } catch { /* ignore */ }
    }
    return null;
}

function escHtml(str) {
    return String(str ?? '')
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;')
        .replace(/'/g, '&#39;');
}

function fmtN(n) {
    return Number(n || 0).toLocaleString('en-IN');
}

function fmtINR(num) {
    const val = Number(num);
    if (isNaN(val)) return '₹0';
    const abs = Math.abs(val);
    const hasFraction = Math.abs(abs - Math.round(abs)) >= 0.005;
    const formatted = abs.toLocaleString('en-IN', {
        minimumFractionDigits: hasFraction ? 2 : 0,
        maximumFractionDigits: hasFraction ? 2 : 0,
    });
    return val < 0 ? `\u2212\u20B9${formatted}` : `₹${formatted}`;
}

function csvCell(val) {
    const plain = String(val ?? '').replace(/<[^>]*>?/gm, '').replace(/\s+/g, ' ').trim();
    const safe  = /^[=+\-@\t\r]/.test(plain) ? `'${plain}` : plain;
    return `"${safe.replace(/"/g, '""')}"`;
}

function showToast(msg, type = 'info') {
    const el = document.getElementById('toastNotification');
    if (!el) return;
    el.textContent = msg;
    el.className = `toast-notification show${type === 'error' ? ' error' : ''}`;
    clearTimeout(showToast._timer);
    showToast._timer = setTimeout(() => { el.className = 'toast-notification'; }, 3500);
}

// ─── Context Resolvers ────────────────────────────────────────────────────────
function resolveCompanyId() {
    const c = localStorage.getItem('company_id');
    if (c && c !== 'null' && c !== 'undefined' && c !== 'all') return c;
    try {
        const ctx = JSON.parse(localStorage.getItem('appContext') || '{}');
        return ctx.company?.company_id || ctx.company?.id || null;
    } catch {
        return null;
    }
}

function resolveBranchId() {
    const s = localStorage.getItem('active_branch_id') || localStorage.getItem('branch_id');
    return (s && s !== 'all' && s !== 'null' && s !== 'undefined') ? s : null;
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
    if (res && typeof res === 'object' && res.get_customer_360_report) {
        res = res.get_customer_360_report;
    }
    if (typeof res === 'string') {
        try { res = JSON.parse(res); } catch { /* ignore */ }
    }
    return (res && typeof res === 'object') ? res : {};
}

async function callCustomer360Rpc(supabase, companyId, customerId, branchId, start, end) {
    const { data, error } = await supabase.rpc('get_customer_360_report', {
        p_company_id:  companyId,
        p_customer_id: customerId || null,
        p_branch_id:   branchId   || null,
        p_start_date:  start      || null,
        p_end_date:    end        || null,
    });
    if (error) throw error;
    return unwrapRpcResult(data);
}

// ============================================================================
// REUSABLE PAGINATION & TABLE CONTROLLER
// ============================================================================
function setupReportTable(headers, rows, options = {}) {
    const thead              = document.getElementById('tableHead');
    const tbody              = document.getElementById('tableBody');
    const recordBadge        = document.getElementById('tableRecordCountBadge');
    const searchInput        = document.getElementById('tableSearchInput');
    const exportBtn          = document.getElementById('btnExportCSV');
    const printBtn           = document.getElementById('btnPrintTable');
    const paginationInfo     = document.getElementById('paginationInfo');
    const paginationControls = document.getElementById('paginationControls');

    const pageSize = options.pageSize || 10;
    const unitName = options.unitName || 'records';
    let currentPage = 1;
    let filteredRows = [...(rows || [])];

    if (thead) {
        thead.innerHTML = `<tr>${headers.map(h => `<th scope="col">${escHtml(h)}</th>`).join('')}</tr>`;
    }

    function renderPage(page) {
        currentPage = page;
        const total = filteredRows.length;
        const totalPages = Math.max(1, Math.ceil(total / pageSize));
        if (currentPage > totalPages) currentPage = totalPages;
        if (currentPage < 1) currentPage = 1;

        const startIdx  = (currentPage - 1) * pageSize;
        const endIdx    = Math.min(startIdx + pageSize, total);
        const pageItems = filteredRows.slice(startIdx, endIdx);

        if (recordBadge) {
            recordBadge.textContent = `${fmtN(total)} ${unitName}`;
        }

        if (!tbody) return;
        if (options.isError) {
            tbody.innerHTML = `<tr><td colspan="${headers.length}" style="text-align:center;padding:2.5rem;color:#dc2626;">${escHtml(options.errorMessage || 'Failed to load customer activity.')}</td></tr>`;
        } else if (pageItems.length === 0) {
            tbody.innerHTML = `<tr><td colspan="${headers.length}" style="text-align:center;padding:2.5rem;color:#94a3b8;">No matching ${escHtml(unitName)} found for selected date range.</td></tr>`;
        } else {
            tbody.innerHTML = pageItems.map(r => {
                const cells = Array.isArray(r) ? r : Object.values(r);
                return `<tr>${cells.map(c => `<td>${c}</td>`).join('')}</tr>`;
            }).join('');
        }

        if (paginationInfo) {
            if (total === 0) {
                paginationInfo.textContent = `Showing 0 to 0 of 0 ${unitName}`;
            } else {
                paginationInfo.textContent = `Showing ${fmtN(startIdx + 1)} to ${fmtN(endIdx)} of ${fmtN(total)} ${unitName}`;
            }
        }

        if (paginationControls) {
            if (totalPages <= 1) {
                paginationControls.innerHTML = '';
            } else {
                let html = '';
                html += `<button type="button" class="page-btn" ${currentPage === 1 ? 'disabled' : ''} data-page="${currentPage - 1}">Previous</button>`;
                for (let p = 1; p <= totalPages; p++) {
                    if (p === 1 || p === totalPages || (p >= currentPage - 1 && p <= currentPage + 1)) {
                        html += `<button type="button" class="page-btn ${p === currentPage ? 'active' : ''}" data-page="${p}">${p}</button>`;
                    } else if (p === currentPage - 2 || p === currentPage + 2) {
                        html += `<span class="page-dots" style="color:#94a3b8;padding:0 4px;font-size:0.85rem;">...</span>`;
                    }
                }
                html += `<button type="button" class="page-btn" ${currentPage === totalPages ? 'disabled' : ''} data-page="${currentPage + 1}">Next</button>`;
                paginationControls.innerHTML = html;

                paginationControls.querySelectorAll('.page-btn:not([disabled])').forEach(btn => {
                    btn.onclick = () => {
                        const target = Number(btn.getAttribute('data-page'));
                        if (!isNaN(target)) renderPage(target);
                    };
                });
            }
        }

        if (typeof feather !== 'undefined') {
            try { feather.replace(); } catch { /* ignore */ }
        }
    }

    if (searchInput) {
        if (options.clearSearch !== false) {
            searchInput.value = '';
        }
        if (options.searchPlaceholder) {
            searchInput.placeholder = options.searchPlaceholder;
        }
        searchInput.oninput = (e) => {
            const q = (e.target.value || '').toLowerCase().trim();
            if (!q) {
                filteredRows = [...(rows || [])];
            } else {
                filteredRows = (rows || []).filter(r => {
                    const text = Array.isArray(r)
                        ? r.map(c => String(c).replace(/<[^>]*>?/gm, '')).join(' ').toLowerCase()
                        : JSON.stringify(r).toLowerCase();
                    return text.includes(q);
                });
            }
            renderPage(1);
        };
    }

    if (exportBtn) {
        exportBtn.onclick = () => {
            if (!filteredRows || filteredRows.length === 0) {
                showToast(`No ${unitName} to export.`, 'error');
                return;
            }
            const csvLines = [headers.map(csvCell).join(',')];
            filteredRows.forEach(r => {
                const rawCells = Array.isArray(r) ? r : Object.values(r);
                csvLines.push(rawCells.map(csvCell).join(','));
            });
            const blob = new Blob([csvLines.join('\n')], { type: 'text/csv;charset=utf-8;' });
            const url  = URL.createObjectURL(blob);
            const a    = document.createElement('a');
            a.href     = url;
            a.download = `${options.reportFileName || 'Customer_360_Report'}_${new Date().toISOString().split('T')[0]}.csv`;
            a.click();
            setTimeout(() => URL.revokeObjectURL(url), 1000);
        };
    }

    if (printBtn) {
        printBtn.onclick = () => window.print();
    }

    renderPage(1);
}

// ============================================================================
// STATUS & BADGE HELPERS
// ============================================================================
function renderStatusPill(rawStatus) {
    const val  = String(rawStatus || '').trim();
    const norm = val.toLowerCase();
    let cls = 'status-pending';
    if (norm === 'completed' || norm === 'paid' || norm === 'active') cls = 'status-completed';
    else if (norm === 'cancelled' || norm === 'canceled' || norm === 'refunded') cls = 'status-cancelled';
    else if (norm === 'no-show' || norm === 'noshow' || norm === 'no_show' || norm === 'partially refunded' || norm === 'partially_refunded') cls = 'status-noshow';
    else if (norm === 'confirmed' || norm === 'booked') cls = 'status-confirmed';
    return `<span class="status-pill ${cls}">${escHtml(val || '—')}</span>`;
}

function tagStyleFor(rawTag) {
    const norm = String(rawTag || '').toLowerCase();
    if (norm.includes('vip')) return { bg: '#fef3c7', color: '#92400e', label: 'VIP' };
    if (norm === 'new') return { bg: '#dcfce7', color: '#166534', label: 'New' };
    if (norm === 'regular') return { bg: '#dbeafe', color: '#1e40af', label: 'Regular' };
    const label = rawTag ? String(rawTag).trim() : 'Regular';
    return { bg: '#f1f5f9', color: '#475569', label };
}

function formatDiscountCell(amount, name) {
    const val = Number(amount || 0);
    if (val <= 0) return '—';
    const label = name ? ` (${escHtml(name)})` : '';
    return `<span style="color:#e11d48;font-weight:600;">-${fmtINR(val)}${label}</span>`;
}

// ============================================================================
// SUB-REPORT 2: CUSTOMER 360° INSIGHTS CONTROLLER
// ============================================================================
async function renderCustInsights(data, supabase) {
    console.log('[customers.js] Initializing Sub-Report 2: Customer 360° Insights');

    const companyId   = resolveCompanyId();
    const filterStart = document.getElementById('filterStartDate');
    const filterEnd   = document.getElementById('filterEndDate');
    const btnApply    = document.getElementById('btnApplyFilters');

    const urlParams = new URLSearchParams(window.location.search);
    let targetCustomerId = urlParams.get('customerId') || null;
    let activeTab = 'bookings';

    // 1. Hide charts grid (.charts-grid) & destroy any Chart.js instances
    trendChartInstance = destroyChart(trendChartInstance);
    distChartInstance  = destroyChart(distChartInstance);
    const chartsGrid = document.querySelector('.charts-grid');
    if (chartsGrid) chartsGrid.style.display = 'none';

    // Remove legacy overview tab bar & any old staff filter pill
    const oldOverviewTabs = document.getElementById('custOverviewTabsBar');
    if (oldOverviewTabs) oldOverviewTabs.remove();
    const oldStaffPill = document.getElementById('custStaffFilterPill');
    if (oldStaffPill) oldStaffPill.remove();

    // 2. Hide local #branchFilterPill (rely on global header branch switcher only)
    const branchPill = document.getElementById('branchFilterPill');
    if (branchPill) branchPill.style.display = 'none';

    // 3. Ensure Top Customer Search & Dossier container above KPI row
    let topWrap = document.getElementById('custInsightsTopWrap');
    if (!topWrap) {
        topWrap = document.createElement('div');
        topWrap.id = 'custInsightsTopWrap';
        topWrap.className = 'cust-insights-top-wrap';
        const kpiRow = document.getElementById('kpiRow');
        if (kpiRow && kpiRow.parentElement) {
            kpiRow.parentElement.insertBefore(topWrap, kpiRow);
        }
    }

    const clearKPIsToPlaceholder = () => {
        updateKPIs(
            { label: 'Total Spent',              value: '—', sub: 'Bookings ₹0 • POS ₹0 • Memberships ₹0' },
            { label: 'Bookings Revenue',         value: '—', sub: '0 completed • 0 cancelled • 0 no-show' },
            { label: 'Product Sales Revenue',    value: '—', sub: '0 units bought • 0 units returned' },
            { label: 'Membership Sales Revenue', value: '—', sub: '0 purchased • 0 cancelled' },
            { label: 'Discounts & Refunds',      value: '—', sub: 'Disc. ₹0 • Ref. ₹0' }
        );
    };

    const renderDossierAndSearch = (profile, kpis, crmDirectory) => {
        const name    = profile.customer_name || 'Customer';
        const initial = escHtml(name.charAt(0).toUpperCase());
        const tagCfg  = tagStyleFor(profile.tags);
        const disc    = Number(kpis.discounts_given || 0);
        const ref     = Number(kpis.refunds_given || 0);

        topWrap.innerHTML = `
            <div class="cust-search-bar-wrap">
                <div class="cust-search-input-box">
                    <i data-feather="search"></i>
                    <input type="text" id="custProfileSearchInput" placeholder="Search customer by name, phone, or email to switch 360° profile..." autocomplete="off">
                </div>
                <div class="cust-search-dropdown" id="custSearchDropdown"></div>
            </div>

            <div class="cust-profile-dossier">
                <div class="cust-dossier-left">
                    <div class="cust-dossier-avatar">${initial}</div>
                    <div>
                        <h3 class="cust-dossier-name">${escHtml(name)}</h3>
                        <div class="cust-dossier-meta">
                            <span><i data-feather="phone" style="width:12px;height:12px;"></i> ${escHtml(profile.customer_phone || '—')}</span>
                            <span><i data-feather="mail" style="width:12px;height:12px;"></i> ${escHtml(profile.customer_email || '—')}</span>
                            <span><i data-feather="calendar" style="width:12px;height:12px;"></i> DOB: ${escHtml(profile.dob_formatted || 'Not Specified')}</span>
                            <span><i data-feather="clock" style="width:12px;height:12px;"></i> Member Since: ${escHtml(profile.joined || '—')}</span>
                        </div>
                    </div>
                </div>
                <div class="cust-dossier-right">
                    <span class="status-pill" style="background:${tagCfg.bg};color:${tagCfg.color};font-size:0.8rem;padding:4px 14px;">
                        ${escHtml(tagCfg.label)} Client
                    </span>
                    <span class="badge-discounts-used">
                        <i data-feather="tag"></i> Discounts: ${fmtINR(disc)} • Refunds: ${fmtINR(ref)}
                    </span>
                </div>
            </div>
        `;

        if (typeof feather !== 'undefined') {
            try { feather.replace(); } catch { /* ignore */ }
        }

        const searchInput = document.getElementById('custProfileSearchInput');
        const dropdown    = document.getElementById('custSearchDropdown');

        if (searchInput && dropdown) {
            searchInput.addEventListener('input', (e) => {
                const q = e.target.value.trim().toLowerCase();
                if (!q) {
                    dropdown.style.display = 'none';
                    return;
                }

                const matches = (crmDirectory || []).filter(c =>
                    (c.customer_name || '').toLowerCase().includes(q) ||
                    (c.customer_phone || '').toLowerCase().includes(q) ||
                    (c.customer_email || '').toLowerCase().includes(q)
                );

                if (matches.length === 0) {
                    dropdown.innerHTML = `<div style="padding:12px 16px;color:#94a3b8;font-size:0.85rem;">No customer matches found for "${escHtml(q)}"</div>`;
                    dropdown.style.display = 'block';
                    return;
                }

                dropdown.innerHTML = matches.slice(0, 10).map(c => {
                    const cName = c.customer_name || 'Customer';
                    const cTag  = tagStyleFor(c.tags);
                    return `
                        <div class="cust-search-item" data-id="${escHtml(c.customer_id)}">
                            <div class="cust-search-left">
                                <div class="cust-avatar-circle">${escHtml(cName.charAt(0).toUpperCase())}</div>
                                <div class="cust-info-text">
                                    <strong>${escHtml(cName)} <span style="display:inline-block;margin-left:4px;padding:1px 8px;border-radius:10px;font-size:0.7rem;font-weight:700;background:${cTag.bg};color:${cTag.color};">${escHtml(cTag.label)}</span></strong>
                                    <span>${escHtml(c.customer_phone || '—')} • ${escHtml(c.customer_email || '—')}</span>
                                </div>
                            </div>
                        </div>
                    `;
                }).join('');
                dropdown.style.display = 'block';

                dropdown.querySelectorAll('.cust-search-item').forEach(item => {
                    item.addEventListener('click', () => {
                        const selId = item.getAttribute('data-id');
                        if (!selId) return;
                        targetCustomerId = selId;
                        try {
                            const newUrl = new URL(window.location.href);
                            newUrl.searchParams.set('customerId', selId);
                            window.history.pushState({}, '', newUrl);
                        } catch { /* ignore */ }
                        dropdown.style.display = 'none';
                        searchInput.value = '';
                        loadCustomerProfile(selId);
                    });
                });
            });
        }
    };

    if (!document.__cust360OutsideClickBound) {
        document.__cust360OutsideClickBound = true;
        document.addEventListener('click', (ev) => {
            const wrap = document.getElementById('custInsightsTopWrap');
            const dd   = document.getElementById('custSearchDropdown');
            if (wrap && dd && !wrap.contains(ev.target)) {
                dd.style.display = 'none';
            }
        });
    }

    const renderActivityTabs = (profile, ledger, errorState = null) => {
        const tableContainer = document.querySelector('.data-table-container');
        if (!tableContainer) return;

        let tabBar = document.getElementById('custInsightsTabsBar');
        if (!tabBar) {
            tabBar = document.createElement('div');
            tabBar.id = 'custInsightsTabsBar';
            tabBar.className = 'report-tabs-bar';
            const topBar = tableContainer.querySelector('.table-top-bar');
            if (topBar) {
                topBar.insertAdjacentElement('afterend', tabBar);
            }
        }

        const custName       = profile?.customer_name || 'Customer';
        const rawBookings    = ledger?.bookings    || [];
        const rawProducts    = ledger?.products    || [];
        const rawMemberships = ledger?.memberships || [];

        tabBar.innerHTML = `
            <button type="button" class="report-tab-btn ${activeTab === 'bookings' ? 'active' : ''}" data-tab="bookings">
                Bookings <span class="tab-badge">${fmtN(rawBookings.length)}</span>
            </button>
            <button type="button" class="report-tab-btn ${activeTab === 'products' ? 'active' : ''}" data-tab="products">
                Product Sales <span class="tab-badge">${fmtN(rawProducts.length)}</span>
            </button>
            <button type="button" class="report-tab-btn ${activeTab === 'memberships' ? 'active' : ''}" data-tab="memberships">
                Memberships <span class="tab-badge">${fmtN(rawMemberships.length)}</span>
            </button>
        `;

        const safeSlug = custName.replace(/\s+/g, '_');

        const tabConfigs = {
            bookings: {
                title: `${custName} — Bookings`,
                headers: ['Customer Name', 'Date & Time', 'Service(s)', 'Staff', 'Price', 'Discount', 'Final Amount', 'Booking Status', 'Payment Status'],
                unitName: 'bookings',
                reportFileName: `${safeSlug}_Bookings`,
                rows: rawBookings.map(b => [
                    `<strong>${escHtml(b.customer_name || custName)}</strong>`,
                    escHtml(b.datetime || '—'),
                    `<span style="font-weight:500;color:#1e293b;">${escHtml(b.services || '—')}</span>`,
                    escHtml(b.staff || '—'),
                    fmtINR(b.price),
                    formatDiscountCell(b.discount, b.discount_name),
                    `<strong>${fmtINR(b.final_amount)}</strong>`,
                    renderStatusPill(b.booking_status),
                    renderStatusPill(b.payment_status),
                ]),
            },
            products: {
                title: `${custName} — Product Sales`,
                headers: ['Customer Name', 'Date & Time', 'Products', 'Qty', 'Staff', 'Price', 'Discount', 'Final Amount', 'Payment Status'],
                unitName: 'product sales',
                reportFileName: `${safeSlug}_Product_Sales`,
                rows: rawProducts.map(p => [
                    `<strong>${escHtml(p.customer_name || custName)}</strong>`,
                    escHtml(p.datetime || '—'),
                    `<span style="font-weight:500;color:#1e293b;">${escHtml(p.products || '—')}</span>`,
                    `<strong>${fmtN(p.qty)}</strong>`,
                    escHtml(p.staff || '—'),
                    fmtINR(p.price),
                    formatDiscountCell(p.discount, p.discount_name),
                    `<strong>${fmtINR(p.final_amount)}</strong>`,
                    renderStatusPill(p.payment_status),
                ]),
            },
            memberships: {
                title: `${custName} — Memberships`,
                headers: ['Customer Name', 'Date & Time', 'Membership Name', 'Duration', 'Staff', 'Price', 'Discount', 'Final Amount', 'Payment Status'],
                unitName: 'memberships',
                reportFileName: `${safeSlug}_Memberships`,
                rows: rawMemberships.map(m => [
                    `<strong>${escHtml(m.customer_name || custName)}</strong>`,
                    escHtml(m.datetime || '—'),
                    `<span style="font-weight:500;color:#1e293b;">${escHtml(m.membership_name || '—')}</span>`,
                    escHtml(m.duration || '—'),
                    escHtml(m.staff || '—'),
                    fmtINR(m.price),
                    formatDiscountCell(m.discount, m.discount_name),
                    `<strong>${fmtINR(m.final_amount)}</strong>`,
                    renderStatusPill(m.payment_status),
                ]),
            },
        };

        const activateTab = (tabKey) => {
            activeTab = tabConfigs[tabKey] ? tabKey : 'bookings';
            tabBar.querySelectorAll('.report-tab-btn').forEach(btn => {
                btn.classList.toggle('active', btn.getAttribute('data-tab') === activeTab);
            });

            const cfg = tabConfigs[activeTab];
            const titleEl = document.getElementById('tableTitleText');
            if (titleEl) titleEl.textContent = cfg.title;

            setupReportTable(cfg.headers, cfg.rows, {
                unitName: cfg.unitName,
                reportFileName: cfg.reportFileName,
                searchPlaceholder: 'Search within selected tab...',
                pageSize: 10,
                isError: Boolean(errorState),
                errorMessage: errorState || '',
            });
        };

        tabBar.querySelectorAll('.report-tab-btn').forEach(btn => {
            btn.addEventListener('click', () => activateTab(btn.getAttribute('data-tab')));
        });

        activateTab(activeTab);
    };

    const loadCustomerProfile = async (customerIdToLoad, allowAutoFallback = true) => {
        const start = filterStart ? filterStart.value : null;
        const end   = filterEnd   ? filterEnd.value   : null;
        const bid   = resolveBranchId();

        if (!companyId) {
            clearKPIsToPlaceholder();
            renderDossierAndSearch(
                { customer_name: 'Session Unavailable', customer_phone: '—', customer_email: '—', dob_formatted: '—', joined: '—', tags: '' },
                { discounts_given: 0, refunds_given: 0 },
                []
            );
            renderActivityTabs({ customer_name: 'Customer' }, { bookings: [], products: [], memberships: [] }, 'No active company session found. Please sign in again.');
            return null;
        }

        updateKPIs(
            { label: 'Total Spent',              value: 'Loading...' },
            { label: 'Bookings Revenue',         value: 'Loading...' },
            { label: 'Product Sales Revenue',    value: 'Loading...' },
            { label: 'Membership Sales Revenue', value: 'Loading...' },
            { label: 'Discounts & Refunds',      value: 'Loading...' }
        );

        try {
            const report = await callCustomer360Rpc(supabase, companyId, customerIdToLoad, bid, start, end);
            const crmDirectory = Array.isArray(report.crm_directory) ? report.crm_directory : [];

            // Auto-select first customer in directory when ?customerId= is omitted
            if ((!customerIdToLoad || !report.profile) && crmDirectory.length > 0 && allowAutoFallback) {
                targetCustomerId = crmDirectory[0].customer_id;
                try {
                    const newUrl = new URL(window.location.href);
                    newUrl.searchParams.set('customerId', targetCustomerId);
                    window.history.replaceState({}, '', newUrl);
                } catch { /* ignore */ }
                return await loadCustomerProfile(targetCustomerId, false);
            }

            if (!report.profile) {
                clearKPIsToPlaceholder();
                const emptyProfile = {
                    customer_name: 'No Active Customers Found',
                    customer_phone: '—',
                    customer_email: '—',
                    dob_formatted: '—',
                    joined: '—',
                    tags: '',
                };
                renderDossierAndSearch(emptyProfile, { discounts_given: 0, refunds_given: 0 }, crmDirectory);
                renderActivityTabs(emptyProfile, { bookings: [], products: [], memberships: [] });
                return report;
            }

            targetCustomerId = report.profile.customer_id || customerIdToLoad;
            const k          = report.spend_kpis || {};
            const ledger     = report.ledger     || { bookings: [], products: [], memberships: [] };

            renderDossierAndSearch(report.profile, k, crmDirectory);

            updateKPIs(
                {
                    label: 'Total Spent',
                    value: fmtINR(k.total_spent),
                    subHtml: `<span>Bookings <strong>${fmtINR(k.net_bookings_revenue)}</strong> • POS <strong>${fmtINR(k.net_pos_revenue)}</strong> • Memberships <strong>${fmtINR(k.net_membership_revenue)}</strong></span>`,
                },
                {
                    label: 'Bookings Revenue',
                    value: fmtINR(k.net_bookings_revenue),
                    subHtml: `<span><strong style="color:#15803d;">${fmtN(k.completed_bookings)} completed</strong> • <strong style="color:#b91c1c;">${fmtN(k.cancelled_bookings)} cancelled</strong> • <strong style="color:#b45309;">${fmtN(k.noshow_bookings)} no-show</strong></span>`,
                },
                {
                    label: 'Product Sales Revenue',
                    value: fmtINR(k.net_pos_revenue),
                    subHtml: `<span><strong style="color:#1d4ed8;">${fmtN(k.units_bought)} units bought</strong> • <strong style="color:#b91c1c;">${fmtN(k.units_returned)} units returned</strong></span>`,
                },
                {
                    label: 'Membership Sales Revenue',
                    value: fmtINR(k.net_membership_revenue),
                    subHtml: `<span><strong style="color:#7c3aed;">${fmtN(k.memberships_purchases)} purchased</strong> • <strong>${fmtN(k.memberships_cancelled)} cancelled</strong></span>`,
                },
                {
                    label: 'Discounts & Refunds',
                    value: fmtINR(k.discounts_and_refunds),
                    subHtml: `<span><strong style="color:#d97706;">Disc. ${fmtINR(k.discounts_given)}</strong> • <strong style="color:#e11d48;">Ref. ${fmtINR(k.refunds_given)}</strong></span>`,
                }
            );

            // Keep charts destroyed & hidden
            trendChartInstance = destroyChart(trendChartInstance);
            distChartInstance  = destroyChart(distChartInstance);
            const g = document.querySelector('.charts-grid');
            if (g) g.style.display = 'none';

            renderActivityTabs(report.profile, ledger);
            return report;
        } catch (err) {
            // If deep-linked customer was invalid/deleted in company, gracefully fall back to first customer once
            if (customerIdToLoad && allowAutoFallback) {
                try {
                    const fallbackCheck = await callCustomer360Rpc(supabase, companyId, null, bid, start, end);
                    const dir = Array.isArray(fallbackCheck.crm_directory) ? fallbackCheck.crm_directory : [];
                    if (dir.length > 0 && dir[0].customer_id !== customerIdToLoad) {
                        targetCustomerId = dir[0].customer_id;
                        try {
                            const newUrl = new URL(window.location.href);
                            newUrl.searchParams.set('customerId', targetCustomerId);
                            window.history.replaceState({}, '', newUrl);
                        } catch { /* ignore */ }
                        return await loadCustomerProfile(targetCustomerId, false);
                    }
                } catch { /* preserve primary error handling below */ }
            }

            console.error('[customers.js] Error loading Customer 360:', err);
            showToast(err?.message || 'Failed to load Customer 360 report.', 'error');
            clearKPIsToPlaceholder();
            const errProfile = {
                customer_name: 'Unable to Load Customer Profile',
                customer_phone: '—',
                customer_email: 'Please retry or check permissions',
                dob_formatted: '—',
                joined: '—',
                tags: '',
            };
            renderDossierAndSearch(errProfile, { discounts_given: 0, refunds_given: 0 }, []);
            renderActivityTabs(
                { customer_name: 'Customer' },
                { bookings: [], products: [], memberships: [] },
                err?.message || 'Unable to load Customer 360 report.'
            );
            return null;
        }
    };

    if (btnApply) {
        btnApply.onclick = () => loadCustomerProfile(targetCustomerId);
    }

    if (!window.__cust360BranchListenersBound) {
        window.__cust360BranchListenersBound = true;
        window.addEventListener('branchChanged', () => loadCustomerProfile(targetCustomerId));
        window.addEventListener('branch:changed', () => loadCustomerProfile(targetCustomerId));
    }

    await loadCustomerProfile(targetCustomerId);
}

// ============================================================================
// SHARED MODULE DISPATCHER
// ============================================================================
const handlers = {
    'cust-insights': renderCustInsights,
};

export async function render(data, supabase, type = data?.type) {
    const handler = handlers[type];
    if (handler) {
        return await handler(data, supabase);
    }
    updateTable(data.headers, data.rows || []);
}
