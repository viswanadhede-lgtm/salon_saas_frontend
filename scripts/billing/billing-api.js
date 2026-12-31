// billing-api.js — Backend data loaders and subscription orchestrator
// Part of scripts/billing/ modularization of billing-subscription.js
// READ-ONLY with respect to subscriptions, subscription_add_ons, and payments.

'use strict';

import { state, CATALOG_ADDONS, setCatalogAddons, syncCatalogWithActiveAddons, validModes } from './billing-state.js';
import { getCompanyId, formatDateDisplay, getAddonVisualMeta, parseRawFeatureKeys, formatFeatureLabel } from './billing-helpers.js';
import {
    renderCurrentPlan,
    renderActiveAddons,
    renderPlanFeatures,
    renderAvailableAddons,
    renderBillingSummary,
    renderBillingInfo,
    renderPaymentHistory,
    renderPaymentMethod,
    renderSubscriptionManagement
} from './billing-renders.js';

// ── Loading Mutex ──────────────────────────────────────────────
// Preserved exactly as in original — prevents concurrent subscription loads.
let isSubLoading = false;

// Realtime subscription channel for live database updates
let subRealtimeChannel = null;

export function setupSubscriptionRealtime(supabase, companyId) {
    if (!supabase || !companyId || subRealtimeChannel) return;
    try {
        subRealtimeChannel = supabase
            .channel(`public:subscriptions:${companyId}`)
            .on(
                'postgres_changes',
                {
                    event: '*',
                    schema: 'public',
                    table: 'subscriptions',
                    filter: `company_id=eq.${companyId}`
                },
                (payload) => {
                    console.log('[Billing Realtime] Subscription change detected:', payload?.eventType);
                    loadActiveSubscriptionOnce();
                }
            )
            .subscribe((status) => {
                if (status === 'SUBSCRIBED') {
                    console.log('[Billing Realtime] Subscribed to subscription updates for company:', companyId);
                }
            });
    } catch (err) {
        console.warn('[Billing Realtime] Could not initialize realtime listener:', err);
    }
}

// Render callbacks set by the orchestrator so api can trigger re-renders
let _renderCallbacks = {};

export function initApi(renderCallbacks) {
    _renderCallbacks = renderCallbacks || {};
}

// ── Company ID Resolution ──────────────────────────────────────

export async function resolveCompanyId() {
    // 1. Direct check in appContext or standard storage keys
    let compId = getCompanyId();
    if (compId) return compId;

    // 2. Auth guard might be completing cold start; poll briefly
    for (let i = 0; i < 8; i++) {
        await new Promise(r => setTimeout(r, 150));
        compId = getCompanyId();
        if (compId) return compId;
    }

    // 3. Fallback: Lookup company_id via logged in user token
    try {
        const token = localStorage.getItem('token');
        if (token) {
            const { supabase } = await import('../../lib/supabase.js');
            const SUPABASE_URL = supabase._url || 'https://qxmgyxjwpxkdbgldpdil.supabase.co';
            const SUPABASE_ANON = supabase._key || 'sb_publishable_aqCSbMiVxH5cSZxgssdNqw_jQZvzmA0';
            const userRes = await fetch(`${SUPABASE_URL}/auth/v1/user`, {
                headers: { 'apikey': SUPABASE_ANON, 'Authorization': `Bearer ${token}` }
            });
            if (userRes.ok) {
                const authUser = await userRes.json().catch(() => null);
                if (authUser?.id) {
                    const { data: uRows } = await supabase.schema('shared')
                        .from('users')
                        .select('company_id')
                        .eq('user_id', authUser.id)
                        .limit(1);
                    if (uRows && uRows[0]?.company_id) {
                        compId = uRows[0].company_id;
                        try { localStorage.setItem('company_id', compId); } catch (_) {}
                        return compId;
                    }
                }
            }
        }
    } catch (e) {
        console.warn('[Billing] Fallback company resolution error:', e);
    }

    return null;
}

// ── Active Add-ons Loader ──────────────────────────────────────

export async function loadActiveAddons(supabase, subscriptionId, companyId) {
    if (!subscriptionId && !companyId) {
        state.activeAddons = [];
        state.activeAddonIds = [];
        state.addonsLoaded = true;
        renderActiveAddons();
        return;
    }

    try {
        // Query subscription_add_ons for current company/subscription where status is active or cancelling
        let query = supabase.schema('platform')
            .from('subscription_add_ons')
            .select('id, subscription_id, company_id, addon_id, addon_name, price, status, started_at, ended_at, billing_interval, total_duration_days')
            .in('status', ['active', 'cancelling']);

        if (companyId) {
            query = query.eq('company_id', companyId);
        } else if (subscriptionId) {
            query = query.eq('subscription_id', subscriptionId);
        }

        const { data: addOnsData, error: addOnsErr } = await query;

        if (addOnsErr) {
            console.error('[Billing] Error fetching active add-ons:', addOnsErr);
            state.activeAddons = [];
            state.activeAddonIds = [];
            state.addonsLoaded = true;
            renderActiveAddons();
            return;
        }

        // Also query add_ons table to resolve master metadata
        const addonIds = [...new Set((addOnsData || []).map(r => r.addon_id).filter(Boolean))];
        let masterMap = {};
        if (addonIds.length > 0) {
            try {
                const { data: masterRows } = await supabase.schema('platform')
                    .from('add_ons')
                    .select('addon_id, name, description')
                    .in('addon_id', addonIds);
                (masterRows || []).forEach(m => {
                    masterMap[m.addon_id] = m;
                });
            } catch (_) {}
        }

        const now = Date.now();
        const validRows = (addOnsData || []).filter(row => {
            const st = (row.status || '').toLowerCase();
            if (st === 'cancelled' || st === 'superseded') return false;
            if (row.ended_at && new Date(row.ended_at).getTime() < now) {
                return false; // Period has passed
            }
            return true;
        });

        const items = validRows.map(row => {
            const master = masterMap[row.addon_id] || {};
            const rawName = row.addon_name || master.name || 'Add-on';
            // Capitalize add-on names nicely (e.g. "add-on 1" -> "Add-on 1")
            const displayName = rawName.charAt(0).toUpperCase() + rawName.slice(1);
            const visual = getAddonVisualMeta(rawName + ' ' + (master.description || ''));
            const isCancelling = (row.status || '').toLowerCase() === 'cancelling';
            return {
                id: row.addon_id,
                subAddonId: row.id,
                name: displayName,
                price: Number(row.price) != null ? Number(row.price) : (Number(master.price) || 0),
                status: isCancelling ? 'cancelling' : (row.status || 'active'),
                startedAt: row.started_at,
                endedAt: row.ended_at,
                billingInterval: row.billing_interval || 'month',
                totalDurationDays: row.total_duration_days || null,
                icon: visual.icon,
                theme: visual.theme
            };
        });

        state.activeAddons = items;
        state.activeAddonIds = items.map(item => item.id);
        state.addonsLoaded = true;

        syncCatalogWithActiveAddons();
        renderActiveAddons();
        renderAvailableAddons(_renderCallbacks.openAddAddonModal);
        renderBillingSummary();
    } catch (err) {
        console.error('[Billing] Failed to load active add-ons:', err);
        state.activeAddons = [];
        state.activeAddonIds = [];
        state.addonsLoaded = true;
        syncCatalogWithActiveAddons();
        renderActiveAddons();
        renderBillingSummary();
    }
}

