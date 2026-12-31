// manage-addons-page.js — Controller for Dedicated Prepaid Manage Add-ons Page (Choice 1)
// Supports multi-addon single-order Razorpay checkout, 30d/365d duration selection per item,
// and extending already-active prepaid add-on passes ("Active until <date>").

'use strict';

import { supabase } from '../../lib/supabase.js';
import { fmtCurrency, formatDateDisplay, showToast, getCompanyId, getAddonVisualMeta } from './billing-helpers.js';

const SUPABASE_URL = 'https://qxmgyxjwpxkdbgldpdil.supabase.co';
const SUPABASE_ANON_KEY = 'sb_publishable_aqCSbMiVxH5cSZxgssdNqw_jQZvzmA0';

// ── State ──────────────────────────────────────────────────────
const pageState = {
    companyId: null,
    eligibility: {
        eligible: false,
        reason: 'LOADING',
        message: 'Checking subscription status...',
        subscription_id: null,
        plan_name: '',
        status: '',
        is_trial: false,
        billing_cycle: 'monthly',
        effective_end_at: null,
        remaining_days: 0
    },
    catalogAddons: [],
    activePassesMap: new Map(),   // addon_id -> active row { subAddonId, name, price, endedAt, billingInterval }
    expiredPassesMap: new Map(),  // addon_id -> latest expired row
    cart: new Map(),              // addon_id -> { cycle: 'monthly' | 'yearly' }
    isProcessingCheckout: false
};

// ── DOM References ─────────────────────────────────────────────
const dom = {};

function cacheDom() {
    dom.eligibilityBanner = document.getElementById('addonEligibilityBanner');
    dom.eligibilityTitle = document.getElementById('addonEligibilityTitle');
    dom.eligibilityMessage = document.getElementById('addonEligibilityMessage');
    dom.eligibilityCta = document.getElementById('addonEligibilityCta');

    dom.availableAddonsList = document.getElementById('pageManageAddonsList');
    dom.availableCountBadge = document.getElementById('pageAvailableCountBadge');
    dom.selectedCountBadge = document.getElementById('pageSelectedCountBadge');
    dom.changesContainer = document.getElementById('pageManageAddonsChanges');
    dom.summaryContainer = document.getElementById('pageManageAddonsSummary');

    dom.confirmDialog = document.getElementById('confirmAddonOrderDialog');
    dom.confirmDialogBody = document.getElementById('confirmOrderDialogBody');
    dom.btnCloseConfirmDialog = document.getElementById('btnCloseConfirmDialog');
    dom.btnCancelConfirmDialog = document.getElementById('btnCancelConfirmDialog');
    dom.btnConfirmPayAddons = document.getElementById('btnConfirmPayAddons');
}

