// scripts/plans.js - Plan selection, downgrade detection modal & upgrade routing

let currentBilling = 'monthly';

const DEFAULT_PLANS_CATALOG = {
    growth: { plan_id: null, plan_name: 'GROWTH', price_monthly: 799, price_yearly: 7999 },
    advance: { plan_id: null, plan_name: 'ADVANCE', price_monthly: 1499, price_yearly: 14999 },
    pro: { plan_id: null, plan_name: 'PRO', price_monthly: 2999, price_yearly: 29999 }
};

function fmtRupees(val) {
    const num = Number(val);
    if (isNaN(num)) return '—';
    return '₹' + num.toLocaleString('en-IN');
}

function formatDateDisplay(val) {
    if (!val) return null;
    try {
        const d = new Date(val);
        if (isNaN(d.getTime())) return null;
        return d.toLocaleDateString('en-GB', {
            day: '2-digit',
            month: 'short',
            year: 'numeric'
        });
    } catch {
        return null;
    }
}

function normalizeCycle(cycle) {
    const raw = (cycle || '').toLowerCase().trim();
    return (raw === 'annual' || raw === 'annually' || raw === 'yearly') ? 'yearly' : 'monthly';
}

function formatCycleLabel(cycle) {
    return normalizeCycle(cycle) === 'yearly' ? 'Annual' : 'Monthly';
}

function getCyclePrice(planRow, cycle) {
    if (!planRow) return null;
    const isYearly = normalizeCycle(cycle) === 'yearly';
    const raw = isYearly ? planRow.price_yearly : planRow.price_monthly;
    const parsed = Number(raw);
    return (!isNaN(parsed) && parsed > 0) ? parsed : null;
}

function resolveCompanyIdFromContext(params) {
    const paramComp = params.get('company_id');
    if (paramComp) return paramComp;
    try {
        const ctx = JSON.parse(localStorage.getItem('appContext') || '{}');
        if (ctx.company?.company_id) return ctx.company.company_id;
        if (ctx.company?.id) return ctx.company.id;
    } catch (_) {}
    return localStorage.getItem('company_id') ||
           localStorage.getItem('current_company_id') ||
           localStorage.getItem('tenant_id') ||
           null;
}

function hideFreeTrialBanner() {
    const trialPill = document.getElementById('plansTrialPill') || document.querySelector('.trial-pill');
    if (trialPill) {
        trialPill.style.display = 'none';
    }
}

function highlightCurrentPlanCard(planKey) {
    if (!planKey) return;
    const norm = planKey.toLowerCase().replace(/\s+plan$/, '').trim();

    document.querySelectorAll('.plan-card').forEach(card => {
        const cardBtn = card.querySelector('.btn-plan');
        const cardKey = (cardBtn?.getAttribute('data-plan') || '').toLowerCase().trim();
        const badge = card.querySelector('.current-plan-badge');
        if (cardKey === norm) {
            card.classList.add('is-current-plan');
            if (!badge) {
                const el = document.createElement('div');
                el.className = 'current-plan-badge';
                el.textContent = '✓ Current Plan';
                card.insertBefore(el, card.firstChild);
            }
            if (cardBtn) {
                cardBtn.textContent = 'Current Plan';
                cardBtn.classList.add('btn-current-plan');
                cardBtn.disabled = true;
            }
        } else {
            card.classList.remove('is-current-plan');
            badge?.remove();
            if (cardBtn && cardBtn.classList.contains('btn-current-plan')) {
                cardBtn.classList.remove('btn-current-plan');
                cardBtn.disabled = false;
                cardBtn.textContent = 'Select Plan';
            }
        }
    });
}

function addCycleToDate(baseDate, cycle) {
    const d = new Date(baseDate.getTime());
    if (normalizeCycle(cycle) === 'yearly') {
        d.setFullYear(d.getFullYear() + 1);
    } else {
        d.setMonth(d.getMonth() + 1);
    }
    return d;
}

function syncCompanyPlanLocalState(newPlanId, newPlanName, billingCycle) {
    const normName = String(newPlanName || '').trim();
    const normKey = normName.toLowerCase().replace(/\s+plan$/, '').trim();
    const normCycle = normalizeCycle(billingCycle) === 'yearly' ? 'yearly' : 'monthly';

    try {
        const ctxStr = localStorage.getItem('appContext');
        if (ctxStr) {
            const ctx = JSON.parse(ctxStr);
            if (ctx && typeof ctx === 'object' && ctx.company) {
                if (newPlanId) ctx.company.plan_id = newPlanId;
                if (normName) {
                    ctx.company.plan_name = normName.toUpperCase();
                    ctx.company.plan = normKey || ctx.company.plan;
                }
                ctx.company.subscription_status = 'active';
                ctx.company.subscription_type = 'PAID';
                ctx.company.billing_cycle = normCycle;
                localStorage.setItem('appContext', JSON.stringify(ctx));
            }
        }
    } catch (e) {
        console.warn('[plans] Could not sync appContext:', e);
    }

    localStorage.removeItem('userFeatures');
    localStorage.removeItem('userSubFeatures');
}

async function postEdgeJson(supabaseClient, functionSlug, payload) {
    const token = localStorage.getItem('token');
    if (!token) {
        const err = new Error('Your session has expired. Please sign in again.');
        err.code = 'NO_TOKEN';
        throw err;
    }

    const sb = supabaseClient || (await import('../lib/supabase.js')).supabase;
    const supabaseUrl = sb?._url || 'https://qxmgyxjwpxkdbgldpdil.supabase.co';
    const supabaseAnonKey = sb?._key || 'sb_publishable_aqCSbMiVxH5cSZxgssdNqw_jQZvzmA0';
    const endpoint = `${supabaseUrl}/functions/v1/${functionSlug}`;
    const body = JSON.stringify(payload);

    const doFetch = (bearer) => fetch(endpoint, {
        method: 'POST',
        headers: {
            'Content-Type': 'application/json',
            'apikey': supabaseAnonKey,
            'Authorization': `Bearer ${bearer}`
        },
        body
    });

    let res = await doFetch(token);
    if (res.status === 401 && sb?.auth?.refreshSession) {
        try {
            const refreshed = await sb.auth.refreshSession();
            const freshToken = refreshed?.data?.session?.access_token;
            if (freshToken) {
                res = await doFetch(freshToken);
            }
        } catch (_) {}
    }

    const data = await res.json().catch(() => ({}));
    return { res, data };
}

function setBilling(mode) {
    currentBilling = mode;

    // Update toggle button styles
    const monthlyBtn = document.getElementById('toggleMonthly');
    const annualBtn  = document.getElementById('toggleAnnual');
    const primary = getComputedStyle(document.documentElement).getPropertyValue('--primary').trim() || '#6366f1';

    if (mode === 'annual') {
        if (annualBtn) {
            annualBtn.style.background = primary;
            annualBtn.style.color      = 'white';
        }
        if (monthlyBtn) {
            monthlyBtn.style.background = 'transparent';
            monthlyBtn.style.color      = '#64748b';
        }
    } else {
        if (monthlyBtn) {
            monthlyBtn.style.background = primary;
            monthlyBtn.style.color      = 'white';
        }
        if (annualBtn) {
            annualBtn.style.background = 'transparent';
            annualBtn.style.color      = '#64748b';
        }
    }

    // Update standard plan prices via data-attributes
    document.querySelectorAll('.amount[data-monthly]').forEach(el => {
        el.textContent = el.getAttribute('data-' + mode);
    });
    document.querySelectorAll('.period[data-monthly]').forEach(el => {
        el.textContent = el.getAttribute('data-' + mode);
    });

    if (typeof window.__refreshPlanCardsUI === 'function') {
        window.__refreshPlanCardsUI();
    }
}

// Expose to window for inline onclick handlers in plans.html
window.setBilling = setBilling;

async function fetchPlansCatalog(supabase) {
    const byName = {
        growth: { ...DEFAULT_PLANS_CATALOG.growth },
        advance: { ...DEFAULT_PLANS_CATALOG.advance },
        pro: { ...DEFAULT_PLANS_CATALOG.pro }
    };
    const byId = {};

    try {
        const { data: rows, error } = await supabase.schema('platform')
            .from('plans')
            .select('plan_id, plan_name, price_monthly, price_yearly, status')
            .eq('status', 'active');

        if (!error && Array.isArray(rows) && rows.length > 0) {
            rows.forEach(row => {
                const key = (row.plan_name || '').toLowerCase().trim();
                if (!key) return;
                byName[key] = row;
                if (row.plan_id) byId[row.plan_id] = row;
            });
        }
    } catch (err) {
        console.warn('[plans] Could not fetch plans catalog, using defaults:', err);
    }

    return { byName, byId };
}