// ── Available Add-ons Catalog Loader ──────────────────────────

export async function loadAvailableAddonsCatalog(supabase) {
    if (!supabase) return;
    try {
        let { data, error } = await supabase.schema('platform')
            .from('add_ons')
            .select('*')
            .eq('status', 'active');

        if (error || !data || data.length === 0) {
            const fallbackRes = await supabase.schema('platform')
                .from('add_ons')
                .select('*');
            if (!fallbackRes.error && fallbackRes.data && fallbackRes.data.length > 0) {
                data = fallbackRes.data;
            }
        }

        if (data && data.length > 0) {
            const dynamicList = data.map(item => {
                const rawName = item.name || 'Add-on';
                const displayName = rawName.charAt(0).toUpperCase() + rawName.slice(1);
                const visual = getAddonVisualMeta(rawName + ' ' + (item.description || ''));
                return {
                    id: item.addon_id || item.id,
                    name: displayName,
                    desc: item.description || '',
                    price: Number(item.price_monthly) || Number(item.price) || 0,
                    priceMonthly: Number(item.price_monthly) || Number(item.price) || 0,
                    priceYearly: Number(item.price_yearly) || 0,
                    durationMonthly: Number(item.duration_monthly) || 30,
                    durationYearly: Number(item.duration_yearly) || 365,
                    icon: visual.icon,
                    theme: visual.theme
                };
            });

            setCatalogAddons(dynamicList);
        }
        // Always ensure active add-ons remain in the catalog
        syncCatalogWithActiveAddons();
        renderAvailableAddons(_renderCallbacks.openAddAddonModal);
    } catch (err) {
        console.error('[Billing] Failed to load available add-ons catalog:', err);
        syncCatalogWithActiveAddons();
    }
}

// ── Billing Settings Loader ────────────────────────────────────

export async function loadBillingSettings(supabase, companyId) {
    if (!supabase || !companyId) return;
    try {
        const { data, error } = await supabase.schema('app')
            .from('billing_settings')
            .select('tax_name, tax_rate, is_active')
            .eq('company_id', companyId)
            .order('created_at', { ascending: false })
            .limit(1);

        if (error) {
            console.warn('[Billing] Notice fetching billing_settings:', error.message || error);
            return;
        }

        if (data && data.length > 0) {
            const setting = data[0];
            const rateNum = setting.tax_rate != null ? Number(setting.tax_rate) : 0;
            state.taxSettings = {
                taxName: (setting.tax_name || 'GST').trim(),
                taxRate: (!isNaN(rateNum) && rateNum > 0) ? rateNum : 0,
                isActive: setting.is_active !== false,
                loaded: true
            };
        } else {
            state.taxSettings = {
                taxName: 'GST',
                taxRate: 0,
                isActive: false,
                loaded: true
            };
        }
    } catch (err) {
        console.warn('[Billing] Non-blocking warning in loadBillingSettings:', err);
    }
}

// ── Billing Information Loader ─────────────────────────────────

export async function loadBillingInformation(supabase, companyId) {
    if (!supabase || !companyId) return;
    try {
        const [billInfoRes, settingsRes, companyRes] = await Promise.all([
            supabase.schema('shared')
                .from('company_billing_information')
                .select('*')
                .eq('company_id', companyId)
                .order('created_at', { ascending: false })
                .limit(1),
            supabase.schema('shared')
                .from('company_settings')
                .select('legal_business_name, display_name, primary_contact_email, primary_contact_phone, billing_same_as_primary, billing_contact_email, billing_contact_phone, registered_address_line1, registered_address_line2, registered_city, registered_state, registered_pin_code, registered_country, pan_number, gst_registrations')
                .eq('company_id', companyId)
                .limit(1),
            supabase.schema('shared')
                .from('companies')
                .select('company_name, display_name, owner_email, owner_phone')
                .eq('company_id', companyId)
                .limit(1)
        ]);

        if (billInfoRes.error) {
            console.warn('[Billing] Notice fetching company_billing_information:', billInfoRes.error.message || billInfoRes.error);
        }

        const billRow = billInfoRes.data?.[0] || {};
        const settingsRow = settingsRes.data?.[0] || {};
        const companyRow = companyRes.data?.[0] || {};

        let ctxLegalName = '';
        try {
            const ctx = JSON.parse(localStorage.getItem('appContext') || '{}');
            ctxLegalName = ctx.company?.display_name || ctx.company?.company_name || '';
        } catch (_) {}

        let settingsGst = '';
        if (Array.isArray(settingsRow.gst_registrations) && settingsRow.gst_registrations.length > 0) {
            const firstGst = settingsRow.gst_registrations[0];
            settingsGst = typeof firstGst === 'string' ? firstGst : (firstGst?.gstin || firstGst?.gst_number || '');
        }

        const usePrimary = settingsRow.billing_same_as_primary !== false;
        const resolvedEmail = billRow.billing_email ||
            (usePrimary ? settingsRow.primary_contact_email : (settingsRow.billing_contact_email || settingsRow.primary_contact_email)) ||
            companyRow.owner_email || '';
        const resolvedPhone = billRow.billing_phone ||
            (usePrimary ? settingsRow.primary_contact_phone : (settingsRow.billing_contact_phone || settingsRow.primary_contact_phone)) ||
            companyRow.owner_phone || '';

        const resolvedLegalName =
            settingsRow.legal_business_name ||
            settingsRow.display_name ||
            companyRow.display_name ||
            companyRow.company_name ||
            ctxLegalName || '';

        state.billingInfo = {
            id: billRow.id || null,
            legalName: resolvedLegalName,
            gstin: billRow.gstin || settingsGst || '',
            pan: billRow.pan || settingsRow.pan_number || '',
            email: resolvedEmail,
            phone: resolvedPhone,
            addressLine1: billRow.address_line_1 || settingsRow.registered_address_line1 || '',
            addressLine2: billRow.address_line_2 || settingsRow.registered_address_line2 || '',
            city: billRow.city || settingsRow.registered_city || '',
            district: billRow.district || '',
            state: billRow.state || settingsRow.registered_state || '',
            pincode: billRow.pin_code || settingsRow.registered_pin_code || '',
            country: billRow.country || settingsRow.registered_country || 'India',
            loaded: true
        };
        renderBillingInfo();
    } catch (err) {
        console.warn('[Billing] Non-blocking warning in loadBillingInformation:', err);
    }
}

