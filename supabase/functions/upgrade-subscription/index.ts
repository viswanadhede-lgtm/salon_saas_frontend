import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { verifyCompanyBillingAccess } from "../_shared/billing-auth.ts";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL") || "";
const SUPABASE_SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
const RAZORPAY_KEY_ID = Deno.env.get("RAZORPAY_KEY_ID") || "";
const RAZORPAY_KEY_SECRET = Deno.env.get("RAZORPAY_KEY_SECRET") || "";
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

function jsonResponse(body: Record<string, unknown>, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...corsHeaders,
      "Content-Type": "application/json"
    }
  });
}

function isUuid(value: string) {
  return /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);
}

function normalizeBillingCycleInput(value: unknown, fallback = "monthly") {
  const raw = String(value || "").trim().toLowerCase();
  if (!raw) return fallback;
  if (raw === "monthly") return "monthly";
  if (raw === "yearly" || raw === "annual" || raw === "annually") return "yearly";
  return null;
}

function unixToIso(value: unknown) {
  const ts = Number(value);
  if (!Number.isFinite(ts) || ts <= 0) return null;
  return new Date(ts * 1000).toISOString();
}

function toMinorUnits(rupees: number) {
  return Math.round(rupees * 100);
}

function normalizePhone(value: unknown) {
  let phone = String(value || "").replace(/\D/g, "");
  if (phone.length === 12 && phone.startsWith("91")) phone = phone.substring(2);
  if (phone.length === 11 && phone.startsWith("0")) phone = phone.substring(1);
  return phone.length === 10 ? phone : null;
}

function getRazorpayAuth() {
  return "Basic " + btoa(`${RAZORPAY_KEY_ID}:${RAZORPAY_KEY_SECRET}`);
}

async function computeHmacSha256Hex(secret: string, message: string) {
  const enc = new TextEncoder();
  const key = await crypto.subtle.importKey(
    "raw",
    enc.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"]
  );
  const sig = await crypto.subtle.sign("HMAC", key, enc.encode(message));
  return Array.from(new Uint8Array(sig)).map((b) => b.toString(16).padStart(2, "0")).join("");
}

function safeCompare(a: string, b: string) {
  if (!a || !b || a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) {
    diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  }
  return diff === 0;
}

async function parseJsonSafe(res: Response) {
  return await res.json().catch(() => ({}));
}

async function cancelRazorpaySubscriptionImmediately(razorpaySubscriptionId: string) {
  if (!razorpaySubscriptionId) return { ok: false, skipped: true, reason: "missing_id" };
  try {
    // Check current provider status first so already-cancelled subs do not throw noisy errors
    const getRes = await fetch(
      `https://api.razorpay.com/v1/subscriptions/${encodeURIComponent(razorpaySubscriptionId)}`,
      {
        method: "GET",
        headers: { Authorization: getRazorpayAuth() }
      }
    );
    const current = await parseJsonSafe(getRes);
    const currentStatus = String(current?.status || "").toLowerCase();
    if (getRes.ok && ["cancelled", "completed", "expired"].includes(currentStatus)) {
      return { ok: true, already_terminal: true, status: currentStatus };
    }

    const cancelRes = await fetch(
      `https://api.razorpay.com/v1/subscriptions/${encodeURIComponent(razorpaySubscriptionId)}/cancel`,
      {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: getRazorpayAuth()
        },
        body: JSON.stringify({ cancel_at_cycle_end: 0 })
      }
    );
    const cancelBody = await parseJsonSafe(cancelRes);
    if (cancelRes.ok) {
      return { ok: true, status: String(cancelBody?.status || "cancelled"), body: cancelBody };
    }
    return {
      ok: false,
      http_status: cancelRes.status,
      provider_status: currentStatus || null,
      error: cancelBody?.error?.description || "Cancel API returned error",
      body: cancelBody
    };
  } catch (err) {
    return {
      ok: false,
      error: err instanceof Error ? err.message : "Network error cancelling old subscription"
    };
  }
}