async function fetchCurrentSubscription(supabase, companyId) {
    const token = localStorage.getItem('token');
    if (!token || !companyId) return null;

    try {
        const { data: subRows, error: subErr } = await supabase.schema('platform')
            .from('subscriptions')
            .select('id, razorpay_subscription_id, company_id, plan_id, plan_name, billing_cycle, billing_amount_minor, status, is_trial, trial_end_at, current_period_end_at, next_billing_at, auto_renew, cancel_at_cycle_end, customer_name, customer_email, customer_phone, created_at')
            .eq('company_id', companyId)
            .in('status', ['active', 'trial', 'past_due'])
            .order('created_at', { ascending: false })
            .limit(10);

        if (!subErr && Array.isArray(subRows) && subRows.length > 0) {
            const rank = { active: 0, trial: 1, past_due: 2 };
            subRows.sort((a, b) => (rank[String(a.status || '').toLowerCase()] ?? 9) - (rank[String(b.status || '').toLowerCase()] ?? 9));
            return subRows[0];
        }
    } catch (err) {
        console.warn('[plans] Direct subscriptions lookup warning:', err);
    }

    // Secondary fallback via unified RPC if direct select returned nothing
    try {
        const { data: rawRes, error: rpcErr } = await supabase.rpc('get_company_subscription_details', {
            p_company_id: companyId
        });
        if (!rpcErr && rawRes) {
            const rpcObj = Array.isArray(rawRes) ? (rawRes[0]?.subscription_details || rawRes[0]) : (rawRes.subscription_details || rawRes);
            if (rpcObj?.subscription) {
                return rpcObj.subscription;
            }
        }
    } catch (rpcErr) {
        console.warn('[plans] RPC subscription lookup warning:', rpcErr);
    }

    return null;
}

async function fetchPendingPlanChange(supabase, subscriptionId) {
    if (!supabase || !subscriptionId) return null;
    try {
        const { data: rows, error } = await supabase.schema('platform')
            .from('subscription_plan_changes')
            .select('id, subscription_id, company_id, old_plan_id, new_plan_id, old_billing_cycle, new_billing_cycle, new_amount_minor, change_type, change_timing, status, effective_at, requested_at')
            .eq('subscription_id', subscriptionId)
            .in('status', ['requested', 'scheduled'])
            .order('requested_at', { ascending: false })
            .limit(1);

        if (error) {
            console.warn('[plans] Could not fetch pending plan change:', error);
            return null;
        }
        return (Array.isArray(rows) && rows.length > 0) ? rows[0] : null;
    } catch (err) {
        console.warn('[plans] Pending plan change lookup exception:', err);
        return null;
    }
}

async function fetchSubscriptionPaymentMethod(supabase, subscriptionId) {
    if (!supabase || !subscriptionId) return '';
    try {
        const { data: rows, error } = await supabase.schema('platform')
            .from('payments')
            .select('payment_method')
            .eq('subscription_id', subscriptionId)
            .in('status', ['captured', 'authorized', 'partially_refunded', 'refunded'])
            .order('created_at', { ascending: false })
            .limit(1);

        if (error || !Array.isArray(rows) || rows.length === 0) return '';
        return String(rows[0].payment_method || '').trim().toLowerCase();
    } catch (_) {
        return '';
    }
}

function markScheduledPlanChangeUI(pendingChange, plansCatalog, activeSubscription) {
    if (!pendingChange) return;

    const targetPlanRow = (pendingChange.new_plan_id && plansCatalog?.byId?.[pendingChange.new_plan_id]) || null;
    const targetPlanNameRaw = targetPlanRow?.plan_name || pendingChange.new_plan_name || '';
    const targetPlanKey = targetPlanNameRaw.toLowerCase().replace(/\s+plan$/, '').trim();
    const targetUpper = (targetPlanNameRaw || 'your new plan').toUpperCase();
    const isRequestedOnly = pendingChange.status === 'requested';
    const targetCycle = normalizeCycle(pendingChange.new_billing_cycle || activeSubscription?.billing_cycle);
    const targetCycleLabel = formatCycleLabel(targetCycle);
    const activeCycle = normalizeCycle(activeSubscription?.billing_cycle);
    const selectedCycle = currentBilling === 'annual' ? 'yearly' : 'monthly';
    const isCycleChange = pendingChange.change_type === 'billing_cycle_change' ||
        (activeSubscription?.plan_id && pendingChange.new_plan_id === activeSubscription.plan_id);
    const effectiveDate = formatDateDisplay(pendingChange.effective_at || activeSubscription?.current_period_end_at) || 'the end of your current billing cycle';

    const banner = document.getElementById('plansScheduledBanner');
    if (banner) {
        banner.hidden = false;
        if (isRequestedOnly) {
            banner.textContent = `Plan change to ${targetUpper} (${targetCycleLabel}) is pending provider verification. Additional changes are locked until verification completes.`;
        } else if (isCycleChange) {
            banner.textContent = `Billing cycle change scheduled: Your ${targetUpper} subscription will switch to ${targetCycleLabel} billing on ${effectiveDate}. Current billing remains active until then.`;
        } else {
            banner.textContent = `Downgrade scheduled: Your subscription will switch to ${targetUpper} (${targetCycleLabel}) on ${effectiveDate}. Current plan features remain active until then.`;
        }
    }

    document.querySelectorAll('.plan-card').forEach(card => {
        const btn = card.querySelector('.btn-plan');
        if (!btn) return;

        const cardPlanKey = (btn.getAttribute('data-plan') || '').toLowerCase().trim();
        const isTargetCard = Boolean(targetPlanKey && cardPlanKey === targetPlanKey);

        if (isTargetCard && (!card.classList.contains('is-current-plan') || isCycleChange)) {
            const existingCurBadge = card.querySelector('.current-plan-badge');
            if (isCycleChange && selectedCycle === activeCycle) {
                card.classList.remove('is-scheduled-plan');
                card.querySelector('.scheduled-plan-badge')?.remove();
                btn.classList.add('btn-scheduled-plan');
                btn.textContent = isRequestedOnly ? 'Pending Verification' : `Switch to ${targetCycleLabel} Scheduled`;
                btn.disabled = true;
            } else {
                existingCurBadge?.remove();
                card.classList.add('is-scheduled-plan');
                if (!card.querySelector('.scheduled-plan-badge')) {
                    const badge = document.createElement('div');
                    badge.className = 'scheduled-plan-badge';
                    badge.textContent = isRequestedOnly
                        ? 'Pending Verification'
                        : (isCycleChange ? `Scheduled (${targetCycleLabel})` : 'Scheduled Downgrade');
                    card.insertBefore(badge, card.firstChild);
                }
                btn.textContent = isRequestedOnly ? 'Pending Verification' : `Scheduled (${effectiveDate})`;
                btn.classList.add('btn-scheduled-plan');
                btn.disabled = true;
            }
            return;
        }

        if (card.classList.contains('is-current-plan')) {
            btn.disabled = true;
            return;
        }

        btn.classList.add('btn-plan-locked');
        btn.disabled = true;
        btn.title = 'A plan change is already scheduled for this subscription';
    });
}

function bindDialogDismissBehavior(dialog, closeBtn) {
    if (!dialog) return;

    closeBtn?.addEventListener('click', () => {
        dialog.close('cancel');
    });

    dialog.addEventListener('close', () => {
        dialog.returnValue = '';
    });

    // Light-dismiss fallback for browsers without native closedby support
    if (!('closedBy' in HTMLDialogElement.prototype)) {
        const outside = (e) => {
            const r = dialog.getBoundingClientRect();
            return e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom;
        };
        let pressedOutside = false;
        dialog.addEventListener('pointerdown', (e) => {
            pressedOutside = outside(e);
        });
        dialog.addEventListener('pointerup', (e) => {
            if (pressedOutside && outside(e)) {
                dialog.close('backdrop');
            }
        });
    }
}

