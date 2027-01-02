// BoundaryFlow server-authoritative entitlement read endpoint.
// Reports active, trialing and expired states without allowing client-side mutations.

import { createClient } from "npm:@supabase/supabase-js@2";

const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
const anonKey = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const allowedOrigins = new Set(
  (Deno.env.get("BOUNDARYFLOW_ALLOWED_ORIGINS") ?? "")
    .split(",").map((value) => value.trim()).filter(Boolean),
);

const jsonHeaders = { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" };

function response(body: Record<string, unknown>, status: number, origin: string) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...jsonHeaders,
      "access-control-allow-origin": origin,
      "access-control-allow-headers": "authorization, apikey, content-type, x-client-info",
      "access-control-allow-methods": "POST, OPTIONS",
      "vary": "Origin",
    },
  });
}

Deno.serve(async (request: Request) => {
  const origin = request.headers.get("origin") ?? "";
  if (!origin || !allowedOrigins.has(origin)) {
    return new Response(JSON.stringify({ error: "origin_not_allowed" }), { status: 403, headers: jsonHeaders });
  }
  if (request.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: {
      "access-control-allow-origin": origin,
      "access-control-allow-headers": "authorization, apikey, content-type, x-client-info",
      "access-control-allow-methods": "POST, OPTIONS",
      "access-control-max-age": "600",
      "vary": "Origin",
    }});
  }
  if (request.method !== "POST") return response({ error: "method_not_allowed" }, 405, origin);
  if (!supabaseUrl || !anonKey || !serviceRoleKey || allowedOrigins.size === 0) {
    return response({ error: "server_configuration_incomplete" }, 503, origin);
  }

  const token = (request.headers.get("authorization") ?? "").match(/^Bearer\s+([^\s]+)$/i)?.[1];
  if (!token) return response({ error: "authentication_required" }, 401, origin);

  try {
    const authClient = createClient(supabaseUrl, anonKey, {
      auth: { persistSession: false, autoRefreshToken: false },
      global: { headers: { Authorization: `Bearer ${token}` } },
    });
    const { data: authData, error: authError } = await authClient.auth.getUser();
    if (authError || !authData.user) return response({ error: "invalid_session" }, 401, origin);

    const admin = createClient(supabaseUrl, serviceRoleKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const ownerEmail = (authData.user.email ?? "").trim().toLowerCase();
    const { data: ownerGrant, error: ownerGrantError } = await admin
      .from("owner_access_grants")
      .select("email")
      .eq("email", ownerEmail)
      .eq("enabled", true)
      .maybeSingle();
    if (ownerGrantError) {
      console.error("entitlement_owner_access_lookup_failed", ownerGrantError.code);
      return response({ error: "entitlement_unavailable" }, 503, origin);
    }
    if (ownerGrant) {
      return response({
        authenticated: true,
        entitlement_status: "owner_access",
        plan: {
          key: "owner", version: 1, name: "Owner development access",
          currency: "USD", amount_minor: 0, billing_interval: "none",
          entitlements: { all_features: true, unlimited_analyses: true, analysis_limit_monthly: null },
        },
        subscription: null,
        trial: null,
        server_time: new Date().toISOString(),
        saved_work_access: true,
        new_analysis_allowed: true,
        owner_access: true,
      }, 200, origin);
    }
    const nowDate = new Date();
    const now = nowDate.toISOString();
    const { data: subscriptions, error: subscriptionError } = await admin
      .from("billing_subscriptions")
      .select("id, plan_key, plan_version, currency, status, current_period_start, current_period_end, grace_period_end")
      .eq("user_id", authData.user.id)
      .in("status", ["active", "trialing"])
      .lte("current_period_start", now)
      .gt("current_period_end", now)
      .order("current_period_end", { ascending: false })
      .limit(2);

    if (subscriptionError) {
      console.error("entitlement_subscription_lookup_failed", subscriptionError.code);
      return response({ error: "entitlement_unavailable" }, 503, origin);
    }
    if ((subscriptions ?? []).length > 1) {
      return response({ error: "subscription_state_requires_review" }, 409, origin);
    }

    const subscription = subscriptions?.[0] ?? null;
    if (!subscription) {
      const { data: trial, error: trialError } = await admin
        .from("trial_grants")
        .select("granted_at, trial_ends_at")
        .eq("user_id", authData.user.id)
        .maybeSingle();
      if (trialError) {
        console.error("entitlement_trial_lookup_failed", trialError.code);
        return response({ error: "entitlement_unavailable" }, 503, origin);
      }
      if (trial) {
        return response({
          authenticated: true,
          entitlement_status: "trial_expired",
          plan: null,
          subscription: {
            status: "expired",
            current_period_start: trial.granted_at,
            current_period_end: trial.trial_ends_at,
          },
          trial: {
            started_at: trial.granted_at,
            ends_at: trial.trial_ends_at,
            days_remaining: 0,
          },
          server_time: now,
          saved_work_access: true,
          new_analysis_allowed: false,
        }, 200, origin);
      }
      return response({
        authenticated: true,
        entitlement_status: "no_active_subscription",
        plan: null,
        subscription: null,
        server_time: now,
        saved_work_access: true,
        new_analysis_allowed: false,
      }, 200, origin);
    }

    const { data: plan, error: planError } = await admin
      .from("plan_catalog")
      .select("plan_key, version, display_name, currency, amount_minor, billing_interval, entitlements")
      .eq("plan_key", subscription.plan_key)
      .eq("version", subscription.plan_version)
      .eq("currency", subscription.currency)
      .eq("is_active", true)
      .maybeSingle();

    if (planError || !plan) {
      console.error("entitlement_plan_lookup_failed", planError?.code ?? "inactive_or_missing_plan");
      return response({ error: "entitlement_unavailable" }, 503, origin);
    }

    const isTrial = subscription.status === "trialing";
    const trialEndsAt = isTrial ? subscription.current_period_end : null;
    const daysRemaining = isTrial && trialEndsAt
      ? Math.max(0, Math.ceil((new Date(trialEndsAt).getTime() - nowDate.getTime()) / 86_400_000))
      : null;

    return response({
      authenticated: true,
      entitlement_status: subscription.status,
      plan: {
        key: plan.plan_key,
        version: plan.version,
        name: plan.display_name,
        currency: plan.currency,
        amount_minor: plan.amount_minor,
        billing_interval: plan.billing_interval,
        entitlements: plan.entitlements,
      },
      subscription: {
        status: subscription.status,
        current_period_start: subscription.current_period_start,
        current_period_end: subscription.current_period_end,
        grace_period_end: subscription.grace_period_end,
      },
      trial: isTrial ? {
        started_at: subscription.current_period_start,
        ends_at: trialEndsAt,
        days_remaining: daysRemaining,
      } : null,
      server_time: now,
      saved_work_access: true,
      new_analysis_allowed: true,
    }, 200, origin);
  } catch (error) {
    console.error("entitlement_unexpected_error", error instanceof Error ? error.message : "unknown");
    return response({ error: "entitlement_unavailable" }, 503, origin);
  }
});
