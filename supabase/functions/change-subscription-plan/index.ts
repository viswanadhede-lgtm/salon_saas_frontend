import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { verifyCompanyBillingAccess } from "../_shared/billing-auth.ts";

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

function toMinorUnits(rupees: number) {
  return Math.round(rupees * 100);
}

function normalizeBillingCycleInput(value: unknown, fallback = "monthly") {
  const raw = String(value || "").trim().toLowerCase();
  if (!raw) return fallback;
  if (raw === "monthly") return "monthly";
  if (raw === "yearly" || raw === "annual" || raw === "annually") return "yearly";
  return null;
}

function unixToIso(value: unknown) {
  const num = Number(value);
  if (!Number.isFinite(num) || num <= 0) {
    return null;
  }
  return new Date(num * 1000).toISOString();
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

async function parseResponse(response: Response) {
  return await response.json().catch(() => ({}));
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

async function fetchRazorpaySubscription(razorpaySubscriptionId: string) {
  const response = await fetch(
    `https://api.razorpay.com/v1/subscriptions/${encodeURIComponent(razorpaySubscriptionId)}`,
    {
      method: "GET",
      headers: {
        Authorization: getRazorpayAuth()
      }
    }
  );
  const data = await parseResponse(response);
  return {
    ok: response.ok,
    status: response.status,
    data
  };
}

async function cancelRazorpaySubscriptionImmediately(razorpaySubscriptionId: string) {
  if (!razorpaySubscriptionId) return { ok: false, skipped: true, reason: "missing_id" };
  try {
    const getRes = await fetchRazorpaySubscription(razorpaySubscriptionId);
    const currentStatus = String(getRes.data?.status || "").toLowerCase();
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
    const cancelData = await parseResponse(cancelRes);
    return {
      ok: cancelRes.ok,
      status: cancelRes.status,
      data: cancelData
    };
  } catch (err) {
    return {
      ok: false,
      error: err instanceof Error ? err.message : "Network error cancelling Razorpay subscription"
    };
  }
}

async function cancelRazorpaySubscriptionAtCycleEnd(razorpaySubscriptionId: string) {
  if (!razorpaySubscriptionId) return { ok: false, confirmed: false, reason: "missing_id" };

  try {
    const preCheck = await fetchRazorpaySubscription(razorpaySubscriptionId);
    const preStatus = String(preCheck.data?.status || "").toLowerCase();
    if (preCheck.ok && ["cancelled", "completed", "expired"].includes(preStatus)) {
      return { ok: true, confirmed: true, already_terminal: true, provider_status: preStatus, data: preCheck.data };
    }

    const cancelRes = await fetch(
      `https://api.razorpay.com/v1/subscriptions/${encodeURIComponent(razorpaySubscriptionId)}/cancel`,
      {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: getRazorpayAuth()
        },
        body: JSON.stringify({ cancel_at_cycle_end: 1 })
      }
    );
    const cancelData = await parseResponse(cancelRes);

    // Fetch authoritative live state after POST to verify whether Razorpay recorded cancellation
    let verifyFetch: { ok: boolean; status: number; data: Record<string, unknown> } | null = null;
    try {
      verifyFetch = await fetchRazorpaySubscription(razorpaySubscriptionId);
    } catch (_) {}

    const postStatus = String(verifyFetch?.data?.status || cancelData?.status || "").toLowerCase();
    const hasScheduledChanges = verifyFetch?.data?.has_scheduled_changes === true || cancelData?.has_scheduled_changes === true;
    const confirmed = cancelRes.ok || ["cancelled", "completed"].includes(postStatus) || hasScheduledChanges;

    return {
      ok: cancelRes.ok,
      confirmed,
      already_terminal: ["cancelled", "completed"].includes(postStatus),
      http_status: cancelRes.status,
      provider_status: postStatus || null,
      has_scheduled_changes: hasScheduledChanges,
      cancel_response: cancelData,
      verify_response: verifyFetch?.data || null
    };
  } catch (err) {
    return {
      ok: false,
      confirmed: false,
      error: err instanceof Error ? err.message : "Network error scheduling cycle-end cancellation"
    };
  }
}

async function resolveSubscriptionPaymentMethod(localSubscriptionId: string, providerBefore: Record<string, unknown>) {
  const fromProvider = String(providerBefore?.payment_method || "").trim().toLowerCase();
  if (fromProvider) return fromProvider;

  const { data: latestPay } = await supabaseAdmin
    .schema("platform")
    .from("payments")
    .select("payment_method")
    .eq("subscription_id", localSubscriptionId)
    .in("status", ["captured", "authorized", "partially_refunded", "refunded"])
    .order("created_at", { ascending: false })
    .limit(1)
    .maybeSingle();

  return String(latestPay?.payment_method || "").trim().toLowerCase();
}

function asRecord(val: unknown): Record<string, unknown> {
  return val && typeof val === "object" && !Array.isArray(val) ? (val as Record<string, unknown>) : {};
}

// ─────────────────────────────────────────────────────────────────────
// MAIN HANDLER
// ─────────────────────────────────────────────────────────────────────
Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  if (req.method !== "POST") {
    return jsonResponse({ error: "Method not allowed" }, 405);
  }

  try {
    // 1. CHECK SERVER CONFIGURATION
    if (!SUPABASE_URL || !SUPABASE_SERVICE_ROLE_KEY || !RAZORPAY_KEY_ID || !RAZORPAY_KEY_SECRET) {
      console.error("Missing Supabase or Razorpay environment variables");
      return jsonResponse({ error: "Server payment configuration is incomplete" }, 500);
    }

    // 2. AUTHENTICATE CALLER
    const authHeader = req.headers.get("Authorization");
    if (!authHeader?.startsWith("Bearer ")) {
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

    // 3. PARSE REQUEST
    let body: Record<string, unknown>;
    try {
      body = await req.json();
    } catch {
      return jsonResponse({ error: "Invalid JSON request body" }, 400);
    }

    const action = String(body.action || "schedule_or_change").trim().toLowerCase();
    const companyId = typeof body.company_id === "string" ? body.company_id.trim() : "";

    if (!companyId || !isUuid(companyId)) {
      return jsonResponse({ error: "Valid company_id is required" }, 400);
    }

    // 4. VERIFY COMPANY OWNERSHIP OR DELEGATED BILLING PERMISSION
    const { data: company, error: companyError } = await supabaseAdmin
      .schema("shared")
      .from("companies")
      .select("company_id, owner_user_id, company_name, plan_id, plan_name")
      .eq("company_id", companyId)
      .maybeSingle();

    if (companyError) {
      console.error("Company lookup error:", companyError);
      return jsonResponse({ error: "Could not verify company" }, 500);
    }
    if (!company) {
      return jsonResponse({ error: "Company not found" }, 404);
    }
    const hasBillingAccess = await verifyCompanyBillingAccess(
      supabaseAdmin,
      company,
      authenticatedUserId,
      "billing_change_plan",
    );
    if (!hasBillingAccess) {
      return jsonResponse({ error: "You do not have permission to change the subscription plan" }, 403);
    }

    // ─────────────────────────────────────────────────────────────────
    // ACTION A: ABORT DISMISSED DOWNGRADE CHECKOUT (UPI / eMandate)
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
          remarks: "Scheduled downgrade mandate checkout dismissed or cancelled before verification",
          updated_at: nowAbort
        })
        .eq("id", subRow.id)
        .eq("status", "created");

      return jsonResponse({ success: true, cleaned: true });
    }

    // ─────────────────────────────────────────────────────────────────
    // ACTION B: VERIFY MANDATE SIGNATURE & SCHEDULE FUTURE DOWNGRADE
    // ─────────────────────────────────────────────────────────────────
    if (action === "verify_and_schedule") {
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
        return jsonResponse({ error: "Scheduled downgrade subscription record not found" }, 404);
      }

      const dbRzpSubId = String(newSub.razorpay_subscription_id || "").trim();
      if (!dbRzpSubId) {
        return jsonResponse({ error: "Missing Razorpay subscription ID on new subscription record" }, 400);
      }

      // 1. Cryptographic signature verification (payment_id|db_stored_subscription_id)
      const expectedSig = await computeHmacSha256Hex(RAZORPAY_KEY_SECRET, `${razorpayPaymentId}|${dbRzpSubId}`);
      if (!safeCompare(expectedSig, razorpaySignature)) {
        console.error("Downgrade mandate checkout signature mismatch:", { localNewSubId, razorpayPaymentId });
        return jsonResponse({ error: "Mandate authorization signature verification failed" }, 400);
      }

      // 2. Verify live payment & future subscription state directly on Razorpay
      const [rzpSubFetch, rzpPayRes] = await Promise.all([
        fetchRazorpaySubscription(dbRzpSubId),
        fetch(`https://api.razorpay.com/v1/payments/${encodeURIComponent(razorpayPaymentId)}`, {
          method: "GET",
          headers: { Authorization: getRazorpayAuth() }
        })
      ]);
      const rzpPayData = await parseResponse(rzpPayRes);

      if (!rzpSubFetch.ok || !rzpSubFetch.data?.id) {
        return jsonResponse({ error: "Could not verify new mandate subscription with Razorpay" }, 502);
      }
      if (!rzpPayRes.ok || !rzpPayData?.id) {
        return jsonResponse({ error: "Could not verify authorization payment with Razorpay" }, 502);
      }

      const rzpSubStatus = String(rzpSubFetch.data.status || "").toLowerCase();
      if (!["authenticated", "active"].includes(rzpSubStatus)) {
        return jsonResponse({
          error: `Mandate is not yet authenticated on Razorpay (status: ${rzpSubStatus || "unknown"})`
        }, 400);
      }

      const payStatus = String(rzpPayData.status || "").toLowerCase();
      if (!["authorized", "captured", "refunded"].includes(payStatus)) {
        return jsonResponse({
          error: `Mandate authentication payment was not completed (status: ${payStatus || "unknown"})`
        }, 400);
      }

      const nowIso = new Date().toISOString();
      const meta = asRecord(newSub.metadata);
      const oldSubId = typeof meta.downgrade_from_subscription_id === "string" ? meta.downgrade_from_subscription_id : null;
      const oldRzpSubId = typeof meta.old_razorpay_subscription_id === "string" ? meta.old_razorpay_subscription_id.trim() : "";
      const isSamePlanCycleSwitch =
        meta.change_type === "billing_cycle_change" ||
        (typeof meta.old_plan_id === "string" && meta.old_plan_id === newSub.plan_id);
      const changeType = isSamePlanCycleSwitch ? "billing_cycle_change" : "downgrade";
      const flowType = changeType === "billing_cycle_change" ? "cycle_change_checkout" : "downgrade_checkout";
      const scheduledStartIso =
        unixToIso(rzpSubFetch.data.charge_at) ||
        unixToIso(rzpSubFetch.data.start_at) ||
        (typeof meta.scheduled_start_at === "string" ? meta.scheduled_start_at : null) ||
        newSub.next_billing_at;

      const effectiveMethod = String(rzpPayData.method || rzpSubFetch.data.payment_method || "upi").toLowerCase();

      // 3. Record new subscription as 'authenticated' (remains dormant until start_at / cycle end)
      const { data: savedNewSub, error: updNewErr } = await supabaseAdmin
        .schema("platform")
        .from("subscriptions")
        .update({
          status: rzpSubStatus === "active" ? "active" : "authenticated",
          authenticated_at: unixToIso(rzpSubFetch.data.authenticated_at) || newSub.authenticated_at || nowIso,
          activated_at: rzpSubStatus === "active" ? (unixToIso(rzpSubFetch.data.start_at) || nowIso) : null,
          current_period_start_at: unixToIso(rzpSubFetch.data.current_start) || null,
          current_period_end_at: unixToIso(rzpSubFetch.data.current_end) || null,
          next_billing_at: scheduledStartIso,
          auto_renew: true,
          cancel_at_cycle_end: false,
          razorpay_customer_id: rzpSubFetch.data.customer_id || newSub.razorpay_customer_id || null,
          remarks: `Scheduled ${changeType === "billing_cycle_change" ? "billing cycle switch" : "downgrade"} mandate verified (${nowIso}); activates on ${scheduledStartIso || "next billing cycle"}`,
          metadata: {
            ...meta,
            source: "downgrade-checkout",
            flow_type: flowType,
            change_type: changeType,
            razorpay_payment_id: razorpayPaymentId,
            auth_payment_method: effectiveMethod,
            scheduled_start_at: scheduledStartIso,
            downgrade_verified: true,
            downgrade_verified_at: nowIso
          },
          updated_at: nowIso
        })
        .eq("id", newSub.id)
        .eq("company_id", companyId)
        .select("*")
        .single();

      if (updNewErr || !savedNewSub) {
        console.error("Failed to mark future downgrade subscription authenticated:", updNewErr);
        return jsonResponse({
          error: "Mandate succeeded, but updating the scheduled subscription record failed. Please contact support."
        }, 500);
      }

      // 4. Record mandate verification payment if not already present (idempotent)
      const { data: existingPay } = await supabaseAdmin
        .schema("platform")
        .from("payments")
        .select("id")
        .eq("razorpay_payment_id", razorpayPaymentId)
        .maybeSingle();

      if (!existingPay) {
        const payAmountMinor = Math.max(0, Number(rzpPayData.amount || 0));
        const mappedStatus = payStatus === "refunded" ? "refunded" : payStatus === "captured" ? "captured" : "authorized";
        const { error: payInsErr } = await supabaseAdmin
          .schema("platform")
          .from("payments")
          .insert({
            subscription_id: savedNewSub.id,
            invoice_id: null,
            company_id: companyId,
            plan_id: savedNewSub.plan_id,
            razorpay_payment_id: razorpayPaymentId,
            razorpay_order_id: rzpPayData.order_id || null,
            razorpay_invoice_id: rzpPayData.invoice_id || null,
            razorpay_subscription_id: dbRzpSubId,
            payment_type: "initial",
            attempt_number: 1,
            amount_minor: payAmountMinor,
            currency: String(rzpPayData.currency || savedNewSub.currency || "INR").toUpperCase(),
            status: mappedStatus,
            payment_method: rzpPayData.method || effectiveMethod,
            authorized_at: unixToIso(rzpPayData.created_at) || nowIso,
            captured_at: mappedStatus === "captured" ? nowIso : null,
            refunded_amount_minor: mappedStatus === "refunded" ? payAmountMinor : 0,
            refund_status: mappedStatus === "refunded" ? "full" : "none",
            customer_name: savedNewSub.customer_name || null,
            customer_email: savedNewSub.customer_email || null,
            customer_phone: savedNewSub.customer_phone || null,
            fee_minor: typeof rzpPayData.fee === "number" ? rzpPayData.fee : null,
            tax_minor: typeof rzpPayData.tax === "number" ? rzpPayData.tax : null,
            metadata: {
              source: "downgrade_mandate_auth",
              is_mandate_auth: true
            }
          });
        if (payInsErr && payInsErr.code !== "23505") {
          console.warn("Downgrade mandate auth payment insert warning:", payInsErr);
        }
      }

      // 5. Stop auto-renewal on the current active subscription (cancel_at_cycle_end: 1 on Razorpay)
      let oldCancelResult: Record<string, unknown> = { skipped: true };
      if (oldRzpSubId && oldRzpSubId !== dbRzpSubId) {
        oldCancelResult = await cancelRazorpaySubscriptionAtCycleEnd(oldRzpSubId);
      }

      if (oldSubId) {
        const { data: oldSubRow } = await supabaseAdmin
          .schema("platform")
          .from("subscriptions")
          .select("id, status, remarks, metadata, current_period_end_at, plan_id, plan_name, razorpay_plan_id, billing_cycle, billing_amount_minor, cancellation_requested_at")
          .eq("id", oldSubId)
          .eq("company_id", companyId)
          .maybeSingle();

        if (oldSubRow) {
          const prevRemarks = typeof oldSubRow.remarks === "string" ? oldSubRow.remarks.trim() : "";
          const oldMeta = asRecord(oldSubRow.metadata);
          const note = `Auto-renewal stopped for cycle end (${scheduledStartIso || oldSubRow.current_period_end_at}): scheduled ${changeType === "billing_cycle_change" ? "billing cycle switch" : "downgrade"} to ${savedNewSub.plan_name} (${savedNewSub.billing_cycle}) (${savedNewSub.id})`;
          const oldUpdate: Record<string, unknown> = {
            auto_renew: false,
            cancel_at_cycle_end: oldCancelResult.already_terminal ? false : true,
            cancellation_requested_at: oldSubRow.cancellation_requested_at || nowIso,
            remarks: prevRemarks ? `${prevRemarks}\n\n${note}` : note,
            metadata: {
              ...oldMeta,
              downgraded_to_subscription_id: savedNewSub.id,
              downgraded_to_razorpay_subscription_id: dbRzpSubId,
              downgrade_scheduled_at: nowIso,
              old_sub_cancel_at_cycle_end_confirmed: Boolean(oldCancelResult.confirmed)
            },
            updated_at: nowIso
          };
          if (oldCancelResult.already_terminal && String(oldSubRow.status || "").toLowerCase() !== "cancelled") {
            oldUpdate.status = "cancelled";
            oldUpdate.cancelled_at = nowIso;
            oldUpdate.ended_at = nowIso;
          }
          await supabaseAdmin
            .schema("platform")
            .from("subscriptions")
            .update(oldUpdate)
            .eq("id", oldSubRow.id)
            .eq("company_id", companyId);
        }
      }

      // If cancelling old subscription at cycle end on Razorpay could not be confirmed,
      // record requested state or surface reconciliation notice without hiding double-billing risk.
      if (oldRzpSubId && oldCancelResult.confirmed !== true) {
        return jsonResponse({
          success: false,
          reconciliation_required: true,
          status: "requested",
          message: "Your new plan mandate was authorized, but stopping auto-renewal on your current subscription could not be verified with Razorpay. Please contact support before next renewal.",
          local_new_subscription_id: savedNewSub.id,
          new_razorpay_subscription_id: dbRzpSubId,
          old_razorpay_subscription_id: oldRzpSubId,
          old_cancel_result: oldCancelResult
        }, 202);
      }

      // 6. Insert idempotent 'scheduled' record in platform.subscription_plan_changes tied to oldSubId
      const targetHistorySubId = oldSubId || savedNewSub.id;
      const { data: existingPending } = await supabaseAdmin
        .schema("platform")
        .from("subscription_plan_changes")
        .select("id")
        .eq("subscription_id", targetHistorySubId)
        .in("status", ["requested", "scheduled"])
        .limit(1);

      let scheduledHistoryId: string | null = existingPending?.[0]?.id || null;
      if (!scheduledHistoryId) {
        const cycleNorm = savedNewSub.billing_cycle === "yearly" ? "yearly" : "monthly";
        const oldCycleNorm = meta.old_billing_cycle === "yearly" ? "yearly" : meta.old_billing_cycle === "monthly" ? "monthly" : cycleNorm;
        const { data: insertedChange, error: histErr } = await supabaseAdmin
          .schema("platform")
          .from("subscription_plan_changes")
          .insert({
            subscription_id: targetHistorySubId,
            company_id: companyId,
            old_plan_id: typeof meta.old_plan_id === "string" ? meta.old_plan_id : savedNewSub.plan_id,
            new_plan_id: savedNewSub.plan_id,
            old_razorpay_plan_id: typeof meta.old_razorpay_plan_id === "string" && meta.old_razorpay_plan_id
              ? meta.old_razorpay_plan_id
              : String(savedNewSub.razorpay_plan_id || ""),
            new_razorpay_plan_id: String(savedNewSub.razorpay_plan_id || ""),
            old_billing_cycle: oldCycleNorm,
            new_billing_cycle: cycleNorm,
            old_amount_minor: Number(meta.old_amount_minor || 0),
            new_amount_minor: Number(savedNewSub.billing_amount_minor || 0),
            currency: String(savedNewSub.currency || "INR").trim().toUpperCase(),
            change_type: changeType,
            change_timing: "cycle_end",
            status: "scheduled",
            requested_by: authenticatedUserId,
            requested_at: String(newSub.created_at || nowIso),
            effective_at: scheduledStartIso,
            razorpay_response: {
              checkout_flow: "future_subscription_checkout",
              razorpay_payment_id: razorpayPaymentId,
              new_razorpay_subscription_id: dbRzpSubId,
              new_subscription_status: rzpSubFetch.data.status || "authenticated",
              old_subscription_cancel_result: oldCancelResult
            },
            metadata: {
              downgrade_flow: "future_subscription_checkout",
              flow_type: flowType,
              payment_method: effectiveMethod,
              new_subscription_id: savedNewSub.id,
              new_razorpay_subscription_id: dbRzpSubId,
              old_razorpay_subscription_id: oldRzpSubId || null,
              customer_notify: meta.customer_notify !== false
            }
          })
          .select("id")
          .single();

        if (histErr) {
          console.warn("Could not insert scheduled plan/cycle change audit record:", histErr);
        } else {
          scheduledHistoryId = insertedChange?.id || null;
        }
      }

      // IMPORTANT: Do NOT touch shared.companies or platform.usage_counters today.
      // The customer keeps current plan/cycle until scheduledStartIso (cycle end).
      return jsonResponse({
        success: true,
        message: changeType === "billing_cycle_change"
          ? "Billing cycle switch mandate authorized and scheduled for the end of the current billing cycle"
          : "Downgrade mandate authorized and scheduled for the end of the current billing cycle",
        change_request_id: scheduledHistoryId,
        local_subscription_id: targetHistorySubId,
        local_new_subscription_id: savedNewSub.id,
        razorpay_subscription_id: dbRzpSubId,
        old_razorpay_subscription_id: oldRzpSubId,
        change_type: changeType,
        change_timing: "cycle_end",
        new_billing_cycle: savedNewSub.billing_cycle,
        payment_method: effectiveMethod,
        status: "scheduled",
        current_plan: {
          plan_id: meta.old_plan_id || null,
          plan_name: meta.old_plan_name || null,
          billing_cycle: meta.old_billing_cycle || null
        },
        requested_plan: {
          plan_id: savedNewSub.plan_id,
          plan_name: savedNewSub.plan_name,
          billing_cycle: savedNewSub.billing_cycle
        },
        effective_at: scheduledStartIso,
        old_subscription_cancel_confirmed: true,
        note: "Current plan and billing cycle remain active until the scheduled switchover date."
      });
    }

    // ─────────────────────────────────────────────────────────────────
    // ACTION C: SCHEDULE OR CHANGE PLAN (DEFAULT / CARD PATCH OR UPI CHECKOUT INIT)
    // ─────────────────────────────────────────────────────────────────
    const subscriptionId = typeof body.subscription_id === "string" ? body.subscription_id.trim() : "";
    const newPlanId = typeof body.new_plan_id === "string" ? body.new_plan_id.trim() : "";
    const requestedNewCycle = typeof body.new_billing_cycle === "string" && body.new_billing_cycle.trim()
      ? normalizeBillingCycleInput(body.new_billing_cycle, "")
      : "";
    if (typeof body.new_billing_cycle === "string" && body.new_billing_cycle.trim() && !requestedNewCycle) {
      return jsonResponse({ error: "new_billing_cycle must be 'monthly' or 'yearly'" }, 400);
    }
    const customerNotify = body.customer_notify === false ? false : true;
    const customerNameInput = typeof body.customer_name === "string" ? body.customer_name.trim() : "";
    const customerEmailInput = typeof body.customer_email === "string" ? body.customer_email.trim() : "";
    const customerPhoneInput = body.customer_phone || "";

    if (!subscriptionId || !newPlanId) {
      return jsonResponse({ error: "company_id, subscription_id and new_plan_id are required" }, 400);
    }
    if (!isUuid(subscriptionId) || !isUuid(newPlanId)) {
      return jsonResponse({ error: "company_id, subscription_id and new_plan_id must be valid UUIDs" }, 400);
    }

    // 5. FETCH LOCAL SUBSCRIPTION
    const { data: subscription, error: subscriptionError } = await supabaseAdmin
      .schema("platform")
      .from("subscriptions")
      .select("*")
      .eq("id", subscriptionId)
      .eq("company_id", companyId)
      .maybeSingle();

    if (subscriptionError) {
      console.error("Subscription lookup error:", subscriptionError);
      return jsonResponse({ error: "Could not fetch subscription" }, 500);
    }
    if (!subscription) {
      return jsonResponse({ error: "Subscription not found for this company" }, 404);
    }
    if (subscription.status !== "active") {
      return jsonResponse({
        error: "Only active subscriptions can change plans. Current subscription status: " + subscription.status
      }, 400);
    }
    if (subscription.is_trial) {
      return jsonResponse({ error: "Plan changes during a trial are not supported yet" }, 400);
    }
    if (subscription.cancel_at_cycle_end || subscription.auto_renew === false) {
      return jsonResponse({
        error: "This subscription is already scheduled to stop renewing. Resolve the cancellation first."
      }, 400);
    }
    if (!subscription.razorpay_subscription_id) {
      return jsonResponse({ error: "The subscription does not have a Razorpay subscription ID" }, 400);
    }
    const currentRazorpayPlanId = String(subscription.razorpay_plan_id || "").trim();
    if (!subscription.plan_id || !currentRazorpayPlanId) {
      return jsonResponse({ error: "The current subscription is missing its plan information" }, 400);
    }
    const oldBillingCycle = subscription.billing_cycle;
    if (oldBillingCycle !== "monthly" && oldBillingCycle !== "yearly") {
      return jsonResponse({ error: "Unsupported subscription billing cycle" }, 400);
    }
    const newBillingCycle = requestedNewCycle || oldBillingCycle;
    if (newBillingCycle !== "monthly" && newBillingCycle !== "yearly") {
      return jsonResponse({ error: "Unsupported target billing cycle" }, 400);
    }
    if (!subscription.current_period_end_at || !Number.isFinite(new Date(subscription.current_period_end_at).getTime())) {
      return jsonResponse({
        error: "The current billing-period end date is missing. Cannot safely schedule a plan change."
      }, 400);
    }

    // 6. FETCH TARGET PLAN AND CURRENT CATALOG PLAN
    const [{ data: newPlan, error: planError }, { data: oldPlan, error: oldPlanError }] = await Promise.all([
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
        .eq("plan_id", subscription.plan_id)
        .maybeSingle()
    ]);

    if (planError) {
      console.error("Target plan lookup error:", planError);
      return jsonResponse({ error: "Could not fetch target plan" }, 500);
    }
    if (!newPlan) {
      return jsonResponse({ error: "Target plan not found" }, 404);
    }
    if (String(newPlan.status || "").toLowerCase() !== "active") {
      return jsonResponse({ error: "The selected plan is not active" }, 400);
    }
    if (newPlan.plan_id === subscription.plan_id && newBillingCycle === oldBillingCycle) {
      return jsonResponse({ error: "The company is already subscribed to this plan and billing cycle" }, 400);
    }
    if (oldPlanError) {
      console.error("Current plan lookup error:", oldPlanError);
      return jsonResponse({ error: "Could not fetch current plan" }, 500);
    }

    // 7. RESOLVE CATALOG PRICES AND TRIMMED RAZORPAY PLAN IDS
    const targetPriceRupees = newBillingCycle === "monthly" ? Number(newPlan.price_monthly) : Number(newPlan.price_yearly);
    const rawTargetRazorpayPlanId = newBillingCycle === "monthly" ? newPlan.razorpay_plan_id_monthly : newPlan.razorpay_plan_id_yearly;
    const targetRazorpayPlanId = typeof rawTargetRazorpayPlanId === "string" ? rawTargetRazorpayPlanId.trim() : "";

    if (!Number.isFinite(targetPriceRupees) || targetPriceRupees <= 0) {
      return jsonResponse({ error: `The target plan does not have a valid ${newBillingCycle} price` }, 400);
    }
    if (!targetRazorpayPlanId) {
      return jsonResponse({ error: `The target plan does not have a Razorpay ${newBillingCycle} plan ID` }, 400);
    }

    const oldCatalogPriceRupees = oldPlan
      ? (oldBillingCycle === "monthly" ? Number(oldPlan.price_monthly) : Number(oldPlan.price_yearly))
      : NaN;
    const oldAmountMinor = Number.isFinite(oldCatalogPriceRupees) && oldCatalogPriceRupees > 0
      ? toMinorUnits(oldCatalogPriceRupees)
      : Number(subscription.billing_amount_minor);
    const newAmountMinor = toMinorUnits(targetPriceRupees);

    if (!Number.isSafeInteger(oldAmountMinor) || !Number.isSafeInteger(newAmountMinor) || oldAmountMinor <= 0 || newAmountMinor <= 0) {
      return jsonResponse({ error: "Invalid subscription amount" }, 400);
    }
    const currency = String(subscription.currency || "INR").trim().toUpperCase();
    if (currency !== "INR") {
      return jsonResponse({ error: "This implementation currently supports INR subscriptions only" }, 400);
    }

    // 8. CLASSIFY CHANGE BY TIER RANK (price_monthly) & BILLING CYCLE
    const oldTierPrice = oldPlan ? Number(oldPlan.price_monthly) : NaN;
    const newTierPrice = Number(newPlan.price_monthly);
    let changeType: "upgrade" | "downgrade" | "billing_cycle_change" | null = null;
    if (newPlan.plan_id === subscription.plan_id) {
      changeType = "billing_cycle_change";
    } else if (Number.isFinite(oldTierPrice) && Number.isFinite(newTierPrice) && oldTierPrice !== newTierPrice) {
      changeType = newTierPrice < oldTierPrice ? "downgrade" : "upgrade";
    } else {
      changeType = newAmountMinor > oldAmountMinor ? "upgrade" : newAmountMinor < oldAmountMinor ? "downgrade" : null;
    }

    if (!changeType) {
      return jsonResponse({
        error: "The new plan has the same tier and price as the current plan."
      }, 400);
    }
    if (changeType === "upgrade" && oldBillingCycle === "yearly" && newBillingCycle === "monthly") {
      return jsonResponse({
        error: "Cannot switch from a lower Annual plan directly to a higher Monthly plan mid-year. Upgrade within Annual billing or switch to Monthly at renewal first."
      }, 400);
    }
    const changeTiming = changeType === "upgrade" ? "now" : "cycle_end";
    const effectiveAt = changeTiming === "cycle_end" ? subscription.current_period_end_at : null;

    // 9. CHECK FOR EXISTING PENDING CHANGE
    const { data: pendingChanges, error: pendingError } = await supabaseAdmin
      .schema("platform")
      .from("subscription_plan_changes")
      .select("id, status, new_plan_id, change_timing")
      .eq("subscription_id", subscriptionId)
      .in("status", ["requested", "scheduled"])
      .limit(1);

    if (pendingError) {
      console.error("Pending plan-change lookup error:", pendingError);
      return jsonResponse({ error: "Could not verify pending plan changes" }, 500);
    }
    if (pendingChanges && pendingChanges.length > 0) {
      return jsonResponse({
        error: "A plan change is already pending for this subscription. Resolve it before requesting another change.",
        pending_change: pendingChanges[0]
      }, 409);
    }

    // 10. VERIFY CURRENT PROVIDER STATE BEFORE MUTATING
    let providerBefore: Record<string, unknown>;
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

    // 11. ROUTE SCHEDULED CHANGES BY PAYMENT METHOD (Card = PATCH, UPI/eMandate = Future-Dated Checkout)
    const paymentMethod = await resolveSubscriptionPaymentMethod(subscription.id, providerBefore);
    const forceFutureCheckout = action === "create_downgrade_checkout" || (changeTiming === "cycle_end" && paymentMethod !== "card");

    if (forceFutureCheckout) {
      // Check start_at future boundary strictly
      const providerEndUnix = Number(providerBefore.current_end);
      const localEndUnix = Math.floor(new Date(subscription.current_period_end_at).getTime() / 1000);
      const startAtUnix = Number.isFinite(providerEndUnix) && providerEndUnix > 0 ? providerEndUnix : localEndUnix;
      const nowUnix = Math.floor(Date.now() / 1000);

      if (!Number.isFinite(startAtUnix) || startAtUnix <= nowUnix + 60) {
        return jsonResponse({
          error: "Your current billing cycle is renewing right now. Please wait a couple of minutes for renewal to finish, then try again."
        }, 409);
      }

      // Validate target plan in Razorpay
      const rzpPlanRes = await fetch(
        `https://api.razorpay.com/v1/plans/${encodeURIComponent(targetRazorpayPlanId)}`,
        { method: "GET", headers: { Authorization: getRazorpayAuth() } }
      );
      const rzpPlan = await parseResponse(rzpPlanRes);
      if (!rzpPlanRes.ok || rzpPlan?.id !== targetRazorpayPlanId) {
        console.error("Razorpay target downgrade plan lookup failed:", rzpPlan);
        return jsonResponse({ error: "Unable to verify the downgraded plan with Razorpay" }, 502);
      }
      if (Number(rzpPlan.item?.amount) !== newAmountMinor || String(rzpPlan.item?.currency || "").toUpperCase() !== currency) {
        return jsonResponse({
          error: "The configured Razorpay plan price does not match the database plan price. Please contact support."
        }, 409);
      }

      // Clean up any abandoned 'created' downgrade checkouts for this company
      const { data: createdRows } = await supabaseAdmin
        .schema("platform")
        .from("subscriptions")
        .select("id, razorpay_subscription_id, metadata")
        .eq("company_id", companyId)
        .eq("status", "created");

      const abandonedRows = (createdRows || []).filter((row) => row?.metadata?.source === "downgrade-checkout");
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
              remarks: "Abandoned future downgrade checkout superseded by a new attempt",
              updated_at: nowCleanup
            })
            .eq("id", ab.id)
            .eq("status", "created");
        }
      }

      // Create future-dated Razorpay subscription (start_at = current cycle end; no plan fee today)
      const customerEmail = authenticatedUserEmail || customerEmailInput || subscription.customer_email || "";
      const customerName = customerNameInput || subscription.customer_name || String(authData.user.user_metadata?.full_name || authData.user.user_metadata?.name || "");
      const customerPhone = normalizePhone(customerPhoneInput || subscription.customer_phone || authData.user.phone);
      const totalCount = newBillingCycle === "yearly" ? 10 : 120;
      const effectiveAtIso = new Date(startAtUnix * 1000).toISOString();
      const flowType = changeType === "billing_cycle_change" ? "cycle_change_checkout" : "downgrade_checkout";

      const subscriptionPayload: Record<string, unknown> = {
        plan_id: targetRazorpayPlanId,
        total_count: totalCount,
        quantity: 1,
        start_at: startAtUnix,
        customer_notify: 0,
        notes: {
          company_id: companyId,
          plan_uuid: newPlan.plan_id,
          billing_cycle: newBillingCycle,
          flow_type: flowType,
          change_type: changeType,
          downgrade_from_subscription_id: subscription.id,
          old_razorpay_subscription_id: String(subscription.razorpay_subscription_id).trim()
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
      const rzpSub = await parseResponse(rzpCreateRes);
      if (!rzpCreateRes.ok || !rzpSub?.id) {
        console.error("Razorpay future downgrade subscription create failed:", rzpSub);
        return jsonResponse({
          error: rzpSub?.error?.description || "Failed to initialize Razorpay future downgrade mandate"
        }, 502);
      }

      const newRzpSubId = String(rzpSub.id);
      const nowIso = new Date().toISOString();
      const { data: savedNewSub, error: saveErr } = await supabaseAdmin
        .schema("platform")
        .from("subscriptions")
        .insert({
          company_id: companyId,
          plan_id: newPlan.plan_id,
          user_id: authenticatedUserId,
          razorpay_subscription_id: newRzpSubId,
          razorpay_plan_id: targetRazorpayPlanId,
          razorpay_customer_id: rzpSub.customer_id || subscription.razorpay_customer_id || null,
          customer_name: customerName || null,
          customer_email: customerEmail || null,
          customer_phone: customerPhone,
          plan_name: newPlan.plan_name || null,
          billing_cycle: newBillingCycle,
          billing_amount_minor: newAmountMinor,
          currency,
          status: "created",
          is_trial: false,
          trial_start_at: null,
          trial_end_at: null,
          authenticated_at: null,
          activated_at: null,
          current_period_start_at: null,
          current_period_end_at: null,
          next_billing_at: unixToIso(rzpSub.charge_at) || effectiveAtIso,
          auto_renew: true,
          cancel_at_cycle_end: false,
          failure_count: 0,
          total_count: Number(rzpSub.total_count || totalCount),
          paid_count: 0,
          remaining_count: Number(rzpSub.remaining_count ?? totalCount),
          remarks: `Pending future ${changeType === "billing_cycle_change" ? "billing cycle switch" : "downgrade"} mandate (${subscription.plan_name || subscription.plan_id} ${oldBillingCycle} -> ${newPlan.plan_name} ${newBillingCycle}, effective ${effectiveAtIso})`,
          metadata: {
            source: "downgrade-checkout",
            flow_type: flowType,
            change_type: changeType,
            downgrade_from_subscription_id: subscription.id,
            old_razorpay_subscription_id: String(subscription.razorpay_subscription_id).trim(),
            old_plan_id: subscription.plan_id,
            old_plan_name: subscription.plan_name || oldPlan?.plan_name || null,
            old_razorpay_plan_id: currentRazorpayPlanId,
            old_billing_cycle: oldBillingCycle,
            new_billing_cycle: newBillingCycle,
            old_amount_minor: oldAmountMinor,
            scheduled_start_at: effectiveAtIso,
            requested_by: authenticatedUserId,
            customer_notify: customerNotify,
            downgrade_verified: false
          },
          created_at: nowIso,
          updated_at: nowIso
        })
        .select("id, razorpay_subscription_id, status")
        .single();

      if (saveErr || !savedNewSub) {
        console.error("Failed to save pending scheduled change subscription:", saveErr);
        await cancelRazorpaySubscriptionImmediately(newRzpSubId);
        return jsonResponse({ error: "Could not initialize scheduled change record in database" }, 500);
      }

      return jsonResponse({
        success: true,
        requires_checkout: true,
        change_type: changeType,
        payment_method: paymentMethod || "upi",
        key_id: RAZORPAY_KEY_ID,
        subscription_id: newRzpSubId,
        local_new_subscription_id: savedNewSub.id,
        old_subscription_id: subscription.id,
        effective_at: effectiveAtIso,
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
    // CARD / PATCH PATH (Zero-popup PATCH /v1/subscriptions/{id})
    // ─────────────────────────────────────────────────────────────────

    // 12. CREATE REQUEST HISTORY BEFORE CALLING RAZORPAY
    const { data: changeRecord, error: insertError } = await supabaseAdmin
      .schema("platform")
      .from("subscription_plan_changes")
      .insert({
        subscription_id: subscriptionId,
        company_id: companyId,
        old_plan_id: subscription.plan_id,
        new_plan_id: newPlan.plan_id,
        old_razorpay_plan_id: currentRazorpayPlanId,
        new_razorpay_plan_id: targetRazorpayPlanId,
        old_billing_cycle: oldBillingCycle,
        new_billing_cycle: newBillingCycle,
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
          payment_method: paymentMethod || "card",
          previous_provider_status: providerBefore.status,
          previous_provider_plan_id: providerBefore.plan_id
        }
      })
      .select("*")
      .single();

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

    // 13. REQUEST PLAN CHANGE FROM RAZORPAY
    const razorpayPayload = {
      plan_id: targetRazorpayPlanId,
      schedule_change_at: changeTiming,
      customer_notify: customerNotify
    };
    let updateResponse: Response;
    try {
      updateResponse = await fetch(
        `https://api.razorpay.com/v1/subscriptions/${encodeURIComponent(subscription.razorpay_subscription_id)}`,
        {
          method: "PATCH",
          headers: {
            "Content-Type": "application/json",
            Authorization: getRazorpayAuth()
          },
          body: JSON.stringify(razorpayPayload)
        }
      );
    } catch (networkError) {
      const errorMessage = networkError instanceof Error ? networkError.message : "Unknown network error";
      await supabaseAdmin
        .schema("platform")
        .from("subscription_plan_changes")
        .update({
          failure_reason: "Razorpay request outcome is unknown. Provider reconciliation required: " + errorMessage,
          metadata: {
            ...asRecord(changeRecord.metadata),
            provider_outcome: "unknown",
            razorpay_request_payload: razorpayPayload
          }
        })
        .eq("id", changeRecord.id);

      return jsonResponse({
        error: "The connection to Razorpay failed while requesting the plan change. The outcome is uncertain. The request has been reserved for reconciliation; do not submit another change.",
        change_request_id: changeRecord.id,
        status: "requested",
        reconciliation_required: true
      }, 202);
    }

    const razorpayUpdateResult = await parseResponse(updateResponse);

    // 14. HANDLE DEFINITE RAZORPAY REJECTION
    if (!updateResponse.ok) {
      const errorMessage =
        typeof razorpayUpdateResult?.error === "object" && razorpayUpdateResult.error !== null
          ? String(razorpayUpdateResult.error.description || "Razorpay rejected the plan change")
          : "Razorpay rejected the plan change";

      const { error: failedUpdateError } = await supabaseAdmin
        .schema("platform")
        .from("subscription_plan_changes")
        .update({
          status: "failed",
          failure_reason: errorMessage,
          razorpay_response: razorpayUpdateResult
        })
        .eq("id", changeRecord.id);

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

    // 15. FETCH PROVIDER STATE AGAIN
    let providerAfter: Record<string, unknown> | null = null;
    try {
      const verifyAfter = await fetchRazorpaySubscription(subscription.razorpay_subscription_id);
      if (verifyAfter.ok) {
        providerAfter = verifyAfter.data;
      }
    } catch (verifyError) {
      console.error("Post-update Razorpay verification failed:", verifyError);
    }

    // 16. PROCESS SCHEDULED DOWNGRADE (Card)
    const providerAfterPlanId = String(providerAfter?.plan_id || "").trim();
    if (changeTiming === "cycle_end") {
      const scheduleConfirmed =
        providerAfter?.has_scheduled_changes === true ||
        (providerAfterPlanId === currentRazorpayPlanId && providerAfter?.change_scheduled_at != null);

      if (!scheduleConfirmed) {
        await supabaseAdmin
          .schema("platform")
          .from("subscription_plan_changes")
          .update({
            failure_reason: "Razorpay accepted the update request, but the scheduled change could not yet be verified.",
            razorpay_response: {
              update_response: razorpayUpdateResult,
              verification_response: providerAfter
            },
            metadata: {
              ...asRecord(changeRecord.metadata),
              provider_outcome: "accepted_but_unverified"
            }
          })
          .eq("id", changeRecord.id);

        return jsonResponse({
          success: false,
          message: "Razorpay accepted the request, but the scheduled downgrade could not be verified. Reconciliation is required.",
          change_request_id: changeRecord.id,
          status: "requested",
          reconciliation_required: true
        }, 202);
      }

      const { data: scheduledRecord, error: scheduleError } = await supabaseAdmin
        .schema("platform")
        .from("subscription_plan_changes")
        .update({
          status: "scheduled",
          effective_at: unixToIso(providerAfter?.change_scheduled_at) || effectiveAt,
          razorpay_response: {
            update_response: razorpayUpdateResult,
            verification_response: providerAfter
          }
        })
        .eq("id", changeRecord.id)
        .eq("status", "requested")
        .select("*")
        .single();

      if (scheduleError || !scheduledRecord) {
        console.error("Could not mark plan change as scheduled:", scheduleError);
        return jsonResponse({
          error: "Razorpay scheduled the downgrade, but the local history record could not be updated. Reconciliation is required.",
          change_request_id: changeRecord.id,
          razorpay_change_confirmed: true
        }, 500);
      }

      return jsonResponse({
        success: true,
        message: changeType === "billing_cycle_change"
          ? "Billing cycle switch successfully scheduled for the end of the current billing cycle"
          : "Downgrade successfully scheduled for the end of the current billing cycle",
        change_request_id: scheduledRecord.id,
        local_subscription_id: subscription.id,
        razorpay_subscription_id: subscription.razorpay_subscription_id,
        change_type: changeType,
        change_timing: changeTiming,
        new_billing_cycle: newBillingCycle,
        payment_method: paymentMethod || "card",
        status: "scheduled",
        current_plan: {
          plan_id: subscription.plan_id,
          plan_name: subscription.plan_name,
          billing_cycle: oldBillingCycle
        },
        requested_plan: {
          plan_id: newPlan.plan_id,
          plan_name: newPlan.plan_name,
          billing_cycle: newBillingCycle
        },
        effective_at: scheduledRecord.effective_at,
        note: "Current plan and billing cycle remain unchanged until the scheduled change takes effect."
      });
    }

    // 17. PROCESS IMMEDIATE UPGRADE (if PATCH was used for Card)
    const immediateChangeConfirmed =
      providerAfterPlanId === targetRazorpayPlanId && providerAfter?.has_scheduled_changes !== true;
    if (!immediateChangeConfirmed) {
      await supabaseAdmin
        .schema("platform")
        .from("subscription_plan_changes")
        .update({
          failure_reason: "Razorpay accepted the immediate update request, but the new plan is not yet confirmed as effective.",
          razorpay_response: {
            update_response: razorpayUpdateResult,
            verification_response: providerAfter
          },
          metadata: {
            ...asRecord(changeRecord.metadata),
            provider_outcome: "accepted_but_not_yet_effective"
          }
        })
        .eq("id", changeRecord.id);

      return jsonResponse({
        success: false,
        message: "Razorpay accepted the upgrade request, but the new plan is not yet confirmed as effective. Company access has not been changed.",
        change_request_id: changeRecord.id,
        status: "requested",
        reconciliation_required: true
      }, 202);
    }

    const now = new Date().toISOString();
    const { data: updatedSubscription, error: localSubUpdateError } = await supabaseAdmin
      .schema("platform")
      .from("subscriptions")
      .update({
        plan_id: newPlan.plan_id,
        plan_name: newPlan.plan_name,
        razorpay_plan_id: targetRazorpayPlanId,
        billing_cycle: newBillingCycle,
        billing_amount_minor: newAmountMinor
      })
      .eq("id", subscription.id)
      .eq("company_id", companyId)
      .eq("plan_id", subscription.plan_id)
      .eq("razorpay_plan_id", subscription.razorpay_plan_id)
      .select("id, company_id, plan_id, plan_name, razorpay_plan_id, billing_cycle, billing_amount_minor, currency, status")
      .maybeSingle();

    if (localSubUpdateError || !updatedSubscription) {
      console.error("Razorpay upgrade succeeded, but local subscription update failed:", localSubUpdateError);
      await supabaseAdmin
        .schema("platform")
        .from("subscription_plan_changes")
        .update({
          failure_reason: "Razorpay applied the upgrade, but the local subscription update failed. Reconciliation required.",
          razorpay_response: {
            update_response: razorpayUpdateResult,
            verification_response: providerAfter
          },
          metadata: {
            ...asRecord(changeRecord.metadata),
            provider_outcome: "applied_local_update_failed"
          }
        })
        .eq("id", changeRecord.id);

      return jsonResponse({
        error: "Razorpay applied the upgrade, but Supabase could not update the subscription. Please reconcile before retrying.",
        change_request_id: changeRecord.id,
        razorpay_change_confirmed: true,
        local_subscription_updated: false
      }, 500);
    }

    const { error: companyUpdateError } = await supabaseAdmin
      .schema("shared")
      .from("companies")
      .update({
        plan_id: newPlan.plan_id,
        plan_name: newPlan.plan_name,
        billing_cycle: newBillingCycle
      })
      .eq("company_id", companyId)
      .eq("plan_id", subscription.plan_id);

    if (companyUpdateError) {
      console.error("Subscription updated but company plan update failed:", companyUpdateError);
      await supabaseAdmin
        .schema("platform")
        .from("subscription_plan_changes")
        .update({
          failure_reason: "Subscription was upgraded, but company plan synchronization failed. Reconciliation required.",
          razorpay_response: {
            update_response: razorpayUpdateResult,
            verification_response: providerAfter
          },
          metadata: {
            ...asRecord(changeRecord.metadata),
            provider_outcome: "subscription_updated_company_update_failed"
          }
        })
        .eq("id", changeRecord.id);

      return jsonResponse({
        error: "The subscription was upgraded, but the company plan could not be synchronized. Reconciliation is required.",
        change_request_id: changeRecord.id,
        subscription_updated: true,
        company_updated: false
      }, 500);
    }

    const { data: appliedRecord, error: appliedError } = await supabaseAdmin
      .schema("platform")
      .from("subscription_plan_changes")
      .update({
        status: "applied",
        applied_at: now,
        effective_at: now,
        razorpay_response: {
          update_response: razorpayUpdateResult,
          verification_response: providerAfter
        },
        failure_reason: null
      })
      .eq("id", changeRecord.id)
      .eq("status", "requested")
      .select("*")
      .single();

    if (appliedError || !appliedRecord) {
      console.error("Plan applied, but history status update failed:", appliedError);
      return jsonResponse({
        error: "The upgrade was applied, but its history record could not be marked as applied. Reconciliation is required.",
        change_request_id: changeRecord.id,
        subscription_updated: true,
        company_updated: true
      }, 500);
    }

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
      billing_cycle: newBillingCycle,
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
