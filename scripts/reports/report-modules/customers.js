// scripts/reports/report-modules/customers.js
// Sub-Report 2: Customer 360° Insights (Frontend Dummy-Data Prototype)
// Features:
//   - One selected customer at a time (search CRM bar + Customer Dossier header)
//   - Filters: Date Filter (report-detail modal) + Staff Filter (All Staff / specific staff)
//   - Local branch pill & charts grid (.charts-grid) hidden per design spec
//   - 5 Stat Cards (Total Spent, Bookings Revenue, Product Sales Revenue, Membership Sales Revenue, Discounts & Refunds)
//   - 3 Ledger Tabs (Bookings, Product Sales, Memberships) with exact 9 columns each

import { formatCurrency, updateKPIs, updateTable } from './shared.js';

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

function csvCell(val) {
    const plain = String(val ?? '').replace(/<[^>]*>?/gm, '').replace(/\s+/g, ' ').trim();
    const safe  = /^[=+\-@\t\r]/.test(plain) ? `'${plain}` : plain;
    return `"${safe.replace(/"/g, '""')}"`;
}

// Relative date helpers so dummy records remain visible under Today / Last 7 / Last 30 / Last 6M presets
const MONTHS_SHORT = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

function isoDaysAgo(days) {
    const d = new Date();
    d.setDate(d.getDate() - days);
    return new Date(d.getTime() - d.getTimezoneOffset() * 60000).toISOString().split('T')[0];
}

function fmtDateDisplay(isoDate, timeStr = '') {
    if (!isoDate || !/^\d{4}-\d{2}-\d{2}$/.test(isoDate)) return isoDate || '—';
    const [y, m, day] = isoDate.split('-');
    const base = `${day} ${MONTHS_SHORT[Number(m) - 1] || m} ${y}`;
    return timeStr ? `${base}, ${timeStr}` : base;
}

