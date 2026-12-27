import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
// ─────────────────────────────────────────────────────────────────────
// ENVIRONMENT
// ─────────────────────────────────────────────────────────────────────
const SUPABASE_URL = Deno.env.get("SUPABASE_URL") || "";
const SUPABASE_SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
const RAZORPAY_KEY_ID = Deno.env.get("RAZORPAY_KEY_ID") || "";
const RAZORPAY_KEY_SECRET = Deno.env.get("RAZORPAY_KEY_SECRET") || "";
const supabaseAdmin = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, {
  auth: {
    persistSession: false
  }
});
const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS"
};
function jsonResponse(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...corsHeaders,
      "Content-Type": "application/json"
    }
  });
}
function isUuid(value) {
  return /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);
}
function toMinorUnits(rupees) {
  return Math.round(rupees * 100);
}
function unixToIso(value) {
  if (typeof value !== "number" || !Number.isFinite(value)) {
    return null;
  }
  return new Date(value * 1000).toISOString();
}
function getRazorpayAuth() {
  return "Basic " + btoa(`${RAZORPAY_KEY_ID}:${RAZORPAY_KEY_SECRET}`);
}
async function parseResponse(response) {
  return await response.json().catch(()=>({}));
}
async function fetchRazorpaySubscription(razorpaySubscriptionId) {
  const response = await fetch(`https://api.razorpay.com/v1/subscriptions/${encodeURIComponent(razorpaySubscriptionId)}`, {
    method: "GET",
    headers: {
      Authorization: getRazorpayAuth()
    }
  });
  const data = await parseResponse(response);
  return {
    ok: response.ok,
    status: response.status,
    data: data
  };
}
// ─────────────────────────────────────────────────────────────────────
// MAIN HANDLER
// ─────────────────────────────────────────────────────────────────────
Deno.serve(async (req)=>{
  if (req.method === "OPTIONS") {
    return new Response("ok", {
      headers: corsHeaders
    });
  }
  if (req.method !== "POST") {
    return jsonResponse({
      error: "Method not allowed"
    }, 405);
  }
  try {
    // 1. CHECK SERVER CONFIGURATION
    if (!SUPABASE_URL || !SUPABASE_SERVICE_ROLE_KEY || !RAZORPAY_KEY_ID || !RAZORPAY_KEY_SECRET) {
      console.error("Missing Supabase or Razorpay environment variables");
      return jsonResponse({
        error: "Server payment configuration is incomplete"
      }, 500);
    }
    // 2. AUTHENTICATE CALLER
    const authHeader = req.headers.get("Authorization");
    if (!authHeader?.startsWith("Bearer ")) {
      return jsonResponse({
        error: "Unauthorized: Missing bearer token"
      }, 401);
    }
    const token = authHeader.replace(/^Bearer\s+/i, "").trim();
    if (!token) {
      return jsonResponse({
        error: "Unauthorized: Empty token"
      }, 401);
    }
    const { data: authData, error: authError } = await supabaseAdmin.auth.getUser(token);
    if (authError || !authData?.user) {
      return jsonResponse({
        error: "Unauthorized: Invalid session"
      }, 401);
    }
    const authenticatedUserId = authData.user.id;
    // 3. PARSE AND VALIDATE REQUEST
    let body;
    try {
      body = await req.json();
    } catch  {
      return jsonResponse({
        error: "Invalid JSON request body"
      }, 400);
    }
    const companyId = typeof body.company_id === "string" ? body.company_id.trim() : "";
    // This must be the local subscriptions.id UUID,
    // NOT the Razorpay subscription ID.
    const subscriptionId = typeof body.subscription_id === "string" ? body.subscription_id.trim() : "";
    const newPlanId = typeof body.new_plan_id === "string" ? body.new_plan_id.trim() : "";
    const customerNotify = body.customer_notify === false ? false : true;
    if (!companyId || !subscriptionId || !newPlanId) {
      return jsonResponse({
        error: "company_id, subscription_id and new_plan_id are required"
      }, 400);
    }
    if (!isUuid(companyId) || !isUuid(subscriptionId) || !isUuid(newPlanId)) {
      return jsonResponse({
        error: "company_id, subscription_id and new_plan_id must be valid UUIDs"
      }, 400);
    }
    // 4. VERIFY COMPANY OWNERSHIP
    const { data: company, error: companyError } = await supabaseAdmin.schema("shared").from("companies").select("company_id, owner_user_id, plan_id, plan_name").eq("company_id", companyId).maybeSingle();
    if (companyError) {
      console.error("Company lookup error:", companyError);
      return jsonResponse({
        error: "Could not verify company"
      }, 500);
    }
    if (!company) {
      return jsonResponse({
        error: "Company not found"
      }, 404);
    }
    if (company.owner_user_id !== authenticatedUserId) {
      return jsonResponse({
        error: "Only the company owner can change the subscription plan"
      }, 403);
    }
    // 5. FETCH LOCAL SUBSCRIPTION
    const { data: subscription, error: subscriptionError } = await supabaseAdmin.schema("platform").from("subscriptions").select("*").eq("id", subscriptionId).eq("company_id", companyId).maybeSingle();
    if (subscriptionError) {
      console.error("Subscription lookup error:", subscriptionError);
      return jsonResponse({
        error: "Could not fetch subscription"
      }, 500);
    }
    if (!subscription) {
      return jsonResponse({
        error: "Subscription not found for this company"
      }, 404);
    }
    if (subscription.status !== "active") {
      return jsonResponse({
        error: "Only active subscriptions can change plans. Current subscription status: " + subscription.status
      }, 400);
    }
    if (subscription.is_trial) {
      return jsonResponse({
        error: "Plan changes during a trial are not supported yet"
      }, 400);
    }
    if (subscription.cancel_at_cycle_end || subscription.auto_renew === false) {
      return jsonResponse({
        error: "This subscription is already scheduled to stop renewing. Resolve the cancellation first."
      }, 400);
    }
    if (!subscription.razorpay_subscription_id) {
      return jsonResponse({
        error: "The subscription does not have a Razorpay subscription ID"
      }, 400);
    }
    const currentRazorpayPlanId = String(subscription.razorpay_plan_id || "").trim();
    if (!subscription.plan_id || !currentRazorpayPlanId) {
      return jsonResponse({
        error: "The current subscription is missing its plan information"
      }, 400);
    }
    const billingCycle = subscription.billing_cycle;
    if (billingCycle !== "monthly" && billingCycle !== "yearly") {
      return jsonResponse({
        error: "Unsupported subscription billing cycle"
      }, 400);
    }
    if (!subscription.current_period_end_at || !Number.isFinite(new Date(subscription.current_period_end_at).getTime())) {
      return jsonResponse({
        error: "The current billing-period end date is missing. Cannot safely schedule a plan change."
      }, 400);
    }
    // 6. FETCH TARGET PLAN AND CURRENT CATALOG PLAN
    const { data: newPlan, error: planError } = await supabaseAdmin.schema("platform").from("plans").select("plan_id, plan_name, price_monthly, price_yearly, razorpay_plan_id_monthly, razorpay_plan_id_yearly, status").eq("plan_id", newPlanId).maybeSingle();
    if (planError) {
      console.error("Target plan lookup error:", planError);
      return jsonResponse({
        error: "Could not fetch target plan"
      }, 500);
    }
    if (!newPlan) {
      return jsonResponse({
        error: "Target plan not found"
      }, 404);
    }
    if (String(newPlan.status || "").toLowerCase() !== "active") {
      return jsonResponse({
        error: "The selected plan is not active"
      }, 400);
    }
    if (newPlan.plan_id === subscription.plan_id) {
      return jsonResponse({
        error: "The company is already subscribed to this plan"
      }, 400);
    }
    const { data: oldPlan, error: oldPlanError } = await supabaseAdmin.schema("platform").from("plans").select("plan_id, plan_name, price_monthly, price_yearly, razorpay_plan_id_monthly, razorpay_plan_id_yearly").eq("plan_id", subscription.plan_id).maybeSingle();
    if (oldPlanError) {
      console.error("Current plan lookup error:", oldPlanError);
      return jsonResponse({
        error: "Could not fetch current plan"
      }, 500);
    }
    // 7. RESOLVE CATALOG PRICES AND TRIMMED RAZORPAY PLAN IDS
    const targetPriceRupees = billingCycle === "monthly" ? Number(newPlan.price_monthly) : Number(newPlan.price_yearly);
    const rawTargetRazorpayPlanId = billingCycle === "monthly" ? newPlan.razorpay_plan_id_monthly : newPlan.razorpay_plan_id_yearly;
    const targetRazorpayPlanId = typeof rawTargetRazorpayPlanId === "string" ? rawTargetRazorpayPlanId.trim() : "";
    if (!Number.isFinite(targetPriceRupees) || targetPriceRupees <= 0) {
      return jsonResponse({
        error: `The target plan does not have a valid ${billingCycle} price`
      }, 400);
    }
    if (!targetRazorpayPlanId) {
      return jsonResponse({
        error: `The target plan does not have a Razorpay ${billingCycle} plan ID`
      }, 400);
    }
    const oldCatalogPriceRupees = oldPlan ? billingCycle === "monthly" ? Number(oldPlan.price_monthly) : Number(oldPlan.price_yearly) : NaN;
    const oldAmountMinor = Number.isFinite(oldCatalogPriceRupees) && oldCatalogPriceRupees > 0 ? toMinorUnits(oldCatalogPriceRupees) : Number(subscription.billing_amount_minor);
    const newAmountMinor = toMinorUnits(targetPriceRupees);
    if (!Number.isSafeInteger(oldAmountMinor) || !Number.isSafeInteger(newAmountMinor) || oldAmountMinor <= 0 || newAmountMinor <= 0) {
      return jsonResponse({
        error: "Invalid subscription amount"
      }, 400);
    }
    const currency = String(subscription.currency || "INR").trim().toUpperCase();
    if (currency !== "INR") {
      return jsonResponse({
        error: "This implementation currently supports INR subscriptions only"
      }, 400);
    }
    // 8. DETERMINE UPGRADE OR DOWNGRADE
    const changeType = newAmountMinor > oldAmountMinor ? "upgrade" : newAmountMinor < oldAmountMinor ? "downgrade" : null;
    if (!changeType) {
      return jsonResponse({
        error: "The new plan has the same price as the current plan. Equal-price plan changes are not supported."
      }, 400);
    }
    const changeTiming = changeType === "upgrade" ? "now" : "cycle_end";
    const effectiveAt = changeTiming === "cycle_end" ? subscription.current_period_end_at : null;
    // 9. CHECK FOR EXISTING PENDING CHANGE
    const { data: pendingChanges, error: pendingError } = await supabaseAdmin.schema("platform").from("subscription_plan_changes").select("id, status, new_plan_id, change_timing").eq("subscription_id", subscriptionId).in("status", [
      "requested",
      "scheduled"
    ]).limit(1);
    if (pendingError) {
      console.error("Pending plan-change lookup error:", pendingError);
      return jsonResponse({
        error: "Could not verify pending plan changes"
      }, 500);
    }
    if (pendingChanges && pendingChanges.length > 0) {
      return jsonResponse({
        error: "A plan change is already pending for this subscription. Resolve it before requesting another change.",
        pending_change: pendingChanges[0]
      }, 409);
    }
    // 10. VERIFY CURRENT PROVIDER STATE BEFORE MUTATING
    let providerBefore;
    try {
      const providerFetch = await fetchRazorpaySubscription(subscription.razorpay_subscription_id);
      if (!providerFetch.ok) {
        console.error("Razorpay subscription fetch failed:", providerFetch.data);
        return jsonResponse({
          error: "Could not verify the current subscription with Razorpay",
          razorpay_status_code: providerFetch.status
        }, 502);
      }
      providerBefore = providerFetch.data;
    } catch (error) {
      console.error("Razorpay subscription fetch network error:", error);
      return jsonResponse({
        error: "Could not connect to Razorpay to verify the subscription. No plan change was requested."
      }, 502);
    }
    if (providerBefore.id !== subscription.razorpay_subscription_id) {
      return jsonResponse({
        error: "Razorpay returned a different subscription ID. Operation aborted."
      }, 502);
    }
    if (providerBefore.status !== "active") {
      return jsonResponse({
        error: "Razorpay does not report this subscription as active",
        razorpay_status: providerBefore.status || null
      }, 409);
    }
    const providerBeforePlanId = String(providerBefore.plan_id || "").trim();
    if (providerBeforePlanId !== currentRazorpayPlanId) {
      return jsonResponse({
        error: "The local subscription plan does not match Razorpay. Reconcile the subscription before changing plans.",
        local_razorpay_plan_id: currentRazorpayPlanId,
        provider_razorpay_plan_id: providerBeforePlanId || null
      }, 409);
    }
    if (providerBefore.has_scheduled_changes === true) {
      return jsonResponse({
        error: "Razorpay already has a scheduled change for this subscription. Reconcile it before requesting another change."
      }, 409);
    }
    // 11. CREATE REQUEST HISTORY BEFORE CALLING RAZORPAY
    //
    // The partial unique index protects against concurrent
    // outstanding requests. A unique violation returns 409.
    const { data: changeRecord, error: insertError } = await supabaseAdmin.schema("platform").from("subscription_plan_changes").insert({
      subscription_id: subscriptionId,
      company_id: companyId,
      old_plan_id: subscription.plan_id,
      new_plan_id: newPlan.plan_id,
      old_razorpay_plan_id: currentRazorpayPlanId,
      new_razorpay_plan_id: targetRazorpayPlanId,
      old_billing_cycle: billingCycle,
      new_billing_cycle: billingCycle,
      old_amount_minor: oldAmountMinor,
      new_amount_minor: newAmountMinor,
      currency,
      change_type: changeType,
      change_timing: changeTiming,
      status: "requested",
      requested_by: authenticatedUserId,
      requested_at: new Date().toISOString(),
      effective_at: effectiveAt,
      metadata: {
        customer_notify: customerNotify,
        previous_provider_status: providerBefore.status,
        previous_provider_plan_id: providerBefore.plan_id
      }
    }).select("*").single();
    if (insertError || !changeRecord) {
      console.error("Plan-change history insert error:", insertError);
      if (insertError?.code === "23505") {
        return jsonResponse({
          error: "Another plan-change request is already being processed for this subscription."
        }, 409);
      }
      return jsonResponse({
        error: "Could not create plan-change history record",
        details: insertError?.message || null
      }, 500);
    }
    // 12. REQUEST PLAN CHANGE FROM RAZORPAY
    const razorpayPayload = {
      plan_id: targetRazorpayPlanId,
      schedule_change_at: changeTiming,
      customer_notify: customerNotify
    };
    let updateResponse;
    try {
      updateResponse = await fetch(`https://api.razorpay.com/v1/subscriptions/${encodeURIComponent(subscription.razorpay_subscription_id)}`, {
        method: "PATCH",
        headers: {
          "Content-Type": "application/json",
          Authorization: getRazorpayAuth()
        },
        body: JSON.stringify(razorpayPayload)
      });
    } catch (networkError) {
      // A timeout/network failure is ambiguous:
      // Razorpay may have accepted the request.
      // Keep status=requested to block duplicate attempts.
      // Do not blindly retry the PATCH.
      const errorMessage = networkError instanceof Error ? networkError.message : "Unknown network error";
      await supabaseAdmin.schema("platform").from("subscription_plan_changes").update({
        failure_reason: "Razorpay request outcome is unknown. Provider reconciliation required: " + errorMessage,
        metadata: {
          ...changeRecord.metadata,
          provider_outcome: "unknown",
          razorpay_request_payload: razorpayPayload
        }
      }).eq("id", changeRecord.id);
      return jsonResponse({
        error: "The connection to Razorpay failed while requesting the plan change. The outcome is uncertain. The request has been reserved for reconciliation; do not submit another change.",
        change_request_id: changeRecord.id,
        status: "requested",
        reconciliation_required: true
      }, 202);
    }
    const razorpayUpdateResult = await parseResponse(updateResponse);
    // 13. HANDLE DEFINITE RAZORPAY REJECTION
    if (!updateResponse.ok) {
      const errorMessage = typeof razorpayUpdateResult?.error === "object" && razorpayUpdateResult.error !== null ? String(razorpayUpdateResult.error.description || "Razorpay rejected the plan change") : "Razorpay rejected the plan change";
      const { error: failedUpdateError } = await supabaseAdmin.schema("platform").from("subscription_plan_changes").update({
        status: "failed",
        failure_reason: errorMessage,
        razorpay_response: razorpayUpdateResult
      }).eq("id", changeRecord.id);
      if (failedUpdateError) {
        console.error("Could not mark rejected plan change as failed:", failedUpdateError);
      }
      return jsonResponse({
        error: errorMessage,
        change_request_id: changeRecord.id,
        razorpay_status_code: updateResponse.status,
        status: "failed"
      }, 502);
    }
    // 14. FETCH PROVIDER STATE AGAIN
    //
    // A successful PATCH response is not sufficient evidence
    // that an immediate change is already effective.
    let providerAfter = null;
    try {
      const verifyAfter = await fetchRazorpaySubscription(subscription.razorpay_subscription_id);
      if (verifyAfter.ok) {
        providerAfter = verifyAfter.data;
      }
    } catch (verifyError) {
      console.error("Post-update Razorpay verification failed:", verifyError);
    }
    // 15. PROCESS SCHEDULED DOWNGRADE
    const providerAfterPlanId = String(providerAfter?.plan_id || "").trim();
    if (changeTiming === "cycle_end") {
      const scheduleConfirmed = providerAfter?.has_scheduled_changes === true || providerAfterPlanId === currentRazorpayPlanId && providerAfter?.change_scheduled_at != null;
      if (!scheduleConfirmed) {
        // Razorpay accepted the PATCH, but its scheduled state
        // could not be confirmed. Keep the record requested
        // so it cannot be duplicated.
        await supabaseAdmin.schema("platform").from("subscription_plan_changes").update({
          failure_reason: "Razorpay accepted the update request, but the scheduled change could not yet be verified.",
          razorpay_response: {
            update_response: razorpayUpdateResult,
            verification_response: providerAfter
          },
          metadata: {
            ...changeRecord.metadata,
            provider_outcome: "accepted_but_unverified"
          }
        }).eq("id", changeRecord.id);
        return jsonResponse({
          success: false,
          message: "Razorpay accepted the request, but the scheduled downgrade could not be verified. Reconciliation is required.",
          change_request_id: changeRecord.id,
          status: "requested",
          reconciliation_required: true
        }, 202);
      }
      const { data: scheduledRecord, error: scheduleError } = await supabaseAdmin.schema("platform").from("subscription_plan_changes").update({
        status: "scheduled",
        effective_at: unixToIso(providerAfter?.change_scheduled_at) || effectiveAt,
        razorpay_response: {
          update_response: razorpayUpdateResult,
          verification_response: providerAfter
        }
      }).eq("id", changeRecord.id).eq("status", "requested").select("*").single();
      if (scheduleError || !scheduledRecord) {
        console.error("Could not mark plan change as scheduled:", scheduleError);
        return jsonResponse({
          error: "Razorpay scheduled the downgrade, but the local history record could not be updated. Reconciliation is required.",
          change_request_id: changeRecord.id,
          razorpay_change_confirmed: true
        }, 500);
      }
      // IMPORTANT:
      // Do not update subscriptions or companies yet.
      // The old plan remains effective until cycle end.
      return jsonResponse({
        success: true,
        message: "Downgrade successfully scheduled for the end of the current billing cycle",
        change_request_id: scheduledRecord.id,
        local_subscription_id: subscription.id,
        razorpay_subscription_id: subscription.razorpay_subscription_id,
        change_type: changeType,
        change_timing: changeTiming,
        status: "scheduled",
        current_plan: {
          plan_id: subscription.plan_id,
          plan_name: subscription.plan_name
        },
        requested_plan: {
          plan_id: newPlan.plan_id,
          plan_name: newPlan.plan_name
        },
        effective_at: scheduledRecord.effective_at,
        note: "Current plan access remains unchanged until the scheduled change takes effect."
      });
    }
    // 16. PROCESS IMMEDIATE UPGRADE
    const immediateChangeConfirmed = providerAfterPlanId === targetRazorpayPlanId && providerAfter?.has_scheduled_changes !== true;
    if (!immediateChangeConfirmed) {
      // Provider accepted the request, but immediate effect
      // is not yet confirmed. Do not change local access.
      await supabaseAdmin.schema("platform").from("subscription_plan_changes").update({
        failure_reason: "Razorpay accepted the immediate update request, but the new plan is not yet confirmed as effective.",
        razorpay_response: {
          update_response: razorpayUpdateResult,
          verification_response: providerAfter
        },
        metadata: {
          ...changeRecord.metadata,
          provider_outcome: "accepted_but_not_yet_effective"
        }
      }).eq("id", changeRecord.id);
      return jsonResponse({
        success: false,
        message: "Razorpay accepted the upgrade request, but the new plan is not yet confirmed as effective. Company access has not been changed.",
        change_request_id: changeRecord.id,
        status: "requested",
        reconciliation_required: true
      }, 202);
    }
    // 17. UPDATE LOCAL SUBSCRIPTION
    //
    // Razorpay has confirmed the new plan ID.
    // Update local subscription first, then company plan.
    const now = new Date().toISOString();
    const { data: updatedSubscription, error: localSubUpdateError } = await supabaseAdmin.schema("platform").from("subscriptions").update({
      plan_id: newPlan.plan_id,
      plan_name: newPlan.plan_name,
      razorpay_plan_id: targetRazorpayPlanId,
      billing_amount_minor: newAmountMinor
    }).eq("id", subscription.id).eq("company_id", companyId).eq("plan_id", subscription.plan_id).eq("razorpay_plan_id", subscription.razorpay_plan_id).select("id, company_id, plan_id, plan_name, razorpay_plan_id, billing_cycle, billing_amount_minor, currency, status").maybeSingle();
    if (localSubUpdateError || !updatedSubscription) {
      console.error("Razorpay upgrade succeeded, but local subscription update failed:", localSubUpdateError);
      await supabaseAdmin.schema("platform").from("subscription_plan_changes").update({
        failure_reason: "Razorpay applied the upgrade, but the local subscription update failed. Reconciliation required.",
        razorpay_response: {
          update_response: razorpayUpdateResult,
          verification_response: providerAfter
        },
        metadata: {
          ...changeRecord.metadata,
          provider_outcome: "applied_local_update_failed"
        }
      }).eq("id", changeRecord.id);
      return jsonResponse({
        error: "Razorpay applied the upgrade, but Supabase could not update the subscription. Please reconcile before retrying.",
        change_request_id: changeRecord.id,
        razorpay_change_confirmed: true,
        local_subscription_updated: false
      }, 500);
    }
    // 18. UPDATE COMPANY'S EFFECTIVE PLAN
    const { error: companyUpdateError } = await supabaseAdmin.schema("shared").from("companies").update({
      plan_id: newPlan.plan_id,
      plan_name: newPlan.plan_name
    }).eq("company_id", companyId).eq("plan_id", subscription.plan_id);
    if (companyUpdateError) {
      console.error("Subscription updated but company plan update failed:", companyUpdateError);
      await supabaseAdmin.schema("platform").from("subscription_plan_changes").update({
        failure_reason: "Subscription was upgraded, but company plan synchronization failed. Reconciliation required.",
        razorpay_response: {
          update_response: razorpayUpdateResult,
          verification_response: providerAfter
        },
        metadata: {
          ...changeRecord.metadata,
          provider_outcome: "subscription_updated_company_update_failed"
        }
      }).eq("id", changeRecord.id);
      return jsonResponse({
        error: "The subscription was upgraded, but the company plan could not be synchronized. Reconciliation is required.",
        change_request_id: changeRecord.id,
        subscription_updated: true,
        company_updated: false
      }, 500);
    }
    // 19. MARK PLAN CHANGE AS APPLIED
    const { data: appliedRecord, error: appliedError } = await supabaseAdmin.schema("platform").from("subscription_plan_changes").update({
      status: "applied",
      applied_at: now,
      effective_at: now,
      razorpay_response: {
        update_response: razorpayUpdateResult,
        verification_response: providerAfter
      },
      failure_reason: null
    }).eq("id", changeRecord.id).eq("status", "requested").select("*").single();
    if (appliedError || !appliedRecord) {
      console.error("Plan applied, but history status update failed:", appliedError);
      return jsonResponse({
        error: "The upgrade was applied, but its history record could not be marked as applied. Reconciliation is required.",
        change_request_id: changeRecord.id,
        subscription_updated: true,
        company_updated: true
      }, 500);
    }
    // 20. SUCCESS
    return jsonResponse({
      success: true,
      message: "Subscription upgraded successfully",
      change_request_id: appliedRecord.id,
      local_subscription_id: updatedSubscription.id,
      razorpay_subscription_id: subscription.razorpay_subscription_id,
      change_type: changeType,
      change_timing: changeTiming,
      status: "applied",
      old_plan: {
        plan_id: subscription.plan_id,
        plan_name: subscription.plan_name,
        amount_minor: oldAmountMinor
      },
      new_plan: {
        plan_id: newPlan.plan_id,
        plan_name: newPlan.plan_name,
        amount_minor: newAmountMinor
      },
      billing_cycle: billingCycle,
      currency,
      effective_at: now
    });
  } catch (error) {
    console.error("change-subscription-plan unhandled error:", error);
    return jsonResponse({
      error: error instanceof Error ? error.message : "Internal server error"
    }, 500);
  }
});