function setupDowngradeDialog() {
    const dialog = document.getElementById('downgradeConfirmDialog');
    const successDialog = document.getElementById('downgradeSuccessDialog');
    if (!dialog) return null;

    const btnClose = document.getElementById('btnClosePlanChangeDialog');
    const btnCloseSuccess = document.getElementById('btnCloseDowngradeSuccessDialog');
    const btnConfirm = document.getElementById('btnConfirmDowngrade');
    const btnGoToDashboard = document.getElementById('btnGoToDashboard');
    const errorEl = document.getElementById('dgErrorMsg');

    bindDialogDismissBehavior(dialog, btnClose);
    bindDialogDismissBehavior(successDialog, btnCloseSuccess);

    btnGoToDashboard?.addEventListener('click', () => {
        window.location.href = 'dashboard.html';
    });

    const setElText = (id, text) => {
        const el = document.getElementById(id);
        if (el) el.textContent = text;
    };

    const setError = (msg) => {
        if (!errorEl) return;
        if (msg) {
            errorEl.textContent = msg;
            errorEl.hidden = false;
        } else {
            errorEl.textContent = '';
            errorEl.hidden = true;
        }
    };

    let pendingDowngrade = null;
    let isSubmitting = false;
    let supabaseClient = null;

    const getDefaultConfirmLabel = () => {
        if (!pendingDowngrade) return 'Confirm downgrade';
        const pm = String(pendingDowngrade.paymentMethod || '').toLowerCase();
        const isCycle = pendingDowngrade.changeType === 'billing_cycle_change';
        if (pm && pm !== 'card') {
            return isCycle ? 'Authorize Mandate & Switch' : 'Authorize Mandate & Schedule';
        }
        return isCycle ? `Confirm Switch to ${pendingDowngrade.newCycleLabel}` : 'Confirm downgrade';
    };

    const setMandateNotice = (paymentMethod, currentUpper, oldCycleLabel, newUpper, newCycleLabel, newPrice, newCycleUnit, dateLabel) => {
        const box = document.getElementById('dgMandateNotice');
        const body = document.getElementById('dgMandateNoticeBody');
        if (!box || !body) return;

        const pm = String(paymentMethod || '').trim().toLowerCase();
        if (!pm || pm === 'card') {
            box.hidden = true;
            body.textContent = '';
            return;
        }

        const modeLabel = pm === 'upi' ? 'UPI AutoPay' : (pm === 'emandate' ? 'eMandate' : pm.toUpperCase());
        body.textContent = `Because ${modeLabel} mandates cannot be edited directly under bank/NPCI rules, you will authorize a new ${newUpper} (${newCycleLabel}) mandate in Razorpay Checkout starting ${dateLabel}. Your ${fmtRupees(newPrice)}/${newCycleUnit} fee is NOT charged today (your app may run a small refundable ₹1–₹5 verification auth), and your current ${currentUpper} (${oldCycleLabel}) subscription will stop renewing automatically at cycle end.`;
        box.hidden = false;
    };

    dialog.addEventListener('cancel', (e) => {
        if (isSubmitting) {
            e.preventDefault();
        }
    });

    btnConfirm?.addEventListener('click', async () => {
        if (!pendingDowngrade || isSubmitting || btnConfirm.disabled) return;

        const {
            companyId,
            subscriptionId,
            targetPlanId,
            changeType,
            oldCycle,
            oldCycleLabel,
            newCycle,
            newCycleLabel,
            currentPlanUpper,
            newPlanUpper,
            newPrice,
            newCycleUnit,
            effectiveDateText,
            customerInfo,
            onScheduledSuccess
        } = pendingDowngrade;

        setError('');

        if (!companyId || !subscriptionId || !targetPlanId) {
            setError('Could not identify your active subscription details. Please refresh this page and try again.');
            return;
        }

        const token = localStorage.getItem('token');
        if (!token) {
            setError('Your session has expired. Please sign in again.');
            return;
        }

        isSubmitting = true;
        btnConfirm.disabled = true;
        btnConfirm.textContent = 'Preparing schedule...';
        if (btnClose) btnClose.disabled = true;

        const isCycleChange = changeType === 'billing_cycle_change';

        const finishSuccess = (result) => {
            const confirmedEffectiveText = formatDateDisplay(result.effective_at) || effectiveDateText;

            setElText('downgradeSuccessTitle', isCycleChange ? 'Billing cycle change scheduled' : 'Downgrade scheduled successfully');
            setElText('dgSuccessCurrentPlan', `${currentPlanUpper} (${oldCycleLabel})`);
            setElText('dgSuccessScheduledPlan', `${newPlanUpper} (${newCycleLabel})`);
            setElText('dgSuccessEffectiveDate', confirmedEffectiveText);
            setElText('dgSuccessNextRenewal', `${fmtRupees(newPrice)}/${newCycleUnit}`);
            setElText(
                'dgSuccessNote',
                isCycleChange
                    ? `Your ${currentPlanUpper} plan remains on ${oldCycleLabel} billing until your current period ends. ${newCycleLabel} billing (${fmtRupees(newPrice)}/${newCycleUnit}) will start from the next renewal.`
                    : `You can continue using all ${currentPlanUpper} features until your current billing period ends. Your ${newPlanUpper} (${newCycleLabel}) plan will take effect from the next billing cycle.`
            );

            if (typeof onScheduledSuccess === 'function') {
                onScheduledSuccess({
                    status: result.status || 'scheduled',
                    change_type: result.change_type || changeType,
                    new_plan_id: targetPlanId,
                    new_plan_name: newPlanUpper,
                    new_billing_cycle: result.new_billing_cycle || newCycle,
                    effective_at: result.effective_at || null
                });
            }

            isSubmitting = false;
            if (btnClose) btnClose.disabled = false;
            dialog.close('confirmed');
            if (successDialog && typeof successDialog.showModal === 'function') {
                successDialog.showModal();
            }
        };

        try {
            const { res, data: result } = await postEdgeJson(supabaseClient, 'change-subscription-plan', {
                company_id: companyId,
                subscription_id: subscriptionId,
                new_plan_id: targetPlanId,
                new_billing_cycle: newCycle,
                customer_notify: true,
                customer_name: customerInfo?.name || '',
                customer_email: customerInfo?.email || '',
                customer_phone: customerInfo?.phone || ''
            });

            if (res.status === 202 || result.status === 'requested' || result.reconciliation_required) {
                const reconMsg = result.message || result.error || 'Plan change request was submitted and is awaiting verification.';
                setError(reconMsg);
                btnConfirm.textContent = 'Awaiting verification';
                btnConfirm.disabled = true;
                if (typeof onScheduledSuccess === 'function') {
                    onScheduledSuccess({
                        status: 'requested',
                        change_type: result.change_type || changeType,
                        new_plan_id: targetPlanId,
                        new_plan_name: newPlanUpper,
                        new_billing_cycle: result.new_billing_cycle || newCycle,
                        effective_at: result.effective_at || null
                    });
                }
                isSubmitting = false;
                if (btnClose) btnClose.disabled = false;
                return;
            }

            if (!res.ok || result.success === false || result.error) {
                const rzpStatusNote = result.razorpay_status ? ` (Razorpay status: ${result.razorpay_status})` : '';
                throw new Error((result.error || result.message || `Request failed (${res.status})`) + rzpStatusNote);
            }

            // UPI / eMandate path: Razorpay returns a future-dated subscription requiring mandate Checkout
            if (result.requires_checkout) {
                if (!result.subscription_id || !result.key_id || !result.local_new_subscription_id) {
                    throw new Error('Invalid mandate checkout response from payment service.');
                }
                if (typeof window.Razorpay !== 'function') {
                    throw new Error('Payment checkout script is still loading. Please wait a moment and try again.');
                }

                const localNewSubId = result.local_new_subscription_id;
                const rzpNewSubId = result.subscription_id;
                const scheduledEffectiveIso = result.effective_at || null;
                const formattedScheduledDate = formatDateDisplay(scheduledEffectiveIso) || effectiveDateText;
                let checkoutHandled = false;
                let failureDetail = '';

                pendingDowngrade.paymentMethod = result.payment_method || pendingDowngrade.paymentMethod || 'upi';
                setMandateNotice(pendingDowngrade.paymentMethod, currentPlanUpper, oldCycleLabel, newPlanUpper, newCycleLabel, newPrice, newCycleUnit, formattedScheduledDate);

                dialog.close('checkout');

                const options = {
                    key: result.key_id,
                    subscription_id: rzpNewSubId,
                    name: 'BharathBots',
                    description: `Authorize ${newPlanUpper} ${newCycleLabel} mandate (starts ${formattedScheduledDate})`,
                    image: 'https://www.bharathbots.com/favicon.ico',
                    prefill: {
                        name: result.customer_name || customerInfo?.name || '',
                        email: result.customer_email || customerInfo?.email || '',
                        contact: result.customer_phone || customerInfo?.phone || ''
                    },
                    theme: { color: '#0f172a' },
                    handler: async (rzpResponse) => {
                        checkoutHandled = true;
                        isSubmitting = true;
                        if (typeof dialog.showModal === 'function' && !dialog.open) {
                            dialog.showModal();
                        }
                        setError('');
                        btnConfirm.disabled = true;
                        btnConfirm.textContent = 'Confirming mandate & scheduling...';
                        if (btnClose) btnClose.disabled = true;

                        try {
                            const { res: verifyRes, data: verifyData } = await postEdgeJson(supabaseClient, 'change-subscription-plan', {
                                action: 'verify_and_schedule',
                                company_id: companyId,
                                local_new_subscription_id: localNewSubId,
                                razorpay_payment_id: rzpResponse?.razorpay_payment_id || '',
                                razorpay_subscription_id: rzpResponse?.razorpay_subscription_id || rzpNewSubId,
                                razorpay_signature: rzpResponse?.razorpay_signature || ''
                            });

                            if (verifyRes.status === 202 || verifyData.status === 'requested' || verifyData.reconciliation_required) {
                                const reconMsg = verifyData.message || verifyData.error || 'Mandate authorized; cycle-end stop is awaiting verification.';
                                setError(reconMsg);
                                btnConfirm.textContent = 'Awaiting verification';
                                btnConfirm.disabled = true;
                                if (typeof onScheduledSuccess === 'function') {
                                    onScheduledSuccess({
                                        status: 'requested',
                                        change_type: verifyData.change_type || changeType,
                                        new_plan_id: targetPlanId,
                                        new_plan_name: newPlanUpper,
                                        new_billing_cycle: verifyData.new_billing_cycle || newCycle,
                                        effective_at: scheduledEffectiveIso
                                    });
                                }
                                isSubmitting = false;
                                if (btnClose) btnClose.disabled = false;
                                return;
                            }

                            if (!verifyRes.ok || verifyData.success === false || verifyData.error) {
                                throw new Error(verifyData.error || verifyData.message || `Mandate verification failed (${verifyRes.status})`);
                            }

                            finishSuccess(verifyData);
                        } catch (verifyErr) {
                            console.error('[plans] Scheduled change mandate verification error:', verifyErr);
                            setError(verifyErr instanceof Error ? verifyErr.message : 'Mandate authorization succeeded, but scheduling verification failed. Please refresh Billing & Subscriptions.');
                            isSubmitting = false;
                            btnConfirm.disabled = false;
                            btnConfirm.textContent = getDefaultConfirmLabel();
                            if (btnClose) btnClose.disabled = false;
                        }
                    },
                    modal: {
                        ondismiss: async () => {
                            if (checkoutHandled) return;
                            try {
                                await postEdgeJson(supabaseClient, 'change-subscription-plan', {
                                    action: 'abort_checkout',
                                    company_id: companyId,
                                    local_new_subscription_id: localNewSubId
                                });
                            } catch (_) {}

                            isSubmitting = false;
                            if (typeof dialog.showModal === 'function' && !dialog.open) {
                                dialog.showModal();
                            }
                            setError(failureDetail || 'Mandate authorization was cancelled. Your current plan and billing were not changed.');
                            btnConfirm.disabled = false;
                            btnConfirm.textContent = getDefaultConfirmLabel();
                            if (btnClose) btnClose.disabled = false;
                        }
                    }
                };

                const rzp = new window.Razorpay(options);
                rzp.on('payment.failed', (failResp) => {
                    failureDetail = failResp?.error?.description
                        ? `Mandate authorization failed: ${failResp.error.description}`
                        : 'Mandate authorization failed. Your current plan was not changed.';
                });
                rzp.open();
                return;
            }

            finishSuccess(result);
        } catch (err) {
            console.error('[plans] Plan/cycle scheduling error:', err);
            if (typeof dialog.showModal === 'function' && !dialog.open) {
                dialog.showModal();
            }
            setError(err instanceof Error ? err.message : 'Could not schedule change. Please try again.');
            isSubmitting = false;
            btnConfirm.disabled = false;
            btnConfirm.textContent = getDefaultConfirmLabel();
            if (btnClose) btnClose.disabled = false;
        }
    });

    return {
        setSupabaseClient(client) {
            supabaseClient = client || null;
        },
        open({
            companyId,
            subscriptionId,
            targetPlanId,
            changeType = 'downgrade',
            currentPlanName,
            currentPrice,
            newPlanName,
            newPrice,
            oldCycle,
            newCycle,
            effectiveDateText,
            paymentMethod,
            customerInfo,
            onScheduledSuccess
        }) {
            const currentUpper = (currentPlanName || '—').toUpperCase();
            const newUpper = (newPlanName || '—').toUpperCase();
            const oldCycleNorm = normalizeCycle(oldCycle);
            const newCycleNorm = normalizeCycle(newCycle || oldCycleNorm);
            const oldCycleUnit = oldCycleNorm === 'yearly' ? 'year' : 'month';
            const newCycleUnit = newCycleNorm === 'yearly' ? 'year' : 'month';
            const oldCycleLabel = formatCycleLabel(oldCycleNorm);
            const newCycleLabel = formatCycleLabel(newCycleNorm);
            const dateLabel = effectiveDateText || 'End of current billing period';
            const pm = String(paymentMethod || '').trim().toLowerCase();
            const resolvedType = changeType === 'billing_cycle_change' ? 'billing_cycle_change' : 'downgrade';
            const isCycle = resolvedType === 'billing_cycle_change';

            pendingDowngrade = {
                companyId: companyId || null,
                subscriptionId: subscriptionId || null,
                targetPlanId: targetPlanId || null,
                changeType: resolvedType,
                oldCycle: oldCycleNorm,
                oldCycleLabel,
                newCycle: newCycleNorm,
                newCycleLabel,
                currentPlanUpper: currentUpper,
                newPlanUpper: newUpper,
                newPrice,
                newCycleUnit,
                effectiveDateText: dateLabel,
                paymentMethod: pm,
                customerInfo: customerInfo || null,
                onScheduledSuccess
            };

            isSubmitting = false;
            setError('');
            if (btnClose) btnClose.disabled = false;
            if (btnConfirm) {
                btnConfirm.disabled = false;
                btnConfirm.textContent = getDefaultConfirmLabel();
            }

            setElText('planChangeTitle', isCycle ? 'Confirm billing cycle change' : 'Confirm plan change');
            const badgeEl = document.getElementById('dgDialogBadge');
            if (badgeEl) {
                badgeEl.textContent = isCycle ? 'Billing Cycle' : 'Downgrade';
                badgeEl.className = isCycle
                    ? 'plan-change-badge plan-change-badge--cycle'
                    : 'plan-change-badge plan-change-badge--downgrade';
            }

            setElText('dgCurrentPlanName', `${currentUpper} (${oldCycleLabel})`);
            setElText('dgCurrentPlanPrice', `${fmtRupees(currentPrice)}/${oldCycleUnit}`);
            setElText('dgNewPlanName', `${newUpper} (${newCycleLabel})`);
            setElText('dgNewPlanPrice', `${fmtRupees(newPrice)}/${newCycleUnit}`);
            setElText('dgPayToday', '₹0');
            setElText('dgActiveUntil', dateLabel);
            setElText('dgEffectiveFrom', dateLabel);
            setElText('dgNextRenewalAmount', `${fmtRupees(newPrice)}/${newCycleUnit}`);
            setElText(
                'dgScheduleNote',
                isCycle
                    ? `You'll continue on ${currentUpper} (${oldCycleLabel}) until your current billing period ends. ${newCycleLabel} billing (${fmtRupees(newPrice)}/${newCycleUnit}) will apply from your next renewal date.`
                    : `You'll continue enjoying all ${currentUpper} features until your current billing period ends. ${newUpper} (${newCycleLabel}) features and pricing will apply from your next billing cycle.`
            );
            setMandateNotice(pm, currentUpper, oldCycleLabel, newUpper, newCycleLabel, newPrice, newCycleUnit, dateLabel);

            if (typeof dialog.showModal === 'function') {
                dialog.showModal();
            }
        }
    };
}