// ── Pure Helpers ───────────────────────────────────────────────
function escapeHtml(val) {
    return String(val ?? '')
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;')
        .replace(/'/g, '&#39;');
}

function addDays(baseDate, days) {
    const d = new Date(baseDate.getTime());
    d.setUTCDate(d.getUTCDate() + Number(days || 0));
    return d;
}

function getCartItemMetrics(addonId) {
    const addon = pageState.catalogAddons.find(a => a.id === addonId);
    const entry = pageState.cart.get(addonId);
    if (!addon || !entry) return null;

    const cycle = entry.cycle === 'yearly' ? 'yearly' : 'monthly';
    const isYearly = cycle === 'yearly';
    const price = isYearly ? Number(addon.priceYearly) : Number(addon.priceMonthly);
    const durationDays = isYearly ? Number(addon.durationYearly || 365) : Number(addon.durationMonthly || 30);

    const activePass = pageState.activePassesMap.get(addonId) || null;
    const isExtension = Boolean(activePass && activePass.endedAt && new Date(activePass.endedAt).getTime() > Date.now());

    const baseStart = isExtension ? new Date(activePass.endedAt) : new Date();
    const projectedEnd = addDays(baseStart, durationDays);

    return {
        addon,
        cycle,
        isYearly,
        price: Number.isFinite(price) ? price : 0,
        durationDays,
        isExtension,
        currentEndedAt: isExtension ? activePass.endedAt : null,
        projectedEndIso: projectedEnd.toISOString(),
        projectedEndLabel: formatDateDisplay(projectedEnd)
    };
}

async function resolveCompanyIdSafe() {
    let cid = getCompanyId();
    if (cid) return cid;

    for (let i = 0; i < 6; i++) {
        await new Promise(r => setTimeout(r, 150));
        cid = getCompanyId();
        if (cid) return cid;
    }

    try {
        const { data: { session } } = await supabase.auth.getSession();
        if (session?.user?.id) {
            const { data: uRows } = await supabase.schema('shared')
                .from('users')
                .select('company_id')
                .eq('user_id', session.user.id)
                .limit(1);
            if (uRows && uRows[0]?.company_id) {
                cid = uRows[0].company_id;
                try { localStorage.setItem('company_id', cid); } catch (_) {}
                return cid;
            }
        }
    } catch (_) {}

    return null;
}

// ── Data Loader ────────────────────────────────────────────────
async function loadPageData() {
    pageState.companyId = await resolveCompanyIdSafe();
    if (!pageState.companyId) {
        showToast('Company ID not found. Please log in again.', 'error');
        return;
    }

    try {
        // 1. Check authoritative base subscription eligibility (>= 1 remaining active day)
        const { data: eligRes, error: eligErr } = await supabase.rpc('get_company_addon_eligibility', {
            p_company_id: pageState.companyId
        });

        if (eligErr) {
            console.error('[ManageAddons] Eligibility check failed:', eligErr);
            pageState.eligibility = {
                eligible: false,
                reason: 'CHECK_FAILED',
                message: 'Could not verify active subscription status.',
                remaining_days: 0
            };
        } else {
            pageState.eligibility = eligRes || {
                eligible: false,
                reason: 'NO_SUBSCRIPTION',
                message: 'An active subscription with at least 1 remaining day is required to purchase add-ons.',
                remaining_days: 0
            };
        }

        // 2. Fetch company add-on pass records
        const { data: addOnsData, error: passErr } = await supabase.schema('platform')
            .from('subscription_add_ons')
            .select('id, addon_id, addon_name, price, status, started_at, ended_at, billing_interval, total_duration_days, created_at')
            .eq('company_id', pageState.companyId)
            .order('ended_at', { ascending: false });

        if (passErr) {
            console.error('[ManageAddons] Error fetching subscription_add_ons:', passErr);
        }

        const nowMs = Date.now();
        pageState.activePassesMap = new Map();
        pageState.expiredPassesMap = new Map();

        (addOnsData || []).forEach(row => {
            const st = String(row.status || '').toLowerCase();
            if (st === 'cancelled' || st === 'superseded') return;

            const endMs = row.ended_at ? new Date(row.ended_at).getTime() : 0;
            const rawName = row.addon_name || 'Add-on';
            const displayName = rawName.charAt(0).toUpperCase() + rawName.slice(1);
            const item = {
                id: row.addon_id,
                subAddonId: row.id,
                name: displayName,
                price: Number(row.price) || 0,
                status: st,
                startedAt: row.started_at,
                endedAt: row.ended_at,
                billingInterval: row.billing_interval || 'month',
                totalDurationDays: row.total_duration_days || null
            };

            if ((st === 'active' || st === 'cancelling') && endMs > nowMs) {
                if (!pageState.activePassesMap.has(row.addon_id)) {
                    pageState.activePassesMap.set(row.addon_id, item);
                }
            } else if (!pageState.activePassesMap.has(row.addon_id) && !pageState.expiredPassesMap.has(row.addon_id)) {
                pageState.expiredPassesMap.set(row.addon_id, item);
            }
        });

        // 3. Fetch active add-ons catalog
        const { data: catData, error: catErr } = await supabase.schema('platform')
            .from('add_ons')
            .select('addon_id, name, description, price_monthly, price_yearly, duration_monthly, duration_yearly, status')
            .eq('status', 'active')
            .order('price_monthly', { ascending: true });

        if (catErr) {
            console.error('[ManageAddons] Error fetching catalog add_ons:', catErr);
        }

        pageState.catalogAddons = (catData || []).map(item => {
            const rawName = String(item.name || 'Add-on').trim();
            const displayName = rawName.charAt(0).toUpperCase() + rawName.slice(1);
            const visual = getAddonVisualMeta(rawName + ' ' + (item.description || ''));
            const priceMonthly = Number(item.price_monthly) || 0;
            const priceYearly = Number(item.price_yearly) || 0;
            return {
                id: item.addon_id,
                name: displayName,
                desc: item.description || 'Prepaid fixed-term add-on pass for your salon.',
                priceMonthly,
                priceYearly,
                durationMonthly: Number(item.duration_monthly) || 30,
                durationYearly: Number(item.duration_yearly) || 365,
                icon: visual.icon,
                theme: visual.theme
            };
        });

        // Drop cart entries no longer in active catalog (or clear if ineligible)
        const validIds = new Set(pageState.catalogAddons.map(a => a.id));
        for (const key of pageState.cart.keys()) {
            if (!validIds.has(key) || !pageState.eligibility?.eligible) {
                pageState.cart.delete(key);
            }
        }

        renderEligibilityBanner();
        renderAllColumns();
    } catch (err) {
        console.error('[ManageAddons] Unexpected load error:', err);
        showToast('Could not load add-ons catalog.', 'error');
    }
}

// ── Renderers ──────────────────────────────────────────────────
function renderEligibilityBanner() {
    if (!dom.eligibilityBanner) return;
    if (pageState.eligibility?.eligible) {
        dom.eligibilityBanner.style.display = 'none';
        return;
    }

    dom.eligibilityBanner.style.display = 'flex';
    const reason = pageState.eligibility?.reason;
    if (dom.eligibilityTitle) {
        dom.eligibilityTitle.textContent = reason === 'LESS_THAN_ONE_DAY_REMAINING'
            ? 'Subscription Renewal Needed'
            : 'Active Base Subscription Required';
    }
    if (dom.eligibilityMessage) {
        dom.eligibilityMessage.textContent = pageState.eligibility?.message ||
            'An active subscription with at least 1 remaining day is required to purchase or extend add-ons.';
    }
    if (dom.eligibilityCta) {
        dom.eligibilityCta.href = reason === 'LESS_THAN_ONE_DAY_REMAINING'
            ? 'billing-subscription.html'
            : 'plans.html';
        dom.eligibilityCta.textContent = reason === 'LESS_THAN_ONE_DAY_REMAINING'
            ? 'Manage Subscription'
            : 'Choose a Plan';
    }
}

function renderAllColumns() {
    renderCatalog();
    renderSelectedPasses();
    renderOrderSummary();
    if (window.feather) window.feather.replace();
}

function renderCatalog() {
    if (!dom.availableAddonsList) return;

    if (dom.availableCountBadge) {
        dom.availableCountBadge.textContent = `${pageState.catalogAddons.length} available`;
    }

    if (pageState.catalogAddons.length === 0) {
        dom.availableAddonsList.innerHTML = `
            <div style="padding: 3rem 1rem; text-align: center; color: #94a3b8;">
                No add-ons are currently available.
            </div>
        `;
        return;
    }

    const canPurchase = Boolean(pageState.eligibility?.eligible);

    dom.availableAddonsList.innerHTML = pageState.catalogAddons.map(addon => {
        const activePass = pageState.activePassesMap.get(addon.id);
        const expiredPass = pageState.expiredPassesMap.get(addon.id);
        const isSelected = pageState.cart.has(addon.id);
        const safeId = 'chk_paddon_' + String(addon.id).replace(/[^a-zA-Z0-9_-]/g, '_');

        let statusBadge = '<span class="page-addon-status-badge status-badge--new">Available</span>';
        let helperLine = '';

        if (activePass) {
            const endLabel = formatDateDisplay(activePass.endedAt);
            statusBadge = `<span class="page-addon-status-badge status-badge--active">Active until ${escapeHtml(endLabel)}</span>`;
            helperLine = isSelected
                ? '<span class="page-addon-card-meta-note">Selected to extend pass duration</span>'
                : '<span class="page-addon-card-meta-note">Select to add another 30-day or 365-day duration</span>';
        } else if (expiredPass) {
            const expLabel = formatDateDisplay(expiredPass.endedAt);
            statusBadge = `<span class="page-addon-status-badge status-badge--expired">Expired ${escapeHtml(expLabel)}</span>`;
        }

        const yearlyPart = addon.priceYearly > 0
            ? `<span class="page-addon-price-cycle">&bull;</span> <span class="page-addon-price-val">${fmtCurrency(addon.priceYearly)}</span><span class="page-addon-price-cycle">/ ${addon.durationYearly} days</span>`
            : '';

        return `
            <div class="page-addon-card ${isSelected ? 'is-selected' : ''} ${!canPurchase ? 'is-disabled' : ''}" data-addon-id="${escapeHtml(addon.id)}">
                <div class="page-addon-card-check">
                    <input
                        type="checkbox"
                        class="page-addon-checkbox"
                        id="${safeId}"
                        data-addon-id="${escapeHtml(addon.id)}"
                        ${isSelected ? 'checked' : ''}
                        ${!canPurchase ? 'disabled' : ''}
                    >
                </div>
                <div class="page-addon-card-content">
                    <div class="page-addon-card-top">
                        <label for="${safeId}" class="page-addon-card-title">${escapeHtml(addon.name)}</label>
                        ${statusBadge}
                    </div>
                    <p class="page-addon-card-desc">${escapeHtml(addon.desc)}</p>
                    ${helperLine}
                    <div class="page-addon-card-pricing">
                        <span class="page-addon-price-val">${fmtCurrency(addon.priceMonthly)}</span>
                        <span class="page-addon-price-cycle">/ ${addon.durationMonthly} days</span>
                        ${yearlyPart}
                    </div>
                </div>
            </div>
        `;
    }).join('');

    dom.availableAddonsList.querySelectorAll('.page-addon-card').forEach(cardEl => {
        const addonId = cardEl.getAttribute('data-addon-id');
        const checkbox = cardEl.querySelector('.page-addon-checkbox');
        if (!canPurchase || !checkbox) return;

        cardEl.addEventListener('click', (e) => {
            if (e.target !== checkbox && e.target.tagName !== 'LABEL') {
                checkbox.checked = !checkbox.checked;
                toggleCartItem(addonId, checkbox.checked);
            }
        });

        checkbox.addEventListener('change', () => {
            toggleCartItem(addonId, checkbox.checked);
        });
    });
}

function toggleCartItem(addonId, shouldAdd) {
    if (!pageState.eligibility?.eligible) return;

    if (shouldAdd) {
        if (!pageState.cart.has(addonId)) {
            pageState.cart.set(addonId, { cycle: 'monthly' });
        }
    } else {
        pageState.cart.delete(addonId);
    }
    renderAllColumns();
}

function setCartItemCycle(addonId, cycle) {
    if (!pageState.cart.has(addonId)) return;
    pageState.cart.set(addonId, { cycle: cycle === 'yearly' ? 'yearly' : 'monthly' });
    renderAllColumns();
}

function setAllCartCycles(cycle) {
    const normalized = cycle === 'yearly' ? 'yearly' : 'monthly';
    for (const addonId of pageState.cart.keys()) {
        pageState.cart.set(addonId, { cycle: normalized });
    }
    renderAllColumns();
}

function renderSelectedPasses() {
    if (!dom.changesContainer) return;

    const count = pageState.cart.size;
    if (dom.selectedCountBadge) {
        dom.selectedCountBadge.textContent = `${count} selected`;
    }

    if (count === 0) {
        dom.changesContainer.innerHTML = `
            <div class="changes-card">
                <div class="changes-empty-notice">
                    Select one or more add-ons from the left to purchase a new pass or extend an existing one.
                </div>
            </div>
        `;
        return;
    }

    const bulkBarHtml = count >= 2
        ? `
            <div class="cart-bulk-bar">
                <span>Apply duration to all ${count} items:</span>
                <div class="cart-bulk-actions">
                    <button type="button" class="cart-bulk-btn" id="btnBulkMonthly">30 Days</button>
                    <button type="button" class="cart-bulk-btn" id="btnBulkYearly">365 Days</button>
                </div>
            </div>
        `
        : '';

    const itemsHtml = Array.from(pageState.cart.keys()).map(addonId => {
        const m = getCartItemMetrics(addonId);
        if (!m) return '';
        const { addon, cycle, isExtension, currentEndedAt, projectedEndLabel } = m;

        const modeText = isExtension
            ? `Extending from ${escapeHtml(formatDateDisplay(currentEndedAt))}`
            : 'New prepaid pass';

        const expiryText = isExtension
            ? `Extends <strong>${escapeHtml(formatDateDisplay(currentEndedAt))}</strong> &rarr; Active until <strong>${escapeHtml(projectedEndLabel)}</strong>`
            : `Starts today &rarr; Active until <strong>${escapeHtml(projectedEndLabel)}</strong>`;

        const hasYearly = Number(addon.priceYearly) > 0;

        return `
            <div class="cart-item-card" data-cart-addon-id="${escapeHtml(addon.id)}">
                <div class="cart-item-top">
                    <div class="cart-item-title-wrap">
                        <span class="cart-item-title">${escapeHtml(addon.name)}</span>
                        <span class="cart-item-mode">${modeText}</span>
                    </div>
                    <button type="button" class="cart-item-remove" data-remove-addon="${escapeHtml(addon.id)}" title="Remove" aria-label="Remove ${escapeHtml(addon.name)}">
                        <i data-feather="x" style="width:16px;height:16px;"></i>
                    </button>
                </div>

                <div class="cart-cycle-grid" style="${hasYearly ? '' : 'grid-template-columns: 1fr;'}">
                    <button type="button" class="cart-cycle-btn ${cycle === 'monthly' ? 'is-active' : ''}" data-set-cycle="monthly" data-addon-id="${escapeHtml(addon.id)}">
                        <span class="cart-cycle-btn-label">${addon.durationMonthly} Days (Monthly)</span>
                        <span class="cart-cycle-btn-price">${fmtCurrency(addon.priceMonthly)}</span>
                    </button>
                    ${hasYearly ? `
                        <button type="button" class="cart-cycle-btn ${cycle === 'yearly' ? 'is-active' : ''}" data-set-cycle="yearly" data-addon-id="${escapeHtml(addon.id)}">
                            <span class="cart-cycle-btn-label">${addon.durationYearly} Days (Yearly)</span>
                            <span class="cart-cycle-btn-price">${fmtCurrency(addon.priceYearly)}</span>
                        </button>
                    ` : ''}
                </div>

                <div class="cart-item-expiry">
                    <i data-feather="calendar" style="width:13px;height:13px;color:#0284c7;flex-shrink:0;"></i>
                    <span>${expiryText}</span>
                </div>
            </div>
        `;
    }).join('');

    dom.changesContainer.innerHTML = `${bulkBarHtml}${itemsHtml}`;

    const btnBulkMonthly = document.getElementById('btnBulkMonthly');
    const btnBulkYearly = document.getElementById('btnBulkYearly');
    if (btnBulkMonthly) btnBulkMonthly.addEventListener('click', () => setAllCartCycles('monthly'));
    if (btnBulkYearly) btnBulkYearly.addEventListener('click', () => setAllCartCycles('yearly'));

    dom.changesContainer.querySelectorAll('[data-remove-addon]').forEach(btn => {
        btn.addEventListener('click', () => toggleCartItem(btn.getAttribute('data-remove-addon'), false));
    });

    dom.changesContainer.querySelectorAll('[data-set-cycle]').forEach(btn => {
        btn.addEventListener('click', () => {
            setCartItemCycle(btn.getAttribute('data-addon-id'), btn.getAttribute('data-set-cycle'));
        });
    });
}

function renderOrderSummary() {
    if (!dom.summaryContainer) return;

    const elig = pageState.eligibility || {};
    const activePasses = Array.from(pageState.activePassesMap.values());
    const cartMetrics = Array.from(pageState.cart.keys()).map(getCartItemMetrics).filter(Boolean);
    const totalPayable = cartMetrics.reduce((sum, item) => sum + Number(item.price || 0), 0);

    const activePassesRowsHtml = activePasses.length > 0
        ? activePasses.map(p => `
            <div class="summary-line-row">
                <span>${escapeHtml(p.name)}</span>
                <span style="color:#15803d;font-weight:600;">Active until ${escapeHtml(formatDateDisplay(p.endedAt))}</span>
            </div>
        `).join('')
        : '<div class="summary-line-row"><span style="color:#94a3b8;">No active add-on passes</span><span>—</span></div>';

    const cartLinesHtml = cartMetrics.length > 0
        ? cartMetrics.map(m => `
            <div class="summary-line-row">
                <span>${escapeHtml(m.addon.name)} (${m.isExtension ? `+${m.durationDays}d extend` : `${m.durationDays}d pass`})</span>
                <span style="font-weight:600;">${fmtCurrency(m.price)}</span>
            </div>
        `).join('')
        : '<div class="summary-line-row"><span style="color:#94a3b8;">No passes selected yet</span><span>₹0</span></div>';

    const baseStatusText = elig.eligible
        ? `${elig.remaining_days} day${elig.remaining_days === 1 ? '' : 's'} remaining`
        : 'Ineligible';

    const ctaDisabled = !elig.eligible || cartMetrics.length === 0 || pageState.isProcessingCheckout;

    dom.summaryContainer.innerHTML = `
        <!-- Read-only Subscription & Active Passes Context (NOT added into add-on total) -->
        <div class="summary-block">
            <div class="summary-block-header">
                <span class="summary-block-title">BASE PLAN &amp; ACTIVE PASSES</span>
                <span class="col-badge" style="${elig.eligible ? 'background:#dcfce7;color:#15803d;' : 'background:#fef2f2;color:#b91c1c;'}">
                    ${escapeHtml(baseStatusText)}
                </span>
            </div>
            <div class="summary-line-row">
                <span>Base Subscription</span>
                <span style="font-weight:600;">${escapeHtml(elig.plan_name || 'None')}</span>
            </div>
            ${activePassesRowsHtml}
        </div>

        <!-- Prepaid Add-on Order Breakdown -->
        <div class="summary-block">
            <div class="summary-block-header">
                <span class="summary-block-title">SELECTED PREPAID PASSES</span>
                <span class="col-badge" style="background:#f1f5f9;color:#475569;">${cartMetrics.length} Item${cartMetrics.length === 1 ? '' : 's'}</span>
            </div>
            ${cartLinesHtml}
        </div>

        <!-- Total Due Today -->
        <div class="summary-due-box ${cartMetrics.length > 0 && elig.eligible ? 'is-payable' : ''}">
            <span class="summary-due-label">TOTAL PAYABLE TODAY</span>
            <div class="summary-due-amount-wrap">
                <span class="summary-due-amount">${fmtCurrency(totalPayable)}</span>
            </div>
            <span class="summary-due-subtext">
                One-time prepaid payment &bull; No auto-renewal
            </span>
        </div>

        <button type="button" id="btnPageAction" class="btn-page-action ${cartMetrics.length > 0 && elig.eligible ? 'btn-page-action--payment' : ''}" ${ctaDisabled ? 'disabled' : ''}>
            <span id="pageActionBtnText">
                ${cartMetrics.length > 0 ? `Review &amp; Pay (${fmtCurrency(totalPayable)})` : 'Select Add-ons to Continue'}
            </span>
        </button>

        <div class="trust-badge-row">
            <i data-feather="shield"></i>
            <span>Secure Razorpay checkout &bull; Instant activation</span>
        </div>
    `;

    const btnAction = document.getElementById('btnPageAction');
    if (btnAction && !ctaDisabled) {
        btnAction.addEventListener('click', openOrderConfirmationDialog);
    }
}

// ── Native <dialog> Confirmation & Consolidated Razorpay Checkout ──
function openOrderConfirmationDialog() {
    if (!dom.confirmDialog || !dom.confirmDialogBody) return;
    if (!pageState.eligibility?.eligible || pageState.cart.size === 0) return;

    const cartMetrics = Array.from(pageState.cart.keys()).map(getCartItemMetrics).filter(Boolean);
    const totalPayable = cartMetrics.reduce((sum, item) => sum + Number(item.price || 0), 0);

    const rowsHtml = cartMetrics.map(m => `
        <div class="dialog-order-row">
            <div>
                <div style="font-weight:700;color:#0f172a;font-size:0.92rem;">${escapeHtml(m.addon.name)}</div>
                <div style="font-size:0.78rem;color:#475569;margin-top:2px;">
                    ${m.isExtension ? `Extend (+${m.durationDays} days)` : `${m.durationDays}-day prepaid pass`} &bull;
                    Active until <strong>${escapeHtml(m.projectedEndLabel)}</strong>
                </div>
            </div>
            <div style="font-weight:700;color:#0f172a;font-size:0.92rem;white-space:nowrap;">${fmtCurrency(m.price)}</div>
        </div>
    `).join('');

    dom.confirmDialogBody.innerHTML = `
        <div class="dialog-order-list">${rowsHtml}</div>
        <div class="dialog-order-total">
            <span>Total Payable Today (${cartMetrics.length} pass${cartMetrics.length === 1 ? '' : 'es'})</span>
            <span style="font-size:1.15rem;color:var(--primary,#0ea5e9);">${fmtCurrency(totalPayable)}</span>
        </div>
        <p style="margin:0.85rem 0 0 0;font-size:0.79rem;color:#64748b;">
            This is a one-time payment. Your add-on passes will remain active until their listed expiry dates and will not auto-renew.
        </p>
    `;

    if (dom.btnConfirmPayAddons) {
        dom.btnConfirmPayAddons.disabled = false;
        dom.btnConfirmPayAddons.textContent = `Pay ${fmtCurrency(totalPayable)} Now`;
    }

    if (window.feather) window.feather.replace();
    dom.confirmDialog.showModal();
}

function closeConfirmDialog() {
    if (dom.confirmDialog && dom.confirmDialog.open && !pageState.isProcessingCheckout) {
        dom.confirmDialog.close();
    }
}

async function initiateConsolidatedCheckout() {
    if (pageState.isProcessingCheckout) return;

    const companyId = pageState.companyId || await resolveCompanyIdSafe();
    const cartMetrics = Array.from(pageState.cart.keys()).map(getCartItemMetrics).filter(Boolean);
    if (!companyId || cartMetrics.length === 0) return;

    const { data: { session } } = await supabase.auth.getSession();
    const accessToken = session?.access_token;
    if (!accessToken) {
        showToast('Session expired. Please log in again.', 'error');
        return;
    }

    if (!window.Razorpay) {
        showToast('Razorpay SDK failed to load. Please refresh the page.', 'error');
        return;
    }

    pageState.isProcessingCheckout = true;
    const originalText = dom.btnConfirmPayAddons.textContent;
    dom.btnConfirmPayAddons.disabled = true;
    dom.btnConfirmPayAddons.textContent = 'Creating order...';

    try {
        const orderRes = await fetch(`${SUPABASE_URL}/functions/v1/purchase-addon`, {
            method: 'POST',
            headers: {
                'Content-Type': 'application/json',
                'apikey': SUPABASE_ANON_KEY,
                'Authorization': `Bearer ${accessToken}`
            },
            body: JSON.stringify({
                action: 'create_order',
                company_id: companyId,
                items: cartMetrics.map(m => ({
                    addon_id: m.addon.id,
                    billing_cycle: m.cycle
                }))
            })
        });

        const orderData = await orderRes.json().catch(() => ({}));
        if (!orderRes.ok || orderData.error || !orderData.order_id) {
            throw new Error(orderData.error || 'Failed to create payment order.');
        }

        const itemNames = (orderData.items || cartMetrics.map(m => ({ addon_name: m.addon.name })))
            .map(i => i.addon_name)
            .join(', ');
        const desc = cartMetrics.length === 1
            ? `${cartMetrics[0].addon.name} (${cartMetrics[0].durationDays}-day pass)`
            : `${cartMetrics.length} Add-on Passes (${itemNames.slice(0, 60)})`;

        // Close dialog cleanly before handing screen focus to Razorpay overlay
        if (dom.confirmDialog.open) {
            dom.confirmDialog.close();
        }

        const rzp = new window.Razorpay({
            key: orderData.key_id,
            amount: Number(orderData.amount_minor) || Math.round(Number(orderData.amount) * 100),
            currency: orderData.currency || 'INR',
            name: 'BharathBots',
            description: desc,
            order_id: orderData.order_id,
            prefill: {
                name: orderData.customer_name || '',
                email: orderData.customer_email || '',
                contact: orderData.customer_phone || ''
            },
            theme: { color: '#0ea5e9' },
            modal: {
                ondismiss: function () {
                    pageState.isProcessingCheckout = false;
                    dom.btnConfirmPayAddons.disabled = false;
                    dom.btnConfirmPayAddons.textContent = originalText;
                    renderOrderSummary();
                }
            },
            handler: async function (paymentResp) {
                try {
                    showToast('Verifying payment & activating passes...', 'info');
                    const verifyRes = await fetch(`${SUPABASE_URL}/functions/v1/purchase-addon`, {
                        method: 'POST',
                        headers: {
                            'Content-Type': 'application/json',
                            'apikey': SUPABASE_ANON_KEY,
                            'Authorization': `Bearer ${accessToken}`
                        },
                        body: JSON.stringify({
                            action: 'verify_and_activate',
                            company_id: companyId,
                            razorpay_order_id: paymentResp.razorpay_order_id,
                            razorpay_payment_id: paymentResp.razorpay_payment_id,
                            razorpay_signature: paymentResp.razorpay_signature
                        })
                    });

                    const verifyData = await verifyRes.json().catch(() => ({}));
                    if (!verifyRes.ok || verifyData.error) {
                        throw new Error(verifyData.error || 'Payment verification failed.');
                    }

                    const activatedCount = Array.isArray(verifyData.items) ? verifyData.items.length : cartMetrics.length;
                    pageState.cart.clear();
                    showToast(
                        `${activatedCount} add-on pass${activatedCount === 1 ? '' : 'es'} activated successfully!`,
                        'success'
                    );
                    await loadPageData();
                } catch (vErr) {
                    console.error('[ManageAddons] Payment verification error:', vErr);
                    showToast(vErr.message || 'Verification failed. Please check payment history or contact support.', 'error');
                } finally {
                    pageState.isProcessingCheckout = false;
                    dom.btnConfirmPayAddons.disabled = false;
                    dom.btnConfirmPayAddons.textContent = originalText;
                    renderOrderSummary();
                }
            }
        });

        rzp.on('payment.failed', function (resp) {
            console.error('[ManageAddons] Razorpay payment failed:', resp?.error);
            showToast(resp?.error?.description || 'Payment failed. Please try again.', 'error');
            pageState.isProcessingCheckout = false;
            dom.btnConfirmPayAddons.disabled = false;
            dom.btnConfirmPayAddons.textContent = originalText;
            renderOrderSummary();
        });

        rzp.open();
    } catch (err) {
        console.error('[ManageAddons] Checkout initiation error:', err);
        showToast(err.message || 'Could not start payment checkout.', 'error');
        pageState.isProcessingCheckout = false;
        dom.btnConfirmPayAddons.disabled = false;
        dom.btnConfirmPayAddons.textContent = originalText;
        renderOrderSummary();
    }
}

function bindDialogEvents() {
    if (!dom.confirmDialog) return;

    if (dom.btnCloseConfirmDialog) {
        dom.btnCloseConfirmDialog.addEventListener('click', closeConfirmDialog);
    }
    if (dom.btnCancelConfirmDialog) {
        dom.btnCancelConfirmDialog.addEventListener('click', closeConfirmDialog);
    }
    if (dom.btnConfirmPayAddons) {
        dom.btnConfirmPayAddons.addEventListener('click', initiateConsolidatedCheckout);
    }

    // Prevent Esc dismiss while checkout request is in flight
    dom.confirmDialog.addEventListener('cancel', (e) => {
        if (pageState.isProcessingCheckout) {
            e.preventDefault();
        }
    });
}

// ── Initialization ─────────────────────────────────────────────
document.addEventListener('DOMContentLoaded', async () => {
    cacheDom();
    bindDialogEvents();
    await loadPageData();
});
