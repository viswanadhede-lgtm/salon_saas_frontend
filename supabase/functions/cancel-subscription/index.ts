import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { verifyCompanyBillingAccess } from "../_shared/billing-auth.ts";

// ── ENVIRONMENT VARIABLES ──────────────────────────────────────────────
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

function getRazorpayAuthHeader() {
  return "Basic " + btoa(`${RAZORPAY_KEY_ID}:${RAZORPAY_KEY_SECRET}`);
}

async function readRazorpayResponse(response: Response) {
  return await response.json().catch(() => ({}));
}

function asRecord(val: unknown): Record<string, unknown> {
  return val && typeof val === "object" && !Array.isArray(val) ? (val as Record<string, unknown>) : {};
}

async function revokeQueuedFutureDowngrades(companyId: string, currentSubId: string, now: string) {
  let revokedCount = 0;

  // 1. Cancel any queued future downgrade subscription rows (status in 'created', 'authenticated')
  const { data: futureCandidates } = await supabaseAdmin
    .schema("platform")
    .from("subscriptions")
    .select("id, razorpay_subscription_id, status, metadata, remarks")
    .eq("company_id", companyId)
    .in("status", ["created", "authenticated"])
    .neq("id", currentSubId);

  const downgradeRows = (futureCandidates || []).filter(
    (row) => ["downgrade_checkout", "cycle_change_checkout"].includes(String(row?.metadata?.flow_type || "")) || row?.metadata?.source === "downgrade-checkout"
  );

  for (const futureSub of downgradeRows) {
    if (futureSub.razorpay_subscription_id) {
      try {
        await fetch(
          `https://api.razorpay.com/v1/subscriptions/${encodeURIComponent(futureSub.razorpay_subscription_id)}/cancel`,
          {
            method: "POST",
            headers: {
              "Content-Type": "application/json",
              "Authorization": getRazorpayAuthHeader()
            },
            body: JSON.stringify({ cancel_at_cycle_end: 0 })
          }
        );
      } catch (e) {
        console.warn("Failed cancelling queued future downgrade subscription on Razorpay:", futureSub.razorpay_subscription_id, e);
      }
    }

    const prevRemarks = typeof futureSub.remarks === "string" ? futureSub.remarks.trim() : "";
    const note = `Revoked (${now}): customer cancelled primary subscription`;
    await supabaseAdmin
      .schema("platform")
      .from("subscriptions")
      .update({
        status: "cancelled",
        auto_renew: false,
        cancel_at_cycle_end: false,
        cancelled_at: now,
        ended_at: now,
        remarks: prevRemarks ? `${prevRemarks}\n\n${note}` : note,
        updated_at: now
      })
      .eq("id", futureSub.id)
      .eq("company_id", companyId);

    revokedCount += 1;
  }

  // 2. Mark any requested/scheduled plan changes on currentSubId or company as cancelled
  const { data: pendingChanges } = await supabaseAdmin
    .schema("platform")
    .from("subscription_plan_changes")
    .select("id")
    .eq("company_id", companyId)
    .in("status", ["requested", "scheduled"]);

  if (pendingChanges && pendingChanges.length > 0) {
    await supabaseAdmin
      .schema("platform")
      .from("subscription_plan_changes")
      .update({
        status: "cancelled",
        cancelled_at: now,
        failure_reason: "Cancelled by customer upon subscription cancellation",
        updated_at: now
      })
      .eq("company_id", companyId)
      .in("status", ["requested", "scheduled"]);
  }

  return revokedCount;
}

