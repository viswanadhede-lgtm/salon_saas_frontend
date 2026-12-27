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
    const currentCard = document.querySelector(`.plan-card [data-plan="${norm}"]`)?.closest('.plan-card');
    if (!currentCard) return;

    currentCard.classList.add('is-current-plan');
    if (!currentCard.querySelector('.current-plan-badge')) {
        const badge = document.createElement('div');
        badge.className = 'current-plan-badge';
        badge.textContent = '✓ Current Plan';
        currentCard.insertBefore(badge, currentCard.firstChild);
    }

    const btn = currentCard.querySelector('.btn-plan');
    if (btn) {
        btn.textContent = 'Current Plan';
        btn.classList.add('btn-current-plan');
        btn.disabled = true;
    }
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
            .select('id, razorpay_subscription_id, company_id, plan_id, plan_name, billing_cycle, billing_amount_minor, status, is_trial, trial_end_at, current_period_end_at, next_billing_at, auto_renew, cancel_at_cycle_end, created_at')
            .eq('company_id', companyId)
            .in('status', ['active', 'trial', 'past_due'])
            .order('created_at', { ascending: false })
            .limit(1);

        if (!subErr && Array.isArray(subRows) && subRows.length > 0) {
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

function markScheduledPlanChangeUI(pendingChange, plansCatalog, activeSubscription) {
    if (!pendingChange) return;

    const targetPlanRow = (pendingChange.new_plan_id && plansCatalog?.byId?.[pendingChange.new_plan_id]) || null;
    const targetPlanNameRaw = targetPlanRow?.plan_name || pendingChange.new_plan_name || '';
    const targetPlanKey = targetPlanNameRaw.toLowerCase().replace(/\s+plan$/, '').trim();
    const targetUpper = (targetPlanNameRaw || 'your new plan').toUpperCase();
    const isRequestedOnly = pendingChange.status === 'requested';
    const effectiveDate = formatDateDisplay(pendingChange.effective_at || activeSubscription?.current_period_end_at) || 'the end of your current billing cycle';

    const banner = document.getElementById('plansScheduledBanner');
    if (banner) {
        banner.hidden = false;
        banner.textContent = isRequestedOnly
            ? `Plan change to ${targetUpper} is pending provider verification. Additional plan changes are locked until verification completes.`
            : `Downgrade scheduled: Your subscription will switch to ${targetUpper} on ${effectiveDate}. Current plan features remain active until then.`;
    }

    document.querySelectorAll('.plan-card').forEach(card => {
        if (card.classList.contains('is-current-plan')) return;
        const btn = card.querySelector('.btn-plan');
        if (!btn) return;

        const cardPlanKey = (btn.getAttribute('data-plan') || '').toLowerCase().trim();
        if (targetPlanKey && cardPlanKey === targetPlanKey) {
            card.classList.add('is-scheduled-plan');
            if (!card.querySelector('.scheduled-plan-badge')) {
                const badge = document.createElement('div');
                badge.className = 'scheduled-plan-badge';
                badge.textContent = isRequestedOnly ? 'Pending Verification' : 'Scheduled Downgrade';
                card.insertBefore(badge, card.firstChild);
            }
            btn.textContent = isRequestedOnly ? 'Pending Verification' : `Scheduled (${effectiveDate})`;
            btn.classList.add('btn-scheduled-plan');
            btn.disabled = true;
        } else {
            btn.classList.add('btn-plan-locked');
            btn.disabled = true;
            btn.title = 'A plan change is already scheduled for this subscription';
        }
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
            currentPlanUpper,
            newPlanUpper,
            newPrice,
            cycleUnit,
            effectiveDateText,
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
        btnConfirm.textContent = 'Scheduling downgrade...';
        if (btnClose) btnClose.disabled = true;

        try {
            const sb = supabaseClient || (await import('../lib/supabase.js')).supabase;
            const supabaseUrl = sb?._url || 'https://qxmgyxjwpxkdbgldpdil.supabase.co';
            const supabaseAnonKey = sb?._key || 'sb_publishable_aqCSbMiVxH5cSZxgssdNqw_jQZvzmA0';
            const endpoint = `${supabaseUrl}/functions/v1/change-subscription-plan`;
            const requestBody = JSON.stringify({
                company_id: companyId,
                subscription_id: subscriptionId,
                new_plan_id: targetPlanId,
                customer_notify: true
            });

            const postChange = (bearerToken) => fetch(endpoint, {
                method: 'POST',
                headers: {
                    'Content-Type': 'application/json',
                    'apikey': supabaseAnonKey,
                    'Authorization': `Bearer ${bearerToken}`
                },
                body: requestBody
            });

            let res = await postChange(token);
            if (res.status === 401 && sb?.auth?.refreshSession) {
                try {
                    const refreshed = await sb.auth.refreshSession();
                    const freshToken = refreshed?.data?.session?.access_token;
                    if (freshToken) {
                        res = await postChange(freshToken);
                    }
                } catch (_) {}
            }

            const result = await res.json().catch(() => ({}));

            if (res.status === 202 || result.status === 'requested' || result.reconciliation_required) {
                const reconMsg = result.message || result.error || 'Downgrade request was submitted and is awaiting verification.';
                setError(reconMsg);
                btnConfirm.textContent = 'Awaiting verification';
                btnConfirm.disabled = true;
                if (typeof onScheduledSuccess === 'function') {
                    onScheduledSuccess({
                        status: 'requested',
                        new_plan_id: targetPlanId,
                        new_plan_name: newPlanUpper,
                        effective_at: result.effective_at || null
                    });
                }
                isSubmitting = false;
                if (btnClose) btnClose.disabled = false;
                return;
            }

            if (!res.ok || result.success === false || result.error) {
                throw new Error(result.error || result.message || `Request failed (${res.status})`);
            }

            const confirmedEffectiveText = formatDateDisplay(result.effective_at) || effectiveDateText;

            setElText('dgSuccessCurrentPlan', currentPlanUpper);
            setElText('dgSuccessScheduledPlan', newPlanUpper);
            setElText('dgSuccessEffectiveDate', confirmedEffectiveText);
            setElText('dgSuccessNextRenewal', `${fmtRupees(newPrice)}/${cycleUnit}`);
            setElText(
                'dgSuccessNote',
                `You can continue using all ${currentPlanUpper} features until your current billing period ends. Your ${newPlanUpper} plan will take effect from the next billing cycle.`
            );

            if (typeof onScheduledSuccess === 'function') {
                onScheduledSuccess({
                    status: result.status || 'scheduled',
                    new_plan_id: targetPlanId,
                    new_plan_name: newPlanUpper,
                    effective_at: result.effective_at || null
                });
            }

            isSubmitting = false;
            if (btnClose) btnClose.disabled = false;
            dialog.close('confirmed');
            if (successDialog && typeof successDialog.showModal === 'function') {
                successDialog.showModal();
            }
        } catch (err) {
            console.error('[plans] Downgrade scheduling error:', err);
            setError(err instanceof Error ? err.message : 'Could not schedule downgrade. Please try again.');
            isSubmitting = false;
            btnConfirm.disabled = false;
            btnConfirm.textContent = 'Confirm downgrade';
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
            currentPlanName,
            currentPrice,
            newPlanName,
            newPrice,
            cycle,
            effectiveDateText,
            onScheduledSuccess
        }) {
            const currentUpper = (currentPlanName || '—').toUpperCase();
            const newUpper = (newPlanName || '—').toUpperCase();
            const cycleUnit = normalizeCycle(cycle) === 'yearly' ? 'year' : 'month';
            const dateLabel = effectiveDateText || 'End of current billing period';

            pendingDowngrade = {
                companyId: companyId || null,
                subscriptionId: subscriptionId || null,
                targetPlanId: targetPlanId || null,
                currentPlanUpper: currentUpper,
                newPlanUpper: newUpper,
                newPrice,
                cycleUnit,
                effectiveDateText: dateLabel,
                onScheduledSuccess
            };

            isSubmitting = false;
            setError('');
            if (btnClose) btnClose.disabled = false;
            if (btnConfirm) {
                btnConfirm.disabled = false;
                btnConfirm.textContent = 'Confirm downgrade';
            }

            setElText('dgCurrentPlanName', currentUpper);
            setElText('dgCurrentPlanPrice', `${fmtRupees(currentPrice)}/${cycleUnit}`);
            setElText('dgNewPlanName', newUpper);
            setElText('dgNewPlanPrice', `${fmtRupees(newPrice)}/${cycleUnit}`);
            setElText('dgPayToday', '₹0');
            setElText('dgActiveUntil', dateLabel);
            setElText('dgEffectiveFrom', dateLabel);
            setElText('dgNextRenewalAmount', `${fmtRupees(newPrice)}/${cycleUnit}`);
            setElText(
                'dgScheduleNote',
                `You'll continue enjoying all ${currentUpper} features until your current billing period ends. ${newUpper} features and pricing will apply from your next billing cycle.`
            );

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

    // Hide free trial banner immediately when changing/upgrading/renewing a plan
    if (currentPlanParam || flow === 'upgrade' || flow === 'renew') {
        hideFreeTrialBanner();
    }

    // Highlight `?current=` immediately if passed from Billing -> Change Plan (prevents FOUC)
    if (currentPlanParam && flow !== 'upgrade') {
        highlightCurrentPlanCard(currentPlanParam);
    }

    const downgradeModal = setupDowngradeDialog();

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
    let pendingPlanChange = null;

    try {
        const { supabase } = await import('../lib/supabase.js');
        downgradeModal?.setSupabaseClient(supabase);
        plansCatalog = await fetchPlansCatalog(supabase);
        if (companyId) {
            activeSubscription = await fetchCurrentSubscription(supabase, companyId);
            if (activeSubscription?.id) {
                pendingPlanChange = await fetchPendingPlanChange(supabase, activeSubscription.id);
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

    const currentPlanKey = (currentSubPlanName || '').toLowerCase().replace(/\s+plan$/, '').trim();
    const currentPlanRow = currentPlanKey ? plansCatalog.byName[currentPlanKey] : null;

    // If active subscription exists and we aren't in ?flow=upgrade, ensure the active card is highlighted
    if (currentPlanKey && flow !== 'upgrade') {
        highlightCurrentPlanCard(currentPlanKey);
        if (pendingPlanChange) {
            markScheduledPlanChangeUI(pendingPlanChange, plansCatalog, activeSubscription);
        }
    }

    // Check if user is in UPGRADE flow (paywall prompts)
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

        const appContextStr = localStorage.getItem('appContext');
        let userPlan = currentPlanKey || 'growth';
        if (!currentPlanKey && appContextStr) {
            try {
                const context = JSON.parse(appContextStr);
                if (context.company && context.company.plan) {
                    userPlan = context.company.plan.toLowerCase();
                }
            } catch (e) {
                console.error('Failed to parse appContext for plan', e);
            }
        }

        const planHierarchy = { 'growth': 1, 'advance': 2, 'pro': 3 };
        const userPlanLevel = planHierarchy[userPlan] || 1;

        const bannerEl = document.getElementById('upgradeCurrentPlanBanner');
        if (bannerEl) {
            const niceName = userPlan.charAt(0).toUpperCase() + userPlan.slice(1);
            bannerEl.innerHTML = `🎯 Your current plan is <strong>${niceName}</strong>`;
            bannerEl.style.display = 'block';
        }

        document.querySelectorAll('.plan-card').forEach(card => {
            const btn = card.querySelector('.btn-plan');
            if (!btn) return;

            const cardPlanStr = btn.getAttribute('data-plan') || '';
            const cardPlanLevel = planHierarchy[cardPlanStr] || 99;

            if (cardPlanLevel === userPlanLevel) {
                card.classList.add('is-current-plan');
                if (!card.querySelector('.current-plan-badge')) {
                    const badge = document.createElement('div');
                    badge.className = 'current-plan-badge';
                    badge.textContent = '✓ Current Plan';
                    card.insertBefore(badge, card.firstChild);
                }
                btn.textContent = 'Current Plan';
                btn.classList.add('btn-current-plan');
                btn.disabled = true;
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
                btn.innerHTML = `UPGRADE <span style="display:block; font-size:0.75rem; font-weight:normal; opacity:0.9;">to ${prettyName}</span>`;
            }
        });
    }

    // Plan Selection Logic
    const planButtons = document.querySelectorAll('.btn-plan');

    planButtons.forEach(btn => {
        btn.addEventListener('click', async () => {
            if (btn.disabled) return;

            const selectedPlan = (btn.getAttribute('data-plan') || '').toLowerCase().trim();
            const targetPlanRow = plansCatalog.byName[selectedPlan] || null;

            // Detect Downgrade:
            // Compare target plan price vs current subscription plan price from `platform.plans`
            if (isChangingExistingPlan && currentPlanRow && targetPlanRow && currentPlanKey !== selectedPlan) {
                const cycleForPricing = activeSubscription?.billing_cycle
                    ? normalizeCycle(activeSubscription.billing_cycle)
                    : (currentBilling === 'annual' ? 'yearly' : 'monthly');

                const currentPrice = getCyclePrice(currentPlanRow, cycleForPricing);
                const targetPrice = getCyclePrice(targetPlanRow, cycleForPricing);

                if (currentPrice !== null && targetPrice !== null && targetPrice < currentPrice) {
                    const effectiveRaw = activeSubscription?.is_trial
                        ? (activeSubscription.trial_end_at || activeSubscription.current_period_end_at)
                        : (activeSubscription?.current_period_end_at || activeSubscription?.next_billing_at);

                    const effectiveDateText = formatDateDisplay(effectiveRaw) || 'End of current billing period';

                    downgradeModal?.open({
                        companyId,
                        subscriptionId: activeSubscription?.id || null,
                        targetPlanId: targetPlanRow?.plan_id || null,
                        currentPlanName: currentPlanRow.plan_name || currentPlanKey,
                        currentPrice,
                        newPlanName: targetPlanRow.plan_name || selectedPlan,
                        newPrice: targetPrice,
                        cycle: cycleForPricing,
                        effectiveDateText,
                        onScheduledSuccess(scheduledInfo) {
                            markScheduledPlanChangeUI(scheduledInfo, plansCatalog, activeSubscription);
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
                        const cid = localStorage.getItem('company_id') || '';
                        const flowVal = latestParams.get('flow');
                        window.location.href = `payments.html?company_id=${cid}&flow=${flowVal}`;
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