// ============================================================================
// REALISTIC DUMMY DATASET (Frontend Prototype Prior to Backend Wiring)
// ============================================================================
function buildDummyCustomers() {
    return [
        {
            id: 'ca92bacf-c52c-4a29-8e1f-644a01db4e67',
            name: 'Savitri',
            phone: '8897549538',
            email: 'savitri@example.com',
            dob: '14 May 1994',
            joined: '09 Nov 2026',
            tag: 'VIP',
            status: 'active',
            bookings: [
                { date: isoDaysAgo(1),  time: '10:30 AM', service: 'Keratin Spa & Styling', staff: 'Shankar',       price: 2600, discount: 400,  final_amount: 2200, booking_status: 'Completed', payment_status: 'Paid' },
                { date: isoDaysAgo(3),  time: '02:00 PM', service: 'Global Hair Color',     staff: 'Viswanadh',     price: 3200, discount: 300,  final_amount: 2900, booking_status: 'Completed', payment_status: 'Paid' },
                { date: isoDaysAgo(6),  time: '11:15 AM', service: 'Bridal Glow Facial',    staff: 'Elena Rostova', price: 1800, discount: 200,  final_amount: 1600, booking_status: 'Completed', payment_status: 'Paid' },
                { date: isoDaysAgo(9),  time: '04:00 PM', service: 'Manicure & Pedicure',   staff: 'Elena Rostova', price: 1200, discount: 100,  final_amount: 1100, booking_status: 'Completed', payment_status: 'Paid' },
                { date: isoDaysAgo(12), time: '01:00 PM', service: 'Botox Hair Treatment',  staff: 'Shankar',       price: 1700, discount: 200,  final_amount: 1500, booking_status: 'Completed', payment_status: 'Paid' },
                { date: isoDaysAgo(14), time: '05:30 PM', service: 'Root Touch-Up',         staff: 'Viswanadh',     price: 1100, discount: 0,    final_amount: 1100, booking_status: 'Completed', payment_status: 'Paid' },
                { date: isoDaysAgo(16), time: '12:00 PM', service: 'De-Tan & Cleanup',      staff: 'Elena Rostova', price: 950,  discount: 50,   final_amount: 900,  booking_status: 'Completed', payment_status: 'Paid' },
                { date: isoDaysAgo(19), time: '03:15 PM', service: 'Deep Conditioning',     staff: 'Shankar',       price: 900,  discount: 0,    final_amount: 900,  booking_status: 'Completed', payment_status: 'Paid' },
                { date: isoDaysAgo(22), time: '06:00 PM', service: 'Party Hair Styling',    staff: 'Viswanadh',     price: 1400, discount: 150,  final_amount: 1250, booking_status: 'Completed', payment_status: 'Paid' },
                { date: isoDaysAgo(26), time: '10:00 AM', service: 'Classic Haircut',       staff: 'Shankar',       price: 800,  discount: 0,    final_amount: 800,  booking_status: 'Completed', payment_status: 'Paid' },
                { date: isoDaysAgo(5),  time: '04:30 PM', service: 'Hydra Facial Session',  staff: 'Elena Rostova', price: 1500, discount: 0,    final_amount: 0,    booking_status: 'Cancelled', payment_status: 'Unpaid' },
                { date: isoDaysAgo(20), time: '11:00 AM', service: 'Scalp Detox Ritual',    staff: 'Viswanadh',     price: 500,  discount: 0,    final_amount: 500,  booking_status: 'Cancelled', payment_status: 'Refunded' },
                { date: isoDaysAgo(24), time: '02:45 PM', service: 'Eyebrow & Threading',   staff: 'Elena Rostova', price: 300,  discount: 0,    final_amount: 0,    booking_status: 'No-Show',   payment_status: 'Unpaid' },
            ],
            products: [
                { date: isoDaysAgo(2),  time: '11:45 AM', products: 'Moroccanoil Serum, Silk Mask',     qty: 8,  staff: 'Shankar',       price: 3600, discount: 200, final_amount: 3400, payment_status: 'Paid' },
                { date: isoDaysAgo(8),  time: '03:10 PM', products: 'Kerastase Repair Shampoo (3x)',     qty: 6,  staff: 'Viswanadh',     price: 2700, discount: 100, final_amount: 2600, payment_status: 'Paid' },
                { date: isoDaysAgo(15), time: '05:20 PM', products: 'Vitamin C Glow Kit, Sunscreen',     qty: 6,  staff: 'Elena Rostova', price: 2400, discount: 0,   final_amount: 2400, payment_status: 'Paid' },
                { date: isoDaysAgo(18), time: '01:05 PM', products: 'Argan Leave-In Conditioner (Ret.)', qty: 12, staff: 'Shankar',       price: 300,  discount: 0,   final_amount: 300,  payment_status: 'Refunded' },
            ],
            memberships: [
                { date: isoDaysAgo(4),  time: '01:20 PM', name: 'Platinum Luxe Annual', duration: '12 Months', staff: 'Shankar',   price: 6300, discount: 300, final_amount: 6000, status: 'Active', payment_status: 'Paid' },
                { date: isoDaysAgo(21), time: '12:30 PM', name: 'Salon Glow Quarterly', duration: '3 Months',  staff: 'Viswanadh', price: 2500, discount: 0,   final_amount: 2500, status: 'Active', payment_status: 'Paid' },
            ],
        },
        {
            id: '64bfa5ec-2236-4f45-9a25-8813374b186a',
            name: 'sireesha viswanadh',
            phone: '9876543210',
            email: 'viswanath.ede@gmail.com',
            dob: '21 Jul 1991',
            joined: '09 Nov 2026',
            tag: 'Regular',
            status: 'active',
            bookings: [
                { date: isoDaysAgo(2),  time: '11:00 AM', service: 'Layer Haircut & Wash',  staff: 'Shankar',       price: 1200, discount: 100, final_amount: 1100, booking_status: 'Completed', payment_status: 'Paid' },
                { date: isoDaysAgo(11), time: '04:15 PM', service: 'Gold Clean-Up',          staff: 'Elena Rostova', price: 1500, discount: 150, final_amount: 1350, booking_status: 'Completed', payment_status: 'Paid' },
                { date: isoDaysAgo(25), time: '12:45 PM', service: 'Hair Spa & Trim',        staff: 'Viswanadh',     price: 1800, discount: 0,   final_amount: 0,    booking_status: 'Cancelled', payment_status: 'Unpaid' },
            ],
            products: [
                { date: isoDaysAgo(2),  time: '11:30 AM', products: 'Nourishing Hair Cream', qty: 2, staff: 'Shankar',   price: 950, discount: 50, final_amount: 900, payment_status: 'Paid' },
                { date: isoDaysAgo(13), time: '06:00 PM', products: 'Travel Mist Bottle',    qty: 1, staff: 'Viswanadh', price: 450, discount: 0,  final_amount: 450, payment_status: 'Refunded' },
            ],
            memberships: [
                { date: isoDaysAgo(10), time: '03:00 PM', name: 'Silver Care Plan', duration: '6 Months', staff: 'Elena Rostova', price: 3500, discount: 250, final_amount: 3250, status: 'Cancelled', payment_status: 'Refunded' },
            ],
        },
        {
            id: '64c741fc-0886-4288-8d70-04862857a6d0',
            name: 'Asha Mehta',
            phone: '8877665544',
            email: 'asha.mehta@example.com',
            dob: '03 Feb 1996',
            joined: '13 Nov 2026',
            tag: 'VIP',
            status: 'active',
            bookings: [
                { date: isoDaysAgo(0),  time: '09:45 AM', service: 'Silk Press & Gloss',    staff: 'Shankar',       price: 2200, discount: 200, final_amount: 2000, booking_status: 'Completed', payment_status: 'Paid' },
                { date: isoDaysAgo(17), time: '02:30 PM', service: 'Aromatherapy Massage',  staff: 'Elena Rostova', price: 2000, discount: 0,   final_amount: 2000, booking_status: 'Completed', payment_status: 'Paid' },
                { date: isoDaysAgo(28), time: '05:00 PM', service: 'Waxing Full Arms',      staff: 'Elena Rostova', price: 650,  discount: 0,   final_amount: 0,    booking_status: 'No-Show',   payment_status: 'Unpaid' },
            ],
            products: [
                { date: isoDaysAgo(0), time: '10:15 AM', products: 'Heat Protectant Spray, Curl Gel', qty: 4, staff: 'Shankar', price: 1900, discount: 150, final_amount: 1750, payment_status: 'Paid' },
            ],
            memberships: [
                { date: isoDaysAgo(17), time: '03:15 PM', name: 'Gold Spa Club', duration: '6 Months', staff: 'Elena Rostova', price: 4200, discount: 200, final_amount: 4000, status: 'Active', payment_status: 'Paid' },
            ],
        },
    ];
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

        const startIdx = (currentPage - 1) * pageSize;
        const endIdx   = Math.min(startIdx + pageSize, total);
        const pageItems = filteredRows.slice(startIdx, endIdx);

        if (recordBadge) {
            recordBadge.textContent = `${total.toLocaleString('en-IN')} ${unitName}`;
        }

        if (!tbody) return;
        if (pageItems.length === 0) {
            tbody.innerHTML = `<tr><td colspan="${headers.length}" style="text-align:center;padding:2.5rem;color:#94a3b8;">No matching ${escHtml(unitName)} found for selected filters.</td></tr>`;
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
                paginationInfo.textContent = `Showing ${(startIdx + 1).toLocaleString('en-IN')} to ${endIdx.toLocaleString('en-IN')} of ${total.toLocaleString('en-IN')} ${unitName}`;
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
                alert(`No ${unitName} to export.`);
                return;
            }
            const csvLines = [headers.map(csvCell).join(',')];
            filteredRows.forEach(r => {
                const rawCells = Array.isArray(r) ? r : Object.values(r);
                csvLines.push(rawCells.map(csvCell).join(','));
            });
            const blob = new Blob([csvLines.join('\n')], { type: 'text/csv;charset=utf-8;' });
            const url = URL.createObjectURL(blob);
            const a = document.createElement('a');
            a.href = url;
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
    const val = String(rawStatus || '').trim();
    const norm = val.toLowerCase();
    let cls = 'status-pending';
    if (norm === 'completed' || norm === 'paid' || norm === 'active') cls = 'status-completed';
    else if (norm === 'cancelled' || norm === 'canceled' || norm === 'refunded') cls = 'status-cancelled';
    else if (norm === 'no-show' || norm === 'noshow' || norm === 'no_show') cls = 'status-noshow';
    else if (norm === 'confirmed' || norm === 'booked') cls = 'status-confirmed';
    return `<span class="status-pill ${cls}">${escHtml(val || '—')}</span>`;
}