function addCycleFallbackEnd(now: Date, cycle: string) {
  const next = new Date(now.getTime());
  if (cycle === "yearly") {
    next.setFullYear(next.getFullYear() + 1);
  } else {
    next.setMonth(next.getMonth() + 1);
  }
  return next.toISOString();
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  if (req.method !== "POST") {
    return jsonResponse({ error: "Method not allowed" }, 405);
  }

  try {
    if (!SUPABASE_URL || !SUPABASE_SERVICE_ROLE_KEY || !RAZORPAY_KEY_ID || !RAZORPAY_KEY_SECRET) {
      console.error("Missing Supabase or Razorpay configuration");
      return jsonResponse({ error: "Server payment configuration is incomplete" }, 500);
    }

    // 1. AUTHENTICATE CALLER
    const authHeader = req.headers.get("Authorization") || "";
    if (!authHeader.startsWith("Bearer ")) {
      return jsonResponse({ error: "Unauthorized: Missing bearer token" }, 401);
    }
    const token = authHeader.replace(/^Bearer\s+/i, "").trim();
    if (!token) {
      return jsonResponse({ error: "Unauthorized: Empty token" }, 401);
    }
    const { data: authData, error: authError } = await supabaseAdmin.auth.getUser(token);
    if (authError || !authData?.user) {
      return jsonResponse({ error: "Unauthorized: Invalid session" }, 401);
    }
    const authenticatedUserId = authData.user.id;
    const authenticatedUserEmail = authData.user.email || "";

    // 2. PARSE REQUEST
    let body: Record<string, unknown>;
    try {
      body = await req.json();
    } catch {
      return jsonResponse({ error: "Invalid JSON request body" }, 400);
    }

    const action = String(body.action || "").trim().toLowerCase();
    const companyId = typeof body.company_id === "string" ? body.company_id.trim() : "";

    if (!companyId || !isUuid(companyId)) {
      return jsonResponse({ error: "Valid company_id is required" }, 400);
    }

    // 3. VERIFY COMPANY OWNERSHIP OR DELEGATED BILLING PERMISSION
    const { data: company, error: companyErr } = await supabaseAdmin
      .schema("shared")
      .from("companies")
      .select("company_id, owner_user_id, company_name, plan_id, plan_name")
      .eq("company_id", companyId)
      .maybeSingle();

    if (companyErr) {
      console.error("Company lookup failed:", companyErr);
      return jsonResponse({ error: "Could not verify company" }, 500);
    }
    if (!company) {
      return jsonResponse({ error: "Company not found" }, 404);
    }
    const hasUpgradeAccess = await verifyCompanyBillingAccess(
      supabaseAdmin,
      company,
      authenticatedUserId,
      "billing_change_plan",
    );
    if (!hasUpgradeAccess) {
      return jsonResponse({ error: "You do not have permission to upgrade the subscription plan" }, 403);
    }

    // ─────────────────────────────────────────────────────────────────
    // ACTION A: CREATE CHECKOUT FOR PLAN UPGRADE
    // ─────────────────────────────────────────────────────────────────
    if (action === "create_checkout") {
      const subscriptionId = typeof body.subscription_id === "string" ? body.subscription_id.trim() : "";
      const newPlanId = typeof body.new_plan_id === "string" ? body.new_plan_id.trim() : "";
      const reqNewCycle = typeof body.new_billing_cycle === "string" && body.new_billing_cycle.trim()
        ? normalizeBillingCycleInput(body.new_billing_cycle, "")
        : "";
      if (typeof body.new_billing_cycle === "string" && body.new_billing_cycle.trim() && !reqNewCycle) {
        return jsonResponse({ error: "new_billing_cycle must be 'monthly' or 'yearly'" }, 400);
      }
      const customerNameInput = typeof body.customer_name === "string" ? body.customer_name.trim() : "";
      const customerEmailInput = typeof body.customer_email === "string" ? body.customer_email.trim() : "";
      const customerPhoneInput = body.customer_phone || "";

      if (!isUuid(subscriptionId) || !isUuid(newPlanId)) {
        return jsonResponse({ error: "Valid subscription_id and new_plan_id are required" }, 400);
      }

      // 1. Fetch current subscription
      const { data: oldSub, error: oldSubErr } = await supabaseAdmin
        .schema("platform")
        .from("subscriptions")
        .select("*")
        .eq("id", subscriptionId)
        .eq("company_id", companyId)
        .maybeSingle();

      if (oldSubErr) {
        console.error("Current subscription lookup failed:", oldSubErr);
        return jsonResponse({ error: "Could not verify current subscription" }, 500);
      }
      if (!oldSub) {
        return jsonResponse({ error: "Current subscription not found for this company" }, 404);
      }
      const oldSubStatus = String(oldSub.status || "").toLowerCase();
      if (!["active", "trial", "past_due"].includes(oldSubStatus)) {
        return jsonResponse({
          error: `Only active subscriptions can be upgraded via this flow. Current status: ${oldSub.status}`
        }, 400);
      }
      if (!oldSub.plan_id) {
        return jsonResponse({ error: "Current subscription is missing plan_id" }, 400);
      }

      const oldBillingCycle = oldSub.billing_cycle;
      if (oldBillingCycle !== "monthly" && oldBillingCycle !== "yearly") {
        return jsonResponse({ error: "Unsupported subscription billing cycle" }, 400);
      }
      const newBillingCycle = reqNewCycle || oldBillingCycle;
      if (oldSub.plan_id === newPlanId && newBillingCycle === oldBillingCycle) {
        return jsonResponse({ error: "The company is already subscribed to this plan and billing cycle" }, 400);
      }
      if (oldSub.plan_id === newPlanId) {
        return jsonResponse({ error: "Same-plan billing cycle switches are scheduled via change-subscription-plan." }, 400);
      }
      if (oldBillingCycle === "yearly" && newBillingCycle === "monthly") {
        return jsonResponse({
          error: "Cannot switch from a lower Annual plan directly to a higher Monthly plan mid-year. Upgrade within Annual billing or switch to Monthly at renewal first."
        }, 400);
      }

      // Check for existing pending downgrade/change before launching upgrade checkout
      const { data: pendingChanges, error: pendingErr } = await supabaseAdmin
        .schema("platform")
        .from("subscription_plan_changes")
        .select("id, status, change_type, new_plan_id")
        .eq("subscription_id", oldSub.id)
        .in("status", ["requested", "scheduled"])
        .limit(1);

      if (pendingErr) {
        console.error("Pending plan change lookup failed:", pendingErr);
        return jsonResponse({ error: "Could not check pending plan changes" }, 500);
      }
      if (pendingChanges && pendingChanges.length > 0) {
        return jsonResponse({
          error: "A plan change is already scheduled or pending verification on this subscription.",
          pending_change: pendingChanges[0]
        }, 409);
      }

      // 2. Fetch old and new catalog plans
      const [{ data: newPlan, error: newPlanErr }, { data: oldPlan, error: oldPlanErr }] = await Promise.all([
        supabaseAdmin
          .schema("platform")
          .from("plans")
          .select("plan_id, plan_name, price_monthly, price_yearly, razorpay_plan_id_monthly, razorpay_plan_id_yearly, status")
          .eq("plan_id", newPlanId)
          .maybeSingle(),
        supabaseAdmin
          .schema("platform")
          .from("plans")
          .select("plan_id, plan_name, price_monthly, price_yearly, razorpay_plan_id_monthly, razorpay_plan_id_yearly")
          .eq("plan_id", oldSub.plan_id)
          .maybeSingle()
      ]);

      if (newPlanErr || oldPlanErr) {
        console.error("Plan lookup failed:", newPlanErr || oldPlanErr);
        return jsonResponse({ error: "Could not fetch plan catalog details" }, 500);
      }
      if (!newPlan) {
        return jsonResponse({ error: "Target plan not found" }, 404);
      }
      if (String(newPlan.status || "").toLowerCase() !== "active") {
        return jsonResponse({ error: "The selected plan is not active" }, 400);
      }

      const targetPriceRupees = newBillingCycle === "monthly" ? Number(newPlan.price_monthly) : Number(newPlan.price_yearly);
      const targetRazorpayPlanId = String(
        (newBillingCycle === "monthly" ? newPlan.razorpay_plan_id_monthly : newPlan.razorpay_plan_id_yearly) || ""
      ).trim();

      if (!Number.isFinite(targetPriceRupees) || targetPriceRupees <= 0 || !targetRazorpayPlanId) {
        return jsonResponse({ error: `Target plan does not have a valid ${newBillingCycle} price or Razorpay plan ID` }, 400);
      }

      const oldCatalogPriceRupees = oldPlan
        ? Number(oldBillingCycle === "monthly" ? oldPlan.price_monthly : oldPlan.price_yearly)
        : NaN;
      const oldAmountMinor = Number.isFinite(oldCatalogPriceRupees) && oldCatalogPriceRupees > 0
        ? toMinorUnits(oldCatalogPriceRupees)
        : Number(oldSub.billing_amount_minor);
      const newAmountMinor = toMinorUnits(targetPriceRupees);

      const oldTierMonthly = oldPlan ? Number(oldPlan.price_monthly) : NaN;
      const newTierMonthly = Number(newPlan.price_monthly);
      const isHigherTier = Number.isFinite(oldTierMonthly) && Number.isFinite(newTierMonthly)
        ? newTierMonthly > oldTierMonthly
        : newAmountMinor > oldAmountMinor;

      if (!Number.isSafeInteger(oldAmountMinor) || !Number.isSafeInteger(newAmountMinor) || !isHigherTier) {
        return jsonResponse({
          error: "Selected plan must be a higher tier than the current plan to use Upgrade checkout."
        }, 400);
      }

      const expectedCurrency = String(oldSub.currency || DEFAULT_CURRENCY).trim().toUpperCase();
      if (expectedCurrency !== "INR") {
        return jsonResponse({ error: "Only INR subscriptions are supported currently" }, 400);
      }

      // 3. Validate target plan in Razorpay
      const rzpPlanRes = await fetch(
        `https://api.razorpay.com/v1/plans/${encodeURIComponent(targetRazorpayPlanId)}`,
        { method: "GET", headers: { Authorization: getRazorpayAuth() } }
      );
      const rzpPlan = await parseJsonSafe(rzpPlanRes);
      if (!rzpPlanRes.ok || rzpPlan?.id !== targetRazorpayPlanId) {
        console.error("Razorpay plan validation failed:", rzpPlan);
        return jsonResponse({ error: "Unable to verify the upgraded plan with Razorpay" }, 502);
      }
      if (Number(rzpPlan.item?.amount) !== newAmountMinor || String(rzpPlan.item?.currency || "").toUpperCase() !== expectedCurrency) {
        return jsonResponse({
          error: "The configured Razorpay plan price does not match the database plan price. Please contact support."
        }, 409);
      }

      // 4. Clean up any prior abandoned 'created' upgrade checkouts for this company
      const { data: createdRows } = await supabaseAdmin
        .schema("platform")
        .from("subscriptions")
        .select("id, razorpay_subscription_id, metadata")
        .eq("company_id", companyId)
        .eq("status", "created");

      const abandonedRows = (createdRows || []).filter((row) => row?.metadata?.source === "upgrade-subscription");
      if (abandonedRows.length > 0) {
        const nowCleanup = new Date().toISOString();
        for (const ab of abandonedRows) {
          if (ab.razorpay_subscription_id) {
            await cancelRazorpaySubscriptionImmediately(ab.razorpay_subscription_id);
          }
          await supabaseAdmin
            .schema("platform")
            .from("subscriptions")
            .update({
              status: "cancelled",
              auto_renew: false,
              cancelled_at: nowCleanup,
              ended_at: nowCleanup,
              remarks: "Abandoned upgrade checkout superseded by a new upgrade attempt",
              updated_at: nowCleanup
            })
            .eq("id", ab.id)
            .eq("status", "created");
        }
      }

      // 5. Create new Razorpay subscription starting immediately (no trial)
      const customerEmail = authenticatedUserEmail || customerEmailInput || oldSub.customer_email || "";
      const customerName = customerNameInput || oldSub.customer_name || String(authData.user.user_metadata?.full_name || authData.user.user_metadata?.name || "");
      const customerPhone = normalizePhone(customerPhoneInput || oldSub.customer_phone || authData.user.phone);
      const totalCount = newBillingCycle === "yearly" ? 10 : 120;

      const subscriptionPayload: Record<string, unknown> = {
        plan_id: targetRazorpayPlanId,
        total_count: totalCount,
        quantity: 1,
        customer_notify: 0,
        notes: {
          company_id: companyId,
          plan_uuid: newPlan.plan_id,
          billing_cycle: newBillingCycle,
          flow_type: "upgrade",
          upgrade_from_subscription_id: oldSub.id,
          old_razorpay_subscription_id: String(oldSub.razorpay_subscription_id || "").trim()
        }
      };
      if (customerEmail || customerPhone) {
        subscriptionPayload.notify_info = {
          ...(customerEmail ? { notify_email: customerEmail } : {}),
          ...(customerPhone ? { notify_phone: customerPhone } : {})
        };
      }

      const rzpCreateRes = await fetch("https://api.razorpay.com/v1/subscriptions", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: getRazorpayAuth()
        },
        body: JSON.stringify(subscriptionPayload)
      });
      const rzpSub = await parseJsonSafe(rzpCreateRes);
      if (!rzpCreateRes.ok || !rzpSub?.id) {
        console.error("Razorpay upgrade subscription create failed:", rzpSub);
        return jsonResponse({
          error: rzpSub?.error?.description || "Failed to initialize Razorpay upgrade checkout"
        }, 502);
      }

      const newRzpSubId = String(rzpSub.id);
      const nowIso = new Date().toISOString();
      const oldRazorpayPlanId = String(oldSub.razorpay_plan_id || "").trim() ||
        String((oldBillingCycle === "monthly" ? oldPlan?.razorpay_plan_id_monthly : oldPlan?.razorpay_plan_id_yearly) || "").trim();

      const newSubRecord = {
        company_id: companyId,
        plan_id: newPlan.plan_id,
        user_id: authenticatedUserId,
        razorpay_subscription_id: newRzpSubId,
        razorpay_plan_id: targetRazorpayPlanId,
        razorpay_customer_id: rzpSub.customer_id || null,
        customer_name: customerName || null,
        customer_email: customerEmail || null,
        customer_phone: customerPhone,
        plan_name: newPlan.plan_name || null,
        billing_cycle: newBillingCycle,
        billing_amount_minor: newAmountMinor,
        currency: expectedCurrency,
        status: "created",
        is_trial: false,
        trial_start_at: null,
        trial_end_at: null,
        authenticated_at: null,
        activated_at: null,
        current_period_start_at: unixToIso(rzpSub.current_start),
        current_period_end_at: unixToIso(rzpSub.current_end),
        next_billing_at: unixToIso(rzpSub.charge_at),
        auto_renew: true,
        cancel_at_cycle_end: false,
        failure_count: 0,
        total_count: Number(rzpSub.total_count || totalCount),
        paid_count: Number(rzpSub.paid_count || 0),
        remaining_count: Number(rzpSub.remaining_count ?? totalCount),
        remarks: `Upgrade checkout created (${oldSub.plan_name || oldSub.plan_id} ${oldBillingCycle} -> ${newPlan.plan_name} ${newBillingCycle})`,
        metadata: {
          source: "upgrade-subscription",
          upgrade_from_subscription_id: oldSub.id,
          old_razorpay_subscription_id: String(oldSub.razorpay_subscription_id || "").trim(),
          old_plan_id: oldSub.plan_id,
          old_plan_name: oldSub.plan_name || oldPlan?.plan_name || null,
          old_razorpay_plan_id: oldRazorpayPlanId,
          old_billing_cycle: oldBillingCycle,
          new_billing_cycle: newBillingCycle,
          old_amount_minor: oldAmountMinor,
          requested_by: authenticatedUserId,
          upgrade_completed: false
        },
        created_at: nowIso,
        updated_at: nowIso
      };

      const { data: savedNewSub, error: saveErr } = await supabaseAdmin
        .schema("platform")
        .from("subscriptions")
        .insert(newSubRecord)
        .select("id, razorpay_subscription_id, status")
        .single();

      if (saveErr || !savedNewSub) {
        console.error("Failed to save pending upgrade subscription:", saveErr);
        await cancelRazorpaySubscriptionImmediately(newRzpSubId);
        return jsonResponse({ error: "Could not initialize upgrade record in database" }, 500);
      }

      return jsonResponse({
        success: true,
        key_id: RAZORPAY_KEY_ID,
        subscription_id: newRzpSubId,
        local_new_subscription_id: savedNewSub.id,
        old_subscription_id: oldSub.id,
        new_plan: {
          plan_id: newPlan.plan_id,
          plan_name: newPlan.plan_name,
          amount_rupees: targetPriceRupees,
          amount_minor: newAmountMinor,
          billing_cycle: newBillingCycle
        },
        customer_name: customerName || company.company_name || "Salon Owner",
        customer_email: customerEmail,
        customer_phone: customerPhone || ""
      });
    }

    // ─────────────────────────────────────────────────────────────────
    // ACTION B: ABORT / CLEANUP CANCELLED CHECKOUT
    // ─────────────────────────────────────────────────────────────────
    if (action === "abort_checkout") {
      const localNewSubId = typeof body.local_new_subscription_id === "string" ? body.local_new_subscription_id.trim() : "";
      if (!isUuid(localNewSubId)) {
        return jsonResponse({ error: "Valid local_new_subscription_id is required" }, 400);
      }

      const { data: subRow } = await supabaseAdmin
        .schema("platform")
        .from("subscriptions")
        .select("id, company_id, status, razorpay_subscription_id, metadata")
        .eq("id", localNewSubId)
        .eq("company_id", companyId)
        .maybeSingle();

      if (!subRow || subRow.status !== "created") {
        return jsonResponse({ success: true, cleaned: false });
      }

      if (subRow.razorpay_subscription_id) {
        await cancelRazorpaySubscriptionImmediately(subRow.razorpay_subscription_id);
      }

      const nowAbort = new Date().toISOString();
      await supabaseAdmin
        .schema("platform")
        .from("subscriptions")
        .update({
          status: "cancelled",
          auto_renew: false,
          cancelled_at: nowAbort,
          ended_at: nowAbort,
          remarks: "Upgrade checkout dismissed or failed before payment",
          updated_at: nowAbort
        })
        .eq("id", subRow.id)
        .eq("status", "created");

      return jsonResponse({ success: true, cleaned: true });
    }

    // ─────────────────────────────────────────────────────────────────
    // ACTION C: VERIFY PAYMENT SIGNATURE, ACTIVATE NEW PLAN, CANCEL OLD SUB
    // ─────────────────────────────────────────────────────────────────
    if (action === "verify_and_activate") {
      const localNewSubId = typeof body.local_new_subscription_id === "string" ? body.local_new_subscription_id.trim() : "";
      const razorpayPaymentId = typeof body.razorpay_payment_id === "string" ? body.razorpay_payment_id.trim() : "";
      const razorpaySignature = typeof body.razorpay_signature === "string" ? body.razorpay_signature.trim() : "";

      if (!isUuid(localNewSubId) || !razorpayPaymentId || !razorpaySignature) {
        return jsonResponse({
          error: "local_new_subscription_id, razorpay_payment_id and razorpay_signature are required"
        }, 400);
      }

      const { data: newSub, error: newSubErr } = await supabaseAdmin
        .schema("platform")
        .from("subscriptions")
        .select("*")
        .eq("id", localNewSubId)
        .eq("company_id", companyId)
        .maybeSingle();

      if (newSubErr || !newSub) {
        return jsonResponse({ error: "Upgraded subscription record not found" }, 404);
      }

      const dbRzpSubId = String(newSub.razorpay_subscription_id || "").trim();
      if (!dbRzpSubId) {
        return jsonResponse({ error: "Missing Razorpay subscription ID on new subscription record" }, 400);
      }

      // 1. Cryptographic signature verification (payment_id|db_stored_subscription_id)
      const expectedSig = await computeHmacSha256Hex(RAZORPAY_KEY_SECRET, `${razorpayPaymentId}|${dbRzpSubId}`);
      if (!safeCompare(expectedSig, razorpaySignature)) {
        console.error("Upgrade checkout signature mismatch:", { localNewSubId, razorpayPaymentId });
        return jsonResponse({ error: "Payment signature verification failed" }, 400);
      }

      // 2. Verify live payment and subscription status directly with Razorpay
      const [rzpSubRes, rzpPayRes] = await Promise.all([
        fetch(`https://api.razorpay.com/v1/subscriptions/${encodeURIComponent(dbRzpSubId)}`, {
          method: "GET",
          headers: { Authorization: getRazorpayAuth() }
        }),
        fetch(`https://api.razorpay.com/v1/payments/${encodeURIComponent(razorpayPaymentId)}`, {
          method: "GET",
          headers: { Authorization: getRazorpayAuth() }
        })
      ]);

      const rzpSubData = await parseJsonSafe(rzpSubRes);
      const rzpPayData = await parseJsonSafe(rzpPayRes);

      if (!rzpPayRes.ok || !rzpPayData?.id) {
        return jsonResponse({ error: "Could not verify payment status with Razorpay" }, 502);
      }
      const payStatus = String(rzpPayData.status || "").toLowerCase();
      if (!["authorized", "captured"].includes(payStatus)) {
        return jsonResponse({
          error: `Payment is not captured or authorized (status: ${payStatus || "unknown"})`
        }, 400);
      }

      const nowDate = new Date();
      const nowIso = nowDate.toISOString();
      const meta = (newSub.metadata && typeof newSub.metadata === "object") ? newSub.metadata as Record<string, unknown> : {};
      const oldSubId = typeof meta.upgrade_from_subscription_id === "string" ? meta.upgrade_from_subscription_id : null;
      const oldRzpSubId = typeof meta.old_razorpay_subscription_id === "string" ? meta.old_razorpay_subscription_id.trim() : "";

      const cycleNorm = newSub.billing_cycle === "yearly" ? "yearly" : "monthly";
      const periodStart = unixToIso(rzpSubData?.current_start) || newSub.current_period_start_at || nowIso;
      const periodEnd = unixToIso(rzpSubData?.current_end) || unixToIso(rzpSubData?.charge_at) || newSub.current_period_end_at || addCycleFallbackEnd(nowDate, cycleNorm);
      const nextBilling = unixToIso(rzpSubData?.charge_at) || periodEnd;
      const paidCount = Math.max(1, Number(rzpSubData?.paid_count || newSub.paid_count || 0));
      const totalCount = Number(rzpSubData?.total_count || newSub.total_count || (cycleNorm === "yearly" ? 10 : 120));
      const remainingCount = Number(rzpSubData?.remaining_count ?? Math.max(0, totalCount - paidCount));

      // 3. Activate new subscription in platform.subscriptions
      const updatedNewMeta = {
        ...meta,
        source: "upgrade-subscription",
        razorpay_payment_id: razorpayPaymentId,
        razorpay_verify_status: rzpSubData?.status || null,
        upgrade_completed: true,
        upgrade_completed_at: nowIso
      };

      const { data: activatedSub, error: actErr } = await supabaseAdmin
        .schema("platform")
        .from("subscriptions")
        .update({
          status: "active",
          activated_at: newSub.activated_at || nowIso,
          authenticated_at: newSub.authenticated_at || nowIso,
          last_payment_at: nowIso,
          last_payment_failure_at: null,
          failure_count: 0,
          current_period_start_at: periodStart,
          current_period_end_at: periodEnd,
          next_billing_at: nextBilling,
          paid_count: paidCount,
          remaining_count: remainingCount,
          auto_renew: true,
          cancel_at_cycle_end: false,
          razorpay_customer_id: rzpSubData?.customer_id || newSub.razorpay_customer_id || null,
          remarks: `Upgraded cleanly to ${newSub.plan_name || "new plan"}`,
          metadata: updatedNewMeta,
          updated_at: nowIso
        })
        .eq("id", newSub.id)
        .eq("company_id", companyId)
        .select("*")
        .single();

      if (actErr || !activatedSub) {
        console.error("Failed to activate upgraded subscription:", actErr);
        return jsonResponse({ error: "Payment succeeded, but activating your subscription failed. Contact support." }, 500);
      }

      // 4. Record payment row if webhook hasn't already recorded it
      const { data: existingPayment } = await supabaseAdmin
        .schema("platform")
        .from("payments")
        .select("id")
        .eq("razorpay_payment_id", razorpayPaymentId)
        .maybeSingle();

      if (!existingPayment) {
        const payAmountMinor = Number(rzpPayData.amount || newSub.billing_amount_minor || 0);
        const { error: payInsertErr } = await supabaseAdmin
          .schema("platform")
          .from("payments")
          .insert({
            subscription_id: activatedSub.id,
            invoice_id: null,
            company_id: companyId,
            plan_id: activatedSub.plan_id,
            razorpay_payment_id: razorpayPaymentId,
            razorpay_order_id: rzpPayData.order_id || null,
            razorpay_invoice_id: rzpPayData.invoice_id || null,
            razorpay_subscription_id: dbRzpSubId,
            payment_type: "initial",
            attempt_number: 1,
            amount_minor: payAmountMinor,
            currency: String(rzpPayData.currency || activatedSub.currency || "INR").toUpperCase(),
            status: payStatus === "authorized" ? "authorized" : "captured",
            payment_method: rzpPayData.method || null,
            authorized_at: unixToIso(rzpPayData.created_at) || nowIso,
            captured_at: payStatus === "captured" ? nowIso : null,
            refunded_amount_minor: 0,
            refund_status: "none",
            customer_name: activatedSub.customer_name || null,
            customer_email: activatedSub.customer_email || null,
            customer_phone: activatedSub.customer_phone || null,
            fee_minor: typeof rzpPayData.fee === "number" ? rzpPayData.fee : null,
            tax_minor: typeof rzpPayData.tax === "number" ? rzpPayData.tax : null,
            metadata: {
              source: "upgrade_checkout_verify"
            }
          });
        if (payInsertErr && payInsertErr.code !== "23505") {
          console.warn("Upgrade payment insert warning:", payInsertErr);
        }
      }

      // 5. Mark old DB subscription superseded & cancel OLD subscription on Razorpay
      // Stamp superseded_by_subscription_id BEFORE calling Razorpay /cancel so any immediate
      // subscription.cancelled webhook ignores overwriting shared.companies.
      if (oldSubId) {
        const { data: oldSubRow } = await supabaseAdmin
          .schema("platform")
          .from("subscriptions")
          .select("id, remarks, metadata")
          .eq("id", oldSubId)
          .eq("company_id", companyId)
          .maybeSingle();

        if (oldSubRow) {
          const prevRemarks = typeof oldSubRow.remarks === "string" ? oldSubRow.remarks.trim() : "";
          const oldMeta = (oldSubRow.metadata && typeof oldSubRow.metadata === "object") ? oldSubRow.metadata as Record<string, unknown> : {};
          const note = `Cancelled immediately (${nowIso}): superseded by upgrade to ${activatedSub.plan_name} (${activatedSub.id})`;
          await supabaseAdmin
            .schema("platform")
            .from("subscriptions")
            .update({
              status: "cancelled",
              auto_renew: false,
              cancel_at_cycle_end: false,
              cancellation_requested_at: nowIso,
              cancelled_at: nowIso,
              ended_at: nowIso,
              remarks: prevRemarks ? `${prevRemarks}\n\n${note}` : note,
              metadata: {
                ...oldMeta,
                superseded_by_subscription_id: activatedSub.id,
                superseded_at: nowIso
              },
              updated_at: nowIso
            })
            .eq("id", oldSubRow.id)
            .eq("company_id", companyId);
        }
      }

      let oldRzpCancelResult: Record<string, unknown> = { skipped: true };
      if (oldRzpSubId && oldRzpSubId !== dbRzpSubId) {
        oldRzpCancelResult = await cancelRazorpaySubscriptionImmediately(oldRzpSubId);
      }

      // 6. Synchronize shared.companies immediately
      const { error: compUpdErr } = await supabaseAdmin
        .schema("shared")
        .from("companies")
        .update({
          plan_id: activatedSub.plan_id,
          plan_name: activatedSub.plan_name,
          subscription_type: "PAID",
          subscription_status: "active",
          billing_cycle: cycleNorm,
          updated_at: nowIso
        })
        .eq("company_id", companyId);

      if (compUpdErr) {
        console.error("Failed to synchronize company plan after upgrade:", compUpdErr);
        return jsonResponse({ error: "Subscription upgraded, but company plan synchronization failed." }, 500);
      }

      // 7. Insert completed audit record in platform.subscription_plan_changes (idempotent)
      const { data: existingAudit } = await supabaseAdmin
        .schema("platform")
        .from("subscription_plan_changes")
        .select("id")
        .eq("subscription_id", activatedSub.id)
        .eq("status", "applied")
        .limit(1);

      if (!existingAudit || existingAudit.length === 0) {
        const oldPlanId = typeof meta.old_plan_id === "string" ? meta.old_plan_id : activatedSub.plan_id;
        const oldRzpPlanId = typeof meta.old_razorpay_plan_id === "string" && meta.old_razorpay_plan_id
          ? meta.old_razorpay_plan_id
          : String(activatedSub.razorpay_plan_id || "");
        const oldBillingCycle = meta.old_billing_cycle === "yearly" ? "yearly" : cycleNorm;
        const oldAmountMinor = Number(meta.old_amount_minor || 0);

        const { error: auditErr } = await supabaseAdmin
          .schema("platform")
          .from("subscription_plan_changes")
          .insert({
            subscription_id: activatedSub.id,
            company_id: companyId,
            old_plan_id: oldPlanId,
            new_plan_id: activatedSub.plan_id,
            old_razorpay_plan_id: oldRzpPlanId,
            new_razorpay_plan_id: activatedSub.razorpay_plan_id,
            old_billing_cycle: oldBillingCycle,
            new_billing_cycle: cycleNorm,
            old_amount_minor: oldAmountMinor,
            new_amount_minor: Number(activatedSub.billing_amount_minor),
            currency: String(activatedSub.currency || "INR").trim().toUpperCase(),
            change_type: "upgrade",
            change_timing: "now",
            status: "applied",
            requested_by: authenticatedUserId,
            requested_at: String(newSub.created_at || nowIso),
            effective_at: nowIso,
            applied_at: nowIso,
            razorpay_response: {
              source: "upgrade_checkout_verify",
              razorpay_payment_id: razorpayPaymentId,
              new_razorpay_subscription_id: dbRzpSubId,
              old_subscription_cancel_result: oldRzpCancelResult
            },
            metadata: {
              checkout_flow: "upgrade_checkout",
              upgrade_from_subscription_id: oldSubId,
              old_razorpay_subscription_id: oldRzpSubId || null,
              new_subscription_id: activatedSub.id
            }
          });

        if (auditErr) {
          console.warn("Upgrade audit insert warning:", auditErr);
        }
      }

      return jsonResponse({
        success: true,
        message: `Successfully upgraded to ${activatedSub.plan_name}`,
        status: "applied",
        local_subscription_id: activatedSub.id,
        razorpay_subscription_id: dbRzpSubId,
        plan_id: activatedSub.plan_id,
        plan_name: activatedSub.plan_name,
        billing_cycle: cycleNorm,
        billing_amount_minor: activatedSub.billing_amount_minor,
        effective_at: nowIso,
        next_billing_at: nextBilling,
        old_subscription_cancelled: true
      });
    }

    return jsonResponse({ error: `Unknown action: ${action}` }, 400);
  } catch (err) {
    console.error("upgrade-subscription unhandled error:", err);
    return jsonResponse({
      error: err instanceof Error ? err.message : "Internal server error"
    }, 500);
  }
});
