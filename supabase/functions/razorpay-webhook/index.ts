import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
// ── ENVIRONMENT ──────────────────────────────────────────────────────────────
const RAZORPAY_WEBHOOK_SECRET = Deno.env.get("RAZORPAY_WEBHOOK_SECRET") || "";
const RAZORPAY_KEY_ID = Deno.env.get("RAZORPAY_KEY_ID") || "";
const RAZORPAY_KEY_SECRET = Deno.env.get("RAZORPAY_KEY_SECRET") || "";
const SUPABASE_URL = Deno.env.get("SUPABASE_URL") || "";
const SUPABASE_SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
const supabaseAdmin = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, {
  auth: {
    persistSession: false
  }
});
const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, content-type, x-razorpay-signature, x-razorpay-event-id",
  "Access-Control-Allow-Methods": "POST, OPTIONS"
};
class WebhookError extends Error {
  status;
  constructor(message, status = 500){
    super(message);
    this.status = status;
  }
}
function jsonResponse(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...corsHeaders,
      "Content-Type": "application/json"
    }
  });
}
function asRecord(value) {
  return value && typeof value === "object" ? value : {};
}
function getEntity(event, entityName) {
  return asRecord(asRecord(event.payload)[entityName]?.entity);
}
function toIso(value) {
  if (value === null || value === undefined || value === "") {
    return null;
  }
  const numericValue = Number(value);
  if (!Number.isFinite(numericValue)) {
    return null;
  }
  const date = new Date(numericValue * 1000);
  return Number.isNaN(date.getTime()) ? null : date.toISOString();
}
function nowIso() {
  return new Date().toISOString();
}
// Razorpay amounts are in the smallest currency unit.
// For INR, this means paise.
function toMinor(value) {
  if (value === null || value === undefined) {
    return null;
  }
  const amount = Number(value);
  if (!Number.isFinite(amount)) {
    return null;
  }
  return Math.round(amount);
}
function normalizeCurrency(value, fallback = "INR") {
  const currency = String(value || fallback).toUpperCase();
  if (!/^[A-Z]{3}$/.test(currency)) {
    throw new WebhookError("Invalid currency in Razorpay payload.", 400);
  }
  return currency;
}
function getPayloadEntityId(event) {
  const payload = asRecord(event.payload);
  for (const key of [
    "subscription",
    "invoice",
    "order",
    "payment",
    "refund"
  ]){
    const entity = asRecord(payload[key]?.entity);
    if (entity.id) {
      return String(entity.id);
    }
  }
  return null;
}
async function computeHmacSha256Hex(secret, message) {
  const encoder = new TextEncoder();
  const key = await crypto.subtle.importKey("raw", encoder.encode(secret), {
    name: "HMAC",
    hash: "SHA-256"
  }, false, [
    "sign"
  ]);
  const signature = await crypto.subtle.sign("HMAC", key, encoder.encode(message));
  return Array.from(new Uint8Array(signature)).map((byte)=>byte.toString(16).padStart(2, "0")).join("");
}
function safeCompare(a, b) {
  a = a.toLowerCase();
  b = b.toLowerCase();
  if (!a || !b || a.length !== b.length) {
    return false;
  }
  let difference = 0;
  for(let i = 0; i < a.length; i++){
    difference |= a.charCodeAt(i) ^ b.charCodeAt(i);
  }
  return difference === 0;
}
function isSuccessfulPaymentStatus(status) {
  return [
    "captured",
    "partially_refunded",
    "refunded"
  ].includes(String(status || "").toLowerCase());
}
// ── SUBSCRIPTION HELPERS ─────────────────────────────────────────────────────
async function findSubscription(razorpaySubscriptionId) {
  const { data, error } = await supabaseAdmin.schema("platform").from("subscriptions").select("*").eq("razorpay_subscription_id", razorpaySubscriptionId).maybeSingle();
  if (error) {
    console.error("Subscription lookup failed:", error);
    throw new WebhookError("Database error during subscription lookup.");
  }
  if (!data) {
    throw new WebhookError(`Subscription not found: ${razorpaySubscriptionId}`, 422);
  }
  return data;
}
async function updateSubscription(localSubscriptionId, changes) {
  const { error } = await supabaseAdmin.schema("platform").from("subscriptions").update({
    ...changes,
    updated_at: nowIso(),
    last_webhook_event_at: nowIso()
  }).eq("id", localSubscriptionId);
  if (error) {
    console.error("Subscription update failed:", error);
    throw new WebhookError("Failed to update subscription.");
  }
}
// ── COMPANY SUBSCRIPTION SNAPSHOT ────────────────────────────────────────────
// The subscriptions table remains the source of truth. This helper copies
// the latest saved subscription state into companies for convenient app reads.
// It deliberately does not infer state from the incoming webhook payload.
async function syncCompanySubscriptionSnapshot(localSubscriptionId) {
  const { data: subscription, error: subscriptionError } = await supabaseAdmin.schema("platform").from("subscriptions").select("id, company_id, plan_id, plan_name, is_trial, status, billing_cycle, paid_count, metadata").eq("id", localSubscriptionId).maybeSingle();
  if (subscriptionError || !subscription) {
    console.error("Company snapshot subscription lookup failed:", subscriptionError);
    throw new WebhookError("Could not load the latest subscription for company synchronization.");
  }
  const subStatusLower = String(subscription.status || "").toLowerCase();
  // Never overwrite shared.companies from an old subscription superseded by an upgrade,
  // or from a future-dated downgrade mandate before it actually starts/activates,
  // or when a newer active/trial/scheduled-downgrade subscription exists for this company.
  if (subscription.metadata?.superseded_by_subscription_id) {
    console.log("Skipping company snapshot sync for superseded subscription:", subscription.id);
    return;
  }
  if (
    ["downgrade_checkout", "cycle_change_checkout"].includes(String(subscription.metadata?.flow_type || "")) &&
    ["created", "authenticated"].includes(subStatusLower) &&
    Number(subscription.paid_count || 0) === 0
  ) {
    console.log("Skipping company snapshot sync for dormant future scheduled subscription:", subscription.id, subStatusLower);
    return;
  }
  if (["cancelled", "completed", "expired"].includes(subStatusLower)) {
    const { data: newerActiveSubs } = await supabaseAdmin
      .schema("platform")
      .from("subscriptions")
      .select("id, status, metadata")
      .eq("company_id", subscription.company_id)
      .in("status", ["active", "trial", "authenticated"])
      .neq("id", subscription.id)
      .limit(10);
    const hasSuccessorSub = (newerActiveSubs || []).some((row) => {
      const rowStatus = String(row.status || "").toLowerCase();
      if (rowStatus === "active" || rowStatus === "trial") return true;
      return rowStatus === "authenticated" && (
        row.id === subscription.metadata?.downgraded_to_subscription_id ||
        ["downgrade_checkout", "cycle_change_checkout"].includes(String(row.metadata?.flow_type || ""))
      );
    });
    if (hasSuccessorSub) {
      console.log("Skipping company snapshot sync for ended subscription because an active or scheduled successor exists:", subscription.id);
      return;
    }
  }
  const normalizedCycle = String(subscription.billing_cycle || "").toLowerCase();
  // is_trial is a historical marker and remains true after conversion.
  // A successful payment (paid_count > 0) means the trial has converted.
  const hasConvertedFromTrial = subscription.is_trial && Number(subscription.paid_count || 0) > 0;
  const companySnapshot = {
    plan_id: subscription.plan_id || null,
    plan_name: subscription.plan_name || null,
    subscription_type: subscription.is_trial && !hasConvertedFromTrial ? "TRIAL" : "PAID",
    subscription_status: subStatusLower || null,
    billing_cycle: normalizedCycle === "monthly" || normalizedCycle === "yearly" ? normalizedCycle : null,
    updated_at: nowIso()
  };
  const { data: updatedCompany, error: companyError } = await supabaseAdmin.schema("shared").from("companies").update(companySnapshot).eq("company_id", subscription.company_id).select("company_id").maybeSingle();
  if (companyError || !updatedCompany) {
    console.error("Company subscription snapshot update failed:", companyError);
    throw new WebhookError("Failed to synchronize the company subscription snapshot.");
  }
  console.log("Company subscription snapshot synchronized:", subscription.company_id, companySnapshot.subscription_status, companySnapshot.subscription_type, companySnapshot.billing_cycle);
}