// ============================================================================
// FILTER & METRICS COMPUTATION (DUMMY ENGINE)
// ============================================================================
function filterCustomerData(customer, { start, end, staff }) {
    const inDate  = (row) => (!start || row.date >= start) && (!end || row.date <= end);
    const byStaff = (row) => (!staff || staff === 'all' || row.staff === staff);

    const bookings    = (customer.bookings || []).filter(r => inDate(r) && byStaff(r));
    const products    = (customer.products || []).filter(r => inDate(r) && byStaff(r));
    const memberships = (customer.memberships || []).filter(r => inDate(r) && byStaff(r));

    // Card 2: Bookings metrics
    let bookingsRev = 0;
    let bkCompleted = 0;
    let bkCancelled = 0;
    let bkNoshow    = 0;
    let bkDisc      = 0;
    let bkRef       = 0;

    bookings.forEach(b => {
        const bs = b.booking_status.toLowerCase();
        const ps = b.payment_status.toLowerCase();
        if (bs === 'completed' && ps === 'paid') {
            bkCompleted++;
            bookingsRev += Number(b.final_amount || 0);
            bkDisc      += Number(b.discount || 0);
        } else if (bs === 'cancelled') {
            bkCancelled++;
        } else if (bs === 'no-show') {
            bkNoshow++;
        }
        if (ps === 'refunded') {
            bkRef += Math.abs(Number(b.final_amount || 0));
        }
    });

    // Card 3: Product Sales metrics
    let posPaidRev    = 0;
    let unitsBought   = 0;
    let unitsReturned = 0;
    let posDisc       = 0;
    let posRef        = 0;

    products.forEach(p => {
        const ps = p.payment_status.toLowerCase();
        if (ps === 'paid') {
            unitsBought += Number(p.qty || 0);
            posPaidRev  += Number(p.final_amount || 0);
            posDisc     += Number(p.discount || 0);
        } else if (ps === 'refunded') {
            unitsReturned += Number(p.qty || 0);
            posRef        += Math.abs(Number(p.final_amount || 0));
        }
    });
    const productsRev = Math.max(0, posPaidRev - posRef);

    // Card 4: Membership metrics
    let membershipsRev = 0;
    let memCount       = 0;
    let memCancelled   = 0;
    let memDisc        = 0;
    let memRef         = 0;

    memberships.forEach(m => {
        const st = m.status.toLowerCase();
        const ps = m.payment_status.toLowerCase();
        if (ps === 'paid') {
            memCount++;
            membershipsRev += Number(m.final_amount || 0);
            memDisc        += Number(m.discount || 0);
        }
        if (st === 'cancelled') {
            memCancelled++;
        }
        if (ps === 'refunded') {
            memRef += Math.abs(Number(m.final_amount || 0));
        }
    });

    const totalSpent      = bookingsRev + productsRev + membershipsRev;
    const totalDiscounts  = bkDisc + posDisc + memDisc;
    const totalRefunds    = bkRef + posRef + memRef;
    const discAndRefTotal = totalDiscounts + totalRefunds;

    return {
        bookings,
        products,
        memberships,
        metrics: {
            totalSpent,
            bookingsRev,
            productsRev,
            membershipsRev,
            bkCompleted,
            bkCancelled,
            bkNoshow,
            unitsBought,
            unitsReturned,
            memCount,
            memCancelled,
            totalDiscounts,
            totalRefunds,
            discAndRefTotal,
        },
    };
}