// ── Payment History Loader ─────────────────────────────────────

export async function loadPaymentHistory(supabase, companyId) {
    if (!supabase || !companyId) {
        state.paymentHistory = [];
        renderPaymentHistory(_renderCallbacks.openInvoiceModal);
        return;
    }

    try {
        const [paymentsRes, plansRes, subsRes, invoicesRes] = await Promise.all([
            supabase.schema('platform')
                .from('payments')
                .select('id, subscription_id, invoice_id, razorpay_payment_id, razorpay_order_id, razorpay_invoice_id, razorpay_subscription_id, amount_minor, status, refund_status, refunded_amount_minor, payment_method, payment_type, metadata, captured_at, authorized_at, failed_at, failure_description, created_at, plan_id')
                .eq('company_id', companyId)
                .order('created_at', { ascending: false }),
            supabase.schema('platform')
                .from('plans')
                .select('plan_id, plan_name'),
            supabase.schema('platform')
                .from('subscriptions')
                .select('id, plan_id, plan_name, billing_cycle, metadata')
                .eq('company_id', companyId),
            supabase.schema('platform')
                .from('subscription_invoices')
                .select('id, razorpay_invoice_id, invoice_number, invoice_url, amount_due_minor, amount_paid_minor, billing_period_start_at, billing_period_end_at, issued_at, paid_at')
                .eq('company_id', companyId)
        ]);

        if (paymentsRes.error) {
            console.warn('[Billing] Error loading payment history from payments table:', paymentsRes.error.message || paymentsRes.error);
            state.paymentHistory = [];
            renderPaymentHistory(_renderCallbacks.openInvoiceModal);
            return;
        }

        const data = paymentsRes.data || [];
        const planNameMap = new Map();
        (plansRes.data || []).forEach(pl => {
            if (pl?.plan_id && pl?.plan_name) planNameMap.set(pl.plan_id, pl.plan_name);
        });
        const subMap = new Map();
        (subsRes.data || []).forEach(s => {
            if (s?.id) subMap.set(s.id, s);
        });
        const invById = new Map();
        const invByRzpId = new Map();
        (invoicesRes.data || []).forEach(inv => {
            if (inv?.id) invById.set(inv.id, inv);
            if (inv?.razorpay_invoice_id) invByRzpId.set(inv.razorpay_invoice_id, inv);
        });

        const toPlanTitle = (rawName) => {
            const clean = String(rawName || '').trim();
            if (!clean) return 'Subscription';
            const formatted = clean.charAt(0).toUpperCase() + clean.slice(1).toLowerCase();
            return formatted.toLowerCase().endsWith('plan') ? formatted : `${formatted} Plan`;
        };

        const formatMethod = (raw) => {
            const m = String(raw || '').trim().toLowerCase();
            if (!m) return 'Razorpay';
            if (m === 'upi') return 'UPI';
            if (m === 'card') return 'Card';
            if (m === 'netbanking') return 'NetBanking';
            if (m === 'wallet') return 'Wallet';
            if (m === 'emandate') return 'eMandate';
            return m.charAt(0).toUpperCase() + m.slice(1);
        };

        const formatStatus = (raw) => {
            const st = String(raw || '').trim().toLowerCase();
            if (st === 'captured' || st === 'paid') return 'Paid';
            if (st === 'partially_refunded') return 'Partially Refunded';
            if (st === 'refunded') return 'Refunded';
            if (st === 'failed') return 'Failed';
            if (st === 'authorized' || st === 'created' || st === 'pending') return 'Pending';
            return st ? st.charAt(0).toUpperCase() + st.slice(1) : 'Paid';
        };

        state.paymentHistory = data.map(row => {
            const meta = (row.metadata && typeof row.metadata === 'object') ? row.metadata : {};
            const isAddonPurchase = meta.type === 'addon_purchase' || (row.payment_type === 'one_time' && Array.isArray(meta.items));
            const subInfo = row.subscription_id ? subMap.get(row.subscription_id) : null;
            const resolvedRawPlan =
                (row.plan_id && planNameMap.get(row.plan_id)) ||
                subInfo?.plan_name ||
                (subInfo?.plan_id && planNameMap.get(subInfo.plan_id)) ||
                (state.plan && state.plan.name) ||
                '';
            const planTitle = toPlanTitle(resolvedRawPlan);
            const formattedDate = formatDateDisplay(row.created_at);
            // amount_minor is in paise → convert to rupees
            const amt = (Number(row.amount_minor) || 0) / 100;
            const displayMethod = formatMethod(row.payment_method);
            const displayStatus = formatStatus(row.status);
            const invInfo = (row.invoice_id && invById.get(row.invoice_id)) ||
                (row.razorpay_invoice_id && invByRzpId.get(row.razorpay_invoice_id)) ||
                null;
            const displayId = invInfo?.invoice_number || row.razorpay_invoice_id || row.razorpay_order_id || row.razorpay_payment_id || `PAY-${row.id}`;
            const paidDateDisplay = formatDateDisplay(invInfo?.paid_at || row.captured_at || row.created_at);

            if (isAddonPurchase && Array.isArray(meta.items) && meta.items.length > 0) {
                const addonNames = meta.items.map(it => it.addon_name || 'Add-on');
                const desc = meta.items.length === 1
                    ? `Add-on Pass: ${addonNames[0]}`
                    : `Add-on Passes (${meta.items.length})`;
                const firstItem = meta.items[0];
                const firstDays = firstItem.duration_days || (firstItem.billing_interval === 'year' ? 365 : 30);
                const firstUntil = firstItem.new_ended_at ? `Active until ${formatDateDisplay(firstItem.new_ended_at)}` : '';
                const subtitle = meta.items.length === 1
                    ? [`${firstDays}-day prepaid pass`, firstUntil].filter(Boolean).join(' • ')
                    : addonNames.join(', ');
                const validityPeriod = (meta.items.length === 1 && firstItem.started_at && firstItem.new_ended_at)
                    ? `${formatDateDisplay(firstItem.started_at)} – ${formatDateDisplay(firstItem.new_ended_at)}`
                    : '';

                const invoiceItems = meta.items.map(it => {
                    const days = it.duration_days || (it.billing_interval === 'year' ? 365 : 30);
                    const untilLabel = it.new_ended_at ? ` until ${formatDateDisplay(it.new_ended_at)}` : '';
                    const verb = it.action === 'extend' ? 'Extended' : 'Active';
                    return {
                        name: `${it.addon_name || 'Add-on'} (${days}-day prepaid pass)`,
                        subtitle: `${verb}${untilLabel}`,
                        amount: it.price_rupees != null ? Number(it.price_rupees) : ((Number(it.amount_minor) || 0) / 100),
                        isAddon: true
                    };
                });

                return {
                    id: displayId,
                    documentType: 'Receipt',
                    date: paidDateDisplay,
                    rawDate: row.created_at,
                    description: desc,
                    subtitle,
                    billingPeriod: validityPeriod,
                    invoiceUrl: '',
                    isAddonPurchase: true,
                    amount: amt,
                    method: displayMethod,
                    paymentRef: row.razorpay_payment_id || '—',
                    status: displayStatus,
                    addons: meta.items.map(it => it.addon_id).filter(Boolean),
                    items: invoiceItems,
                    taxIncluded: true
                };
            }

            const isMandateAuth = Boolean(meta.is_mandate_auth || String(meta.source || '').includes('mandate_auth'));
            if (isMandateAuth) {
                const subMeta = (subInfo?.metadata && typeof subInfo.metadata === 'object') ? subInfo.metadata : {};
                const flowLabel = subMeta.flow_type === 'cycle_change_checkout'
                    ? 'Billing cycle switch mandate verification (auto-refunded)'
                    : 'Scheduled downgrade mandate verification (auto-refunded)';

                return {
                    id: displayId,
                    documentType: 'Receipt',
                    date: formattedDate,
                    rawDate: row.created_at,
                    description: `${planTitle} — Mandate Verification`,
                    subtitle: flowLabel,
                    billingPeriod: '',
                    invoiceUrl: '',
                    amount: amt,
                    method: displayMethod,
                    paymentRef: row.razorpay_payment_id || '—',
                    status: displayStatus,
                    addons: [],
                    items: [
                        {
                            name: `${planTitle} — UPI AutoPay Mandate Verification`,
                            subtitle: flowLabel,
                            amount: amt,
                            isPlan: true
                        }
                    ],
                    taxIncluded: true
                };
            }

            const rawCycle = String(subInfo?.billing_cycle || '').trim().toLowerCase();
            const cycleLabel = (rawCycle === 'yearly' || rawCycle === 'annual' || rawCycle === 'annually') ? 'Annual' : 'Monthly';
            const subMeta = (subInfo?.metadata && typeof subInfo.metadata === 'object') ? subInfo.metadata : {};
            const isUpgrade = subMeta.flow_type === 'upgrade' || subMeta.source === 'upgrade-subscription';
            const paymentKind = row.payment_type === 'recurring'
                ? `${cycleLabel} renewal`
                : (isUpgrade ? `${cycleLabel} plan upgrade` : `${cycleLabel} subscription`);
            const subPeriod = (invInfo?.billing_period_start_at && invInfo?.billing_period_end_at)
                ? `${formatDateDisplay(invInfo.billing_period_start_at)} – ${formatDateDisplay(invInfo.billing_period_end_at)}`
                : '';

            return {
                id: displayId,
                documentType: 'Invoice',
                date: paidDateDisplay,
                rawDate: row.created_at,
                description: `${planTitle} (${cycleLabel})`,
                subtitle: paymentKind.charAt(0).toUpperCase() + paymentKind.slice(1),
                billingPeriod: subPeriod,
                invoiceUrl: invInfo?.invoice_url || '',
                amount: amt,
                method: displayMethod,
                paymentRef: row.razorpay_payment_id || '—',
                status: displayStatus,
                addons: [],
                items: [
                    {
                        name: `${planTitle} — ${cycleLabel} Subscription`,
                        subtitle: paymentKind.charAt(0).toUpperCase() + paymentKind.slice(1),
                        amount: amt,
                        isPlan: true
                    }
                ],
                taxIncluded: true
            };
        });

        // Set payment method display from most recent paid transaction
        if (data && data.length > 0) {
            const latest = data[0];
            const rawMethod = (latest.payment_method || '').toLowerCase().trim();
            state.paymentMethod.paymentRef = latest.razorpay_payment_id || '';
            state.paymentMethod.lastPaidDate = formatDateDisplay(latest.created_at);
            state.paymentMethod.methodName = latest.payment_method || 'Razorpay';

            if (rawMethod.includes('card')) {
                state.paymentMethod.type = 'card';
                state.paymentMethod.brand = 'Card';
            } else if (rawMethod.includes('upi')) {
                state.paymentMethod.type = 'upi';
                state.paymentMethod.upiApp = 'UPI';
            } else if (rawMethod.includes('netbanking')) {
                state.paymentMethod.type = 'netbanking';
            } else {
                state.paymentMethod.type = 'online';
                state.paymentMethod.brand = 'Razorpay';
            }
            renderPaymentMethod();
        }

        renderPaymentHistory(_renderCallbacks.openInvoiceModal);
    } catch (err) {
        console.warn('[Billing] Non-blocking warning in loadPaymentHistory:', err);
        state.paymentHistory = [];
        renderPaymentHistory(_renderCallbacks.openInvoiceModal);
    }
}

