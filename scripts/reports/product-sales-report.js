// scripts/reports/product-sales-report.js
// Single-page Product Sales Report — Phase 1 Frontend UI Design.
// Live categories are fetched client-side from app.product_categories.
// Transaction rows currently use mock data for UI review until Phase 2 RPC integration.

import { supabase } from '../../lib/supabase.js';

// ─── Constants ────────────────────────────────────────────────────────────────
const PAGE_SIZE = 25;

const STATUS_STYLES = {
    paid:     { bg: '#dcfce7', color: '#166534' },
    refunded: { bg: '#fef3c7', color: '#b45309' },
};

const METHOD_STYLES = {
    upi:  { bg: '#ecfdf5', color: '#047857', border: '#a7f3d0' },
    card: { bg: '#eff6ff', color: '#1d4ed8', border: '#bfdbfe' },
    cash: { bg: '#fefce8', color: '#a16207', border: '#fef08a' },
};

const ACCENT = {
    indigo: '#6366f1',
    green:  '#10b981',
    red:    '#ef4444',
    amber:  '#f59e0b',
    sky:    '#0ea5e9',
    purple: '#8b5cf6',
};

const MONTHS_SHORT = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

// ─── State ────────────────────────────────────────────────────────────────────
let liveCategories     = [];    // Fetched from app.product_categories
let allRows            = [];    // Rows for active period (mock until Phase 2 RPC)
let filteredRows       = [];    // After category / status / staff / search filters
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

function statusPill(raw) {
    const key   = (raw || '').toLowerCase().trim();
    const cfg   = STATUS_STYLES[key] || { bg: '#f1f5f9', color: '#475569' };
    const label = key ? key.charAt(0).toUpperCase() + key.slice(1) : '—';
    return `<span class="status-pill" style="background:${cfg.bg};color:${cfg.color};">${escHtml(label)}</span>`;
}

function methodPill(raw) {
    const key   = (raw || '').toLowerCase().trim();
    const cfg   = METHOD_STYLES[key] || { bg: '#f1f5f9', color: '#475569', border: '#e2e8f0' };
    const label = key ? key.toUpperCase() : '—';
    return `<span class="method-pill" style="background:${cfg.bg};color:${cfg.color};border:1px solid ${cfg.border};">${escHtml(label)}</span>`;
}