// ── MAIN HANDLER ──────────────────────────────────────────────────────
Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  if (req.method !== "POST") {
    return jsonResponse({ error: "Method not allowed" }, 405);
  }

  try {
    // 1. AUTHENTICATE CALLER
    const authHeader = req.headers.get("Authorization");
    if (!authHeader?.startsWith("Bearer ")) {
      return jsonResponse({ error: "Unauthorized: Missing or invalid token" }, 401);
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

    // 2. VALIDATE REQUEST BODY
    let body: Record<string, unknown>;
    try {
      body = await req.json();
    } catch {
      return jsonResponse({ error: "Invalid JSON body" }, 400);
    }

    const companyId = typeof body.company_id === "string" ? body.company_id.trim() : "";
    const requestedSubscriptionId = typeof body.subscription_id === "string" ? body.subscription_id.trim() : "";
    const reason = typeof body.reason === "string" ? body.reason.trim().slice(0, 500) : "other";
    const feedback = typeof body.feedback === "string" ? body.feedback.trim().slice(0, 2000) : "";
    let cancelAtCycleEnd = body.cancel_at_cycle_end !== false;

    if (!companyId) {
      return jsonResponse({ error: "company_id is required" }, 400);
    }

    // 3. VERIFY COMPANY OWNERSHIP OR DELEGATED CANCEL PERMISSION
    const { data: company, error: companyError } = await supabaseAdmin
      .schema("shared")
      .from("companies")
      .select("company_id, owner_user_id, company_name")
      .eq("company_id", companyId)
      .maybeSingle();

    if (companyError) {
      console.error("Company lookup error:", companyError);
      return jsonResponse({ error: "Database error during company lookup" }, 500);
    }
    if (!company) {
      return jsonResponse({ error: "Company not found" }, 404);
    }
    const hasCancelAccess = await verifyCompanyBillingAccess(
      supabaseAdmin,
      company,
      authenticatedUserId,
      "billing_cancel_subscription",
    );
    if (!hasCancelAccess) {
      return jsonResponse({ error: "You do not have permission to manage this company's subscription" }, 403);
    }

    // 4. FIND LOCAL SUBSCRIPTION (prioritizing active/trial/past_due)
    let currentSub: Record<string, unknown> | null = null;
    if (requestedSubscriptionId) {
      const { data: localMatch, error: localError } = await supabaseAdmin
        .schema("platform")
        .from("subscriptions")
        .select("*")
        .eq("company_id", companyId)
        .eq("id", requestedSubscriptionId)
        .maybeSingle();
      if (localError) {
        console.error("Local subscription lookup error:", localError);
        return jsonResponse({ error: "Database error while fetching subscription" }, 500);
      }
      currentSub = localMatch;
      if (!currentSub) {
        const { data: razorpayMatch, error: razorpayLookupError } = await supabaseAdmin
          .schema("platform")
          .from("subscriptions")
          .select("*")
          .eq("company_id", companyId)
          .eq("razorpay_subscription_id", requestedSubscriptionId)
          .maybeSingle();
        if (razorpayLookupError) {
          console.error("Razorpay subscription lookup error:", razorpayLookupError);
          return jsonResponse({ error: "Database error while fetching subscription" }, 500);
        }
        currentSub = razorpayMatch;
      }
    } else {
      const { data: subscriptions, error: subscriptionsError } = await supabaseAdmin
        .schema("platform")
        .from("subscriptions")
        .select("*")
        .eq("company_id", companyId)
        .in("status", ["active", "trial", "created", "authenticated", "pending", "halted", "paused"])
        .order("created_at", { ascending: false })
        .limit(10);

      if (subscriptionsError) {
        console.error("Subscription lookup error:", subscriptionsError);
        return jsonResponse({ error: "Database error while fetching subscription" }, 500);
      }
      const priority = ["active", "trial", "past_due", "pending", "authenticated", "paused", "halted", "created"];
      currentSub = (subscriptions || []).sort(
        (a, b) => priority.indexOf(String(a.status || "").toLowerCase()) - priority.indexOf(String(b.status || "").toLowerCase())
      )[0] ?? null;
    }

    if (!currentSub) {
      return jsonResponse({ error: "No matching subscription found for this company" }, 404);
    }

    const isTrialCancellation = currentSub.is_trial === true && Number(currentSub.paid_count ?? 0) === 0;
    if (isTrialCancellation) {
      cancelAtCycleEnd = false;
    }

    const localSubscriptionId = String(currentSub.id || "");
    const razorpaySubscriptionId = String(currentSub.razorpay_subscription_id || "");
    if (!localSubscriptionId) {
      return jsonResponse({ error: "Subscription has no local database ID" }, 500);
    }

    // 5. CHECK CREDENTIALS & REVOKE ANY QUEUED FUTURE DOWNGRADE MANDATES FIRST
    if (!RAZORPAY_KEY_ID || !RAZORPAY_KEY_SECRET) {
      console.error("Razorpay credentials are not configured");
      return jsonResponse({ error: "Payment gateway credentials are not configured on the server" }, 500);
    }

    const now = new Date().toISOString();
    const revokedFutureCount = await revokeQueuedFutureDowngrades(companyId, localSubscriptionId, now);

    // 6. HANDLE EXISTING CANCELLATION STATE
    if (currentSub.status === "cancelled") {
      return jsonResponse({
        success: true,
        already_cancelled: true,
        revoked_future_downgrades: revokedFutureCount,
        message: "Subscription is already marked as cancelled",
        local_subscription_id: localSubscriptionId,
        razorpay_subscription_id: razorpaySubscriptionId,
        status: currentSub.status,
        auto_renew: false
      });
    }

    // Note: If auto_renew=false & cancel_at_cycle_end=true was ONLY due to a scheduled UPI downgrade,
    // revoking the queued downgrade above converts it cleanly into an explicit cancellation.
    if (!isTrialCancellation && currentSub.auto_renew === false && currentSub.cancel_at_cycle_end === true && revokedFutureCount === 0) {
      return jsonResponse({
        success: true,
        already_scheduled: true,
        message: "Subscription is already scheduled for cancellation at the end of its billing cycle",
        local_subscription_id: localSubscriptionId,
        razorpay_subscription_id: razorpaySubscriptionId,
        status: currentSub.status,
        auto_renew: false,
        subscription_end_date: currentSub.current_period_end_at
      });
    }

    if (!razorpaySubscriptionId) {
      console.error("Subscription has no Razorpay subscription ID:", localSubscriptionId);
      return jsonResponse({
        error: "No Razorpay subscription ID is available. Cancellation cannot be safely verified. Please contact support."
      }, 400);
    }

    const razorpayAuth = getRazorpayAuthHeader();

    // 7. CREATE CANCELLATION AUDIT LOG BEFORE CALLING RAZORPAY
    const { data: cancellationLog, error: cancellationLogError } = await supabaseAdmin
      .schema("platform")
      .from("subscription_cancellation_logs")
      .insert({
        subscription_id: localSubscriptionId,
        company_id: companyId,
        razorpay_subscription_id: razorpaySubscriptionId,
        requested_by: authenticatedUserId,
        cancellation_reason: reason || "other",
        feedback,
        cancel_at_cycle_end: cancelAtCycleEnd,
        request_status: "requested",
        verification_status: "pending"
      })
      .select("id")
      .single();

    if (cancellationLogError || !cancellationLog) {
      console.error("Could not create subscription cancellation audit log:", cancellationLogError);
      return jsonResponse({
        error: "Could not create the cancellation audit record. No cancellation request was sent to Razorpay. Please try again or contact support.",
        local_database_updated: false
      }, 500);
    }
    const cancellationLogId = cancellationLog.id;

    // 8. REQUEST CANCELLATION FROM RAZORPAY
    console.log(`Requesting Razorpay cancellation: ${razorpaySubscriptionId}; cycle_end=${cancelAtCycleEnd}`);
    const cancelRequestBody = {
      cancel_at_cycle_end: cancelAtCycleEnd ? 1 : 0
    };
    const cancelResponse = await fetch(
      `https://api.razorpay.com/v1/subscriptions/${encodeURIComponent(razorpaySubscriptionId)}/cancel`,
      {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "Authorization": razorpayAuth
        },
        body: JSON.stringify(cancelRequestBody)
      }
    );
    const razorpayResult = await readRazorpayResponse(cancelResponse);
    let razorpayCancellationConfirmed = cancelResponse.ok;
    let alreadyCancelledAtProvider = false;
    let providerVerificationResult: Record<string, unknown> | null = null;
    let providerVerificationHttpStatus: number | null = null;
    let providerStatus = "";
    let verificationStatus = "pending";

    // 9. FETCH LATEST RAZORPAY SUBSCRIPTION STATE AFTER POST
    let verifyResponse: Response | null = null;
    try {
      verifyResponse = await fetch(
        `https://api.razorpay.com/v1/subscriptions/${encodeURIComponent(razorpaySubscriptionId)}`,
        {
          method: "GET",
          headers: { "Authorization": razorpayAuth }
        }
      );
      providerVerificationHttpStatus = verifyResponse.status;
      providerVerificationResult = await readRazorpayResponse(verifyResponse);
      providerStatus = String(providerVerificationResult?.status || "").toLowerCase();
    } catch (verificationError) {
      console.error("Razorpay subscription verification request failed:", verificationError);
      providerVerificationResult = {
        fetch_error: verificationError instanceof Error ? verificationError.message : "Unknown Razorpay verification error"
      };
    }

    const providerFetchSucceeded = Boolean(verifyResponse?.ok);
    if (!cancelResponse.ok) {
      console.warn("Razorpay cancellation request failed:", razorpayResult);
      if (providerFetchSucceeded && providerStatus === "cancelled") {
        razorpayCancellationConfirmed = true;
        alreadyCancelledAtProvider = true;
      } else if (
        cancelAtCycleEnd &&
        providerFetchSucceeded &&
        revokedFutureCount > 0 &&
        (providerVerificationResult?.has_scheduled_changes === true ||
          asRecord(currentSub.metadata)?.old_sub_cancel_at_cycle_end_confirmed === true ||
          currentSub.cancel_at_cycle_end === true)
      ) {
        // Already scheduled at cycle end on Razorpay from earlier future-downgrade step
        razorpayCancellationConfirmed = true;
      } else {
        const errorDescription = razorpayResult?.error?.description || "Razorpay cancellation request failed";
        verificationStatus = "failed";
        const failureLogPayload = {
          request_status: "failed",
          razorpay_response: {
            http_status: cancelResponse.status,
            request: cancelRequestBody,
            body: razorpayResult
          },
          verification_response: {
            http_status: providerVerificationHttpStatus,
            fetched_at: new Date().toISOString(),
            body: providerVerificationResult,
            assessment: {
              provider_status: providerStatus || null,
              provider_fetch_succeeded: providerFetchSucceeded,
              cancellation_confirmed: false
            }
          },
          verification_status: verificationStatus,
          verified_at: null,
          updated_at: new Date().toISOString()
        };
        const { error: failureLogUpdateError } = await supabaseAdmin
          .schema("platform")
          .from("subscription_cancellation_logs")
          .update(failureLogPayload)
          .eq("id", cancellationLogId);
        if (failureLogUpdateError) {
          console.error("Could not update failed cancellation audit log:", failureLogUpdateError);
        }
        return jsonResponse({
          error: `Razorpay did not confirm cancellation: ${errorDescription}. The local subscription was not changed.`,
          razorpay_status: providerStatus || null,
          cancellation_log_id: cancellationLogId,
          cancellation_log_updated: !failureLogUpdateError
        }, 400);
      }
    }

    if (!razorpayCancellationConfirmed) {
      return jsonResponse({
        error: "Razorpay cancellation could not be confirmed. The local subscription was not changed.",
        cancellation_log_id: cancellationLogId
      }, 400);
    }

    if (providerFetchSucceeded && providerStatus === "cancelled") {
      alreadyCancelledAtProvider = true;
    }

    const expectedProviderStatus = alreadyCancelledAtProvider
      ? "cancelled"
      : (cancelAtCycleEnd ? String(currentSub.status || "active").toLowerCase() : "cancelled");
    const providerStateMatchesExpected = providerFetchSucceeded && providerStatus === expectedProviderStatus;
    verificationStatus = providerStateMatchesExpected ? "verified" : "failed";

    const providerScheduleIndicators = {
      has_scheduled_changes: typeof providerVerificationResult?.has_scheduled_changes === "boolean"
        ? providerVerificationResult.has_scheduled_changes
        : null,
      change_scheduled_at: providerVerificationResult?.change_scheduled_at ?? null,
      schedule_change_at: providerVerificationResult?.schedule_change_at ?? null,
      current_end: providerVerificationResult?.current_end ?? null,
      charge_at: providerVerificationResult?.charge_at ?? null,
      ended_at: providerVerificationResult?.ended_at ?? null
    };

    const { error: cancellationLogUpdateError } = await supabaseAdmin
      .schema("platform")
      .from("subscription_cancellation_logs")
      .update({
        request_status: "accepted",
        razorpay_response: {
          http_status: cancelResponse.status,
          request: cancelRequestBody,
          body: razorpayResult,
          revoked_future_downgrades: revokedFutureCount
        },
        verification_response: {
          http_status: providerVerificationHttpStatus,
          fetched_at: new Date().toISOString(),
          body: providerVerificationResult,
          assessment: {
            provider_status: providerStatus || null,
            expected_provider_status: expectedProviderStatus,
            provider_fetch_succeeded: providerFetchSucceeded,
            provider_state_matches_expected: providerStateMatchesExpected,
            schedule_indicators: providerScheduleIndicators
          }
        },
        verification_status: verificationStatus,
        verified_at: verificationStatus === "verified" ? new Date().toISOString() : null,
        updated_at: new Date().toISOString()
      })
      .eq("id", cancellationLogId);

    if (cancellationLogUpdateError) {
      console.error("Razorpay accepted cancellation, but audit log update failed:", cancellationLogUpdateError);
    }

    // 10. UPDATE LOCAL SUBSCRIPTION
    const existingRemarks = typeof currentSub.remarks === "string" ? currentSub.remarks.trim() : "";
    const cancellationNote = [
      `Cancellation requested: ${now}`,
      `Reason: ${reason || "other"}`,
      feedback ? `Feedback: ${feedback}` : "",
      `Timing: ${cancelAtCycleEnd ? "cycle_end" : "immediate"}`,
      revokedFutureCount > 0 ? `Revoked ${revokedFutureCount} scheduled future downgrade mandate(s).` : "",
      alreadyCancelledAtProvider ? "Razorpay had already marked the subscription cancelled." : ""
    ].filter(Boolean).join("\n");
    const updatedRemarks = existingRemarks ? `${existingRemarks}\n\n${cancellationNote}` : cancellationNote;

    const currentMeta = { ...asRecord(currentSub.metadata) };
    delete currentMeta.downgraded_to_subscription_id;
    delete currentMeta.downgraded_to_razorpay_subscription_id;

    const updatePayload: Record<string, unknown> = {
      auto_renew: false,
      cancel_at_cycle_end: cancelAtCycleEnd,
      cancellation_requested_at: currentSub.cancellation_requested_at || now,
      remarks: updatedRemarks,
      metadata: currentMeta,
      updated_at: now
    };

    if (!cancelAtCycleEnd || alreadyCancelledAtProvider) {
      updatePayload.status = "cancelled";
      updatePayload.cancelled_at = currentSub.cancelled_at || now;
      updatePayload.ended_at = currentSub.ended_at || now;
      updatePayload.cancel_at_cycle_end = false;
    }

    const { data: updatedSubscription, error: updateError } = await supabaseAdmin
      .schema("platform")
      .from("subscriptions")
      .update(updatePayload)
      .eq("id", localSubscriptionId)
      .eq("company_id", companyId)
      .select("*")
      .single();

    if (updateError || !updatedSubscription) {
      console.error("Razorpay cancellation succeeded, but local database update failed:", updateError);
      return jsonResponse({
        error: "Razorpay cancellation was confirmed, but the local database update failed. Please contact support before retrying.",
        razorpay_cancellation_confirmed: true,
        local_database_updated: false,
        local_subscription_id: localSubscriptionId,
        razorpay_subscription_id: razorpaySubscriptionId,
        database_error: updateError?.message || null
      }, 500);
    }

    const immediate = !cancelAtCycleEnd || alreadyCancelledAtProvider;
    return jsonResponse({
      success: true,
      message: immediate
        ? "Subscription cancellation confirmed in Razorpay and updated in the system"
        : "Subscription scheduled for cancellation at the end of the billing cycle",
      local_subscription_id: updatedSubscription.id,
      razorpay_subscription_id: updatedSubscription.razorpay_subscription_id,
      status: updatedSubscription.status,
      auto_renew: updatedSubscription.auto_renew,
      cancel_at_cycle_end: updatedSubscription.cancel_at_cycle_end,
      cancellation_requested_at: updatedSubscription.cancellation_requested_at,
      subscription_end_date: updatedSubscription.current_period_end_at,
      revoked_future_downgrades: revokedFutureCount,
      razorpay_cancellation_confirmed: true,
      local_database_updated: true,
      cancellation_log_id: cancellationLogId,
      cancellation_log_updated: !cancellationLogUpdateError,
      razorpay_verification_status: verificationStatus,
      razorpay_provider_status: providerStatus || null,
      razorpay_schedule_indicators: providerScheduleIndicators
    });
  } catch (err) {
    console.error("cancel-subscription unhandled error:", err);
    return jsonResponse({
      error: err instanceof Error ? err.message : "Internal server error"
    }, 500);
  }
});