// ── Plan Features Loader ───────────────────────────────────────

export async function loadPlanFeatures(supabase, planId) {
    if (!planId) {
        state.features = { included: [], excluded: [], loaded: true };
        renderPlanFeatures();
        return;
    }

    try {
        // Import MODULES_META for existing ordering and human-readable feature labels
        // Dynamic import preserved — must remain lazy
        let modulesMeta = [];
        try {
            const mod = await import('../../config/feature-registry.js');
            if (mod && mod.MODULES_META) modulesMeta = mod.MODULES_META;
        } catch (metaErr) {
            console.warn('[Billing] Could not import feature-registry.js:', metaErr);
        }

        const metaMap = new Map((modulesMeta || []).map((m, idx) => [m.key, { label: m.label, order: idx }]));

        function getFeatureInfo(key) {
            if (metaMap.has(key)) {
                return metaMap.get(key);
            }
            const label = formatFeatureLabel(key);
            return { label, order: 999 };
        }

        // 1. Fetch all distinct feature keys across plan_features (master catalog)
        // 2. Fetch feature keys for the current plan_id
        const [allRes, planRes] = await Promise.all([
            supabase.schema('platform').from('plan_features').select('feature_key'),
            supabase.schema('platform').from('plan_features').select('feature_key').eq('plan_id', planId)
        ]);

        if (allRes.error) {
            console.error('[Billing] Error fetching plan_features catalog:', allRes.error);
        }
        if (planRes.error) {
            console.error('[Billing] Error fetching plan-specific features:', planRes.error);
        }

        const allFeatureKeys = parseRawFeatureKeys(allRes.data);
        const includedKeys = parseRawFeatureKeys(planRes.data);
        const includedKeySet = new Set(includedKeys);
        const notIncludedKeys = allFeatureKeys.filter(k => !includedKeySet.has(k));

        const sortFeatures = (keys) => {
            return [...keys].sort((a, b) => {
                const orderA = getFeatureInfo(a).order;
                const orderB = getFeatureInfo(b).order;
                if (orderA !== orderB) return orderA - orderB;
                return a.localeCompare(b);
            });
        };

        state.features = {
            included: sortFeatures(includedKeys).map(k => getFeatureInfo(k).label),
            excluded: sortFeatures(notIncludedKeys).map(k => getFeatureInfo(k).label),
            loaded: true
        };

        renderPlanFeatures();
    } catch (err) {
        console.error('[Billing] Failed to load plan features:', err);
        state.features.loaded = true;
        renderPlanFeatures();
    }
}

