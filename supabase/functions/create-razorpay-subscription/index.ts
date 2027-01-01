import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { verifyCompanyBillingAccess } from "../_shared/billing-auth.ts";
// ââ ENVIRONMENT ââââââââââââââââââââââââââââââââââââââââââââââââââââââââââââââ
const RAZORPAY_KEY_ID = Deno.env.get("RAZORPAY_KEY_ID") || "";
const RAZORPAY_KEY_SECRET = Deno.env.get("RAZORPAY_KEY_SECRET") || "";
const SUPABASE_URL = Deno.env.get("SUPABASE_URL") || "";
const SUPABASE_SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
const TRIAL_DAYS = 7;
const DEFAULT_CURRENCY = "INR";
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
// ââ HELPERS âââââââââââââââââââââââââââââââââââââââââââââââââââââââââââââââââ
function jsonResponse(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...corsHeaders,
      "Content-Type": "application/json"
    }
  });
}
function unixToIso(value) {
  const timestamp = Number(value);
  if (!Number.isFinite(timestamp) || timestamp <= 0) {
    return null;
  }
  return new Date(timestamp * 1000).toISOString();
}
function normalizePhone(value) {
  let phone = String(value || "").replace(/\D/g, "");
  if (phone.length === 12 && phone.startsWith("91")) {
    phone = phone.substring(2);
  }
  if (phone.length === 11 && phone.startsWith("0")) {
    phone = phone.substring(1);
  }
  return phone.length === 10 ? phone : null;
}
function getRazorpayAuth() {
  return "Basic " + btoa(`${RAZORPAY_KEY_ID}:${RAZORPAY_KEY_SECRET}`);
}
async function cancelRazorpaySubscription(razorpaySubscriptionId) {
  try {
    const response = await fetch(`https://api.razorpay.com/v1/subscriptions/${encodeURIComponent(razorpaySubscriptionId)}/cancel`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: getRazorpayAuth()
      },
      body: JSON.stringify({
        cancel_at_cycle_end: 0
      })
    });
    if (response.ok) {
      return true;
    }
    const errorBody = await response.json().catch(()=>({}));
    console.error("Razorpay subscription cancellation failed:", razorpaySubscriptionId, errorBody);
    return false;
  } catch (error) {
    console.error("Could not cancel Razorpay subscription:", razorpaySubscriptionId, error);
    return false;
  }
}
// ââ MAIN HANDLER ââââââââââââââââââââââââââââââââââââââââââââââââââââââââââââ
Deno.serve(async (req)=>{
  if (req.method === "OPTIONS") {
    return new Response("ok", {
      headers: corsHeaders
    });
  }
  if (req.method !== "POST") {
    return jsonResponse({
      error: "Method not allowed."
    }, 405);
  }
  try {
    // ââ 1. CHECK SERVER CONFIGURATION âââââââââââââââââââââââââââââââââââââââ
    if (!SUPABASE_URL || !SUPABASE_SERVICE_ROLE_KEY || !RAZORPAY_KEY_ID || !RAZORPAY_KEY_SECRET) {
      console.error("Required payment environment variables are missing.");
      return jsonResponse({
        error: "Payment service is not configured."
      }, 500);
    }
    // ââ 2. AUTHENTICATE CALLER ââââââââââââââââââââââââââââââââââââââââââââââ
    const authHeader = req.headers.get("Authorization") || "";
    if (!authHeader.startsWith("Bearer ")) {
      return jsonResponse({
        error: "Unauthorized."
      }, 401);
    }
    const token = authHeader.replace(/^Bearer\s+/i, "").trim();
    if (!token) {
      return jsonResponse({
        error: "Unauthorized."
      }, 401);
    }
    const { data: authData, error: authError } = await supabaseAdmin.auth.getUser(token);
    if (authError || !authData?.user) {
      return jsonResponse({
        error: "Invalid or expired session."
      }, 401);
    }
    const authenticatedUserId = authData.user.id;
    const authenticatedUserEmail = authData.user.email || "";
    // ââ 3. PARSE REQUEST ââââââââââââââââââââââââââââââââââââââââââââââââââââ
    let body;
    try {
      body = await req.json();
    } catch  {
      return jsonResponse({
        error: "Invalid JSON body."
      }, 400);
    }
    const companyId = String(body.company_id || "").trim();
    const planId = String(body.db_plan_id || body.plan_id || "").trim();
    const rawCycle = String(body.billing_cycle || body.cycle || "").toLowerCase().trim();
    const isTrial = body.is_trial === true;
    const requestedEmail = String(body.customer_email || "").trim();
    const requestedName = String(body.customer_name || "").trim();
    const requestedPhone = body.customer_phone || "";
    if (!companyId) {
      return jsonResponse({
        error: "company_id is required."
      }, 400);
    }
    if (!planId) {
      return jsonResponse({
        error: "db_plan_id is required."
      }, 400);
    }
    // ââ 4. NORMALIZE BILLING CYCLE ââââââââââââââââââââââââââââââââââââââââââ
    let billingCycle;
    if (rawCycle === "monthly") {
      billingCycle = "monthly";
    } else if (rawCycle === "yearly" || rawCycle === "annual") {
      billingCycle = "yearly";
    } else {
      return jsonResponse({
        error: "billing_cycle must be monthly or yearly."
      }, 400);
    }
    // ââ 5. VERIFY COMPANY OWNERSHIP ââââââââââââââââââââââââââââââââââââââââ
    const { data: company, error: companyError } = await supabaseAdmin.schema("shared").from("companies").select("company_id, owner_user_id, company_name").eq("company_id", companyId).maybeSingle();
    if (companyError) {
      console.error("Company lookup failed:", companyError);
      return jsonResponse({
        error: "Unable to verify company."
      }, 500);
    }
    const hasSubAccess = company ? await verifyCompanyBillingAccess(supabaseAdmin, company, authenticatedUserId, "billing_change_plan") : false;
    if (!company || !hasSubAccess) {
      return jsonResponse({
        error: "You do not have permission to change subscription plans for this company."
      }, 403);
    }
    // ââ 6. FETCH AND VALIDATE DATABASE PLAN âââââââââââââââââââââââââââââââââ
    const { data: plan, error: planError } = await supabaseAdmin.schema("platform").from("plans").select("*").eq("plan_id", planId).maybeSingle();
    if (planError) {
      console.error("Plan lookup failed:", planError);
      return jsonResponse({
        error: "Unable to retrieve plan."
      }, 500);
    }
    if (!plan || plan.status !== "active") {
      return jsonResponse({
        error: "Invalid or inactive plan."
      }, 400);
    }
    const razorpayPlanId = String(billingCycle === "monthly" ? plan.razorpay_plan_id_monthly || "" : plan.razorpay_plan_id_yearly || "").trim();
    if (!razorpayPlanId) {
      return jsonResponse({
        error: "Razorpay plan is not configured for this billing cycle."
      }, 400);
    }
    // Your plans table stores prices in RUPEES.
    // Razorpay and our payment tables use PAISE for INR.
    const priceRupees = Number(billingCycle === "monthly" ? plan.price_monthly : plan.price_yearly);
    if (!Number.isFinite(priceRupees) || priceRupees <= 0) {
      return jsonResponse({
        error: "Invalid plan price configured."
      }, 400);
    }
    const amountMinor = Math.round(priceRupees * 100);
    if (!Number.isSafeInteger(amountMinor) || amountMinor <= 0) {
      return jsonResponse({
        error: "Invalid plan amount."
      }, 400);
    }
    const expectedCurrency = String(plan.currency || DEFAULT_CURRENCY).toUpperCase();
    // ââ 7. VERIFY RAZORPAY PLAN DETAILS âââââââââââââââââââââââââââââââââââââ
    const razorpayPlanResponse = await fetch(`https://api.razorpay.com/v1/plans/${encodeURIComponent(razorpayPlanId)}`, {
      method: "GET",
      headers: {
        Authorization: getRazorpayAuth()
      }
    });
    const razorpayPlan = await razorpayPlanResponse.json().catch(()=>({}));
    if (!razorpayPlanResponse.ok) {
      console.error("Razorpay plan verification failed:", razorpayPlan);
      return jsonResponse({
        error: "Unable to verify the configured Razorpay plan."
      }, 502);
    }
    const razorpayAmount = Number(razorpayPlan.item?.amount);
    const razorpayCurrency = String(razorpayPlan.item?.currency || "").toUpperCase();
    if (razorpayPlan.id !== razorpayPlanId || razorpayAmount !== amountMinor || razorpayCurrency !== expectedCurrency) {
      console.error("Razorpay plan mismatch:", {
        localPlanId: planId,
        razorpayPlanId,
        expectedAmountMinor: amountMinor,
        actualAmountMinor: razorpayAmount,
        expectedCurrency,
        actualCurrency: razorpayCurrency
      });
      return jsonResponse({
        error: "The configured Razorpay plan does not match the database plan price or currency. Please contact support."
      }, 409);
    }
    // ââ 8. CUSTOMER DETAILS âââââââââââââââââââââââââââââââââââââââââââââââââ
    const customerEmail = authenticatedUserEmail || requestedEmail;
    const customerName = requestedName || String(authData.user.user_metadata?.full_name || authData.user.user_metadata?.name || "");
    const customerPhone = normalizePhone(requestedPhone || authData.user.phone);
    if (!customerEmail) {
      return jsonResponse({
        error: "A valid customer email is required."
      }, 400);
    }
    // ââ 9. CHECK TRIAL ELIGIBILITY ââââââââââââââââââââââââââââââââââââââââââ
    if (isTrial) {
      const { data: previousTrial, error: trialError } = await supabaseAdmin.schema("platform").from("subscriptions").select("id, status, created_at").eq("company_id", company.company_id).eq("is_trial", true).limit(1).maybeSingle();
      if (trialError) {
        console.error("Trial eligibility lookup failed:", trialError);
        return jsonResponse({
          error: "Unable to verify trial eligibility."
        }, 500);
      }
      if (previousTrial) {
        return jsonResponse({
          error: "This company has already used its free trial."
        }, 409);
      }
    }
    // ââ 10. PREVENT DUPLICATE ACTIVE SUBSCRIPTIONS ââââââââââââââââââââââââââ
    const blockingStatuses = [
      "created",
      "pending",
      "authenticated",
      "active",
      "trial",
      "halted",
      "paused"
    ];
    const { data: existingSubs, error: existingError } = await supabaseAdmin.schema("platform").from("subscriptions").select("id, razorpay_subscription_id, status, is_trial").eq("company_id", company.company_id).in("status", blockingStatuses).order("created_at", {
      ascending: false
    }).limit(1);
    if (existingError) {
      console.error("Existing subscription lookup failed:", existingError);
      return jsonResponse({
        error: "Unable to verify existing subscriptions."
      }, 500);
    }
    if (existingSubs && existingSubs.length > 0) {
      return jsonResponse({
        error: "Company already has an active or in-progress subscription.",
        subscription_id: existingSubs[0].razorpay_subscription_id,
        local_subscription_id: existingSubs[0].id,
        status: existingSubs[0].status
      }, 409);
    }
    // ââ 11. CREATE RAZORPAY SUBSCRIPTION ââââââââââââââââââââââââââââââââââââ
    const now = new Date();
    const nowIso = now.toISOString();
    const trialStartTimestamp = Math.floor(now.getTime() / 1000);
    const trialEndTimestamp = trialStartTimestamp + TRIAL_DAYS * 24 * 60 * 60;
    const totalCount = billingCycle === "yearly" ? 10 : 120;
    const subscriptionPayload = {
      plan_id: razorpayPlanId,
      total_count: totalCount,
      quantity: 1,
      customer_notify: 0,
      notes: {
        company_id: company.company_id,
        plan_uuid: plan.plan_id,
        billing_cycle: billingCycle,
        customer_name: customerName,
        email: customerEmail,
        flow_type: isTrial ? "trial" : "paid"
      }
    };
    if (customerEmail || customerPhone) {
      subscriptionPayload.notify_info = {
        ...customerEmail ? {
          notify_email: customerEmail
        } : {},
        ...customerPhone ? {
          notify_phone: customerPhone
        } : {}
      };
    }
    if (isTrial) {
      subscriptionPayload.start_at = trialEndTimestamp;
    }
    const razorpayResponse = await fetch("https://api.razorpay.com/v1/subscriptions", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: getRazorpayAuth()
      },
      body: JSON.stringify(subscriptionPayload)
    });
    const razorpaySubscription = await razorpayResponse.json().catch(()=>({}));
    if (!razorpayResponse.ok || !razorpaySubscription.id) {
      console.error("Razorpay subscription creation failed:", razorpaySubscription);
      return jsonResponse({
        error: razorpaySubscription.error?.description || "Failed to create subscription with payment provider."
      }, 400);
    }
    const razorpaySubscriptionId = String(razorpaySubscription.id);
    // ââ 12. PREPARE LOCAL SUBSCRIPTION RECORD ââââââââââââââââââââââââââââââââ
    // Prefer Razorpay's confirmed first-charge timestamp. If it is absent
    // or invalid, retain the calculated seven-day trial end as a fallback.
    const providerChargeAt = unixToIso(razorpaySubscription.charge_at);
    const trialEndAt = isTrial ? providerChargeAt ?? unixToIso(trialEndTimestamp) : null;
    // For trial subscriptions, keep next_billing_at aligned with the known
    // trial end even when Razorpay omits charge_at from its create response.
    // The paid-subscription value remains exactly as before.
    const nextBillingAt = isTrial ? providerChargeAt ?? trialEndAt : unixToIso(razorpaySubscription.charge_at);
    const subscriptionRecord = {
      company_id: company.company_id,
      plan_id: plan.plan_id,
      user_id: authenticatedUserId,
      razorpay_subscription_id: razorpaySubscriptionId,
      razorpay_plan_id: razorpayPlanId,
      razorpay_customer_id: razorpaySubscription.customer_id || null,
      customer_name: customerName || null,
      customer_email: customerEmail || null,
      customer_phone: customerPhone,
      plan_name: plan.plan_name || null,
      billing_cycle: billingCycle,
      billing_amount_minor: amountMinor,
      currency: expectedCurrency,
      status: "created",
      is_trial: isTrial,
      // Trial starts only after Razorpay authenticates
      // the subscription.
      trial_start_at: null,
      trial_end_at: trialEndAt,
      authenticated_at: null,
      activated_at: null,
      current_period_start_at: unixToIso(razorpaySubscription.current_start),
      current_period_end_at: unixToIso(razorpaySubscription.current_end),
      next_billing_at: nextBillingAt,
      auto_renew: true,
      cancel_at_cycle_end: false,
      failure_count: 0,
      total_count: Number(razorpaySubscription.total_count || totalCount),
      paid_count: Number(razorpaySubscription.paid_count || 0),
      remaining_count: Number(razorpaySubscription.remaining_count ?? totalCount),
      remarks: isTrial ? `${TRIAL_DAYS}-day trial subscription created` : "Paid subscription created",
      metadata: {
        source: "create-razorpay-subscription",
        trial_days: isTrial ? TRIAL_DAYS : null,
        razorpay_status: razorpaySubscription.status || "created"
      },
      created_at: nowIso,
      updated_at: nowIso
    };
    // ââ 13. SAVE LOCAL SUBSCRIPTION âââââââââââââââââââââââââââââââââââââââââ
    const { data: savedSubscription, error: insertError } = await supabaseAdmin.schema("platform").from("subscriptions").insert(subscriptionRecord).select("id, razorpay_subscription_id, status").single();
    if (insertError || !savedSubscription) {
      console.error("Local subscription insert failed:", insertError);
      // If the unique trial index rejected this insert,
      // another request may have successfully created a trial.
      const isTrialConflict = isTrial && insertError?.code === "23505";
      // Compensating action: cancel the provider subscription
      // because its local record could not be saved.
      const cancellationSucceeded = await cancelRazorpaySubscription(razorpaySubscriptionId);
      if (!cancellationSucceeded) {
        console.error("IMPORTANT: Orphan Razorpay subscription may remain active:", razorpaySubscriptionId);
      }
      if (isTrialConflict) {
        return jsonResponse({
          error: "This company has already used its free trial or another trial request was processed simultaneously."
        }, 409);
      }
      return jsonResponse({
        error: "Subscription could not be saved locally. Please contact support before retrying.",
        provider_subscription_cancelled: cancellationSucceeded
      }, 500);
    }
    // ââ 14. RETURN RESPONSE âââââââââââââââââââââââââââââââââââââââââââââââââ
    return jsonResponse({
      success: true,
      // Existing frontend expects this to be the Razorpay ID.
      subscription_id: razorpaySubscriptionId,
      id: razorpaySubscriptionId,
      // Internal UUID for database references.
      local_subscription_id: savedSubscription.id,
      key_id: RAZORPAY_KEY_ID,
      status: savedSubscription.status,
      is_trial: isTrial,
      trial_days: isTrial ? TRIAL_DAYS : null
    });
  } catch (error) {
    console.error("create-razorpay-subscription error:", error);
    return jsonResponse({
      error: "An unexpected error occurred while creating the subscription."
    }, 500);
  }
});