async function completeUpgradeCheckoutFromWebhook(newSubscription) {
  const meta = asRecord(newSubscription?.metadata);
  if (meta.source !== "upgrade-subscription" || meta.upgrade_completed === true) {
    return;
  }
  const oldSubId = meta.upgrade_from_subscription_id ? String(meta.upgrade_from_subscription_id) : null;
  const oldRzpSubId = meta.old_razorpay_subscription_id ? String(meta.old_razorpay_subscription_id).trim() : "";
  const now = nowIso();

  if (oldSubId) {
    const { data: oldSubRow } = await supabaseAdmin.schema("platform").from("subscriptions").select("id, remarks, metadata").eq("id", oldSubId).eq("company_id", newSubscription.company_id).maybeSingle();
    if (oldSubRow) {
      const oldMeta = asRecord(oldSubRow.metadata);
      const prevRemarks = typeof oldSubRow.remarks === "string" ? oldSubRow.remarks.trim() : "";
      const note = `Cancelled immediately via webhook (${now}): superseded by upgrade (${newSubscription.id})`;
      await supabaseAdmin.schema("platform").from("subscriptions").update({
        status: "cancelled",
        auto_renew: false,
        cancel_at_cycle_end: false,
        cancellation_requested_at: now,
        cancelled_at: now,
        ended_at: now,
        remarks: prevRemarks ? `${prevRemarks}\n\n${note}` : note,
        metadata: {
          ...oldMeta,
          superseded_by_subscription_id: newSubscription.id,
          superseded_at: now
        },
        updated_at: now
      }).eq("id", oldSubRow.id);
    }
  }

  let oldCancelOutcome = "skipped";
  if (oldRzpSubId && oldRzpSubId !== newSubscription.razorpay_subscription_id && RAZORPAY_KEY_ID && RAZORPAY_KEY_SECRET) {
    try {
      const res = await fetch(`https://api.razorpay.com/v1/subscriptions/${encodeURIComponent(oldRzpSubId)}/cancel`, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: "Basic " + btoa(`${RAZORPAY_KEY_ID}:${RAZORPAY_KEY_SECRET}`)
        },
        body: JSON.stringify({ cancel_at_cycle_end: 0 })
      });
      oldCancelOutcome = res.ok ? "cancelled" : `status_${res.status}`;
    } catch (e) {
      console.warn("Webhook fallback old subscription cancel warning:", e);
      oldCancelOutcome = "network_error";
    }
  }

  const { data: existingAudit } = await supabaseAdmin.schema("platform").from("subscription_plan_changes").select("id").eq("subscription_id", newSubscription.id).eq("status", "applied").limit(1);
  if (!existingAudit || existingAudit.length === 0) {
    const cycleNorm = newSubscription.billing_cycle === "yearly" ? "yearly" : "monthly";
    await supabaseAdmin.schema("platform").from("subscription_plan_changes").insert({
      subscription_id: newSubscription.id,
      company_id: newSubscription.company_id,
      old_plan_id: meta.old_plan_id || newSubscription.plan_id,
      new_plan_id: newSubscription.plan_id,
      old_razorpay_plan_id: meta.old_razorpay_plan_id || newSubscription.razorpay_plan_id || "",
      new_razorpay_plan_id: newSubscription.razorpay_plan_id || "",
      old_billing_cycle: meta.old_billing_cycle === "yearly" ? "yearly" : cycleNorm,
      new_billing_cycle: cycleNorm,
      old_amount_minor: Number(meta.old_amount_minor || 0),
      new_amount_minor: Number(newSubscription.billing_amount_minor || 0),
      currency: String(newSubscription.currency || "INR").trim().toUpperCase(),
      change_type: "upgrade",
      change_timing: "now",
      status: "applied",
      requested_by: meta.requested_by || newSubscription.user_id || newSubscription.company_id,
      requested_at: newSubscription.created_at || now,
      effective_at: now,
      applied_at: now,
      razorpay_response: {
        source: "razorpay_webhook_upgrade_fallback",
        old_subscription_cancel_outcome: oldCancelOutcome
      },
      metadata: {
        checkout_flow: "upgrade_checkout",
        upgrade_from_subscription_id: oldSubId,
        new_subscription_id: newSubscription.id
      }
    });
  }

  await supabaseAdmin.schema("platform").from("subscriptions").update({
    metadata: {
      ...meta,
      upgrade_completed: true,
      upgrade_completed_at: now
    },
    updated_at: now
  }).eq("id", newSubscription.id);
}

async function completeDowngradeCheckoutFromWebhook(newSubscription) {
  const meta = asRecord(newSubscription?.metadata);
  const flowType = String(meta.flow_type || "");
  if (!["downgrade_checkout", "cycle_change_checkout"].includes(flowType) || meta.downgrade_verified === true) {
    return;
  }
  const changeType = meta.change_type === "billing_cycle_change" ||
    (meta.old_plan_id && meta.old_plan_id === newSubscription.plan_id)
    ? "billing_cycle_change"
    : "downgrade";
  const oldSubId = meta.downgrade_from_subscription_id ? String(meta.downgrade_from_subscription_id) : null;
  const oldRzpSubId = meta.old_razorpay_subscription_id ? String(meta.old_razorpay_subscription_id).trim() : "";
  const scheduledStartIso = meta.scheduled_start_at ? String(meta.scheduled_start_at) : (newSubscription.next_billing_at || null);
  const now = nowIso();

  let oldCancelOutcome = "skipped";
  let oldCancelAlreadyTerminal = false;
  if (oldRzpSubId && oldRzpSubId !== newSubscription.razorpay_subscription_id && RAZORPAY_KEY_ID && RAZORPAY_KEY_SECRET) {
    try {
      const res = await fetch(`https://api.razorpay.com/v1/subscriptions/${encodeURIComponent(oldRzpSubId)}/cancel`, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: "Basic " + btoa(`${RAZORPAY_KEY_ID}:${RAZORPAY_KEY_SECRET}`)
        },
        body: JSON.stringify({ cancel_at_cycle_end: 1 })
      });
      const resBody = await res.json().catch(() => ({}));
      oldCancelOutcome = res.ok ? "cancel_at_cycle_end_scheduled" : `status_${res.status}`;
      if (!res.ok) {
        const getRes = await fetch(`https://api.razorpay.com/v1/subscriptions/${encodeURIComponent(oldRzpSubId)}`, {
          method: "GET",
          headers: { Authorization: "Basic " + btoa(`${RAZORPAY_KEY_ID}:${RAZORPAY_KEY_SECRET}`) }
        });
        const getBody = await getRes.json().catch(() => ({}));
        if (String(getBody?.status || "").toLowerCase() === "cancelled") {
          oldCancelAlreadyTerminal = true;
          oldCancelOutcome = "already_cancelled";
        } else if (getBody?.has_scheduled_changes === true) {
          oldCancelOutcome = "already_scheduled";
        }
      }
    } catch (e) {
      console.warn("Webhook fallback old subscription cycle-end cancel warning:", e);
      oldCancelOutcome = "network_error";
    }
  }

  if (oldSubId) {
    const { data: oldSubRow } = await supabaseAdmin.schema("platform").from("subscriptions").select("id, status, remarks, metadata, cancellation_requested_at").eq("id", oldSubId).eq("company_id", newSubscription.company_id).maybeSingle();
    if (oldSubRow) {
      const oldMeta = asRecord(oldSubRow.metadata);
      const prevRemarks = typeof oldSubRow.remarks === "string" ? oldSubRow.remarks.trim() : "";
      const note = `Auto-renewal stopped via webhook (${now}): scheduled ${changeType === "billing_cycle_change" ? "billing cycle switch" : "downgrade"} (${newSubscription.id})`;
      const oldPatch = {
        auto_renew: false,
        cancel_at_cycle_end: oldCancelAlreadyTerminal ? false : true,
        cancellation_requested_at: oldSubRow.cancellation_requested_at || now,
        remarks: prevRemarks ? `${prevRemarks}\n\n${note}` : note,
        metadata: {
          ...oldMeta,
          downgraded_to_subscription_id: newSubscription.id,
          downgraded_to_razorpay_subscription_id: newSubscription.razorpay_subscription_id,
          downgrade_scheduled_at: now
        },
        updated_at: now
      };
      if (oldCancelAlreadyTerminal && String(oldSubRow.status || "").toLowerCase() !== "cancelled") {
        oldPatch.status = "cancelled";
        oldPatch.cancelled_at = now;
        oldPatch.ended_at = now;
      }
      await supabaseAdmin.schema("platform").from("subscriptions").update(oldPatch).eq("id", oldSubRow.id);
    }
  }

  const targetHistorySubId = oldSubId || newSubscription.id;
  const { data: existingPending } = await supabaseAdmin.schema("platform").from("subscription_plan_changes").select("id").eq("subscription_id", targetHistorySubId).in("status", ["requested", "scheduled", "applied"]).limit(1);
  if (!existingPending || existingPending.length === 0) {
    const cycleNorm = newSubscription.billing_cycle === "yearly" ? "yearly" : "monthly";
    await supabaseAdmin.schema("platform").from("subscription_plan_changes").insert({
      subscription_id: targetHistorySubId,
      company_id: newSubscription.company_id,
      old_plan_id: meta.old_plan_id || newSubscription.plan_id,
      new_plan_id: newSubscription.plan_id,
      old_razorpay_plan_id: meta.old_razorpay_plan_id || newSubscription.razorpay_plan_id || "",
      new_razorpay_plan_id: newSubscription.razorpay_plan_id || "",
      old_billing_cycle: meta.old_billing_cycle === "yearly" ? "yearly" : meta.old_billing_cycle === "monthly" ? "monthly" : cycleNorm,
      new_billing_cycle: cycleNorm,
      old_amount_minor: Number(meta.old_amount_minor || 0),
      new_amount_minor: Number(newSubscription.billing_amount_minor || 0),
      currency: String(newSubscription.currency || "INR").trim().toUpperCase(),
      change_type: changeType,
      change_timing: "cycle_end",
      status: "scheduled",
      requested_by: meta.requested_by || newSubscription.user_id || newSubscription.company_id,
      requested_at: newSubscription.created_at || now,
      effective_at: scheduledStartIso,
      razorpay_response: {
        source: "razorpay_webhook_downgrade_fallback",
        old_subscription_cancel_outcome: oldCancelOutcome
      },
      metadata: {
        downgrade_flow: "future_subscription_checkout",
        new_subscription_id: newSubscription.id,
        new_razorpay_subscription_id: newSubscription.razorpay_subscription_id,
        old_razorpay_subscription_id: oldRzpSubId || null
      }
    });
  }

  await supabaseAdmin.schema("platform").from("subscriptions").update({
    metadata: {
      ...meta,
      downgrade_verified: true,
      downgrade_verified_at: now
    },
    updated_at: now
  }).eq("id", newSubscription.id);
}