export async function loadScheduledPlanChange(supabase, subscriptionId) {
    state.scheduledPlanChange = null;
    if (!supabase || !subscriptionId) return null;

    try {
        const { data: rows, error } = await supabase.schema('platform')
            .from('subscription_plan_changes')
            .select('id, new_plan_id, new_billing_cycle, new_amount_minor, change_type, change_timing, status, effective_at, requested_at')
            .eq('subscription_id', subscriptionId)
            .in('status', ['requested', 'scheduled'])
            .order('requested_at', { ascending: false })
            .limit(1);

        if (error || !Array.isArray(rows) || rows.length === 0) {
            return null;
        }

        const row = rows[0];
        let newPlanName = '';
        if (row.new_plan_id) {
            const { data: planRow } = await supabase.schema('platform')
                .from('plans')
                .select('plan_name')
                .eq('plan_id', row.new_plan_id)
                .maybeSingle();
            if (planRow?.plan_name) {
                newPlanName = planRow.plan_name;
            }
        }

        state.scheduledPlanChange = {
            id: row.id,
            newPlanId: row.new_plan_id,
            newPlanName,
            newBillingCycle: row.new_billing_cycle || null,
            newAmountMinor: row.new_amount_minor ?? null,
            changeType: row.change_type || 'downgrade',
            changeTiming: row.change_timing || 'cycle_end',
            status: row.status,
            effectiveAt: row.effective_at || null
        };
        return state.scheduledPlanChange;
    } catch (err) {
        console.warn('[Billing] Scheduled plan change lookup warning:', err);
        return null;
    }
}

// ── Master Unified Read RPC Loader ─────────────────────────────