function resolveUpgradeCustomerInfo(activeSubscription) {
    let name = activeSubscription?.customer_name || '';
    let email = activeSubscription?.customer_email || '';
    let phone = activeSubscription?.customer_phone || '';

    try {
        const ctx = JSON.parse(localStorage.getItem('appContext') || '{}');
        name = name || ctx.user?.full_name || ctx.company?.display_name || '';
        email = email || ctx.user?.email || '';
        phone = phone || ctx.user?.phone || '';
    } catch (_) {}

    try {
        const sd = JSON.parse(localStorage.getItem('signup_data') || '{}');
        name = name || sd.full_name || '';
        email = email || sd.email || '';
        phone = phone || sd.phone || '';
    } catch (_) {}

    let cleanPhone = String(phone || '').replace(/\D/g, '');
    if (cleanPhone.length === 12 && cleanPhone.startsWith('91')) cleanPhone = cleanPhone.substring(2);
    return { name, email, phone: cleanPhone };
}

function setupUpgradeDialog() {
    const dialog = document.getElementById('upgradeConfirmDialog');
    const successDialog = document.getElementById('upgradeSuccessDialog');
    if (!dialog) return null;

    const btnClose = document.getElementById('btnCloseUpgradeConfirmDialog');
    const btnCloseSuccess = document.getElementById('btnCloseUpgradeSuccessDialog');
    const btnConfirm = document.getElementById('btnConfirmUpgrade');
    const btnGoToDashboard = document.getElementById('btnUpgradeGoToDashboard');
    const errorEl = document.getElementById('ugErrorMsg');

    bindDialogDismissBehavior(dialog, btnClose);
    bindDialogDismissBehavior(successDialog, btnCloseSuccess);

    btnGoToDashboard?.addEventListener('click', () => {
        window.location.href = 'dashboard.html';
    });

    const setElText = (id, text) => {
        const el = document.getElementById(id);
        if (el) el.textContent = text;
    };

    const setError = (msg) => {
        if (!errorEl) return;
        if (msg) {
            errorEl.textContent = msg;
            errorEl.hidden = false;
        } else {
            errorEl.textContent = '';
            errorEl.hidden = true;
        }
    };

    let pendingUpgrade = null;
    let isSubmitting = false;
    let supabaseClient = null;

    const resetButtonLabel = () => {
        if (!btnConfirm) return;
        btnConfirm.disabled = false;
        if (pendingUpgrade?.isGuardOnly) {
            btnConfirm.textContent = `Switch to Annual & View ${pendingUpgrade.newPlanUpper}`;
        } else {
            btnConfirm.textContent = pendingUpgrade
                ? `Pay ${fmtRupees(pendingUpgrade.newPrice)} & Activate`
                : 'Pay Now & Activate';
        }
        if (btnClose) btnClose.disabled = false;
    };

    dialog.addEventListener('cancel', (e) => {
        if (isSubmitting) e.preventDefault();
    });

    btnConfirm?.addEventListener('click', async () => {
        if (!pendingUpgrade || isSubmitting || btnConfirm.disabled) return;

        if (pendingUpgrade.isGuardOnly) {
            const onSwitch = pendingUpgrade.onSwitchToAnnualView;
            dialog.close('switch-annual');
            if (typeof onSwitch === 'function') onSwitch();
            return;
        }

        const {
            companyId,
            subscriptionId,
            targetPlanId,
            oldCycleLabel,
            newCycle,
            newCycleLabel,
            currentPlanUpper,
            newPlanUpper,
            newPrice,
            cycleUnit,
            nextRenewalFallback,
            customerInfo,
            onUpgradedSuccess
        } = pendingUpgrade;

        setError('');

        if (!companyId || !subscriptionId || !targetPlanId) {
            setError('Could not identify your active subscription details. Please refresh and try again.');
            return;
        }

        if (typeof window.Razorpay !== 'function') {
            setError('Payment checkout script is still loading. Please wait a moment and try again.');
            return;
        }

        isSubmitting = true;
        btnConfirm.disabled = true;
        btnConfirm.textContent = 'Preparing payment...';
        if (btnClose) btnClose.disabled = true;

        try {
            const { res, data: checkout } = await postEdgeJson(supabaseClient, 'upgrade-subscription', {
                action: 'create_checkout',
                company_id: companyId,
                subscription_id: subscriptionId,
                new_plan_id: targetPlanId,
                new_billing_cycle: newCycle,
                customer_name: customerInfo?.name || '',
                customer_email: customerInfo?.email || '',
                customer_phone: customerInfo?.phone || ''
            });

            if (!res.ok || checkout.success === false || checkout.error) {
                throw new Error(checkout.error || checkout.message || `Could not start upgrade checkout (${res.status})`);
            }
            if (!checkout.subscription_id || !checkout.key_id || !checkout.local_new_subscription_id) {
                throw new Error('Invalid checkout session response from payment service.');
            }

            const localNewSubId = checkout.local_new_subscription_id;
            const rzpNewSubId = checkout.subscription_id;
            let checkoutHandled = false;
            let failureDetail = '';

            // Close top-layer <dialog> BEFORE opening Razorpay Checkout so iframe receives all pointer input cleanly
            dialog.close('checkout');

            const options = {
                key: checkout.key_id,
                subscription_id: rzpNewSubId,
                name: 'BharathBots',
                description: `Upgrade to ${newPlanUpper} (${cycleUnit === 'year' ? 'Annual' : 'Monthly'})`,
                image: 'https://www.bharathbots.com/favicon.ico',
                prefill: {
                    name: checkout.customer_name || customerInfo?.name || '',
                    email: checkout.customer_email || customerInfo?.email || '',
                    contact: checkout.customer_phone || customerInfo?.phone || ''
                },
                theme: { color: '#4f46e5' },
                handler: async (rzpResponse) => {
                    checkoutHandled = true;
                    isSubmitting = true;
                    if (typeof dialog.showModal === 'function' && !dialog.open) {
                        dialog.showModal();
                    }
                    setError('');
                    if (btnConfirm) {
                        btnConfirm.disabled = true;
                        btnConfirm.textContent = 'Verifying & activating plan...';
                    }
                    if (btnClose) btnClose.disabled = true;

                    try {
                        const { res: verifyRes, data: verifyData } = await postEdgeJson(supabaseClient, 'upgrade-subscription', {
                            action: 'verify_and_activate',
                            company_id: companyId,
                            subscription_id: subscriptionId,
                            local_new_subscription_id: localNewSubId,
                            razorpay_payment_id: rzpResponse?.razorpay_payment_id || '',
                            razorpay_subscription_id: rzpResponse?.razorpay_subscription_id || rzpNewSubId,
                            razorpay_signature: rzpResponse?.razorpay_signature || ''
                        });

                        if (!verifyRes.ok || verifyData.success === false || verifyData.error) {
                            throw new Error(verifyData.error || verifyData.message || `Activation verification failed (${verifyRes.status})`);
                        }

                        syncCompanyPlanLocalState(targetPlanId, verifyData.plan_name || newPlanUpper, verifyData.billing_cycle || newCycle);

                        const effectiveLabel = formatDateDisplay(verifyData.effective_at) || formatDateDisplay(new Date()) || 'Today';
                        const nextRenewalLabel = formatDateDisplay(verifyData.next_billing_at) || nextRenewalFallback;

                        setElText('ugSuccessOldPlan', `${currentPlanUpper} (${oldCycleLabel})`);
                        setElText('ugSuccessNewPlan', `${(verifyData.plan_name || newPlanUpper).toUpperCase()} (${newCycleLabel})`);
                        setElText('ugSuccessEffectiveDate', effectiveLabel);
                        setElText('ugSuccessNextRenewal', `${nextRenewalLabel} (${fmtRupees(newPrice)}/${cycleUnit})`);
                        setElText(
                            'ugSuccessNote',
                            `All ${(verifyData.plan_name || newPlanUpper).toUpperCase()} features (${newCycleLabel} billing) are now unlocked on your workspace, and your previous ${currentPlanUpper} (${oldCycleLabel}) subscription has been cancelled.`
                        );

                        if (typeof onUpgradedSuccess === 'function') {
                            onUpgradedSuccess(verifyData);
                        }

                        isSubmitting = false;
                        if (btnClose) btnClose.disabled = false;
                        dialog.close('upgraded');
                        if (successDialog && typeof successDialog.showModal === 'function') {
                            successDialog.showModal();
                        }
                    } catch (verifyErr) {
                        console.error('[plans] Upgrade verification error:', verifyErr);
                        setError(verifyErr instanceof Error ? verifyErr.message : 'Payment was received, but activation verification failed. Please refresh Billing & Subscriptions.');
                        isSubmitting = false;
                        resetButtonLabel();
                    }
                },
                modal: {
                    ondismiss: async () => {
                        if (checkoutHandled) return;
                        try {
                            await postEdgeJson(supabaseClient, 'upgrade-subscription', {
                                action: 'abort_checkout',
                                company_id: companyId,
                                local_new_subscription_id: localNewSubId
                            });
                        } catch (_) {}

                        isSubmitting = false;
                        if (typeof dialog.showModal === 'function' && !dialog.open) {
                            dialog.showModal();
                        }
                        setError(failureDetail || 'Payment was cancelled. Your current plan was not changed.');
                        resetButtonLabel();
                    }
                }
            };

            const rzp = new window.Razorpay(options);
            rzp.on('payment.failed', (failResp) => {
                failureDetail = failResp?.error?.description
                    ? `Payment failed: ${failResp.error.description}`
                    : 'Payment failed. Please try another payment method.';
            });
            rzp.open();
        } catch (err) {
            console.error('[plans] Upgrade checkout error:', err);
            isSubmitting = false;
            if (typeof dialog.showModal === 'function' && !dialog.open) {
                dialog.showModal();
            }
            setError(err instanceof Error ? err.message : 'Could not initiate upgrade checkout. Please try again.');
            resetButtonLabel();
        }
    });

    return {
        setSupabaseClient(client) {
            supabaseClient = client || null;
        },
        open({
            companyId,
            subscriptionId,
            targetPlanId,
            currentPlanName,
            currentPrice,
            newPlanName,
            newPrice,
            oldCycle,
            newCycle,
            cycle,
            isGuardOnly = false,
            annualAltPrice = null,
            onSwitchToAnnualView = null,
            customerInfo,
            onUpgradedSuccess
        }) {
            const currentUpper = (currentPlanName || '—').toUpperCase();
            const newUpper = (newPlanName || '—').toUpperCase();
            const oldCycleNorm = normalizeCycle(oldCycle || cycle);
            const newCycleNorm = normalizeCycle(newCycle || cycle || oldCycleNorm);
            const oldCycleUnit = oldCycleNorm === 'yearly' ? 'year' : 'month';
            const cycleUnit = newCycleNorm === 'yearly' ? 'year' : 'month';
            const oldCycleLabel = formatCycleLabel(oldCycleNorm);
            const newCycleLabel = formatCycleLabel(newCycleNorm);
            const nextRenewalFallback = formatDateDisplay(addCycleToDate(new Date(), newCycleNorm)) || 'Next billing cycle';

            pendingUpgrade = {
                companyId: companyId || null,
                subscriptionId: subscriptionId || null,
                targetPlanId: targetPlanId || null,
                currentPlanUpper: currentUpper,
                newPlanUpper: newUpper,
                newPrice,
                oldCycle: oldCycleNorm,
                oldCycleLabel,
                newCycle: newCycleNorm,
                newCycleLabel,
                cycle: newCycleNorm,
                cycleUnit,
                nextRenewalFallback,
                isGuardOnly: Boolean(isGuardOnly),
                onSwitchToAnnualView,
                customerInfo,
                onUpgradedSuccess
            };

            isSubmitting = false;
            setError('');
            resetButtonLabel();

            setElText('ugCurrentPlanName', `${currentUpper} (${oldCycleLabel})`);
            setElText('ugCurrentPlanPrice', `${fmtRupees(currentPrice)}/${oldCycleUnit}`);
            setElText('ugNewPlanName', `${newUpper} (${newCycleLabel})`);
            setElText('ugNewPlanPrice', `${fmtRupees(newPrice)}/${cycleUnit}`);

            if (isGuardOnly) {
                const altLabel = annualAltPrice != null ? `${fmtRupees(annualAltPrice)}/year` : `${newUpper} Annual`;
                setElText('ugPayNow', 'Blocked mid-year');
                setElText('ugActivationTiming', 'Annual cycle active');
                setElText('ugNextRenewalDate', 'Upgrade within Annual');
                setElText('ugNextRenewalAmount', altLabel);
                setElText(
                    'ugUpgradeNote',
                    `You are currently on an Annual plan (${currentUpper} Annual). Upgrading directly to a Monthly plan mid-year would forfeit remaining prepaid months.`
                );
                setError(`Upgrade to ${newUpper} (${altLabel}) within your Annual cycle, or switch ${currentUpper} to Monthly at renewal first.`);
            } else {
                setElText('ugPayNow', fmtRupees(newPrice));
                setElText('ugActivationTiming', 'Immediate (today)');
                setElText('ugNextRenewalDate', nextRenewalFallback);
                setElText('ugNextRenewalAmount', `${fmtRupees(newPrice)}/${cycleUnit}`);
                setElText(
                    'ugUpgradeNote',
                    `Pay ${fmtRupees(newPrice)} now to activate ${newUpper} (${newCycleLabel}) immediately. Your previous ${currentUpper} (${oldCycleLabel}) subscription will be cancelled automatically once payment succeeds.`
                );
            }

            if (typeof dialog.showModal === 'function') {
                dialog.showModal();
            }
        }
    };
}