async function promoteScheduledDowngradeFromWebhook(newSubscription) {
  const meta = asRecord(newSubscription?.metadata);
  if (!["downgrade_checkout", "cycle_change_checkout"].includes(String(meta.flow_type || "")) || meta.downgrade_promoted === true) {
    return;
  }

  // Never promote a future-dated downgrade before it is active / past start boundary
  const subStatusLower = String(newSubscription.status || "").toLowerCase();
  const startBoundaryMs = meta.scheduled_start_at
    ? new Date(String(meta.scheduled_start_at)).getTime()
    : (newSubscription.next_billing_at ? new Date(String(newSubscription.next_billing_at)).getTime() : NaN);
  const boundaryReached = !Number.isFinite(startBoundaryMs) || Date.now() >= startBoundaryMs - 3600_000;
  if (subStatusLower !== "active" && !boundaryReached) {
    return;
  }

  const now = nowIso();
  const oldSubId = meta.downgrade_from_subscription_id ? String(meta.downgrade_from_subscription_id) : null;

  // Finalize pending row in subscription_plan_changes
  const historySubId = oldSubId || newSubscription.id;
  await supabaseAdmin.schema("platform").from("subscription_plan_changes").update({
    status: "applied",
    applied_at: now,
    effective_at: now,
    failure_reason: null,
    razorpay_response: {
      reconciliation_source: "razorpay_webhook_future_downgrade",
      new_subscription_id: newSubscription.id,
      new_razorpay_subscription_id: newSubscription.razorpay_subscription_id
    }
  }).eq("subscription_id", historySubId).in("status", ["requested", "scheduled"]);

  // Ensure old subscription is marked superseded & closed so late webhooks cannot overwrite companies
  if (oldSubId) {
    const { data: oldSubRow } = await supabaseAdmin.schema("platform").from("subscriptions").select("id, status, cancelled_at, ended_at, metadata").eq("id", oldSubId).eq("company_id", newSubscription.company_id).maybeSingle();
    if (oldSubRow) {
      const oldMeta = asRecord(oldSubRow.metadata);
      await supabaseAdmin.schema("platform").from("subscriptions").update({
        status: "cancelled",
        auto_renew: false,
        cancel_at_cycle_end: false,
        cancelled_at: oldSubRow.cancelled_at || now,
        ended_at: oldSubRow.ended_at || now,
        metadata: {
          ...oldMeta,
          superseded_by_subscription_id: newSubscription.id,
          superseded_at: now
        },
        updated_at: now
      }).eq("id", oldSubRow.id);
    }
  }

  await supabaseAdmin.schema("platform").from("subscriptions").update({
    metadata: {
      ...meta,
      downgrade_promoted: true,
      downgrade_promoted_at: now
    },
    updated_at: now
  }).eq("id", newSubscription.id);
}
async function findLocalInvoiceId(razorpayInvoiceId) {
  if (!razorpayInvoiceId) {
    return null;
  }
  const { data, error } = await supabaseAdmin.schema("platform").from("subscription_invoices").select("id").eq("razorpay_invoice_id", razorpayInvoiceId).maybeSingle();
  if (error) {
    console.error("Invoice lookup failed:", error);
    throw new WebhookError("Failed to look up local invoice.");
  }
  return data?.id || null;
}
async function getPaymentAttemptCount(localSubscriptionId, razorpayInvoiceId) {
  let query = supabaseAdmin.schema("platform").from("payments").select("id", {
    count: "exact",
    head: true
  }).eq("subscription_id", localSubscriptionId);
  if (razorpayInvoiceId) {
    query = query.eq("razorpay_invoice_id", razorpayInvoiceId);
  }
  const { count, error } = await query;
  if (error) {
    console.error("Payment attempt count failed:", error);
    throw new WebhookError("Failed to determine payment attempt number.");
  }
  return count || 0;
}
// ── WEBHOOK EVENT LOGGING ────────────────────────────────────────────────────
async function registerWebhookEvent(event, razorpayEventId) {
  const eventName = String(event.event || "unknown");
  const entityId = getPayloadEntityId(event);
  if (razorpayEventId) {
    const { data: existing, error: lookupError } = await supabaseAdmin.schema("platform").from("razorpay_webhook_events").select("id, processing_status, retry_count, updated_at").eq("razorpay_event_id", razorpayEventId).maybeSingle();
    if (lookupError) {
      console.error("Webhook event lookup failed:", lookupError);
      throw new WebhookError("Failed to check webhook event history.");
    }
    if (existing) {
      if (existing.processing_status === "processed" || existing.processing_status === "ignored") {
        return {
          eventLogId: existing.id,
          alreadyProcessed: true
        };
      }
      // Avoid immediately processing the same event again
      // while another invocation is likely still handling it.
      if (existing.processing_status === "processing") {
        const lastUpdated = existing.updated_at ? new Date(existing.updated_at).getTime() : 0;
        const ageMs = Date.now() - lastUpdated;
        const processingWindowMs = 5 * 60 * 1000;
        if (lastUpdated > 0 && ageMs >= 0 && ageMs < processingWindowMs) {
          return {
            eventLogId: existing.id,
            alreadyProcessed: true
          };
        }
      }
      // Retry failed or stale processing events.
      const { error: retryError } = await supabaseAdmin.schema("platform").from("razorpay_webhook_events").update({
        processing_status: "processing",
        retry_count: Number(existing.retry_count || 0) + 1,
        error_message: null,
        processed_at: null,
        updated_at: nowIso()
      }).eq("id", existing.id);
      if (retryError) {
        console.error("Webhook retry update failed:", retryError);
        throw new WebhookError("Failed to restart webhook event.");
      }
      return {
        eventLogId: existing.id,
        alreadyProcessed: false
      };
    }
  }
  const { data: inserted, error: insertError } = await supabaseAdmin.schema("platform").from("razorpay_webhook_events").insert({
    razorpay_event_id: razorpayEventId,
    event_type: eventName,
    entity_type: entityId ? eventName.split(".")[0] : null,
    entity_id: entityId,
    payload: event,
    processing_status: "processing",
    retry_count: 0,
    received_at: nowIso()
  }).select("id").single();
  if (insertError || !inserted) {
    if (razorpayEventId && insertError?.code === "23505") {
      const { data: concurrentEvent } = await supabaseAdmin.schema("platform").from("razorpay_webhook_events").select("id, processing_status").eq("razorpay_event_id", razorpayEventId).maybeSingle();
      if (concurrentEvent?.processing_status === "processed" || concurrentEvent?.processing_status === "ignored" || concurrentEvent?.processing_status === "processing") {
        return {
          eventLogId: concurrentEvent.id,
          alreadyProcessed: true
        };
      }
    }
    console.error("Webhook event insert failed:", insertError);
    throw new WebhookError("Failed to record webhook event.");
  }
  return {
    eventLogId: inserted.id,
    alreadyProcessed: false
  };
}
async function finishWebhookEvent(eventLogId, status, errorMessage = null) {
  const { error } = await supabaseAdmin.schema("platform").from("razorpay_webhook_events").update({
    processing_status: status,
    error_message: errorMessage,
    processed_at: status === "processed" || status === "ignored" ? nowIso() : null,
    updated_at: nowIso()
  }).eq("id", eventLogId);
  if (error) {
    console.error("Webhook event finalization failed:", error);
    throw new WebhookError("Failed to update webhook event log.");
  }
}
// ── SUBSCRIPTION PLAN-CHANGE RECONCILIATION ───────────────────────────────────
// Razorpay is the source of truth for whether a requested plan change
// has actually become effective. A scheduled change must not update local
// feature access while has_scheduled_changes is still true.
async function fetchRazorpaySubscriptionForReconciliation(razorpaySubscriptionId) {
  if (!RAZORPAY_KEY_ID || !RAZORPAY_KEY_SECRET) {
    throw new WebhookError("Razorpay API credentials are required for plan-change reconciliation.");
  }
  const auth = "Basic " + btoa(`${RAZORPAY_KEY_ID}:${RAZORPAY_KEY_SECRET}`);
  const response = await fetch(`https://api.razorpay.com/v1/subscriptions/${encodeURIComponent(razorpaySubscriptionId)}`, {
    method: "GET",
    headers: {
      Authorization: auth
    }
  });
  const result = await response.json().catch(()=>({}));
  if (!response.ok) {
    console.error("Razorpay subscription reconciliation fetch failed:", result);
    throw new WebhookError("Could not verify subscription plan with Razorpay.");
  }
  return asRecord(result);
}
async function reconcileSubscriptionPlanChange(razorpaySubscriptionId) {
  const subscription = await findSubscription(razorpaySubscriptionId);
  const { data: pendingChange, error: pendingError } = await supabaseAdmin.schema("platform").from("subscription_plan_changes").select("*").eq("subscription_id", subscription.id).in("status", [
    "requested",
    "scheduled"
  ]).order("requested_at", {
    ascending: false
  }).limit(1).maybeSingle();
  if (pendingError) {
    console.error("Plan-change history lookup failed:", pendingError);
    throw new WebhookError("Could not look up pending subscription plan change.");
  }
  if (!pendingChange) {
    return;
  }
  if (pendingChange.metadata?.downgrade_flow === "future_subscription_checkout") {
    return;
  }
  // Fetch current provider state instead of trusting a possibly stale
  // or out-of-order webhook entity.
  const provider = await fetchRazorpaySubscriptionForReconciliation(razorpaySubscriptionId);
  if (provider.id !== razorpaySubscriptionId) {
    throw new WebhookError("Razorpay returned a mismatched subscription during reconciliation.");
  }
  const providerPlanId = String(provider.plan_id || "").trim();
  const targetPlanId = String(pendingChange.new_razorpay_plan_id || "").trim();
  if (!targetPlanId || providerPlanId !== targetPlanId) {
    // For a scheduled downgrade, the provider normally continues
    // reporting the old plan until the scheduled change takes effect.
    // For an immediate upgrade, this also means it is not effective yet.
    console.log("Plan change is not effective yet:", pendingChange.id, providerPlanId);
    return;
  }
  if (provider.has_scheduled_changes === true) {
    // A provider may expose the target plan while the change is still
    // scheduled. Do not grant the new plan until the schedule is cleared.
    console.log("Razorpay still reports scheduled changes; keeping current local plan:", pendingChange.id);
    return;
  }
  if (String(provider.status || "").toLowerCase() !== "active") {
    console.log("Plan matches target, but subscription is not active; deferring local plan application:", provider.status);
    return;
  }
  const { data: targetPlan, error: targetPlanError } = await supabaseAdmin.schema("platform").from("plans").select("plan_id, plan_name, price_monthly, price_yearly").eq("plan_id", pendingChange.new_plan_id).maybeSingle();
  if (targetPlanError || !targetPlan) {
    console.error("Target plan lookup failed during reconciliation:", targetPlanError);
    throw new WebhookError("Could not load target plan during plan-change reconciliation.");
  }
  const targetCycle = String(pendingChange.new_billing_cycle || subscription.billing_cycle);
  if (targetCycle !== "monthly" && targetCycle !== "yearly") {
    throw new WebhookError("Pending plan change has an invalid billing cycle.");
  }
  const targetPriceRupees = Number(targetCycle === "monthly" ? targetPlan.price_monthly : targetPlan.price_yearly);
  if (!Number.isFinite(targetPriceRupees) || targetPriceRupees <= 0) {
    throw new WebhookError("Target plan has an invalid price during reconciliation.");
  }
  const targetAmountMinor = Math.round(targetPriceRupees * 100);
  const now = nowIso();
  // First synchronize the subscription record. This update is safe to
  // repeat if a prior webhook partially completed the reconciliation.
  const { data: updatedSubscription, error: subscriptionUpdateError } = await supabaseAdmin.schema("platform").from("subscriptions").update({
    plan_id: pendingChange.new_plan_id,
    plan_name: targetPlan.plan_name,
    razorpay_plan_id: targetPlanId,
    billing_cycle: targetCycle,
    billing_amount_minor: targetAmountMinor,
    updated_at: now,
    last_webhook_event_at: now
  }).eq("id", subscription.id).eq("company_id", subscription.company_id).select("id").maybeSingle();
  if (subscriptionUpdateError || !updatedSubscription) {
    console.error("Subscription plan synchronization failed:", subscriptionUpdateError);
    throw new WebhookError("Failed to synchronize the effective subscription plan.");
  }
  // Then synchronize the company plan. If this fails, the event remains
  // retryable and a subsequent delivery can safely repeat this step.
  const { error: companyUpdateError } = await supabaseAdmin.schema("shared").from("companies").update({
    plan_id: pendingChange.new_plan_id,
    plan_name: targetPlan.plan_name,
    billing_cycle: targetCycle,
    updated_at: now
  }).eq("company_id", subscription.company_id);
  if (companyUpdateError) {
    console.error("Company plan synchronization failed:", companyUpdateError);
    throw new WebhookError("Subscription plan was synchronized, but company plan synchronization failed.");
  }
  const { error: historyUpdateError } = await supabaseAdmin.schema("platform").from("subscription_plan_changes").update({
    status: "applied",
    applied_at: now,
    effective_at: now,
    failure_reason: null,
    razorpay_response: {
      reconciliation_source: "razorpay_webhook",
      verified_subscription: provider
    }
  }).eq("id", pendingChange.id).in("status", [
    "requested",
    "scheduled"
  ]);
  if (historyUpdateError) {
    console.error("Plan-change history finalization failed:", historyUpdateError);
    throw new WebhookError("Plan was synchronized, but plan-change history could not be finalized.");
  }
  console.log("Subscription plan change reconciled successfully:", pendingChange.id, targetPlanId);
}
// ── INVOICE PAID ─────────────────────────────────────────────────────────────
async function handleInvoicePaid(event) {
  const invoice = getEntity(event, "invoice");
  const payment = getEntity(event, "payment");
  const razorpaySubscriptionId = invoice.subscription_id ? String(invoice.subscription_id) : null;
  const razorpayInvoiceId = invoice.id ? String(invoice.id) : null;
  const razorpayPaymentId = payment.id || invoice.payment_id ? String(payment.id || invoice.payment_id) : null;
  if (!razorpaySubscriptionId || !razorpayInvoiceId) {
    throw new WebhookError("invoice.paid is missing subscription_id or invoice id.", 400);
  }
  let subscription = await findSubscription(razorpaySubscriptionId);
  // If this invoice marks the billing boundary for a scheduled downgrade,
  // reconcile the provider's effective plan before associating this invoice
  // and payment with a local plan_id.
  await reconcileSubscriptionPlanChange(razorpaySubscriptionId);
  await completeUpgradeCheckoutFromWebhook(subscription);
  await completeDowngradeCheckoutFromWebhook(subscription);
  await promoteScheduledDowngradeFromWebhook(subscription);
  subscription = await findSubscription(razorpaySubscriptionId);
  const amountPaid = toMinor(invoice.amount_paid) ?? toMinor(payment.amount) ?? toMinor(invoice.amount);
  if (amountPaid === null || amountPaid <= 0) {
    throw new WebhookError("invoice.paid has an invalid amount.", 400);
  }
  const currency = normalizeCurrency(invoice.currency || payment.currency, subscription.currency || "INR");
  const paidAt = toIso(invoice.paid_at) || toIso(payment.created_at) || nowIso();

  let fetchedInvoice = null;
  if ((invoice.billing_start == null || invoice.billing_end == null || (!invoice.short_url && !invoice.invoice_url)) && RAZORPAY_KEY_ID && RAZORPAY_KEY_SECRET) {
    try {
      const auth = "Basic " + btoa(`${RAZORPAY_KEY_ID}:${RAZORPAY_KEY_SECRET}`);
      const invRes = await fetch(`https://api.razorpay.com/v1/invoices/${encodeURIComponent(razorpayInvoiceId)}`, {
        headers: { Authorization: auth }
      });
      if (invRes.ok) {
        fetchedInvoice = await invRes.json().catch(() => null);
      }
    } catch (invFetchErr) {
      console.warn("Razorpay invoice details fetch warning:", invFetchErr);
    }
  }

  const billingStart = toIso(invoice.billing_start) || toIso(fetchedInvoice?.billing_start) || subscription.current_period_start_at || null;
  const billingEnd = toIso(invoice.billing_end) || toIso(fetchedInvoice?.billing_end) || subscription.current_period_end_at || null;
  // Record the invoice using its Razorpay invoice ID.
  const invoiceRecord = {
    subscription_id: subscription.id,
    company_id: subscription.company_id,
    plan_id: subscription.plan_id,
    razorpay_subscription_id: razorpaySubscriptionId,
    razorpay_invoice_id: razorpayInvoiceId,
    invoice_number: invoice.invoice_number || fetchedInvoice?.invoice_number || null,
    invoice_url: invoice.short_url || invoice.invoice_url || fetchedInvoice?.short_url || fetchedInvoice?.invoice_url || null,
    amount_due_minor: toMinor(invoice.amount) ?? amountPaid,
    amount_paid_minor: amountPaid,
    currency,
    status: "paid",
    billing_period_start_at: billingStart,
    billing_period_end_at: billingEnd,
    issued_at: toIso(invoice.issued_at),
    due_at: toIso(invoice.expire_by),
    paid_at: paidAt,
    expired_at: null,
    metadata: {
      razorpay_invoice_status: invoice.status || null
    },
    updated_at: nowIso()
  };
  const { data: localInvoice, error: invoiceError } = await supabaseAdmin.schema("platform").from("subscription_invoices").upsert(invoiceRecord, {
    onConflict: "razorpay_invoice_id"
  }).select("id").single();
  if (invoiceError || !localInvoice) {
    console.error("Paid invoice upsert failed:", invoiceError);
    throw new WebhookError("Failed to record paid invoice.");
  }
  // Find an existing payment using the Razorpay payment ID.
  let existingPayment = null;
  if (razorpayPaymentId) {
    const { data, error } = await supabaseAdmin.schema("platform").from("payments").select("id, status").eq("razorpay_payment_id", razorpayPaymentId).maybeSingle();
    if (error) {
      console.error("Payment duplicate check failed:", error);
      throw new WebhookError("Failed to check existing payment.");
    }
    existingPayment = data;
  } else {
    const { data, error } = await supabaseAdmin.schema("platform").from("payments").select("id, status").eq("razorpay_invoice_id", razorpayInvoiceId).in("status", [
      "captured",
      "partially_refunded",
      "refunded"
    ]).limit(1).maybeSingle();
    if (error) {
      console.error("Invoice payment duplicate check failed:", error);
      throw new WebhookError("Failed to check invoice payment.");
    }
    existingPayment = data;
  }
  const attemptNumber = await getPaymentAttemptCount(subscription.id, razorpayInvoiceId) + (existingPayment ? 0 : 1);
  if (existingPayment) {
    // A failed or authorized payment can become captured.
    // Never downgrade an already successful/refunded payment.
    if (!isSuccessfulPaymentStatus(existingPayment.status)) {
      const { error: paymentUpdateError } = await supabaseAdmin.schema("platform").from("payments").update({
        invoice_id: localInvoice.id,
        razorpay_invoice_id: razorpayInvoiceId,
        razorpay_subscription_id: razorpaySubscriptionId,
        amount_minor: amountPaid,
        currency,
        status: "captured",
        payment_method: payment.method || null,
        captured_at: paidAt,
        failure_code: null,
        failure_description: null,
        failed_at: null,
        updated_at: nowIso()
      }).eq("id", existingPayment.id);
      if (paymentUpdateError) {
        console.error("Existing payment capture update failed:", paymentUpdateError);
        throw new WebhookError("Failed to update existing payment.");
      }
    }
  } else {
    const paymentType = Number(subscription.paid_count || 0) > 0 ? "recurring" : "initial";
    const paymentRecord = {
      subscription_id: subscription.id,
      invoice_id: localInvoice.id,
      company_id: subscription.company_id,
      plan_id: subscription.plan_id,
      razorpay_payment_id: razorpayPaymentId,
      razorpay_invoice_id: razorpayInvoiceId,
      razorpay_subscription_id: razorpaySubscriptionId,
      payment_type: paymentType,
      attempt_number: attemptNumber,
      amount_minor: amountPaid,
      currency,
      status: "captured",
      payment_method: payment.method || null,
      authorized_at: toIso(payment.created_at),
      captured_at: paidAt,
      refunded_amount_minor: 0,
      refund_status: "none",
      customer_name: subscription.customer_name || null,
      customer_email: subscription.customer_email || null,
      customer_phone: subscription.customer_phone || null,
      fee_minor: toMinor(payment.fee),
      tax_minor: toMinor(payment.tax),
      metadata: {
        razorpay_invoice_id: razorpayInvoiceId
      }
    };
    const { error: paymentInsertError } = await supabaseAdmin.schema("platform").from("payments").insert(paymentRecord);
    if (paymentInsertError) {
      if (paymentInsertError.code !== "23505") {
        console.error("Captured payment insert failed:", paymentInsertError);
        throw new WebhookError("Failed to record captured payment.");
      }
    }
  }
  // Recalculate paid_count from actual successful payment rows.
  const { count: capturedCount, error: countError } = await supabaseAdmin.schema("platform").from("payments").select("id", {
    count: "exact",
    head: true
  }).eq("subscription_id", subscription.id).in("status", [
    "captured",
    "partially_refunded",
    "refunded"
  ]);
  if (countError) {
    console.error("Captured payment count failed:", countError);
    throw new WebhookError("Failed to reconcile captured payment count.");
  }
  const paidCount = capturedCount || 0;
  const protectedStatuses = [
    "cancelled",
    "completed",
    "halted",
    "paused"
  ];
  const currentStatus = String(subscription.status || "").toLowerCase();
  const subMeta = asRecord(subscription.metadata);
  const scheduledBoundaryMs = subMeta.scheduled_start_at ? new Date(String(subMeta.scheduled_start_at)).getTime() : NaN;
  const isPreStartAuthDowngradeInvoice =
    ["downgrade_checkout", "cycle_change_checkout"].includes(String(subMeta.flow_type || "")) &&
    currentStatus !== "active" &&
    Number.isFinite(scheduledBoundaryMs) &&
    Date.now() < scheduledBoundaryMs - 3600_000 &&
    amountPaid < Number(subscription.billing_amount_minor || 0);
  const subscriptionUpdate = {
    last_payment_at: paidAt,
    last_payment_failure_at: null,
    failure_count: 0,
    paid_count: paidCount
  };
  if (!protectedStatuses.includes(currentStatus) && !isPreStartAuthDowngradeInvoice) {
    subscriptionUpdate.status = "active";
  }
  if (subscription.total_count != null) {
    subscriptionUpdate.remaining_count = Math.max(0, Number(subscription.total_count) - paidCount);
  }
  if (billingStart) {
    subscriptionUpdate.current_period_start_at = billingStart;
  }
  if (billingEnd) {
    subscriptionUpdate.current_period_end_at = billingEnd;
    subscriptionUpdate.next_billing_at = billingEnd;
  }
  await updateSubscription(subscription.id, subscriptionUpdate);
  // Keep the company snapshot in sync after the subscription write succeeds.
  await syncCompanySubscriptionSnapshot(subscription.id);
}
// ── INVOICE EXPIRED ──────────────────────────────────────────────────────────
async function handleInvoiceExpired(event) {
  const invoice = getEntity(event, "invoice");
  const razorpaySubscriptionId = invoice.subscription_id ? String(invoice.subscription_id) : null;
  const razorpayInvoiceId = invoice.id ? String(invoice.id) : null;
  if (!razorpaySubscriptionId || !razorpayInvoiceId) {
    throw new WebhookError("invoice.expired is missing subscription_id or invoice id.", 400);
  }
  const subscription = await findSubscription(razorpaySubscriptionId);
  const { data: existingInvoice, error: existingError } = await supabaseAdmin.schema("platform").from("subscription_invoices").select("id, status").eq("razorpay_invoice_id", razorpayInvoiceId).maybeSingle();
  if (existingError) {
    console.error("Existing invoice lookup failed:", existingError);
    throw new WebhookError("Failed to check existing invoice.");
  }
  // Never overwrite a paid invoice with a late expiry event.
  if (existingInvoice?.status === "paid") {
    console.log(`Ignoring late invoice.expired for paid invoice ${razorpayInvoiceId}`);
    await updateSubscription(subscription.id, {});
    return;
  }
  const amountDue = toMinor(invoice.amount) ?? Number(subscription.billing_amount_minor || 0);
  const currency = normalizeCurrency(invoice.currency, subscription.currency || "INR");
  const { error } = await supabaseAdmin.schema("platform").from("subscription_invoices").upsert({
    subscription_id: subscription.id,
    company_id: subscription.company_id,
    plan_id: subscription.plan_id,
    razorpay_subscription_id: razorpaySubscriptionId,
    razorpay_invoice_id: razorpayInvoiceId,
    invoice_number: invoice.invoice_number || null,
    invoice_url: invoice.short_url || invoice.invoice_url || null,
    amount_due_minor: amountDue,
    amount_paid_minor: toMinor(invoice.amount_paid) ?? 0,
    currency,
    status: "expired",
    billing_period_start_at: toIso(invoice.billing_start),
    billing_period_end_at: toIso(invoice.billing_end),
    issued_at: toIso(invoice.issued_at),
    due_at: toIso(invoice.expire_by),
    expired_at: toIso(invoice.expired_at) || nowIso(),
    metadata: {
      razorpay_invoice_status: invoice.status || "expired"
    },
    updated_at: nowIso()
  }, {
    onConflict: "razorpay_invoice_id"
  });
  if (error) {
    console.error("Expired invoice upsert failed:", error);
    throw new WebhookError("Failed to record expired invoice.");
  }
  // An expired invoice is not itself a payment attempt.
  await updateSubscription(subscription.id, {});
}
// ── PAYMENT AUTHORIZED ───────────────────────────────────────────────────────
async function handlePaymentAuthorized(event) {
  const payment = getEntity(event, "payment");
  const razorpayPaymentId = payment.id ? String(payment.id) : null;
  const razorpaySubscriptionId = payment.subscription_id ? String(payment.subscription_id) : null;
  if (!razorpayPaymentId || !razorpaySubscriptionId) {
    console.log("payment.authorized without subscription/payment ID; skipping subscription payment record.");
    return;
  }
  const subscription = await findSubscription(razorpaySubscriptionId);
  const { data: existing, error: lookupError } = await supabaseAdmin.schema("platform").from("payments").select("id, status").eq("razorpay_payment_id", razorpayPaymentId).maybeSingle();
  if (lookupError) {
    console.error("Authorized payment lookup failed:", lookupError);
    throw new WebhookError("Failed to check authorized payment.");
  }
  // Never downgrade a payment that is already captured/refunded.
  if (isSuccessfulPaymentStatus(existing?.status)) {
    return;
  }
  const amountMinor = toMinor(payment.amount);
  if (amountMinor === null || amountMinor <= 0) {
    throw new WebhookError("payment.authorized has an invalid amount.", 400);
  }
  const razorpayInvoiceId = payment.invoice_id ? String(payment.invoice_id) : null;
  const localInvoiceId = await findLocalInvoiceId(razorpayInvoiceId);
  const attemptNumber = await getPaymentAttemptCount(subscription.id, razorpayInvoiceId) + (existing ? 0 : 1);
  const paymentRecord = {
    subscription_id: subscription.id,
    invoice_id: localInvoiceId,
    company_id: subscription.company_id,
    plan_id: subscription.plan_id,
    razorpay_payment_id: razorpayPaymentId,
    razorpay_invoice_id: razorpayInvoiceId,
    razorpay_subscription_id: razorpaySubscriptionId,
    payment_type: Number(subscription.paid_count || 0) > 0 ? "recurring" : "initial",
    attempt_number: attemptNumber,
    amount_minor: amountMinor,
    currency: normalizeCurrency(payment.currency, subscription.currency || "INR"),
    status: "authorized",
    payment_method: payment.method || null,
    authorized_at: toIso(payment.created_at) || nowIso(),
    refunded_amount_minor: 0,
    refund_status: "none",
    customer_name: subscription.customer_name || null,
    customer_email: subscription.customer_email || null,
    customer_phone: subscription.customer_phone || null,
    metadata: {},
    updated_at: nowIso()
  };
  if (existing) {
    const { error } = await supabaseAdmin.schema("platform").from("payments").update(paymentRecord).eq("id", existing.id);
    if (error) {
      console.error("Authorized payment update failed:", error);
      throw new WebhookError("Failed to update authorized payment.");
    }
  } else {
    const { error } = await supabaseAdmin.schema("platform").from("payments").insert(paymentRecord);
    if (error) {
      // A concurrent webhook may have inserted the same payment.
      if (error.code === "23505") {
        console.warn("Duplicate authorized payment insert ignored:", razorpayPaymentId);
        return;
      }
      console.error("Authorized payment insert failed:", error);
      throw new WebhookError("Failed to record authorized payment.");
    }
  }
}
// ── PAYMENT FAILED ───────────────────────────────────────────────────────────
async function handlePaymentFailed(event) {
  const payment = getEntity(event, "payment");
  const razorpayPaymentId = payment.id ? String(payment.id) : null;
  const razorpaySubscriptionId = payment.subscription_id ? String(payment.subscription_id) : null;
  const razorpayInvoiceId = payment.invoice_id ? String(payment.invoice_id) : null;
  if (!razorpaySubscriptionId) {
    console.warn("payment.failed has no subscription_id; skipping subscription payment record.");
    return;
  }
  const subscription = await findSubscription(razorpaySubscriptionId);
  let existingPayment = null;
  if (razorpayPaymentId) {
    const { data, error } = await supabaseAdmin.schema("platform").from("payments").select("id, status").eq("razorpay_payment_id", razorpayPaymentId).maybeSingle();
    if (error) {
      console.error("Failed payment duplicate check failed:", error);
      throw new WebhookError("Failed to check failed payment.");
    }
    existingPayment = data;
  }
  // Do not overwrite a successful payment or repeatedly count
  // the same failed payment as a new failure.
  if (isSuccessfulPaymentStatus(existingPayment?.status) || existingPayment?.status === "failed") {
    return;
  }
  const amountMinor = toMinor(payment.amount);
  if (amountMinor === null || amountMinor <= 0) {
    throw new WebhookError("payment.failed has an invalid amount.", 400);
  }
  const localInvoiceId = await findLocalInvoiceId(razorpayInvoiceId);
  const attemptNumber = await getPaymentAttemptCount(subscription.id, razorpayInvoiceId) + (existingPayment ? 0 : 1);
  const paymentRecord = {
    subscription_id: subscription.id,
    invoice_id: localInvoiceId,
    company_id: subscription.company_id,
    plan_id: subscription.plan_id,
    razorpay_payment_id: razorpayPaymentId,
    razorpay_invoice_id: razorpayInvoiceId,
    razorpay_subscription_id: razorpaySubscriptionId,
    payment_type: Number(subscription.paid_count || 0) > 0 ? "recurring" : "initial",
    attempt_number: attemptNumber,
    amount_minor: amountMinor,
    currency: normalizeCurrency(payment.currency, subscription.currency || "INR"),
    status: "failed",
    payment_method: payment.method || null,
    failure_code: payment.error_code || null,
    failure_description: payment.error_description || null,
    failed_at: toIso(payment.created_at) || nowIso(),
    refunded_amount_minor: 0,
    refund_status: "none",
    customer_name: subscription.customer_name || null,
    customer_email: subscription.customer_email || null,
    customer_phone: subscription.customer_phone || null,
    metadata: {
      razorpay_error_source: payment.error_source || null,
      razorpay_error_step: payment.error_step || null,
      razorpay_error_reason: payment.error_reason || null
    },
    updated_at: nowIso()
  };
  let paymentError = null;
  if (existingPayment) {
    const { error } = await supabaseAdmin.schema("platform").from("payments").update(paymentRecord).eq("id", existingPayment.id);
    paymentError = error;
  } else {
    const { error } = await supabaseAdmin.schema("platform").from("payments").insert(paymentRecord);
    paymentError = error;
  }
  if (paymentError) {
    if (paymentError.code === "23505") {
      return;
    }
    console.error("Failed payment write failed:", paymentError);
    throw new WebhookError("Failed to record failed payment.");
  }
  await updateSubscription(subscription.id, {
    failure_count: Number(subscription.failure_count || 0) + 1,
    last_payment_failure_at: nowIso()
  });
}
// ── SUBSCRIPTION LIFECYCLE ────────────────────────────────────────────────────
async function handleSubscriptionLifecycle(event) {
  const eventName = String(event.event || "");
  const subscriptionEntity = getEntity(event, "subscription");
  const razorpaySubscriptionId = subscriptionEntity.id ? String(subscriptionEntity.id) : null;
  if (!razorpaySubscriptionId) {
    throw new WebhookError(`${eventName} is missing the subscription ID.`, 400);
  }
  const subscription = await findSubscription(razorpaySubscriptionId);
  const currentStatus = String(subscription.status || "").toLowerCase();
  const changes = {};
  // Do not let late events reverse a terminal state.
  const isTerminal = currentStatus === "cancelled" || currentStatus === "completed";
  if (isTerminal) {
    console.log(`Ignoring lifecycle state change for terminal subscription ${razorpaySubscriptionId} (${currentStatus}).`);
    await updateSubscription(subscription.id, {});
    await syncCompanySubscriptionSnapshot(subscription.id);
    return;
  }
  switch(eventName){
    case "subscription.updated":
      {
        break;
      }
    case "subscription.pending":
      {
        changes.status = "pending";
        break;
      }
    case "subscription.authenticated":
      {
        const authenticatedAt = toIso(subscriptionEntity.authenticated_at) || toIso(event.created_at) || nowIso();
        changes.authenticated_at = authenticatedAt;
        if (subscription.is_trial) {
          // Authentication is the point at which the trial begins. Do not
          // overwrite a trial start already recorded by an earlier event.
          if (!subscription.trial_start_at) {
            changes.trial_start_at = authenticatedAt;
          }
          // Razorpay's charge_at is the scheduled first charge after the trial.
          // Preserve the value calculated when the local subscription was made.
          if (!subscription.trial_end_at) {
            const trialEndAt = toIso(subscriptionEntity.charge_at);
            if (trialEndAt) {
              changes.trial_end_at = trialEndAt;
            }
          }
          if (!subscription.next_billing_at) {
            const nextBillingAt = toIso(subscriptionEntity.charge_at);
            if (nextBillingAt) {
              changes.next_billing_at = nextBillingAt;
            }
          }
          // A delayed authenticated event must not turn a paid subscription
          // back into trial after invoice.paid has already been processed.
          const hasSuccessfulPayment = Number(subscription.paid_count || 0) > 0 || currentStatus === "active";
          if (!hasSuccessfulPayment) {
            changes.status = "trial";
          }
        } else if (currentStatus === "created" || currentStatus === "pending") {
          changes.status = "authenticated";
        }
        break;
      }
    case "subscription.activated":
      {
        // start_at is the subscription start time.
        // charge_at is the scheduled charge timestamp.
        changes.activated_at = toIso(subscriptionEntity.start_at) || nowIso();
        if (subscription.is_trial) {
          // Keep the trial state until a successful invoice payment converts it.
          // Also guard against a delayed activation event arriving after payment.
          const hasSuccessfulPayment = Number(subscription.paid_count || 0) > 0 || currentStatus === "active";
          if (!hasSuccessfulPayment) {
            changes.status = "trial";
          }
          if (!subscription.trial_start_at) {
            const trialStartAt = toIso(subscriptionEntity.authenticated_at) || toIso(event.created_at);
            if (trialStartAt) {
              changes.trial_start_at = trialStartAt;
            }
          }
          if (!subscription.trial_end_at) {
            const trialEndAt = toIso(subscriptionEntity.charge_at);
            if (trialEndAt) {
              changes.trial_end_at = trialEndAt;
            }
          }
          if (!subscription.next_billing_at) {
            const nextBillingAt = toIso(subscriptionEntity.charge_at);
            if (nextBillingAt) {
              changes.next_billing_at = nextBillingAt;
            }
          }
        } else if (["created", "authenticated", "pending"].includes(currentStatus)) {
          changes.status = "active";
        }
        break;
      }
    case "subscription.paused":
      {
        changes.status = "paused";
        changes.paused_at = nowIso();
        break;
      }
    case "subscription.resumed":
      {
        changes.status = subscription.is_trial ? "trial" : "active";
        changes.resumed_at = nowIso();
        break;
      }
    case "subscription.cancelled":
      {
        changes.status = "cancelled";
        changes.cancelled_at = toIso(subscriptionEntity.ended_at) || nowIso();
        changes.auto_renew = false;
        changes.cancel_at_cycle_end = false;
        const endedAt = toIso(subscriptionEntity.ended_at) || toIso(subscriptionEntity.cancel_at);
        if (endedAt) {
          changes.ended_at = endedAt;
        }
        break;
      }
    case "subscription.halted":
      {
        changes.status = "halted";
        changes.halted_at = nowIso();
        break;
      }
    case "subscription.completed":
      {
        changes.status = "completed";
        changes.ended_at = toIso(subscriptionEntity.ended_at) || toIso(subscriptionEntity.current_end) || nowIso();
        changes.auto_renew = false;
        break;
      }
  }
  const currentStart = toIso(subscriptionEntity.current_start);
  const currentEnd = toIso(subscriptionEntity.current_end);
  if (currentStart && !subscription.is_trial) {
    changes.current_period_start_at = currentStart;
  }
  if (currentEnd && !subscription.is_trial) {
    changes.current_period_end_at = currentEnd;
    changes.next_billing_at = currentEnd;
  }
  await updateSubscription(subscription.id, changes);
  if (eventName === "subscription.updated") {
    await reconcileSubscriptionPlanChange(razorpaySubscriptionId);
  }
  if (eventName === "subscription.authenticated" || eventName === "subscription.activated") {
    const refreshedSub = await findSubscription(razorpaySubscriptionId);
    if (eventName === "subscription.authenticated") {
      await completeDowngradeCheckoutFromWebhook(refreshedSub);
    }
    if (eventName === "subscription.activated") {
      await completeUpgradeCheckoutFromWebhook(refreshedSub);
      await completeDowngradeCheckoutFromWebhook(refreshedSub);
      await promoteScheduledDowngradeFromWebhook(refreshedSub);
    }
  }
  // Sync only after lifecycle and any plan reconciliation writes complete.
  await syncCompanySubscriptionSnapshot(subscription.id);
}
// ── REFUND EVENTS ────────────────────────────────────────────────────────────
async function handleRefundEvent(event) {
  const eventName = String(event.event || "");
  const refund = getEntity(event, "refund");
  const razorpayRefundId = refund.id ? String(refund.id) : null;
  const razorpayPaymentId = refund.payment_id ? String(refund.payment_id) : null;
  if (!razorpayRefundId || !razorpayPaymentId) {
    throw new WebhookError(`${eventName} is missing refund or payment ID.`, 400);
  }
  const { data: payment, error: paymentLookupError } = await supabaseAdmin.schema("platform").from("payments").select("*").eq("razorpay_payment_id", razorpayPaymentId).maybeSingle();
  if (paymentLookupError) {
    console.error("Refund payment lookup failed:", paymentLookupError);
    throw new WebhookError("Failed to find payment for refund.");
  }
  if (!payment) {
    throw new WebhookError(`Payment not found for refund: ${razorpayPaymentId}`, 422);
  }
  const { data: existingRefund, error: refundLookupError } = await supabaseAdmin.schema("platform").from("payment_refunds").select("id, status, processed_at").eq("razorpay_refund_id", razorpayRefundId).maybeSingle();
  if (refundLookupError) {
    console.error("Refund lookup failed:", refundLookupError);
    throw new WebhookError("Failed to check existing refund.");
  }
  // A processed refund cannot be downgraded by a late or concurrent event.
  if (existingRefund?.status === "processed" && eventName !== "refund.processed") {
    return;
  }
  const refundStatus = eventName === "refund.processed" ? "processed" : eventName === "refund.failed" ? "failed" : "created";
  const refundAmount = toMinor(refund.amount);
  if (refundAmount === null || refundAmount <= 0) {
    throw new WebhookError("Refund amount is invalid.", 400);
  }
  const now = nowIso();
  // Save the refund event using state precedence (created < failed / processed)
  // so concurrent/out-of-order deliveries cannot downgrade a 'processed' row.
  const refundRecord = {
    payment_id: payment.id,
    razorpay_refund_id: razorpayRefundId,
    amount_minor: refundAmount,
    currency: normalizeCurrency(refund.currency, payment.currency),
    status: refundStatus,
    reason: refund.notes?.reason || null,
    failure_reason: refund.error_reason || null,
    processed_at: refundStatus === "processed" ? (existingRefund?.processed_at || now) : null,
    metadata: {
      razorpay_status: refund.status || null
    },
    updated_at: now
  };
  if (refundStatus === "created") {
    // Atomic insert-only: if refund.processed or refund.failed already wrote this row, do nothing.
    const { error: refundError } = await supabaseAdmin.schema("platform").from("payment_refunds").upsert(refundRecord, {
      onConflict: "razorpay_refund_id",
      ignoreDuplicates: true
    });
    if (refundError) {
      console.error("Refund insert-if-absent failed:", refundError);
      throw new WebhookError("Failed to record refund.");
    }
  } else if (refundStatus === "failed") {
    // Never overwrite a row that has already reached 'processed'.
    const { data: updatedFailedRows, error: failedUpdErr } = await supabaseAdmin.schema("platform").from("payment_refunds").update({
      status: "failed",
      failure_reason: refundRecord.failure_reason,
      metadata: refundRecord.metadata,
      updated_at: now
    }).eq("razorpay_refund_id", razorpayRefundId).neq("status", "processed").select("id");
    if (failedUpdErr) {
      console.error("Refund failed status update error:", failedUpdErr);
      throw new WebhookError("Failed to update failed refund.");
    }
    if (!updatedFailedRows || updatedFailedRows.length === 0) {
      const { error: insFailedErr } = await supabaseAdmin.schema("platform").from("payment_refunds").upsert(refundRecord, {
        onConflict: "razorpay_refund_id",
        ignoreDuplicates: true
      });
      if (insFailedErr) {
        console.error("Failed refund insert-if-absent failed:", insFailedErr);
        throw new WebhookError("Failed to record failed refund.");
      }
    }
  } else {
    const { error: refundError } = await supabaseAdmin.schema("platform").from("payment_refunds").upsert(refundRecord, {
      onConflict: "razorpay_refund_id"
    });
    if (refundError) {
      console.error("Refund upsert failed:", refundError);
      throw new WebhookError("Failed to record refund.");
    }
  }
  // Recalculate processed refunds from the refund ledger.
  const { data: processedRefunds, error: refundsLookupError } = await supabaseAdmin.schema("platform").from("payment_refunds").select("amount_minor").eq("payment_id", payment.id).eq("status", "processed");
  if (refundsLookupError) {
    console.error("Processed refunds lookup failed:", refundsLookupError);
    throw new WebhookError("Failed to calculate refunded amount.");
  }
  const totalRefunded = (processedRefunds || []).reduce((total, item)=>total + Number(item.amount_minor || 0), 0);
  const originalAmount = Number(payment.amount_minor || 0);
  if (totalRefunded > originalAmount) {
    throw new WebhookError("Processed refunds exceed the original payment amount.");
  }
  let paymentStatus = payment.status;
  let refundSummary = "processing";
  if (totalRefunded >= originalAmount && originalAmount > 0) {
    paymentStatus = "refunded";
    refundSummary = "full";
  } else if (totalRefunded > 0) {
    paymentStatus = "partially_refunded";
    refundSummary = "partial";
  } else if (refundStatus === "failed") {
    refundSummary = "failed";
  } else if (refundStatus === "created" && payment.refund_status === "failed") {
    refundSummary = "processing";
  }
  // Enforce monotonic updates on platform.payments so an out-of-order
  // refund.created/failed webhook cannot reset a higher already-committed refund total.
  let paymentUpdateQuery = supabaseAdmin.schema("platform").from("payments").update({
    refunded_amount_minor: totalRefunded,
    refund_status: refundSummary,
    status: paymentStatus,
    updated_at: now
  }).eq("id", payment.id);
  if (totalRefunded === 0) {
    paymentUpdateQuery = paymentUpdateQuery.eq("refunded_amount_minor", 0).in("refund_status", [
      "none",
      "processing",
      "failed"
    ]);
  } else {
    paymentUpdateQuery = paymentUpdateQuery.lte("refunded_amount_minor", totalRefunded);
  }
  const { error: paymentUpdateError } = await paymentUpdateQuery;
  if (paymentUpdateError) {
    console.error("Payment refund summary update failed:", paymentUpdateError);
    throw new WebhookError("Failed to update payment refund summary.");
  }
}
// ── ORDER PAID (PREPAID ADD-ONS SAFETY NET) ─────────────────────────────────
async function handleOrderPaid(event) {
  const order = getEntity(event, "order");
  const payment = getEntity(event, "payment");
  const razorpayOrderId = order.id ? String(order.id) : (payment.order_id ? String(payment.order_id) : null);
  if (!razorpayOrderId) {
    console.log("order.paid missing order ID; skipping.");
    return;
  }

  const { data: orderRow, error: orderLookupErr } = await supabaseAdmin
    .schema("platform")
    .from("addon_orders")
    .select("*")
    .eq("razorpay_order_id", razorpayOrderId)
    .maybeSingle();

  if (orderLookupErr) {
    console.error("addon_orders lookup failed in webhook:", orderLookupErr);
    throw new WebhookError("Failed to look up add-on order.");
  }

  if (!orderRow) {
    console.log(`order.paid for non-addon order ${razorpayOrderId}; skipping.`);
    return;
  }

  if (String(orderRow.status || "").toLowerCase() === "paid") {
    console.log(`Add-on order ${razorpayOrderId} already marked paid; skipping duplicate webhook.`);
    return;
  }

  let razorpayPaymentId = payment.id ? String(payment.id) : null;
  let paymentMethod = payment.method ? String(payment.method) : "online";

  if (!razorpayPaymentId && RAZORPAY_KEY_ID && RAZORPAY_KEY_SECRET) {
    const auth = "Basic " + btoa(`${RAZORPAY_KEY_ID}:${RAZORPAY_KEY_SECRET}`);
    const listRes = await fetch(`https://api.razorpay.com/v1/orders/${encodeURIComponent(razorpayOrderId)}/payments`, {
      headers: { Authorization: auth }
    });
    if (listRes.ok) {
      const listData = await listRes.json().catch(() => ({}));
      const items = Array.isArray(listData?.items) ? listData.items : [];
      const captured = items.find((p) => String(p?.status || "").toLowerCase() === "captured") || items[0];
      if (captured?.id) {
        razorpayPaymentId = String(captured.id);
        paymentMethod = String(captured.method || paymentMethod);
      }
    }
  }

  if (!razorpayPaymentId) {
    console.warn(`order.paid for ${razorpayOrderId} has no payment ID; skipping activation.`);
    return;
  }

  const amountPaidMinor = toMinor(order.amount_paid) ?? toMinor(payment.amount) ?? Number(orderRow.amount_minor);
  if (amountPaidMinor < Number(orderRow.amount_minor)) {
    console.warn(`order.paid amount (${amountPaidMinor}) less than expected (${orderRow.amount_minor}) for ${razorpayOrderId}.`);
    return;
  }

  const { error: rpcErr } = await supabaseAdmin
    .schema("platform")
    .rpc("activate_prepaid_addons_atomic", {
      p_company_id: orderRow.company_id,
      p_subscription_id: orderRow.subscription_id,
      p_order_id: razorpayOrderId,
      p_payment_id: razorpayPaymentId,
      p_amount_minor: Number(orderRow.amount_minor),
      p_currency: String(orderRow.currency || "INR"),
      p_payment_method: paymentMethod,
      p_items: orderRow.items,
      p_customer_name: orderRow.customer_name || null,
      p_customer_email: orderRow.customer_email || null,
      p_customer_phone: orderRow.customer_phone || null
    });

  if (rpcErr) {
    console.error("activate_prepaid_addons_atomic failed inside webhook:", rpcErr);
    throw new WebhookError("Failed to activate prepaid add-ons from order.paid webhook.");
  }
}
// ── EVENT ROUTER ─────────────────────────────────────────────────────────────
async function processEvent(event) {
  const eventName = String(event.event || "");
  switch(eventName){
    case "invoice.paid":
      await handleInvoicePaid(event);
      return {
        action: "processed"
      };
    case "order.paid":
      await handleOrderPaid(event);
      return {
        action: "processed"
      };
    case "invoice.expired":
      await handleInvoiceExpired(event);
      return {
        action: "processed"
      };
    case "payment.authorized":
      await handlePaymentAuthorized(event);
      return {
        action: "processed"
      };
    case "payment.failed":
      await handlePaymentFailed(event);
      return {
        action: "processed"
      };
    case "subscription.authenticated":
    case "subscription.updated":
    case "subscription.pending":
    case "subscription.activated":
    case "subscription.cancelled":
    case "subscription.halted":
    case "subscription.completed":
    case "subscription.paused":
    case "subscription.resumed":
      await handleSubscriptionLifecycle(event);
      return {
        action: "processed"
      };
    case "refund.created":
    case "refund.processed":
    case "refund.failed":
      await handleRefundEvent(event);
      return {
        action: "processed"
      };
    default:
      console.log(`Ignoring unsupported Razorpay event: ${eventName}`);
      return {
        action: "ignored"
      };
  }
}
// ── HTTP ENTRY POINT ────────────────────────────────────────────────────────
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
  if (!SUPABASE_URL || !SUPABASE_SERVICE_ROLE_KEY) {
    console.error("Supabase environment variables are missing.");
    return jsonResponse({
      error: "Webhook service is not configured."
    }, 500);
  }
  if (!RAZORPAY_WEBHOOK_SECRET) {
    console.error("RAZORPAY_WEBHOOK_SECRET is not configured.");
    return jsonResponse({
      error: "Webhook secret is not configured."
    }, 500);
  }
  // Read raw body before parsing. Razorpay signature verification
  // must use the exact raw request body.
  let rawBody;
  try {
    rawBody = await req.text();
  } catch (error) {
    console.error("Failed to read webhook body:", error);
    return jsonResponse({
      error: "Failed to read request body."
    }, 400);
  }
  const receivedSignature = req.headers.get("x-razorpay-signature") || "";
  if (!receivedSignature) {
    return jsonResponse({
      error: "Missing webhook signature."
    }, 401);
  }
  let computedSignature;
  try {
    computedSignature = await computeHmacSha256Hex(RAZORPAY_WEBHOOK_SECRET, rawBody);
  } catch (error) {
    console.error("HMAC computation failed:", error);
    return jsonResponse({
      error: "Signature verification failed."
    }, 500);
  }
  if (!safeCompare(computedSignature, receivedSignature)) {
    console.warn("Rejected webhook: signature mismatch.");
    return jsonResponse({
      error: "Invalid webhook signature."
    }, 401);
  }
  // Parse only after signature verification.
  let event;
  try {
    event = JSON.parse(rawBody);
  } catch  {
    return jsonResponse({
      error: "Invalid JSON body."
    }, 400);
  }
  const eventName = String(event.event || "");
  if (!eventName) {
    return jsonResponse({
      error: "Missing event name."
    }, 400);
  }
  const razorpayEventId = req.headers.get("x-razorpay-event-id") || null;
  let eventLogId = null;
  try {
    const registration = await registerWebhookEvent(event, razorpayEventId);
    eventLogId = registration.eventLogId;
    if (registration.alreadyProcessed) {
      return jsonResponse({
        received: true,
        action: "already_processed_or_processing",
        event: eventName
      });
    }
    const result = await processEvent(event);
    await finishWebhookEvent(eventLogId, result.action === "ignored" ? "ignored" : "processed");
    return jsonResponse({
      received: true,
      action: result.action,
      event: eventName
    });
  } catch (error) {
    console.error(`Webhook processing failed for ${eventName}:`, error);
    if (eventLogId) {
      try {
        await finishWebhookEvent(eventLogId, "failed", error instanceof Error ? error.message : "Unknown error");
      } catch (logError) {
        console.error("Could not mark webhook event as failed:", logError);
      }
    }
    const status = error instanceof WebhookError ? error.status : 500;
    return jsonResponse({
      error: error instanceof Error ? error.message : "Webhook processing failed.",
      event: eventName
    }, status);
  }
});