export async function loadActiveSubscriptionViaRpc(supabase, companyId) {
    if (!supabase || !companyId) return false;
    try {
        const { data: rawRes, error: rpcErr } = await supabase.rpc('get_company_subscription_details', {
            p_company_id: companyId
        });

        if (rpcErr) {
            console.warn('[Billing] RPC get_company_subscription_details error, using fallback:', rpcErr.message || rpcErr);
            return false;
        }

        let rpcRes = rawRes;
        if (Array.isArray(rawRes) && rawRes[0]) {
            rpcRes = rawRes[0].subscription_details || rawRes[0];
        } else if (rawRes?.subscription_details) {
            rpcRes = rawRes.subscription_details;
        }

        if (!rpcRes || rpcRes.success === false) {
            console.warn('[Billing] RPC get_company_subscription_details unsuccessful:', rpcRes?.message);
            return false;
        }

        // 1. Process Subscription
        const sub = rpcRes.subscription;
        if (!sub) {
            state.currentMode = 'noplan';
            state.localSubscriptionId = null;
            state.razorpaySubscriptionId = null;
            state.subscriptionId = null;
            state.planId = null;
            state.features = { included: [], excluded: [], loaded: true };
            state.activeAddons = [];
            state.activeAddonIds = [];
            state.addonsLoaded = true;
        } else {
            // ── Subscription identifiers ──────────────────────────────────
            // subscriptions.id        → local UUID primary key (for cancel calls)
            // subscriptions.razorpay_subscription_id → "sub_..." text (from Razorpay)
            // The RPC may return either or both. Prefer the explicit columns.
            state.localSubscriptionId    = sub.id || sub.local_id || null;
            state.razorpaySubscriptionId = sub.razorpay_subscription_id || null;
            // Legacy alias — some render modules still read state.subscriptionId.
            // Keep it set to the razorpay ID so display labels remain correct.
            state.subscriptionId         = state.razorpaySubscriptionId || state.localSubscriptionId;
            state.planId = sub.plan_id || null;

            const rawStatus = (sub.status || 'Active').trim().toLowerCase();
            const isAutoRenew = sub.auto_renew !== false;
            const isCancelAtCycleEnd = sub.cancel_at_cycle_end === true;
            const isExpired = rawStatus === 'expired';
            const isTrialSub = sub.is_trial === true || rawStatus === 'trial';
            const isTrialCancelled = isTrialSub && rawStatus === 'cancelled';
            const isScheduledCancellation = !isTrialCancelled && (isCancelAtCycleEnd ||
                ((rawStatus === 'active' || rawStatus === 'trial' || rawStatus === 'past_due' || rawStatus === 'cancelled') && !isAutoRenew));

            if (isExpired) {
                state.currentMode = 'noplan';
            } else if (isTrialCancelled) {
                // Trial cancelled immediately — access ends now, not at trial_end_at
                state.currentMode = 'trialCancelled';
            } else if (isScheduledCancellation || rawStatus === 'cancelled') {
                state.currentMode = 'cancelled';
            } else {
                state.currentMode = 'active';
            }

            const rawCycle = (sub.billing_cycle || 'monthly').toLowerCase().trim();
            const cycleKey = (rawCycle === 'annual' || rawCycle === 'annually' || rawCycle === 'yearly') ? 'annual' : 'monthly';
            const formattedPlanName = sub.plan_name
                ? sub.plan_name.charAt(0).toUpperCase() + sub.plan_name.slice(1)
                : '';

            // ── Amount: billing_amount_minor is in paise → convert to rupees ──
            const billingAmountRupees = sub.billing_amount_minor != null
                ? Number(sub.billing_amount_minor) / 100
                : (sub.billing_amount != null ? Number(sub.billing_amount) : 0);

            // ── Date columns: new schema uses *_at suffix instead of *_date ──
            const periodStart = sub.current_period_start_at || sub.subscription_start_date || null;
            const periodEnd   = sub.current_period_end_at   || sub.subscription_end_date   || null;

            // For a cancelled trial, effective end is cancelled_at (not trial_end_at)
            const effectivePeriodEnd = isTrialCancelled
                ? (sub.cancelled_at || periodEnd)
                : periodEnd;

            state.plan = {
                name: formattedPlanName,
                cycle: cycleKey,
                price: billingAmountRupees,
                startDate: formatDateDisplay(periodStart),
                validUntil: formatDateDisplay(effectivePeriodEnd),
                nextBillingDate: (!isAutoRenew || isScheduledCancellation || rawStatus === 'cancelled')
                    ? 'None'
                    : (sub.next_billing_at ? formatDateDisplay(sub.next_billing_at) : 'None'),
                status: isScheduledCancellation ? 'Active' : (rawStatus.charAt(0).toUpperCase() + rawStatus.slice(1)),
                autoRenew: isAutoRenew,
                // New trial / cancellation fields
                isTrial: isTrialSub,
                trialEndAt: sub.trial_end_at || null,
                cancelledAt: sub.cancelled_at || null,
                cancelAtCycleEnd: isCancelAtCycleEnd,
                cancellationRequested: isCancelAtCycleEnd || Boolean(sub.cancellation_requested_at),
                cancellationRequestedAt: sub.cancellation_requested_at || null
            };
        }

        // 2. Process Features with feature-registry labels
        let modulesMeta = [];
        try {
            const mod = await import('../../config/feature-registry.js');
            if (mod && mod.MODULES_META) modulesMeta = mod.MODULES_META;
        } catch (_) {}
        const metaMap = new Map((modulesMeta || []).map((m, idx) => [m.key, { label: m.label, order: idx }]));

        function getFeatureInfo(key) {
            if (metaMap.has(key)) return metaMap.get(key);
            const label = formatFeatureLabel(key);
            return { label, order: 999 };
        }

        const sortFeatures = (keys) => {
            return [...keys].sort((a, b) => {
                const orderA = getFeatureInfo(a).order;
                const orderB = getFeatureInfo(b).order;
                if (orderA !== orderB) return orderA - orderB;
                return a.localeCompare(b);
            });
        };

        const rawIncluded = rpcRes.features?.included_keys || [];
        const rawExcluded = rpcRes.features?.excluded_keys || [];
        const includedKeys = parseRawFeatureKeys(rawIncluded);
        const includedKeySet = new Set(includedKeys);
        const excludedKeys = parseRawFeatureKeys(rawExcluded).filter(k => !includedKeySet.has(k));

        state.features = {
            included: sortFeatures(includedKeys).map(k => getFeatureInfo(k).label),
            excluded: sortFeatures(excludedKeys).map(k => getFeatureInfo(k).label),
            loaded: true
        };

        // 3. Process Available Add-ons Catalog
        if (rpcRes.available_addons && rpcRes.available_addons.length > 0) {
            const dynamicList = rpcRes.available_addons.map(item => {
                const rawName = item.name || 'Add-on';
                const displayName = rawName.charAt(0).toUpperCase() + rawName.slice(1);
                const visual = getAddonVisualMeta(rawName + ' ' + (item.description || ''));
                return {
                    id: item.id,
                    name: displayName,
                    desc: item.description || '',
                    price: Number(item.price) != null ? Number(item.price) : 0,
                    priceMonthly: Number(item.price_monthly) || 0,
                    priceYearly: Number(item.price_yearly) || 0,
                    icon: visual.icon,
                    theme: visual.theme
                };
            });
            setCatalogAddons(dynamicList);
        }

        // 4. Process Active Add-ons
        const activeItems = (rpcRes.active_addons || []).map(row => {
            const rawName = row.name || 'Add-on';
            const displayName = rawName.charAt(0).toUpperCase() + rawName.slice(1);
            const visual = getAddonVisualMeta(rawName + ' ' + (row.description || ''));
            return {
                id: row.id,
                subAddonId: row.sub_addon_id,
                name: displayName,
                price: Number(row.price) != null ? Number(row.price) : 0,
                status: row.status || 'active',
                startedAt: row.started_at,
                endedAt: row.ended_at,
                icon: visual.icon,
                theme: visual.theme
            };
        });
        state.activeAddons = activeItems;
        state.activeAddonIds = activeItems.map(item => item.id);
        state.addonsLoaded = true;
        syncCatalogWithActiveAddons();

        // 5. Process Billing Settings (Tax)
        const bSettings = rpcRes.billing_settings || {};
        state.taxSettings = {
            taxName: (bSettings.tax_name || 'GST').trim(),
            taxRate: Number(bSettings.tax_rate) || 0,
            isActive: bSettings.is_active !== false,
            loaded: true
        };

        // 6. Process Company Billing Information
        const bInfo = rpcRes.billing_information;
        if (bInfo) {
            // legalName is sourced from companies / company_settings (single source of truth via appContext),
            // NOT from company_billing_information.legal_business_name.
            let resolvedLegalName = '';
            try {
                const ctx = JSON.parse(localStorage.getItem('appContext') || '{}');
                resolvedLegalName = ctx.company?.display_name || ctx.company?.company_name || '';
            } catch (_) {}
            state.billingInfo = {
                id: bInfo.id,
                legalName: resolvedLegalName,
                gstin: bInfo.gstin || '',
                pan: bInfo.pan || '',
                email: bInfo.billing_email || '',
                phone: bInfo.billing_phone || '',
                addressLine1: bInfo.address_line_1 || '',
                addressLine2: bInfo.address_line_2 || '',
                city: bInfo.city || '',
                district: bInfo.district || '',
                state: bInfo.state || '',
                pincode: bInfo.pin_code || '',
                country: bInfo.country || 'India',
                loaded: true
            };
        }

        // 7. Process Payment History
        const planTitle = (state.plan && state.plan.name) ? `${state.plan.name} Plan` : 'Subscription';
        state.paymentHistory = (rpcRes.payment_history || []).map(row => {
            const formattedDate = formatDateDisplay(row.created_at);
            // Amount: amount_minor is in paise (÷100 for rupees), fallback to amount
            const amt = row.amount_minor != null ? (Number(row.amount_minor) / 100) : (Number(row.amount) || 0);
            const rawMethod = (row.payment_method || 'Razorpay').trim();
            const displayMethod = rawMethod.charAt(0).toUpperCase() + rawMethod.slice(1);
            const rawStatus = (row.status || 'paid').trim();
            const displayStatus = rawStatus.charAt(0).toUpperCase() + rawStatus.slice(1);
            const displayId = row.razorpay_invoice_id || row.razorpay_payment_id || row.invoice_id || row.payment_id || row.order_id || `PAY-${row.id}`;

            return {
                id: displayId,
                date: formattedDate,
                rawDate: row.created_at,
                description: planTitle,
                amount: amt,
                method: displayMethod,
                paymentRef: row.razorpay_payment_id || row.payment_id || row.order_id || '—',
                status: displayStatus,
                addons: [],
                items: [
                    {
                        name: `${planTitle} — Subscription Payment`,
                        subtitle: 'Core salon management & features',
                        amount: amt,
                        isPlan: true
                    }
                ]
            };
        });

        // 8. Process Payment Method (if available from payments)
        const pm = rpcRes.payment_method;
        if (pm && (pm.payment_method || pm.razorpay_payment_id || pm.payment_id)) {
            const rawMethod = (pm.payment_method || '').toLowerCase().trim();
            state.paymentMethod.paymentRef = pm.razorpay_payment_id || pm.payment_id || '';
            state.paymentMethod.lastPaidDate = formatDateDisplay(pm.created_at);
            state.paymentMethod.methodName = pm.payment_method || 'Razorpay';

            if (rawMethod.includes('card')) {
                state.paymentMethod.type = 'card';
                state.paymentMethod.brand = 'Card';
            } else if (rawMethod.includes('upi')) {
                state.paymentMethod.type = 'upi';
                state.paymentMethod.upiApp = 'UPI';
            } else if (rawMethod.includes('netbanking')) {
                state.paymentMethod.type = 'netbanking';
            } else {
                state.paymentMethod.type = 'online';
                state.paymentMethod.brand = 'Razorpay';
            }
        }

        // 8b. Load pending scheduled downgrade/change if subscription is active
        await loadScheduledPlanChange(supabase, state.localSubscriptionId);
        const rpcScheduledDowngrade = Boolean(
            state.scheduledPlanChange &&
            ['scheduled', 'requested'].includes(state.scheduledPlanChange.status) &&
            ['downgrade', 'billing_cycle_change'].includes(state.scheduledPlanChange.changeType)
        );
        if (state.plan && rpcScheduledDowngrade && String(state.plan.status || '').toLowerCase() !== 'cancelled') {
            state.currentMode = 'active';
            state.plan.status = 'Active';
            const schedDate = formatDateDisplay(state.scheduledPlanChange.effectiveAt) || state.plan.validUntil;
            if (schedDate && schedDate !== '—') {
                state.plan.nextBillingDate = schedDate;
            }
        }

        // 9. Re-render all cards
        renderCurrentPlan(_renderCallbacks.handleRenewSubscription);
        renderPlanFeatures();
        renderActiveAddons();
        renderAvailableAddons(_renderCallbacks.openAddAddonModal);
        renderBillingSummary();
        renderBillingInfo();
        renderPaymentHistory(_renderCallbacks.openInvoiceModal);
        renderPaymentMethod();
        renderSubscriptionManagement(_renderCallbacks.openCancelSubscriptionModal, _renderCallbacks.handleRenewSubscription);

        if (window.feather) feather.replace();
        console.log('[Billing] Successfully loaded subscription via unified RPC get_company_subscription_details');
        return true;
    } catch (err) {
        console.error('[Billing] Error in loadActiveSubscriptionViaRpc:', err);
        return false;
    }
}

