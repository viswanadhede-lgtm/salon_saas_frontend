import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

// ── ENVIRONMENT VARIABLES ───────────────────────────────────────────────────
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

function isUuid(value: unknown): value is string {
  return typeof value === "string" && /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);
}

function normalizeCycle(value: unknown): "monthly" | "yearly" | null {
  const raw = String(value || "monthly").trim().toLowerCase();
  if (raw === "monthly" || raw === "month") return "monthly";
  if (raw === "yearly" || raw === "annual" || raw === "annually" || raw === "year") return "yearly";
  return null;
}

// ── HMAC-SHA256 SIGNATURE VERIFICATION ──────────────────────────────────────
async function computeHmacSha256Hex(secret: string, message: string) {
  const enc = new TextEncoder();
  const key = await crypto.subtle.importKey(
    "raw",
    enc.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"]
  );
  const signature = await crypto.subtle.sign("HMAC", key, enc.encode(message));
  return Array.from(new Uint8Array(signature))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

function safeCompare(a: string, b: string) {
  const aLow = a.toLowerCase();
  const bLow = b.toLowerCase();
  if (!aLow || !bLow || aLow.length !== bLow.length) return false;
  let diff = 0;
  for (let i = 0; i < aLow.length; i++) {
    diff |= aLow.charCodeAt(i) ^ bLow.charCodeAt(i);
  }
  return diff === 0;
}

// ── MAIN HANDLER ────────────────────────────────────────────────────────────
Deno.serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  if (req.method !== "POST") {
    return jsonResponse({ error: "Method not allowed" }, 405);
  }

  try {
    // ── 1. AUTHENTICATE CALLER JWT ──────────────────────────────────────────
    const authHeader = req.headers.get("Authorization") || req.headers.get("authorization");
    if (!authHeader || !authHeader.startsWith("Bearer ")) {
      return jsonResponse({ error: "Unauthorized: Missing Bearer token" }, 401);
    }

    const token = authHeader.replace(/^Bearer\s+/i, "").trim();
    const { data: authData, error: authError } = await supabaseAdmin.auth.getUser(token);
    if (authError || !authData?.user) {
      return jsonResponse({ error: "Unauthorized: Invalid session" }, 401);
    }

    const authenticatedUserId = authData.user.id;
    const authenticatedEmail = authData.user.email || "";

    // ── 2. PARSE REQUEST BODY ───────────────────────────────────────────────
    let body: Record<string, unknown> = {};
    try {
      body = (await req.json()) as Record<string, unknown>;
    } catch {
      return jsonResponse({ error: "Invalid JSON body" }, 400);
    }

    const action = String(body.action || "create_order").trim().toLowerCase();
    const company_id = body.company_id;
    if (!isUuid(company_id)) {
      return jsonResponse({ error: "Valid company_id (UUID) is required" }, 400);
    }

    // ── 3. VERIFY COMPANY ACCESS (shared.companies & shared.users) ──────────
    const { data: company, error: companyErr } = await supabaseAdmin
      .schema("shared")
      .from("companies")
      .select("company_id, owner_user_id, company_name, owner_name, owner_email, owner_phone")
      .eq("company_id", company_id)
      .maybeSingle();

    if (companyErr || !company) {
      console.error("Company lookup error:", companyErr);
      return jsonResponse({ error: "Company not found" }, 404);
    }

    let hasAccess = company.owner_user_id === authenticatedUserId;
    let userRow: { user_id: string; name?: string | null; email?: string | null; phone?: string | null } | null = null;
    if (!hasAccess) {
      const { data: uRow } = await supabaseAdmin
        .schema("shared")
        .from("users")
        .select("user_id, company_id, status, name, email, phone")
        .eq("company_id", company_id)
        .eq("user_id", authenticatedUserId)
        .eq("status", "active")
        .maybeSingle();
      if (uRow) {
        hasAccess = true;
        userRow = uRow;
      }
    }

    if (!hasAccess) {
      return jsonResponse({ error: "You do not have access to this company" }, 403);
    }

    const verifiedName = String(
      body.customer_name ||
      userRow?.name ||
      authData.user.user_metadata?.full_name ||
      authData.user.user_metadata?.name ||
      company.owner_name ||
      "Salon Owner"
    ).trim();
    const verifiedEmail = String(
      authenticatedEmail || userRow?.email || company.owner_email || body.customer_email || ""
    ).trim();

    const rawPhone = String(
      body.customer_phone || userRow?.phone || authData.user.phone || company.owner_phone || ""
    );
    let verifiedPhone = rawPhone.replace(/\D/g, "");
    if (verifiedPhone.length === 12 && verifiedPhone.startsWith("91")) {
      verifiedPhone = verifiedPhone.substring(2);
    }

    // ── ACTION A: CREATE MULTI-ADDON RAZORPAY ORDER ─────────────────────────
    if (action === "create_order") {
      // Enforce active base subscription with >= 1 remaining day
      const { data: eligibility, error: eligErr } = await supabaseAdmin
        .schema("platform")
        .rpc("check_company_addon_eligibility", { p_company_id: company_id });

      if (eligErr) {
        console.error("Eligibility check error:", eligErr);
        return jsonResponse({ error: "Failed to verify subscription eligibility" }, 500);
      }

      if (!eligibility || eligibility.eligible !== true || !eligibility.subscription_id) {
        return jsonResponse({
          error: eligibility?.message || "An active subscription with at least 1 remaining day is required to purchase add-ons.",
          code: eligibility?.reason || "SUBSCRIPTION_INELIGIBLE",
          eligibility
        }, 403);
      }

      // Normalize cart items (supports multi-item `items` array OR single `addon_id`)
      const rawItems = Array.isArray(body.items)
        ? body.items
        : (body.addon_id
            ? [{ addon_id: body.addon_id, billing_cycle: body.billing_cycle || body.cycle || "monthly" }]
            : []);

      if (rawItems.length === 0) {
        return jsonResponse({ error: "At least one add-on item must be selected." }, 400);
      }
      if (rawItems.length > 25) {
        return jsonResponse({ error: "Maximum 25 add-ons per order." }, 400);
      }

      const normalizedCart: Array<{ addon_id: string; billing_cycle: "monthly" | "yearly" }> = [];
      const seenAddonIds = new Set<string>();

      for (const rawItem of rawItems) {
        const rec = (rawItem && typeof rawItem === "object" ? rawItem : {}) as Record<string, unknown>;
        const addonId = rec.addon_id;
        const cycle = normalizeCycle(rec.billing_cycle ?? rec.cycle);
        if (!isUuid(addonId)) {
          return jsonResponse({ error: "Each item must contain a valid addon_id UUID." }, 400);
        }
        if (!cycle) {
          return jsonResponse({ error: "billing_cycle must be 'monthly' or 'yearly'." }, 400);
        }
        if (seenAddonIds.has(addonId)) {
          return jsonResponse({ error: "Duplicate add-on in order payload." }, 400);
        }
        seenAddonIds.add(addonId);
        normalizedCart.push({ addon_id: addonId, billing_cycle: cycle });
      }

      const requestedIds = normalizedCart.map((c) => c.addon_id);

      // Fetch authoritative catalog rows from platform.add_ons
      const { data: catalogRows, error: addonErr } = await supabaseAdmin
        .schema("platform")
        .from("add_ons")
        .select("addon_id, name, description, price_monthly, price_yearly, duration_monthly, duration_yearly, status")
        .in("addon_id", requestedIds)
        .eq("status", "active");

      if (addonErr) {
        console.error("Add-ons catalog lookup failed:", addonErr);
        return jsonResponse({ error: "Failed to load add-ons catalog." }, 500);
      }

      const catalogMap = new Map((catalogRows || []).map((row) => [row.addon_id, row]));

      // Check existing unexpired active passes to determine 'activate' vs 'extend'
      const nowIso = new Date().toISOString();
      const { data: existingRows } = await supabaseAdmin
        .schema("platform")
        .from("subscription_add_ons")
        .select("id, addon_id, status, ended_at")
        .eq("company_id", company_id)
        .in("addon_id", requestedIds)
        .in("status", ["active", "cancelling"])
        .gt("ended_at", nowIso);

      const existingMap = new Map<string, { id: string; ended_at: string }>();
      for (const row of existingRows || []) {
        const prev = existingMap.get(row.addon_id);
        if (!prev || new Date(row.ended_at).getTime() > new Date(prev.ended_at).getTime()) {
          existingMap.set(row.addon_id, { id: row.id, ended_at: row.ended_at });
        }
      }

      const orderItems: Array<{
        addon_id: string;
        addon_name: string;
        billing_cycle: "monthly" | "yearly";
        billing_interval: "month" | "year";
        duration_days: number;
        price_rupees: number;
        amount_minor: number;
        action: "activate" | "extend";
        current_ended_at: string | null;
      }> = [];

      let totalAmountMinor = 0;

      for (const cartItem of normalizedCart) {
        const addon = catalogMap.get(cartItem.addon_id);
        if (!addon) {
          return jsonResponse({ error: "One or more selected add-ons were not found or are inactive." }, 404);
        }

        const isYearly = cartItem.billing_cycle === "yearly";
        const priceRupees = isYearly ? Number(addon.price_yearly) : Number(addon.price_monthly);
        const durationDays = isYearly
          ? Number(addon.duration_yearly || 365)
          : Number(addon.duration_monthly || 30);

        if (!Number.isFinite(priceRupees) || priceRupees <= 0) {
          return jsonResponse({
            error: `Invalid ${cartItem.billing_cycle} price configured for ${addon.name}.`
          }, 400);
        }
        if (!Number.isFinite(durationDays) || durationDays <= 0) {
          return jsonResponse({ error: `Invalid duration configured for ${addon.name}.` }, 400);
        }

        const amountMinor = Math.round(priceRupees * 100);
        totalAmountMinor += amountMinor;

        const existingActive = existingMap.get(addon.addon_id) || null;

        orderItems.push({
          addon_id: addon.addon_id,
          addon_name: String(addon.name || "Add-on").trim(),
          billing_cycle: cartItem.billing_cycle,
          billing_interval: isYearly ? "year" : "month",
          duration_days: Math.round(durationDays),
          price_rupees: amountMinor / 100,
          amount_minor: amountMinor,
          action: existingActive ? "extend" : "activate",
          current_ended_at: existingActive ? existingActive.ended_at : null
        });
      }

      if (totalAmountMinor <= 0) {
        return jsonResponse({ error: "Total order amount must be greater than zero." }, 400);
      }

      if (!RAZORPAY_KEY_ID || !RAZORPAY_KEY_SECRET) {
        return jsonResponse({ error: "Payment gateway credentials are not configured on server." }, 500);
      }

      const rzpAuthHeader = "Basic " + btoa(`${RAZORPAY_KEY_ID}:${RAZORPAY_KEY_SECRET}`);
      const receipt = `addon_${company_id.slice(0, 8)}_${Date.now().toString().slice(-8)}`;

      // Create consolidated Razorpay Order
      const rzpRes = await fetch("https://api.razorpay.com/v1/orders", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: rzpAuthHeader
        },
        body: JSON.stringify({
          amount: totalAmountMinor,
          currency: "INR",
          receipt,
          notes: {
            type: "addon_purchase",
            mode: "prepaid",
            company_id,
            subscription_id: String(eligibility.subscription_id),
            item_count: String(orderItems.length)
          }
        })
      });

      const orderData = await rzpRes.json().catch(() => ({}));
      if (!rzpRes.ok || !orderData?.id) {
        console.error("Razorpay order creation failed:", orderData);
        return jsonResponse({
          error: orderData?.error?.description || "Failed to create payment order"
        }, 400);
      }

      // Persist authoritative order cart in platform.addon_orders
      const { error: orderInsertErr } = await supabaseAdmin
        .schema("platform")
        .from("addon_orders")
        .insert({
          company_id,
          subscription_id: eligibility.subscription_id,
          user_id: authenticatedUserId,
          razorpay_order_id: String(orderData.id),
          amount_minor: totalAmountMinor,
          currency: "INR",
          status: "created",
          items: orderItems,
          customer_name: verifiedName,
          customer_email: verifiedEmail || null,
          customer_phone: verifiedPhone || null
        });

      if (orderInsertErr) {
        console.error("Failed to record pending addon_orders row:", orderInsertErr);
        return jsonResponse({ error: "Failed to initialize add-on checkout record." }, 500);
      }

      return jsonResponse({
        success: true,
        order_id: orderData.id,
        key_id: RAZORPAY_KEY_ID,
        amount_minor: totalAmountMinor,
        amount: totalAmountMinor / 100,
        currency: "INR",
        items: orderItems,
        eligibility,
        customer_name: verifiedName,
        customer_email: verifiedEmail,
        customer_phone: verifiedPhone
      }, 200);
    }

    // ── ACTION B: VERIFY PAYMENT & ACTIVATE/EXTEND BATCH ADD-ONS ────────────
    if (action === "verify_and_activate" || action === "verify_payment") {
      const razorpay_order_id = String(body.razorpay_order_id || body.order_id || "").trim();
      const razorpay_payment_id = String(body.razorpay_payment_id || body.payment_id || "").trim();
      const razorpay_signature = String(body.razorpay_signature || body.signature || "").trim();

      if (!razorpay_order_id || !razorpay_payment_id || !razorpay_signature) {
        return jsonResponse({ error: "Missing required payment verification parameters" }, 400);
      }
      if (!RAZORPAY_KEY_ID || !RAZORPAY_KEY_SECRET) {
        return jsonResponse({ error: "Payment gateway credentials are not configured on server." }, 500);
      }

      // 1. Verify Razorpay Checkout HMAC signature
      const expectedSign = await computeHmacSha256Hex(
        RAZORPAY_KEY_SECRET,
        `${razorpay_order_id}|${razorpay_payment_id}`
      );
      if (!safeCompare(expectedSign, razorpay_signature)) {
        console.error("Signature mismatch in purchase-addon verification:", {
          razorpay_order_id,
          razorpay_payment_id
        });
        return jsonResponse({ error: "Payment verification failed: Signature mismatch" }, 400);
      }

      // 2. Lookup authoritative order cart for this company
      const { data: orderRow, error: orderLookupErr } = await supabaseAdmin
        .schema("platform")
        .from("addon_orders")
        .select("*")
        .eq("razorpay_order_id", razorpay_order_id)
        .maybeSingle();

      if (orderLookupErr || !orderRow) {
        console.error("addon_orders lookup failed:", orderLookupErr, razorpay_order_id);
        return jsonResponse({ error: "Add-on order record not found." }, 404);
      }
      if (orderRow.company_id !== company_id) {
        return jsonResponse({ error: "Order does not belong to this company." }, 403);
      }

      // 3. Verify payment status & amount directly with Razorpay Payments API
      const rzpAuthHeader = "Basic " + btoa(`${RAZORPAY_KEY_ID}:${RAZORPAY_KEY_SECRET}`);
      let paymentMethod = "online";

      const payRes = await fetch(
        `https://api.razorpay.com/v1/payments/${encodeURIComponent(razorpay_payment_id)}`,
        { headers: { Authorization: rzpAuthHeader } }
      );
      const payData = await payRes.json().catch(() => ({}));
      if (!payRes.ok || !payData?.id) {
        console.error("Razorpay payment fetch failed:", payData);
        return jsonResponse({ error: "Could not verify payment with Razorpay." }, 502);
      }

      if (payData.order_id && String(payData.order_id) !== razorpay_order_id) {
        return jsonResponse({ error: "Payment does not match the specified order." }, 400);
      }
      if (Number(payData.amount) !== Number(orderRow.amount_minor)) {
        return jsonResponse({ error: "Payment amount mismatch detected." }, 400);
      }

      let payStatus = String(payData.status || "").toLowerCase();
      if (payStatus === "authorized") {
        // Capture authorized order payment if merchant account is set to manual capture
        const capRes = await fetch(
          `https://api.razorpay.com/v1/payments/${encodeURIComponent(razorpay_payment_id)}/capture`,
          {
            method: "POST",
            headers: {
              "Content-Type": "application/json",
              Authorization: rzpAuthHeader
            },
            body: JSON.stringify({
              amount: Number(orderRow.amount_minor),
              currency: String(orderRow.currency || "INR")
            })
          }
        );
        const capData = await capRes.json().catch(() => ({}));
        if (capRes.ok && capData?.status) {
          payStatus = String(capData.status).toLowerCase();
        }
      }

      if (!["captured", "authorized"].includes(payStatus)) {
        return jsonResponse({
          error: `Payment is not captured (status: ${payData.status || "unknown"}).`
        }, 400);
      }

      paymentMethod = String(payData.method || "online");

      // 4. Atomically activate/extend all add-ons in the order & log single payment row
      const { data: rpcRes, error: rpcErr } = await supabaseAdmin
        .schema("platform")
        .rpc("activate_prepaid_addons_atomic", {
          p_company_id: company_id,
          p_subscription_id: orderRow.subscription_id,
          p_order_id: razorpay_order_id,
          p_payment_id: razorpay_payment_id,
          p_amount_minor: Number(orderRow.amount_minor),
          p_currency: String(orderRow.currency || "INR"),
          p_payment_method: paymentMethod,
          p_items: orderRow.items,
          p_customer_name: orderRow.customer_name || verifiedName,
          p_customer_email: orderRow.customer_email || verifiedEmail || null,
          p_customer_phone: orderRow.customer_phone || verifiedPhone || null
        });

      if (rpcErr || !rpcRes || rpcRes.success === false) {
        console.error("activate_prepaid_addons_atomic RPC error:", rpcErr || rpcRes);
        return jsonResponse({
          error: "Failed to record add-on pass in database: " + (rpcErr?.message || rpcRes?.message || "Unknown error")
        }, 500);
      }

      return jsonResponse({
        success: true,
        already_processed: Boolean(rpcRes.already_processed),
        payment_row_id: rpcRes.payment_row_id || null,
        items: rpcRes.items || orderRow.items,
        message: "Add-on passes activated successfully!"
      }, 200);
    }

    // ── ACTION C: DEACTIVATE (Disabled for Prepaid Passes) ──────────────────
    if (action === "deactivate") {
      return jsonResponse({
        error: "Prepaid add-on passes do not auto-renew and stay active until their expiry date."
      }, 400);
    }

    return jsonResponse({ error: `Unknown action: ${action}` }, 400);
  } catch (err: unknown) {
    console.error("purchase-addon error:", err);
    const msg = err instanceof Error ? err.message : "Internal server error";
    return jsonResponse({ error: msg }, 500);
  }
});
