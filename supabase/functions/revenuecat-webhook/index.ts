/**
 * Supabase Edge Function — revenuecat-webhook
 *
 * Synchronise automatiquement `public.profiles.plan` et `public.subscriptions`
 * à partir des événements RevenueCat, en utilisant `SUPABASE_SERVICE_ROLE_KEY`.
 *
 * Secret requis dans Supabase Dashboard (Edge Functions → Secrets) :
 *   REVENUECAT_WEBHOOK_SECRET  (identique au Bearer token configuré dans RevenueCat)
 *
 * Déploiement :
 *   supabase functions deploy revenuecat-webhook --no-verify-jwt
 */

import { serve } from "https://deno.land/std@0.224.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const PRO_ACTIVE_EVENTS = new Set([
  "INITIAL_PURCHASE",
  "RENEWAL",
  "UNCANCELLATION",
  "PRODUCT_CHANGE",
  "NON_RENEWING_PURCHASE",
]);

const PRO_INACTIVE_EVENTS = new Set([
  "EXPIRATION",
]);

const UUID_REGEX =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function jsonResponse(data: unknown, status = 200): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

serve(async (req: Request) => {
  if (req.method !== "POST") {
    return jsonResponse({ error: "Method not allowed" }, 405);
  }

  // 1. Authentifier l'appel RevenueCat via le secret partagé
  const expectedSecret = Deno.env.get("REVENUECAT_WEBHOOK_SECRET");
  const authHeader = req.headers.get("Authorization") ?? "";
  if (!expectedSecret || authHeader !== `Bearer ${expectedSecret}`) {
    return jsonResponse({ error: "Unauthorized" }, 401);
  }

  let payload: { event?: Record<string, unknown> };
  try {
    payload = await req.json();
  } catch {
    return jsonResponse({ error: "Invalid JSON" }, 400);
  }

  const event = payload.event;
  if (!event) {
    return jsonResponse({ ok: true, ignored: "no event" });
  }

  const eventType = String(event.type ?? "");
  const userId = String(event.app_user_id ?? "");
  const entitlementIds = Array.isArray(event.entitlement_ids)
    ? (event.entitlement_ids as string[])
    : [];

  // Ignorer les événements de test ou comptes anonymes ($RCAnonymousID:...)
  if (eventType === "TEST") {
    return jsonResponse({ ok: true, eventType: "TEST" });
  }

  if (!UUID_REGEX.test(userId)) {
    return jsonResponse({ ok: true, ignored: "non-uuid app_user_id" });
  }

  // Filtrer sur l'entitlement 'Kotizz Pro' s'il est renseigné
  if (entitlementIds.length > 0 && !entitlementIds.includes("Kotizz Pro")) {
    return jsonResponse({ ok: true, ignored: "other entitlement" });
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!supabaseUrl || !serviceRoleKey) {
    return jsonResponse({ error: "Missing Supabase service credentials" }, 500);
  }

  const supabase = createClient(supabaseUrl, serviceRoleKey);

  const expiresAt =
    typeof event.expiration_at_ms === "number"
      ? new Date(event.expiration_at_ms).toISOString()
      : null;
  const startedAt =
    typeof event.purchased_at_ms === "number"
      ? new Date(event.purchased_at_ms).toISOString()
      : new Date().toISOString();

  const txId = String(
    event.original_transaction_id ?? event.transaction_id ?? event.id ?? "",
  );

  try {
    if (PRO_ACTIVE_EVENTS.has(eventType)) {
      await supabase
        .from("profiles")
        .update({ plan: "pro", plan_expires_at: expiresAt })
        .eq("id", userId)
        .throwOnError();

      if (txId) {
        await supabase.from("subscriptions").upsert(
          {
            user_id: userId,
            product_id: String(event.product_id ?? "kotizz_pro_monthly"),
            entitlement: "Kotizz Pro",
            status: "active",
            price_usd: typeof event.price === "number" ? event.price : 9.99,
            started_at: startedAt,
            expires_at: expiresAt,
            cancelled_at: null,
            revenuecat_tx_id: txId,
          },
          { onConflict: "revenuecat_tx_id" },
        );
      }
    } else if (eventType === "CANCELLATION") {
      // L'utilisateur conserve son accès PRO jusqu'à `expires_at`
      if (txId) {
        await supabase
          .from("subscriptions")
          .update({
            status: "cancelled",
            cancelled_at: new Date().toISOString(),
            expires_at: expiresAt,
          })
          .eq("revenuecat_tx_id", txId);
      }
    } else if (eventType === "BILLING_ISSUE") {
      if (txId) {
        await supabase
          .from("subscriptions")
          .update({ status: "grace_period" })
          .eq("revenuecat_tx_id", txId);
      }
    } else if (PRO_INACTIVE_EVENTS.has(eventType)) {
      await supabase
        .from("profiles")
        .update({ plan: "free", plan_expires_at: expiresAt })
        .eq("id", userId)
        .throwOnError();

      if (txId) {
        await supabase
          .from("subscriptions")
          .update({ status: "expired", expires_at: expiresAt })
          .eq("revenuecat_tx_id", txId);
      }
    }

    return jsonResponse({ ok: true, eventType, userId });
  } catch (err) {
    console.error("RevenueCat webhook error:", err);
    return jsonResponse({ error: String(err) }, 500);
  }
});