export async function initPlans() {
    const params = new URLSearchParams(window.location.search);
    const flow = params.get('flow');
    const currentPlanParam = params.get('current');
    const companyId = resolveCompanyIdFromContext(params);

    // RBAC enforcement when an already-onboarded user tries to change/upgrade plan
    try {
        const ctx = JSON.parse(localStorage.getItem('appContext') || '{}');
        const roleName = (ctx.user?.role_name || localStorage.getItem('role_name') || '').toLowerCase();
        const userFeats = JSON.parse(localStorage.getItem('userFeatures') || '[]');
        const userSubFeats = JSON.parse(localStorage.getItem('userSubFeatures') || '[]');
        const isExistingCompanyFlow = Boolean(currentPlanParam || flow === 'upgrade' || flow === 'renew' || ctx.user?.user_id);
        const canChangePlan = !roleName
            || roleName === 'owner'
            || roleName === 'super_admin'
            || userFeats.includes('ALL')
            || userSubFeats.includes('billing_change_plan');
        if (isExistingCompanyFlow && !canChangePlan) {
            hideFreeTrialBanner();
            document.querySelectorAll('.btn-plan').forEach(btn => {
                btn.disabled = true;
                btn.style.opacity = '0.55';
                btn.style.cursor = 'not-allowed';
                btn.textContent = 'Permission Required';
                btn.title = 'Your role does not have permission to change subscription plans.';
            });
            const container = document.querySelector('.plans-grid');
            if (container && !document.getElementById('plansOwnerOnlyNotice')) {
                container.insertAdjacentHTML('beforebegin', `
                    <div id="plansOwnerOnlyNotice" role="alert" style="max-width:780px;margin:0 auto 20px;padding:14px 18px;border-radius:10px;background:#fef2f2;border:1px solid #fecaca;color:#991b1b;font-size:0.9rem;font-weight:600;display:flex;align-items:center;justify-content:space-between;gap:12px;">
                        <span>Restricted: Your role does not have permission to change, upgrade, or downgrade the subscription plan.</span>
                        <a href="billing-subscription.html" style="padding:7px 14px;border-radius:7px;background:#991b1b;color:#fff;text-decoration:none;font-size:0.82rem;white-space:nowrap;">Back to Billing</a>
                    </div>
                `);
            }
            return;
        }
    } catch (_) {}

    // Hide free trial banner immediately when changing/upgrading/renewing a plan
    if (currentPlanParam || flow === 'upgrade' || flow === 'renew') {
        hideFreeTrialBanner();
    }

    // Highlight `?current=` immediately if passed from Billing -> Change Plan (prevents FOUC)
    if (currentPlanParam && flow !== 'upgrade') {
        highlightCurrentPlanCard(currentPlanParam);
    }

    const downgradeModal = setupDowngradeDialog();
    const upgradeModal = setupUpgradeDialog();

    // Load live plans catalog & current company subscription from Supabase
    let plansCatalog = {
        byName: {
            growth: { ...DEFAULT_PLANS_CATALOG.growth },
            advance: { ...DEFAULT_PLANS_CATALOG.advance },
            pro: { ...DEFAULT_PLANS_CATALOG.pro }
        },
        byId: {}
    };
    let activeSubscription = null;
    let activeSubscriptionPaymentMethod = '';
    let pendingPlanChange = null;

    try {
        const { supabase } = await import('../lib/supabase.js');
        downgradeModal?.setSupabaseClient(supabase);
        upgradeModal?.setSupabaseClient(supabase);
        plansCatalog = await fetchPlansCatalog(supabase);
        if (companyId) {
            activeSubscription = await fetchCurrentSubscription(supabase, companyId);
            if (activeSubscription?.id) {
                const [pendingRes, methodRes] = await Promise.all([
                    fetchPendingPlanChange(supabase, activeSubscription.id),
                    fetchSubscriptionPaymentMethod(supabase, activeSubscription.id)
                ]);
                pendingPlanChange = pendingRes;
                activeSubscriptionPaymentMethod = methodRes;
            }
        }
    } catch (err) {
        console.warn('[plans] Continuing with fallback catalog:', err);
    }

    const isChangingExistingPlan = Boolean(activeSubscription || currentPlanParam || flow === 'upgrade' || flow === 'renew');
    if (isChangingExistingPlan) {
        hideFreeTrialBanner();
    }

    // Sync billing toggle with active subscription cycle when available
    if (activeSubscription?.billing_cycle) {
        const subCycleMode = normalizeCycle(activeSubscription.billing_cycle) === 'yearly' ? 'annual' : 'monthly';
        setBilling(subCycleMode);
    }

    // Resolve current plan row using subscriptions.plan_name -> plans table (authoritative price lookup)
    let currentSubPlanName = activeSubscription?.plan_name || '';
    if (!currentSubPlanName && activeSubscription?.plan_id && plansCatalog.byId[activeSubscription.plan_id]) {
        currentSubPlanName = plansCatalog.byId[activeSubscription.plan_id].plan_name;
    }
    if (!currentSubPlanName && currentPlanParam) {
        currentSubPlanName = currentPlanParam;
    }

    let currentPlanKey = (currentSubPlanName || '').toLowerCase().replace(/\s+plan$/, '').trim();
    let currentPlanRow = currentPlanKey ? plansCatalog.byName[currentPlanKey] : null;

    if (flow === 'upgrade') {
        const headerTitle = document.querySelector('.plans-header h1');
        const headerSubtitle = document.querySelector('.plans-header p');
        if (headerTitle) headerTitle.textContent = 'Upgrade Your Plan';
        if (headerSubtitle) headerSubtitle.textContent = 'Unlock advanced features to grow your salon business.';

        const grid = document.querySelector('.plans-grid');
        if (grid) {
            const banner = document.createElement('div');
            banner.id = 'upgradeCurrentPlanBanner';
            banner.style.cssText = 'grid-column: 1 / -1; background: #e0f2fe; color: #0369a1; padding: 12px 16px; border-radius: 8px; text-align: center; font-weight: 600; margin-bottom: 8px; display: none;';
            grid.parentNode.insertBefore(banner, grid);
        }

        if (!currentPlanKey) {
            try {
                const context = JSON.parse(localStorage.getItem('appContext') || '{}');
                if (context.company?.plan) {
                    currentPlanKey = context.company.plan.toLowerCase();
                    currentPlanRow = plansCatalog.byName[currentPlanKey] || null;
                }
            } catch (e) {
                console.error('Failed to parse appContext for plan', e);
            }
        }

        const bannerEl = document.getElementById('upgradeCurrentPlanBanner');
        if (bannerEl && currentPlanKey) {
            const niceName = currentPlanKey.charAt(0).toUpperCase() + currentPlanKey.slice(1);
            const activeCycleWord = activeSubscription?.billing_cycle ? ` (${formatCycleLabel(activeSubscription.billing_cycle)})` : '';
            bannerEl.innerHTML = `🎯 Your current plan is <strong>${niceName}${activeCycleWord}</strong>`;
            bannerEl.style.display = 'block';
        }
    }

    const planHierarchy = { growth: 1, advance: 2, pro: 3 };

    function renderPlanCardsState() {
        const selectedCycle = currentBilling === 'annual' ? 'yearly' : 'monthly';
        const activeCycle = normalizeCycle(activeSubscription?.billing_cycle || selectedCycle);
        const targetCycleLabel = formatCycleLabel(selectedCycle);
        const activeCycleLabel = formatCycleLabel(activeCycle);

        // Clean slate across cards so switching Monthly <-> Annual updates cleanly
        document.querySelectorAll('.plan-card').forEach(card => {
            card.classList.remove('is-current-plan', 'is-scheduled-plan');
            card.style.opacity = '';
            card.querySelector('.current-plan-badge')?.remove();
            card.querySelector('.scheduled-plan-badge')?.remove();
            const btn = card.querySelector('.btn-plan');
            if (btn) {
                btn.classList.remove('btn-current-plan', 'btn-scheduled-plan', 'btn-plan-locked');
                btn.disabled = false;
                btn.style.background = '';
                btn.style.color = '';
                btn.style.border = '';
                btn.style.cursor = '';
                btn.title = '';
                btn.textContent = 'Select Plan';
            }
        });

        if (flow === 'upgrade') {
            const userPlan = currentPlanKey || 'growth';
            const userPlanLevel = planHierarchy[userPlan] || 1;
            document.querySelectorAll('.plan-card').forEach(card => {
                const btn = card.querySelector('.btn-plan');
                if (!btn) return;
                const cardPlanStr = (btn.getAttribute('data-plan') || '').toLowerCase().trim();
                const cardPlanLevel = planHierarchy[cardPlanStr] || 99;

                if (cardPlanLevel === userPlanLevel) {
                    card.classList.add('is-current-plan');
                    const badge = document.createElement('div');
                    badge.className = 'current-plan-badge';
                    if (activeSubscription?.billing_cycle && selectedCycle !== activeCycle && activeCycle === 'monthly') {
                        badge.textContent = `✓ Current Plan (${activeCycleLabel})`;
                        btn.textContent = `Switch to ${targetCycleLabel}`;
                        btn.disabled = false;
                    } else {
                        badge.textContent = activeSubscription?.billing_cycle ? `✓ Current Plan (${activeCycleLabel})` : '✓ Current Plan';
                        btn.textContent = 'Current Plan';
                        btn.classList.add('btn-current-plan');
                        btn.disabled = true;
                    }
                    card.insertBefore(badge, card.firstChild);
                } else if (cardPlanLevel < userPlanLevel) {
                    card.style.opacity = '0.7';
                    btn.textContent = 'Included in your plan';
                    btn.style.background = '#f1f5f9';
                    btn.style.color = '#94a3b8';
                    btn.style.border = '1px solid #cbd5e1';
                    btn.style.cursor = 'not-allowed';
                    btn.disabled = true;
                } else {
                    const prettyName = cardPlanStr.charAt(0).toUpperCase() + cardPlanStr.slice(1);
                    btn.innerHTML = `UPGRADE <span style="display:block; font-size:0.75rem; font-weight:normal; opacity:0.9;">to ${prettyName} (${targetCycleLabel})</span>`;
                }
            });
        } else if (currentPlanKey) {
            document.querySelectorAll('.plan-card').forEach(card => {
                const btn = card.querySelector('.btn-plan');
                if (!btn) return;
                const cardKey = (btn.getAttribute('data-plan') || '').toLowerCase().trim();
                if (cardKey !== currentPlanKey) return;

                card.classList.add('is-current-plan');
                const badge = document.createElement('div');
                badge.className = 'current-plan-badge';

                if (activeSubscription?.billing_cycle && selectedCycle !== activeCycle) {
                    badge.textContent = `✓ Current Plan (${activeCycleLabel})`;
                    card.insertBefore(badge, card.firstChild);
                    btn.textContent = `Switch to ${targetCycleLabel}`;
                    btn.disabled = false;
                } else {
                    badge.textContent = '✓ Current Plan';
                    card.insertBefore(badge, card.firstChild);
                    btn.textContent = 'Current Plan';
                    btn.classList.add('btn-current-plan');
                    btn.disabled = true;
                }
            });
        }

        if (pendingPlanChange) {
            markScheduledPlanChangeUI(pendingPlanChange, plansCatalog, activeSubscription);
        }
    }

    window.__refreshPlanCardsUI = renderPlanCardsState;
    renderPlanCardsState();

    // Plan Selection Logic
    const planButtons = document.querySelectorAll('.btn-plan');

    planButtons.forEach(btn => {
        btn.addEventListener('click', async () => {
            if (btn.disabled) return;

            const selectedPlan = (btn.getAttribute('data-plan') || '').toLowerCase().trim();
            const targetPlanRow = plansCatalog.byName[selectedPlan] || null;

            // Detect Downgrade, Billing Cycle Switch, or Upgrade using Tier Rank (`price_monthly`) + Toggle Cycle
            if (isChangingExistingPlan && currentPlanRow && targetPlanRow) {
                const activeCycle = normalizeCycle(activeSubscription?.billing_cycle || (currentBilling === 'annual' ? 'yearly' : 'monthly'));
                const selectedCycle = currentBilling === 'annual' ? 'yearly' : 'monthly';

                if (currentPlanKey === selectedPlan && activeCycle === selectedCycle) {
                    return;
                }

                const currentPrice = getCyclePrice(currentPlanRow, activeCycle);
                const targetPrice = getCyclePrice(targetPlanRow, selectedCycle);
                const oldTierPrice = getCyclePrice(currentPlanRow, 'monthly');
                const newTierPrice = getCyclePrice(targetPlanRow, 'monthly');

                const effectiveRaw = activeSubscription?.is_trial
                    ? (activeSubscription.trial_end_at || activeSubscription.current_period_end_at)
                    : (activeSubscription?.current_period_end_at || activeSubscription?.next_billing_at);
                const effectiveDateText = formatDateDisplay(effectiveRaw) || 'End of current billing period';

                // 1. Same-plan billing cycle switch (Monthly <-> Annual) OR Lower Tier Downgrade -> Scheduled at Cycle End
                const isSamePlanCycleSwitch = currentPlanKey === selectedPlan && selectedCycle !== activeCycle;
                const isTierDowngrade = oldTierPrice !== null && newTierPrice !== null
                    ? newTierPrice < oldTierPrice
                    : (currentPrice !== null && targetPrice !== null && targetPrice < currentPrice);

                if ((isSamePlanCycleSwitch || isTierDowngrade) && currentPrice !== null && targetPrice !== null) {
                    const scheduledType = isSamePlanCycleSwitch ? 'billing_cycle_change' : 'downgrade';
                    downgradeModal?.open({
                        companyId,
                        subscriptionId: activeSubscription?.id || null,
                        targetPlanId: targetPlanRow?.plan_id || null,
                        changeType: scheduledType,
                        currentPlanName: currentPlanRow.plan_name || currentPlanKey,
                        currentPrice,
                        newPlanName: targetPlanRow.plan_name || selectedPlan,
                        newPrice: targetPrice,
                        oldCycle: activeCycle,
                        newCycle: selectedCycle,
                        effectiveDateText,
                        paymentMethod: activeSubscriptionPaymentMethod,
                        customerInfo: resolveUpgradeCustomerInfo(activeSubscription),
                        onScheduledSuccess(scheduledInfo) {
                            pendingPlanChange = scheduledInfo;
                            renderPlanCardsState();
                        }
                    });
                    return;
                }

                // 2. Higher Tier Upgrade
                const isTierUpgrade = oldTierPrice !== null && newTierPrice !== null
                    ? newTierPrice > oldTierPrice
                    : (currentPrice !== null && targetPrice !== null && targetPrice > currentPrice);

                if (activeSubscription?.id && isTierUpgrade && currentPrice !== null && targetPrice !== null) {
                    // Protect prepaid Annual subscribers from switching mid-year to a Monthly tier plan
                    if (activeCycle === 'yearly' && selectedCycle === 'monthly') {
                        upgradeModal?.open({
                            companyId,
                            subscriptionId: activeSubscription.id,
                            targetPlanId: targetPlanRow?.plan_id || null,
                            currentPlanName: currentPlanRow.plan_name || currentPlanKey,
                            currentPrice,
                            newPlanName: targetPlanRow.plan_name || selectedPlan,
                            newPrice: targetPrice,
                            oldCycle: activeCycle,
                            newCycle: selectedCycle,
                            isGuardOnly: true,
                            annualAltPrice: getCyclePrice(targetPlanRow, 'yearly'),
                            onSwitchToAnnualView() {
                                setBilling('annual');
                            }
                        });
                        return;
                    }

                    upgradeModal?.open({
                        companyId,
                        subscriptionId: activeSubscription.id,
                        targetPlanId: targetPlanRow?.plan_id || null,
                        currentPlanName: currentPlanRow.plan_name || currentPlanKey,
                        currentPrice,
                        newPlanName: targetPlanRow.plan_name || selectedPlan,
                        newPrice: targetPrice,
                        oldCycle: activeCycle,
                        newCycle: selectedCycle,
                        customerInfo: resolveUpgradeCustomerInfo(activeSubscription),
                        onUpgradedSuccess(verifyData) {
                            const upgradedName = verifyData.plan_name || targetPlanRow.plan_name || selectedPlan;
                            const upgradedKey = upgradedName.toLowerCase().replace(/\s+plan$/, '').trim();
                            currentPlanKey = upgradedKey;
                            currentPlanRow = plansCatalog.byName[upgradedKey] || targetPlanRow;
                            activeSubscription = {
                                ...activeSubscription,
                                id: verifyData.local_subscription_id || activeSubscription.id,
                                razorpay_subscription_id: verifyData.razorpay_subscription_id || activeSubscription.razorpay_subscription_id,
                                plan_id: verifyData.plan_id || targetPlanRow.plan_id,
                                plan_name: upgradedName,
                                billing_cycle: verifyData.billing_cycle || selectedCycle,
                                status: 'active'
                            };
                            pendingPlanChange = null;
                            renderPlanCardsState();
                        }
                    });
                    return;
                }
            }

            const originalHtml = btn.innerHTML;
            btn.textContent = 'Selecting...';
            btn.style.opacity = '0.8';

            try {
                let planId = targetPlanRow?.plan_id || null;
                let planName = targetPlanRow?.plan_name
                    || (selectedPlan ? selectedPlan.charAt(0).toUpperCase() + selectedPlan.slice(1) : 'Growth');

                localStorage.setItem('selected_plan', selectedPlan);
                let signupData = JSON.parse(localStorage.getItem('signup_data') || '{}');
                signupData.plan_id = planId;
                signupData.plan_name = planName;
                signupData.billing_cycle = currentBilling;
                localStorage.setItem('signup_data', JSON.stringify(signupData));

                btn.textContent = 'Selected!';
                btn.style.backgroundColor = '#10b981';
                btn.style.color = 'white';

                setTimeout(() => {
                    const latestParams = new URLSearchParams(window.location.search);
                    if (latestParams.get('flow') === 'renew' || latestParams.get('flow') === 'upgrade') {
                        const cid = companyId || localStorage.getItem('company_id') || '';
                        const flowVal = latestParams.get('flow');
                        const nextParams = new URLSearchParams({
                            company_id: cid,
                            flow: flowVal,
                            plan_name: planName,
                            billing_cycle: currentBilling
                        });
                        if (planId) nextParams.set('plan_id', planId);
                        window.location.href = `payments.html?${nextParams.toString()}`;
                    } else {
                        window.location.href = 'onboarding.html';
                    }
                }, 800);
            } catch (err) {
                console.error('[plans] Plan selection error:', err);
                btn.innerHTML = originalHtml;
                btn.style.opacity = '';
            }
        });
    });
}

// Safe initialization guard
if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', initPlans);
} else {
    initPlans();
}