function chipCell(val, deduplicate = false) {
    const arr = Array.isArray(val)
        ? val
        : (val && val !== '-' ? String(val).split(',') : []);
    let names = arr.map(s => String(s || '').trim()).filter(Boolean);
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

// ─── Live Product Categories Dropdown (client-side from app.product_categories) ─
async function loadCategoriesDropdown() {
    const sel       = document.getElementById('filterCategory');
    const companyId = resolveCompanyId();
    const branchId  = resolveBranchId();
    if (!sel || !companyId) return;

    const existing = sel.value || 'all';
    try {
        let query = supabase.schema('app')
            .from('product_categories')
            .select('category_id, category_name, status, branch_id')
            .eq('company_id', companyId);

        if (branchId) {
            query = query.eq('branch_id', branchId);
        }

        const { data, error } = await query;
        if (error) throw error;

        const names = new Set();
        (data || []).forEach(c => {
            const st   = (c.status || 'active').toLowerCase().trim();
            const name = (c.category_name || '').trim();
            if (st !== 'deleted' && name) names.add(name);
        });

        liveCategories = [...names].sort((a, b) => a.localeCompare(b));

        sel.innerHTML = '<option value="all">All Categories</option>' +
            liveCategories.map(name => `<option value="${escHtml(name)}">${escHtml(name)}</option>`).join('');

        sel.value = (existing !== 'all' && names.has(existing)) ? existing : 'all';
    } catch (err) {
        console.warn('[product-sales-report] Failed to load product_categories:', err);
        liveCategories = [];
    }
}

// ─── Staff Dropdown (client-side, built from row data) ───────────────────────
function populateStaffDropdown(rows) {
    const sel = document.getElementById('filterStaff');
    if (!sel) return;
    const names = new Set();
    rows.forEach(r => {
        (r.staff || '').split(',').forEach(n => {
            const t = n.trim();
            if (t && t !== '-' && t !== '—') names.add(t);
        });
    });
    const existing = sel.value;
    sel.innerHTML = '<option value="all">All Staff</option>' +
        [...names].sort().map(n => `<option value="${escHtml(n)}">${escHtml(n)}</option>`).join('');
    sel.value = (existing && existing !== 'all' && names.has(existing)) ? existing : 'all';
}

// ─── Fetch Data (Phase 1 Mock Data for UI Preview) ────────────────────────────
async function fetchData(companyId, branchId, startDate, endDate) {
    // ── PHASE 1 MOCK DATA (Frontend UI design preview) ───────────────────────
    // Phase 2 will wire this cleanly to the new hardened backend RPC.
    const catPool = liveCategories.length ? liveCategories : ['Hair care', 'skin care', 'Nail care'];
    const catalogByCat = {
        'Hair care': [
            { name: 'Set Wet', price: 199 },
            { name: 'Firm Hold', price: 288 },
            { name: 'Argan Serum', price: 650 },
        ],
        'skin care': [
            { name: 'Fox tale', price: 249 },
            { name: 'skin care combo', price: 399 },
            { name: 'Hydra Sunscreen', price: 499 },
        ],
        'Nail care': [
            { name: 'Cuticle Oil', price: 320 },
            { name: 'Gel Top Coat', price: 450 },
        ],
    };

    const staffs    = ['Test 1', 'Shankar', 'viswanadh', 'Meena D', 'Priya S'];
    const customers = ['Savitri', 'sireesha viswanadh', 'Shiva', 'Ananya R', 'Karthik M', 'Walk-in'];
    const methods   = ['cash', 'upi', 'upi', 'card'];
    const discNames = [
        { type: 'membership', name: 'Diamond', pct: 0.05 },
        { type: 'coupon',     name: 'SAVE10',  pct: 0.10 },
        { type: 'manual',     name: 'Loyalty', pct: 0.15 },
    ];

    const rows  = [];
    const start = new Date((startDate || toIso(new Date())) + 'T00:00:00');
    const end   = new Date((endDate   || toIso(new Date())) + 'T00:00:00');
    let d       = new Date(start);
    let idx     = 1;

    while (d <= end) {
        const dayIso  = toIso(d);
        const dayFmt  = fmtShortDate(dayIso);
        const count   = dayIso === endDate ? Math.max(2, Math.floor(Math.random() * 4)) : Math.floor(Math.random() * 3);

        for (let i = 0; i < count; i++) {
            const cat      = catPool[(idx + i) % catPool.length];
            const pool     = catalogByCat[cat] || [{ name: `${cat} Item`, price: 299 }];
            const item1    = pool[Math.floor(Math.random() * pool.length)];
            const multi    = Math.random() > 0.7 && pool.length > 1;
            const item2    = multi ? pool.find(p => p.name !== item1.name) : null;
            const prodList = item2 ? [item1.name, item2.name] : [item1.name];
            const catList  = item2 ? [cat, cat] : [cat];

            const qty      = (item2 ? 2 : 1) + (Math.random() > 0.75 ? 1 : 0);
            const gross    = item2
                ? item1.price + item2.price + (qty > 2 ? item1.price * (qty - 2) : 0)
                : item1.price * qty;
            const isRefund = idx % 7 === 0;
            const hasDisc  = !isRefund && Math.random() > 0.55;
            const discCfg  = hasDisc ? discNames[idx % discNames.length] : null;
            const discAmt  = discCfg ? Math.round(gross * discCfg.pct) : 0;
            const finalAmt = Math.max(0, gross - discAmt);

            const hh = 10 + Math.floor(Math.random() * 10);
            const mm = [0, 15, 30, 45][Math.floor(Math.random() * 4)];
            const ampm = hh >= 12 ? 'PM' : 'AM';
            const dh   = hh > 12 ? hh - 12 : hh;
            const time = `${String(dh).padStart(2, '0')}:${String(mm).padStart(2, '0')} ${ampm}`;

            rows.push({
                sale_id:        `sale-${String(idx++).padStart(4, '0')}`,
                date:           dayFmt,
                raw_date:       dayIso,
                time,
                customer:       customers[Math.floor(Math.random() * customers.length)],
                customer_id:    '',
                products:       prodList,
                categories:     catList,
                staff:          staffs[Math.floor(Math.random() * staffs.length)],
                qty,
                amount:         gross,
                discount:       discAmt,
                discount_name:  discCfg ? discCfg.name : '',
                final_amount:   finalAmt,
                payment_method: methods[Math.floor(Math.random() * methods.length)],
                payment_status: isRefund ? 'refunded' : 'paid',
            });
        }
        d.setDate(d.getDate() + 1);
    }

    return rows.sort((a, b) => (b.raw_date || '').localeCompare(a.raw_date || ''));
}

// ─── Adaptive KPI Cards (driven by Category filter) ───────────────────────────
function setCard(n, { label, value, sub = '', subHtml = '', color, isText = false }) {
    const lbl  = document.getElementById('kpiLabel' + n);
    const val  = document.getElementById('kpiVal'   + n);
    const sub_ = document.getElementById('kpiSub'   + n);
    if (lbl)  lbl.textContent  = label;
    if (val) {
        val.textContent = value;
        val.style.color = color || '#0f172a';
        val.classList.toggle('kpi-value-text', Boolean(isText));
    }
    if (sub_) {
        if (subHtml) sub_.innerHTML = subHtml;
        else sub_.textContent = sub;
    }

    const card = val?.closest('.kpi-card');
    if (card) card.style.borderLeft = `3px solid ${color || ACCENT.indigo}`;
}

function summarizeRows(rows) {
    const paidRows     = rows.filter(r => (r.payment_status || '').toLowerCase() === 'paid');
    const refundedRows = rows.filter(r => (r.payment_status || '').toLowerCase() === 'refunded');

    const grossUnits    = paidRows.reduce((s, r) => s + Number(r.qty || 0), 0);
    const returnedUnits = refundedRows.reduce((s, r) => s + Number(r.qty || 0), 0);
    const netUnits      = Math.max(0, grossUnits - returnedUnits);

    const grossAmount   = paidRows.reduce((s, r) => s + Number(r.amount || 0), 0);
    const totalDisc     = paidRows.reduce((s, r) => s + Number(r.discount || 0), 0);
    const totalRefunds  = refundedRows.reduce((s, r) => s + Number(r.final_amount || 0), 0);
    const paidFinal     = paidRows.reduce((s, r) => s + Number(r.final_amount || 0), 0);
    const netRevenue    = Math.max(0, paidFinal - totalRefunds);

    return {
        totalBills:    rows.length,
        paidCount:     paidRows.length,
        refundCount:   refundedRows.length,
        grossUnits,
        returnedUnits,
        netUnits,
        grossAmount,
        totalDisc,
        totalRefunds,
        netRevenue,
    };
}

function getUniqueProductsCount(rows) {
    const names = new Set();
    rows.forEach(r => {
        if ((r.payment_status || '').toLowerCase() !== 'paid') return;
        const prods = Array.isArray(r.products) ? r.products : [];
        prods.forEach(p => {
            const t = String(p || '').trim();
            if (t) names.add(t.toLowerCase());
        });
    });
    return names.size;
}

function getTopCategoryInRows(rows) {
    const unitsMap = new Map();
    const revMap   = new Map();

    rows.forEach(r => {
        const isRefund = (r.payment_status || '').toLowerCase() === 'refunded';
        const sign     = isRefund ? -1 : 1;
        const cats     = [...new Set(Array.isArray(r.categories) ? r.categories : [])].filter(Boolean);
        if (!cats.length) return;
        const perUnits = (Number(r.qty || 0) * sign) / cats.length;
        const perRev   = (Number(r.final_amount || 0) * sign) / cats.length;
        cats.forEach(c => {
            unitsMap.set(c, (unitsMap.get(c) || 0) + perUnits);
            revMap.set(c, (revMap.get(c) || 0) + perRev);
        });
    });

    let topName  = '—';
    let topUnits = 0;
    let topRev   = 0;
    unitsMap.forEach((u, name) => {
        const netU = Math.max(0, Math.round(u));
        const netR = Math.max(0, revMap.get(name) || 0);
        if (netU > topUnits || (netU === topUnits && netR > topRev)) {
            topName  = name;
            topUnits = netU;
            topRev   = netR;
        }
    });
    return { topName, topUnits, topRev };
}

function getTopProductInRows(rows) {
    const unitsMap = new Map();
    const revMap   = new Map();

    rows.forEach(r => {
        const isRefund = (r.payment_status || '').toLowerCase() === 'refunded';
        const sign     = isRefund ? -1 : 1;
        const prods    = Array.isArray(r.products) ? r.products : [];
        if (!prods.length) return;
        const perUnit  = (Number(r.qty || 1) * sign) / prods.length;
        const perRev   = (Number(r.final_amount || 0) * sign) / prods.length;
        prods.forEach(p => {
            unitsMap.set(p, (unitsMap.get(p) || 0) + perUnit);
            revMap.set(p, (revMap.get(p) || 0) + perRev);
        });
    });

    let topName  = '—';
    let topUnits = 0;
    let topRev   = 0;
    unitsMap.forEach((u, name) => {
        const netU = Math.max(0, Math.round(u));
        const netR = Math.max(0, revMap.get(name) || 0);
        if (netU > topUnits || (netU === topUnits && netR > topRev)) {
            topName  = name;
            topUnits = netU;
            topRev   = netR;
        }
    });
    return { topName, topUnits, topRev };
}

function updateKPIs() {
    const selectedCat = document.getElementById('filterCategory')?.value || 'all';
    const allStats    = summarizeRows(allRows);

    const subDot = '<span style="color:#cbd5e1;">•</span>';

    if (selectedCat === 'all') {
        const uniqueProducts = getUniqueProductsCount(allRows);
        const deductions     = allStats.totalDisc + allStats.totalRefunds;
        const topCat         = getTopCategoryInRows(allRows);
        const topProd        = getTopProductInRows(allRows);

        setCard(1, {
            label:   'Net Product Sales',
            value:   fmtINR(allStats.netRevenue),
            subHtml: `Gross sales: <strong style="color:#0f172a;">${fmtINR(allStats.grossAmount)}</strong>`,
            color:   ACCENT.green,
        });
        setCard(2, {
            label:   'Units Sold',
            value:   fmtN(allStats.netUnits),
            subHtml: `<strong style="color:#0284c7;">${fmtN(uniqueProducts)}</strong> unique product${uniqueProducts !== 1 ? 's' : ''}`,
            color:   ACCENT.sky,
        });
        setCard(3, {
            label:   'Discounts & Refunds',
            value:   fmtINR(deductions),
            subHtml: `<span style="color:#d97706;font-weight:700;">Disc: ${fmtINR(allStats.totalDisc)}</span> ${subDot} <span style="color:#dc2626;font-weight:700;">Ref: ${fmtINR(allStats.totalRefunds)}</span>`,
            color:   ACCENT.red,
        });
        setCard(4, {
            label:   'Top Selling Category',
            value:   topCat.topName,
            subHtml: topCat.topUnits > 0
                ? `<span style="color:#4f46e5;font-weight:700;">${fmtN(topCat.topUnits)} units sold</span> ${subDot} <span style="color:#059669;font-weight:700;">${fmtINR(topCat.topRev)} revenue</span>`
                : `<span style="color:#64748b;">0 units sold</span> ${subDot} <span style="color:#64748b;">₹0 revenue</span>`,
            color:   ACCENT.purple,
            isText:  true,
        });
        setCard(5, {
            label:   'Top Selling Product',
            value:   topProd.topName,
            subHtml: topProd.topUnits > 0
                ? `<span style="color:#4f46e5;font-weight:700;">${fmtN(topProd.topUnits)} units sold</span> ${subDot} <span style="color:#059669;font-weight:700;">${fmtINR(topProd.topRev)} revenue</span>`
                : `<span style="color:#64748b;">0 units sold</span> ${subDot} <span style="color:#64748b;">₹0 revenue</span>`,
            color:   ACCENT.amber,
            isText:  true,
        });
    } else {
        const catRows  = allRows.filter(r =>
            (Array.isArray(r.categories) ? r.categories : []).some(
                c => c.toLowerCase() === selectedCat.toLowerCase()
            )
        );
        const catStats      = summarizeRows(catRows);
        const catUnique     = getUniqueProductsCount(catRows);
        const catDeductions = catStats.totalDisc + catStats.totalRefunds;
        const topProd       = getTopProductInRows(catRows);
        const sharePct      = allStats.netRevenue > 0
            ? (catStats.netRevenue / allStats.netRevenue) * 100
            : 0;

        setCard(1, {
            label:   'Category Net Sales',
            value:   fmtINR(catStats.netRevenue),
            subHtml: `Gross sales: <strong style="color:#0f172a;">${fmtINR(catStats.grossAmount)}</strong>`,
            color:   ACCENT.green,
        });
        setCard(2, {
            label:   'Units Sold',
            value:   fmtN(catStats.netUnits),
            subHtml: `<strong style="color:#0284c7;">${fmtN(catUnique)}</strong> unique product${catUnique !== 1 ? 's' : ''} sold`,
            color:   ACCENT.sky,
        });
        setCard(3, {
            label:   'Discounts & Refunds',
            value:   fmtINR(catDeductions),
            subHtml: `<span style="color:#d97706;font-weight:700;">Disc: ${fmtINR(catStats.totalDisc)}</span> ${subDot} <span style="color:#dc2626;font-weight:700;">Ref: ${fmtINR(catStats.totalRefunds)}</span>`,
            color:   ACCENT.red,
        });
        setCard(4, {
            label:   'Top Selling Product',
            value:   topProd.topName,
            subHtml: topProd.topUnits > 0
                ? `<span style="color:#4f46e5;font-weight:700;">${fmtN(topProd.topUnits)} units sold</span> ${subDot} <span style="color:#059669;font-weight:700;">${fmtINR(topProd.topRev)} revenue</span>`
                : `<span style="color:#64748b;">0 units sold</span> ${subDot} <span style="color:#64748b;">₹0 revenue</span>`,
            color:   ACCENT.amber,
            isText:  true,
        });
        setCard(5, {
            label:   'Category Sales Contribution',
            value:   fmtRate(sharePct),
            subHtml: `Total POS: <strong style="color:#4f46e5;">${fmtINR(allStats.netRevenue)}</strong> ${subDot} Category: <strong style="color:#059669;">${fmtINR(catStats.netRevenue)}</strong>`,
            color:   ACCENT.purple,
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
    if (badge) badge.textContent = `${total.toLocaleString('en-IN')} sale${total !== 1 ? 's' : ''}`;

    if (pageRows.length === 0) {
        tbody.innerHTML = `<tr><td colspan="12" class="empty-state">
            <i data-feather="inbox"></i>
            No product sales match your filter criteria.
        </td></tr>`;
        if (typeof feather !== 'undefined') feather.replace();
        const info = document.getElementById('paginationInfo');
        if (info) info.textContent = 'Showing 0 sales';
        renderPagination(0, 1, 1);
        return;
    }

    tbody.innerHTML = pageRows.map(r => {
        const custId   = (r.customer_id || '').replace(/'/g, "\\'");
        const custName = (r.customer || 'Walk-in').replace(/'/g, "\\'");
        const custCell = (r.customer && r.customer !== 'Walk-in')
            ? `<span class="customer-link" onclick="if(window.viewCustomerProfile) window.viewCustomerProfile('${escHtml(custId)}', '${escHtml(custName)}')">${escHtml(r.customer)}</span>`
            : `<span style="color:#475569;font-weight:500;">${escHtml(r.customer || 'Walk-in')}</span>`;

        const isRefunded = (r.payment_status || '').toLowerCase() === 'refunded';
        const amtColor   = isRefunded ? '#dc2626' : '#059669';

        const discountVal  = Number(r.discount || 0);
        const discountHtml = discountVal > 0
            ? '−' + fmtINR(discountVal)
            : '<span style="color:#94a3b8;font-size:0.8rem;">N/A</span>';

        return `<tr>
            <td><strong style="color:#0f172a;font-size:0.85rem;white-space:nowrap;">${escHtml(r.date || '—')}</strong></td>
            <td style="color:#64748b;font-size:0.84rem;white-space:nowrap;">${escHtml(r.time || '—')}</td>
            <td>${custCell}</td>
            <td style="max-width:210px;">${chipCell(r.products)}</td>
            <td style="max-width:160px;">${chipCell(r.categories, true)}</td>
            <td style="max-width:150px;">${chipCell(r.staff, true)}</td>
            <td style="font-weight:600;color:#0f172a;">${fmtN(r.qty)}</td>
            <td style="font-weight:700;color:${amtColor};">${fmtINR(r.amount)}</td>
            <td style="color:#ef4444;font-weight:600;">${discountHtml}</td>
            <td style="font-weight:700;color:${amtColor};">${fmtINR(r.final_amount)}</td>
            <td>${methodPill(r.payment_method)}</td>
            <td style="text-align:center;">${statusPill(r.payment_status)}</td>
        </tr>`;
    }).join('');

    if (typeof feather !== 'undefined') feather.replace();

    const info = document.getElementById('paginationInfo');
    if (info) info.textContent = `Showing ${start + 1}–${end} of ${total.toLocaleString('en-IN')} sales`;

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

// ─── Client-side Filter (category, payment status, staff, search) ─────────────
function applyClientFilters() {
    const catVal    = document.getElementById('filterCategory')?.value      || 'all';
    const statusVal = document.getElementById('filterPaymentStatus')?.value || 'all';
    const staffVal  = document.getElementById('filterStaff')?.value         || 'all';
    const search    = (document.getElementById('tableSearch')?.value || '').toLowerCase().trim();

    filteredRows = allRows.filter(r => {
        if (catVal !== 'all') {
            const cats = Array.isArray(r.categories) ? r.categories : [];
            if (!cats.some(c => c.toLowerCase() === catVal.toLowerCase())) return false;
        }

        if (statusVal !== 'all') {
            if ((r.payment_status || '').toLowerCase().trim() !== statusVal.toLowerCase()) return false;
        }

        if (staffVal !== 'all') {
            const staffNames = (r.staff || '').split(',').map(s => s.trim());
            if (!staffNames.includes(staffVal)) return false;
        }

        if (search) {
            const haystack = [
                r.customer,
                ...(Array.isArray(r.products) ? r.products : [r.products]),
                ...(Array.isArray(r.categories) ? r.categories : [r.categories]),
                r.staff,
                r.date,
                r.payment_method,
                r.payment_status,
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
    if (!filteredRows.length) { alert('No product sales to export.'); return; }
    const headers = ['Date', 'Time', 'Customer', 'Product(s)', 'Category', 'Staff', 'Qty', 'Amount', 'Discount', 'Final Amount', 'Payment Method', 'Status'];
    const lines   = [headers.join(',')];
    filteredRows.forEach(r => {
        const prods       = Array.isArray(r.products) ? r.products.join('; ') : (r.products || '');
        const cats        = Array.isArray(r.categories) ? [...new Set(r.categories)].join('; ') : (r.categories || '');
        const discountVal = Number(r.discount || 0);
        lines.push([
            `"${r.date || ''}"`,
            `"${r.time || ''}"`,
            `"${(r.customer || '').replace(/"/g, '""')}"`,
            `"${prods.replace(/"/g, '""')}"`,
            `"${cats.replace(/"/g, '""')}"`,
            `"${(r.staff || '').replace(/"/g, '""')}"`,
            `"${Number(r.qty || 0)}"`,
            `"${Number(r.amount || 0)}"`,
            `"${discountVal > 0 ? discountVal : 'N/A'}"`,
            `"${Number(r.final_amount ?? 0)}"`,
            `"${(r.payment_method || '').toUpperCase()}"`,
            `"${r.payment_status || ''}"`,
        ].join(','));
    });

    const blob = new Blob([lines.join('\n')], { type: 'text/csv;charset=utf-8;' });
    const url  = URL.createObjectURL(blob);
    const a    = document.createElement('a');
    a.href     = url;
    const { start: s, end: e } = getDateRange(activeDatePreset);
    a.download = `Product_Sales_Report_${s || 'all'}_to_${e || 'all'}.csv`;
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
    if (tbody) tbody.innerHTML = `<tr><td colspan="12" class="empty-state" style="color:#6366f1;">
        Loading product sales…
    </td></tr>`;

    ['kpiVal1','kpiVal2','kpiVal3','kpiVal4','kpiVal5'].forEach(id => {
        const el = document.getElementById(id); if (el) el.textContent = '…';
    });

    try {
        allRows = await fetchData(companyId, branchId, startDate, endDate);
        populateStaffDropdown(allRows);
        applyClientFilters();
    } catch (err) {
        console.error('[product-sales-report] loadData error:', err);
        allRows      = [];
        filteredRows = [];
        if (tbody) tbody.innerHTML = `<tr><td colspan="12" class="empty-state" style="color:#ef4444;">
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

    if (sel.value === 'custom') {
        sel.style.width = '';
        return;
    }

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

    sel.style.width = `${textWidth + 34}px`;
}

function initDateFilterControls() {
    const dateSelect   = document.getElementById('filterDateRange');
    const customOption = document.getElementById('customDateOption');
    const popover      = document.getElementById('psCustomDatePopover');
    const controlGroup = document.getElementById('dateControlGroup');
    const btnDateIcon  = document.getElementById('btnDateIcon');
    const startInput   = document.getElementById('filterStartDate');
    const endInput     = document.getElementById('filterEndDate');
    const applyBtn     = document.getElementById('psCustomDateApply');
    const resetBtn     = document.getElementById('psCustomDateReset');
    const closeBtn     = document.getElementById('psCustomDateClose');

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
            let s     = startInput?.value?.trim() || '';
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

    const handleBranchReload = async () => {
        await loadCategoriesDropdown();
        await loadData();
    };
    window.addEventListener('branchChanged', handleBranchReload);
    window.addEventListener('branch:changed', handleBranchReload);

    const searchInput = document.getElementById('tableSearch');
    if (searchInput) searchInput.oninput = applyClientFilters;

    ['filterCategory', 'filterPaymentStatus', 'filterStaff'].forEach(id => {
        const el = document.getElementById(id);
        if (el) el.onchange = applyClientFilters;
    });

    const btnExport = document.getElementById('btnExportCSV2');
    if (btnExport) btnExport.onclick = exportCSV;

    const btnPrint = document.getElementById('btnPrint2');
    if (btnPrint) btnPrint.onclick = () => window.print();

    // Load live categories from app.product_categories before rendering preview rows
    await loadCategoriesDropdown();
    await loadData();
});