// ── Main Subscription Orchestrator ────────────────────────────

export async function loadActiveSubscription() {
    const urlParams = new URLSearchParams(window.location.search);
    const paramState = urlParams.get('state');
    if (paramState && validModes.includes(paramState)) {
        console.log('[Billing] Dev mode override active:', paramState);
        if (paramState === 'noplan') {
            state.features = { included: [], excluded: [], loaded: true };
            state.activeAddons = [];
            state.activeAddonIds = [];
            state.addonsLoaded = true;
            renderPlanFeatures();
            renderActiveAddons();
        }
        return;
    }

    const companyId = await resolveCompanyId();
    if (!companyId) {
        console.warn('[Billing] No active company detected. Showing empty plan state.');
        state.currentMode = 'noplan';
        state.localSubscriptionId = null;
        state.razorpaySubscriptionId = null;
        state.subscriptionId = null;
        state.planId = null;
        state.scheduledPlanChange = null;
        state.features = { included: [], excluded: [], loaded: true };
        state.activeAddons = [];
        state.activeAddonIds = [];
        state.addonsLoaded = true;
        try {
            const { supabase } = await import('../../lib/supabase.js');
            await loadAvailableAddonsCatalog(supabase);
        } catch (_) {}
        renderCurrentPlan(_renderCallbacks.handleRenewSubscription);
        renderPlanFeatures();
        renderActiveAddons();
        renderSubscriptionManagement(_renderCallbacks.openCancelSubscriptionModal, _renderCallbacks.handleRenewSubscription);
        return;
    }

    try {
        const { supabase } = await import('../../lib/supabase.js');

        // Setup Realtime listener on subscriptions table for live updates
        setupSubscriptionRealtime(supabase, companyId);

        // 0. Attempt Master Unified Read RPC first
        const rpcLoaded = await loadActiveSubscriptionViaRpc(supabase, companyId);
        if (rpcLoaded) {
            return;
        }

        console.log('[Billing] RPC unavailable or returned error, falling back to direct table queries...');

        // 1. Fetch subscription for current company (prioritize active > trial > past_due > cancelled;
        //    do not select future dormant 'authenticated' or abandoned 'created' checkout rows)
        let { data: subRows, error: subErr } = await supabase.schema('platform')
            .from('subscriptions')
            .select('id, razorpay_subscription_id, company_id, plan_id, billing_cycle, billing_amount_minor, status, is_trial, trial_start_at, trial_end_at, current_period_start_at, current_period_end_at, next_billing_at, auto_renew, cancel_at_cycle_end, cancellation_requested_at, plan_name, created_at')
            .eq('company_id', companyId)
            .in('status', ['active', 'trial', 'past_due', 'cancelled'])
            .order('created_at', { ascending: false })
            .limit(10);

        if (subErr) {
            console.error('[Billing] Subscription fetch error:', subErr);
        }

        if (Array.isArray(subRows) && subRows.length > 1) {
            const rank = { active: 0, trial: 1, past_due: 2, cancelled: 3 };
            subRows.sort((a, b) => (rank[String(a.status || '').toLowerCase()] ?? 9) - (rank[String(b.status || '').toLowerCase()] ?? 9));
        }

        // Fallback to most recent subscription row for company
        if (!subRows || subRows.length === 0) {
            const { data: recentRows, error: recentErr } = await supabase.schema('platform')
                .from('subscriptions')
                .select('id, razorpay_subscription_id, company_id, plan_id, billing_cycle, billing_amount_minor, status, is_trial, trial_start_at, trial_end_at, current_period_start_at, current_period_end_at, next_billing_at, auto_renew, cancel_at_cycle_end, cancellation_requested_at, plan_name, created_at')
                .eq('company_id', companyId)
                .order('created_at', { ascending: false })
                .limit(1);

            if (!recentErr && recentRows && recentRows.length > 0) {
                subRows = recentRows;
            }
        }

        // Secondary Fallback: Lookup by current user_id if company has no subscription
        if (!subRows || subRows.length === 0) {
            try {
                const ctx = JSON.parse(localStorage.getItem('appContext') || '{}');
                const userId = ctx.user?.user_id || ctx.user?.id;
                if (userId) {
                    const { data: userSubRows } = await supabase.schema('platform')
                        .from('subscriptions')
                        .select('id, razorpay_subscription_id, company_id, plan_id, billing_cycle, billing_amount_minor, status, is_trial, trial_start_at, trial_end_at, current_period_start_at, current_period_end_at, next_billing_at, auto_renew, cancel_at_cycle_end, cancellation_requested_at, plan_name, created_at')
                        .eq('user_id', userId)
                        .order('created_at', { ascending: false })
                        .limit(1);
                    if (userSubRows && userSubRows.length > 0) {
                        subRows = userSubRows;
                    }
                }
            } catch (_) {}
        }

        if (!subRows || subRows.length === 0) {
            console.log('[Billing] No subscription record found for company:', companyId);
            state.currentMode = 'noplan';
            state.localSubscriptionId = null;
            state.razorpaySubscriptionId = null;
            state.subscriptionId = null;
            state.planId = null;
            state.features = { included: [], excluded: [], loaded: true };
            state.activeAddons = [];
            state.activeAddonIds = [];
            state.addonsLoaded = true;
            await Promise.all([
                loadAvailableAddonsCatalog(supabase),
                loadBillingSettings(supabase, companyId),
                loadBillingInformation(supabase, companyId),
                loadPaymentHistory(supabase, companyId)
            ]);
            renderCurrentPlan(_renderCallbacks.handleRenewSubscription);
            renderPlanFeatures();
            renderActiveAddons();
            renderBillingSummary();
            renderBillingInfo();
            renderSubscriptionManagement(_renderCallbacks.openCancelSubscriptionModal, _renderCallbacks.handleRenewSubscription);
            return;
        }

        const sub = subRows[0];
        // ── Subscription identifiers ──────────────────────────────────────────
        // subscriptions.id               → local UUID PK (send to cancel-subscription)
        // subscriptions.razorpay_subscription_id → "sub_..." Razorpay text ID
        state.localSubscriptionId    = sub.id || null;
        state.razorpaySubscriptionId = sub.razorpay_subscription_id || null;
        // Legacy alias kept for render modules that still read state.subscriptionId
        state.subscriptionId         = state.razorpaySubscriptionId || state.localSubscriptionId;
        state.planId = sub.plan_id || null;
        let planName = sub.plan_name;

        // 2. Fetch plan_name from plans table if plan_id exists
        if (sub.plan_id) {
            const { data: planData, error: planErr } = await supabase.schema('platform')
                .from('plans')
                .select('plan_name')
                .eq('plan_id', sub.plan_id)
                .maybeSingle();

            if (!planErr && planData?.plan_name) {
                planName = planData.plan_name;
            }
        }

        // Check if this subscription has an active scheduled downgrade first so UPI cycle-end
        // auto_renew=false isn't misclassified as an account cancellation.
        const scheduledChange = await loadScheduledPlanChange(supabase, state.localSubscriptionId);
        const hasScheduledDowngrade = Boolean(
            scheduledChange &&
            ['scheduled', 'requested'].includes(scheduledChange.status) &&
            ['downgrade', 'billing_cycle_change'].includes(scheduledChange.changeType)
        );

        const rawStatus = (sub.status || 'Active').trim().toLowerCase();
        const isAutoRenew = sub.auto_renew !== false;
        const isCancelAtCycleEnd = sub.cancel_at_cycle_end === true;
        const isExpired = rawStatus === 'expired';
        const isTrialSub = sub.is_trial === true || rawStatus === 'trial';
        const isTrialCancelled = isTrialSub && rawStatus === 'cancelled';
        const isScheduledCancellation = !isTrialCancelled && !hasScheduledDowngrade && (isCancelAtCycleEnd ||
            ((rawStatus === 'active' || rawStatus === 'trial' || rawStatus === 'past_due' || rawStatus === 'cancelled') && !isAutoRenew));

        if (isExpired) {
            state.currentMode = 'noplan';
        } else if (isTrialCancelled) {
            // Trial cancelled immediately — access ends now, not at trial_end_at
            state.currentMode = 'trialCancelled';
        } else if (isScheduledCancellation || rawStatus === 'cancelled') {
            state.currentMode = 'cancelled';
        } else {
            state.currentMode = 'active';
        }

        const rawCycle = (sub.billing_cycle || 'monthly').toLowerCase().trim();
        const cycleKey = (rawCycle === 'annual' || rawCycle === 'annually' || rawCycle === 'yearly') ? 'annual' : 'monthly';

        // Clean plan display name (e.g., "advance" -> "Advance")
        const formattedPlanName = planName
            ? planName.charAt(0).toUpperCase() + planName.slice(1)
            : '';

        // ── Amount: billing_amount_minor is in paise → convert to rupees ──────
        const billingAmountRupees = sub.billing_amount_minor != null
            ? Number(sub.billing_amount_minor) / 100
            : (sub.billing_amount != null ? Number(sub.billing_amount) : 0);

        // ── Date columns: new schema uses *_at suffix instead of *_date ────────
        const periodStart = sub.current_period_start_at || sub.subscription_start_date || null;
        const periodEnd   = sub.current_period_end_at   || sub.subscription_end_date   || null;

        // For a cancelled trial, effective end is cancelled_at (not trial_end_at)
        const effectivePeriodEnd = isTrialCancelled
            ? (sub.cancelled_at || periodEnd)
            : periodEnd;

        state.plan = {
            name: formattedPlanName,
            cycle: cycleKey,
            price: billingAmountRupees,
            startDate: formatDateDisplay(periodStart),
            validUntil: formatDateDisplay(effectivePeriodEnd),
            nextBillingDate: hasScheduledDowngrade
                ? (formatDateDisplay(scheduledChange?.effectiveAt || effectivePeriodEnd) || 'None')
                : ((!isAutoRenew || isScheduledCancellation || rawStatus === 'cancelled')
                    ? 'None'
                    : (sub.next_billing_at ? formatDateDisplay(sub.next_billing_at) : 'None')),
            status: isScheduledCancellation ? 'Active' : (rawStatus.charAt(0).toUpperCase() + rawStatus.slice(1)),
            autoRenew: isAutoRenew,
            // New trial / cancellation fields
            isTrial: isTrialSub,
            trialEndAt: sub.trial_end_at || null,
            cancelledAt: sub.cancelled_at || null,
            cancelAtCycleEnd: isCancelAtCycleEnd,
            cancellationRequested: isCancelAtCycleEnd || Boolean(sub.cancellation_requested_at),
            cancellationRequestedAt: sub.cancellation_requested_at || null
        };

        renderCurrentPlan(_renderCallbacks.handleRenewSubscription);

        // Load features, active add-ons, available add-ons catalog, billing settings,
        // billing information, and payment history in parallel
        await Promise.all([
            loadPlanFeatures(supabase, sub.plan_id),
            loadActiveAddons(supabase, state.localSubscriptionId, companyId),
            loadAvailableAddonsCatalog(supabase),
            loadBillingSettings(supabase, companyId),
            loadBillingInformation(supabase, companyId),
            loadPaymentHistory(supabase, companyId)
        ]);

        renderCurrentPlan(_renderCallbacks.handleRenewSubscription);
        renderBillingSummary();
        renderBillingInfo();
        renderPaymentMethod();
        renderSubscriptionManagement(_renderCallbacks.openCancelSubscriptionModal, _renderCallbacks.handleRenewSubscription);

        if (window.feather) feather.replace();
    } catch (err) {
        console.error('[Billing] Error loading subscription:', err);
    }
}

// ── Mutex Wrapper ──────────────────────────────────────────────
// Coupled with isSubLoading exactly as in the original.

export async function loadActiveSubscriptionOnce() {
    if (isSubLoading) return;
    isSubLoading = true;
    try {
        await loadActiveSubscription();
    } catch (err) {
        console.error('[Billing] Error in subscription load runner:', err);
    } finally {
        isSubLoading = false;
    }
}