// ============================================================================
// SUB-REPORT 2: CUSTOMER 360° INSIGHTS CONTROLLER
// ============================================================================
async function renderCustInsights() {
    console.log('[customers.js] Initializing Sub-Report 2: Customer 360° Insights (Dummy Data Prototype)');

    const DUMMY_CUSTOMERS = buildDummyCustomers();
    const filterStart = document.getElementById('filterStartDate');
    const filterEnd   = document.getElementById('filterEndDate');
    const btnApply    = document.getElementById('btnApplyFilters');

    const urlParams = new URLSearchParams(window.location.search);
    let targetCustomerId = urlParams.get('customerId') || DUMMY_CUSTOMERS[0].id;
    let activeTab = 'bookings';

    // 1. Hide charts grid (.charts-grid) & destroy any Chart.js instances
    trendChartInstance = destroyChart(trendChartInstance);
    distChartInstance  = destroyChart(distChartInstance);
    const chartsGrid = document.querySelector('.charts-grid');
    if (chartsGrid) chartsGrid.style.display = 'none';

    // Remove legacy overview tab bar if present
    const oldOverviewTabs = document.getElementById('custOverviewTabsBar');
    if (oldOverviewTabs) oldOverviewTabs.remove();

    // 2. Hide local #branchFilterPill (rely on global header branch switcher only)
    const branchPill = document.getElementById('branchFilterPill');
    if (branchPill) branchPill.style.display = 'none';

    // 3. Inject Staff Filter pill cleanly into #headerRightActions (Date Filter + Staff Filter + Download)
    let staffSelect = document.getElementById('filterCustStaff');
    const headerActions = document.getElementById('headerRightActions');
    const dateContainer = document.getElementById('dateFilterDropdownContainer');
    if (headerActions && !staffSelect) {
        const staffPill = document.createElement('div');
        staffPill.className = 'report-filter-pill';
        staffPill.id = 'custStaffFilterPill';
        staffPill.title = 'Filter by Staff';
        staffPill.innerHTML = `
            <i data-feather="user-check" class="pill-icon"></i>
            <select id="filterCustStaff" class="pill-select" aria-label="Filter by Staff">
                <option value="all">All Staff</option>
            </select>
        `;
        if (dateContainer) {
            headerActions.insertBefore(staffPill, dateContainer.nextSibling);
        } else {
            headerActions.prepend(staffPill);
        }
        staffSelect = document.getElementById('filterCustStaff');
        if (typeof feather !== 'undefined') {
            try { feather.replace(); } catch { /* ignore */ }
        }
    }

    // 4. Create Top Customer Search & Dossier container above KPI row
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

    const resolveSelectedCustomer = () => {
        return DUMMY_CUSTOMERS.find(c => c.id === targetCustomerId) || DUMMY_CUSTOMERS[0];
    };

    const syncStaffFilterOptions = (customer) => {
        if (!staffSelect) return;
        const prev = staffSelect.value || 'all';
        const staffNames = Array.from(new Set([
            ...(customer.bookings || []).map(b => b.staff),
            ...(customer.products || []).map(p => p.staff),
            ...(customer.memberships || []).map(m => m.staff),
        ].filter(Boolean))).sort((a, b) => a.localeCompare(b));

        staffSelect.innerHTML = `<option value="all">All Staff</option>` +
            staffNames.map(s => `<option value="${escHtml(s)}">${escHtml(s)}</option>`).join('');
        staffSelect.value = staffNames.includes(prev) ? prev : 'all';
    };

    const renderDossierAndSearch = (customer, metrics) => {
        const initial = escHtml((customer.name || 'C').charAt(0).toUpperCase());
        const tagStyle = customer.tag === 'VIP'
            ? 'background:#fef3c7;color:#92400e;'
            : 'background:#dbeafe;color:#1e40af;';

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
                        <h3 class="cust-dossier-name">${escHtml(customer.name)}</h3>
                        <div class="cust-dossier-meta">
                            <span><i data-feather="phone" style="width:12px;height:12px;"></i> ${escHtml(customer.phone)}</span>
                            <span><i data-feather="mail" style="width:12px;height:12px;"></i> ${escHtml(customer.email)}</span>
                            <span><i data-feather="calendar" style="width:12px;height:12px;"></i> DOB: ${escHtml(customer.dob)}</span>
                            <span><i data-feather="clock" style="width:12px;height:12px;"></i> Member Since: ${escHtml(customer.joined)}</span>
                        </div>
                    </div>
                </div>
                <div class="cust-dossier-right">
                    <span class="status-pill" style="${tagStyle} font-size:0.8rem; padding:4px 14px;">
                        ${escHtml(customer.tag)} Client
                    </span>
                    <span class="badge-discounts-used">
                        <i data-feather="tag"></i> Discounts: ${formatCurrency(metrics.totalDiscounts)} • Refunds: ${formatCurrency(metrics.totalRefunds)}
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

                const matches = DUMMY_CUSTOMERS.filter(c =>
                    c.name.toLowerCase().includes(q) ||
                    c.phone.toLowerCase().includes(q) ||
                    c.email.toLowerCase().includes(q)
                );

                if (matches.length === 0) {
                    dropdown.innerHTML = `<div style="padding:12px 16px;color:#94a3b8;font-size:0.85rem;">No customer matches found for "${escHtml(q)}"</div>`;
                    dropdown.style.display = 'block';
                    return;
                }

                dropdown.innerHTML = matches.map(c => `
                    <div class="cust-search-item" data-id="${escHtml(c.id)}">
                        <div class="cust-search-left">
                            <div class="cust-avatar-circle">${escHtml(c.name.charAt(0).toUpperCase())}</div>
                            <div class="cust-info-text">
                                <strong>${escHtml(c.name)} <span style="display:inline-block;margin-left:4px;padding:1px 8px;border-radius:10px;font-size:0.7rem;font-weight:700;background:#e0e7ff;color:#3730a3;">${escHtml(c.tag)}</span></strong>
                                <span>${escHtml(c.phone)} • ${escHtml(c.email)}</span>
                            </div>
                        </div>
                    </div>
                `).join('');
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
                        syncStaffFilterOptions(resolveSelectedCustomer());
                        refreshView();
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

    const renderActivityTabs = (customer, filtered) => {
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

        const custName = customer.name || 'Customer';
        const rawBookings    = filtered.bookings || [];
        const rawProducts    = filtered.products || [];
        const rawMemberships = filtered.memberships || [];

        tabBar.innerHTML = `
            <button type="button" class="report-tab-btn ${activeTab === 'bookings' ? 'active' : ''}" data-tab="bookings">
                Bookings <span class="tab-badge">${rawBookings.length}</span>
            </button>
            <button type="button" class="report-tab-btn ${activeTab === 'products' ? 'active' : ''}" data-tab="products">
                Product Sales <span class="tab-badge">${rawProducts.length}</span>
            </button>
            <button type="button" class="report-tab-btn ${activeTab === 'memberships' ? 'active' : ''}" data-tab="memberships">
                Memberships <span class="tab-badge">${rawMemberships.length}</span>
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
                    `<strong>${escHtml(custName)}</strong>`,
                    escHtml(fmtDateDisplay(b.date, b.time)),
                    `<span style="font-weight:500;color:#1e293b;">${escHtml(b.service)}</span>`,
                    escHtml(b.staff),
                    formatCurrency(b.price),
                    b.discount > 0 ? `<span style="color:#e11d48;font-weight:600;">-${formatCurrency(b.discount)}</span>` : '—',
                    `<strong>${formatCurrency(b.final_amount)}</strong>`,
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
                    `<strong>${escHtml(custName)}</strong>`,
                    escHtml(fmtDateDisplay(p.date, p.time)),
                    `<span style="font-weight:500;color:#1e293b;">${escHtml(p.products)}</span>`,
                    `<strong>${p.qty}</strong>`,
                    escHtml(p.staff),
                    formatCurrency(p.price),
                    p.discount > 0 ? `<span style="color:#e11d48;font-weight:600;">-${formatCurrency(p.discount)}</span>` : '—',
                    `<strong>${formatCurrency(p.final_amount)}</strong>`,
                    renderStatusPill(p.payment_status),
                ]),
            },
            memberships: {
                title: `${custName} — Memberships`,
                headers: ['Customer Name', 'Date & Time', 'Membership Name', 'Duration', 'Staff', 'Price', 'Discount', 'Final Amount', 'Payment Status'],
                unitName: 'memberships',
                reportFileName: `${safeSlug}_Memberships`,
                rows: rawMemberships.map(m => [
                    `<strong>${escHtml(custName)}</strong>`,
                    escHtml(fmtDateDisplay(m.date, m.time)),
                    `<span style="font-weight:500;color:#1e293b;">${escHtml(m.name)}</span>`,
                    escHtml(m.duration),
                    escHtml(m.staff),
                    formatCurrency(m.price),
                    m.discount > 0 ? `<span style="color:#e11d48;font-weight:600;">-${formatCurrency(m.discount)}</span>` : '—',
                    `<strong>${formatCurrency(m.final_amount)}</strong>`,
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
            });
        };

        tabBar.querySelectorAll('.report-tab-btn').forEach(btn => {
            btn.addEventListener('click', () => activateTab(btn.getAttribute('data-tab')));
        });

        activateTab(activeTab);
    };

    const refreshView = () => {
        const customer = resolveSelectedCustomer();
        const start    = filterStart ? filterStart.value : isoDaysAgo(29);
        const end      = filterEnd   ? filterEnd.value   : isoDaysAgo(0);
        const staff    = staffSelect ? staffSelect.value : 'all';

        const filtered = filterCustomerData(customer, { start, end, staff });
        const m        = filtered.metrics;

        // Render top Search + Dossier
        renderDossierAndSearch(customer, m);

        // Render 5 Stat Cards
        updateKPIs(
            {
                label: 'Total Spent',
                value: formatCurrency(m.totalSpent),
                subHtml: `<span>Bookings <strong>${formatCurrency(m.bookingsRev)}</strong> • POS <strong>${formatCurrency(m.productsRev)}</strong> • Memberships <strong>${formatCurrency(m.membershipsRev)}</strong></span>`,
            },
            {
                label: 'Bookings Revenue',
                value: formatCurrency(m.bookingsRev),
                subHtml: `<span><strong style="color:#15803d;">${m.bkCompleted} completed</strong> • <strong style="color:#b91c1c;">${m.bkCancelled} cancelled</strong> • <strong style="color:#b45309;">${m.bkNoshow} no-show</strong></span>`,
            },
            {
                label: 'Product Sales Revenue',
                value: formatCurrency(m.productsRev),
                subHtml: `<span><strong style="color:#1d4ed8;">${m.unitsBought} units bought</strong> • <strong style="color:#b91c1c;">${m.unitsReturned} units returned</strong></span>`,
            },
            {
                label: 'Membership Sales Revenue',
                value: formatCurrency(m.membershipsRev),
                subHtml: `<span><strong style="color:#7c3aed;">${m.memCount} memberships</strong> • <strong>${m.memCancelled} cancelled</strong></span>`,
            },
            {
                label: 'Discounts & Refunds',
                value: formatCurrency(m.discAndRefTotal),
                subHtml: `<span><strong style="color:#d97706;">Disc. ${formatCurrency(m.totalDiscounts)}</strong> • <strong style="color:#e11d48;">Ref. ${formatCurrency(m.totalRefunds)}</strong></span>`,
            }
        );

        // Keep charts destroyed & hidden
        trendChartInstance = destroyChart(trendChartInstance);
        distChartInstance  = destroyChart(distChartInstance);
        const g = document.querySelector('.charts-grid');
        if (g) g.style.display = 'none';

        // Render 3 Activity Tabs
        renderActivityTabs(customer, filtered);
    };

    const selectedCust = resolveSelectedCustomer();
    syncStaffFilterOptions(selectedCust);

    if (staffSelect) {
        staffSelect.onchange = refreshView;
    }
    if (btnApply) {
        btnApply.onclick = refreshView;
    }

    refreshView();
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
