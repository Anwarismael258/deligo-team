import { createClient } from "https://esm.sh/@supabase/supabase-js@2.46.1";

const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
const admin = createClient(supabaseUrl, serviceRoleKey, {
  auth: { persistSession: false, autoRefreshToken: false },
});

const corsHeaders: HeadersInit = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", ...corsHeaders },
  });
}

function readBearerToken(request: Request): string | null {
  const value = request.headers.get("authorization") ?? "";
  if (!value.toLowerCase().startsWith("bearer ")) return null;
  const token = value.slice(7).trim();
  return token.length > 0 ? token : null;
}

Deno.serve(async (request: Request) => {
  if (request.method === "OPTIONS") {
    return new Response("ok", { status: 200, headers: corsHeaders });
  }
  if (request.method !== "POST") return json({ error: "method_not_allowed" }, 405);
  if (!supabaseUrl || !serviceRoleKey) return json({ error: "server_not_configured" }, 500);

  const accessToken = readBearerToken(request);
  if (!accessToken) return json({ error: "unauthorized" }, 401);

  try {
    const { data: authResult, error: authError } = await admin.auth.getUser(accessToken);
    const user = authResult?.user;
    if (authError || !user?.id) return json({ error: "invalid_session" }, 401);

    const { data: app, error: appError } = await admin
      .schema("core")
      .from("apps")
      .select("id,slug,name,is_active")
      .eq("slug", "deligo_pay")
      .maybeSingle();

    if (appError) throw appError;
    if (!app?.id || app.is_active !== true) return json({ error: "app_unavailable" }, 503);

    const core = admin.schema("core");
    const { data: existingMembership, error: membershipReadError } = await core
      .from("user_app_memberships")
      .select("membership_status")
      .eq("user_id", user.id)
      .eq("app_id", app.id)
      .maybeSingle();

    if (membershipReadError) throw membershipReadError;
    if (existingMembership && existingMembership.membership_status !== "active") {
      return json({ error: "membership_not_active" }, 403);
    }

    if (!existingMembership) {
      const { error: membershipInsertError } = await core
        .from("user_app_memberships")
        .insert({
          user_id: user.id,
          app_id: app.id,
          membership_status: "active",
          metadata: { source: "deligo_pay", created_by: "deligo-pay-account" },
        });

      // A simultaneous first login can create the same membership. Re-read
      // and accept only an active record; never reactivate a suspended one.
      if (membershipInsertError) {
        if (membershipInsertError.code !== "23505") throw membershipInsertError;
        const { data: racedMembership, error: raceReadError } = await core
          .from("user_app_memberships")
          .select("membership_status")
          .eq("user_id", user.id)
          .eq("app_id", app.id)
          .maybeSingle();
        if (raceReadError) throw raceReadError;
        if (racedMembership?.membership_status !== "active") {
          return json({ error: "membership_not_active" }, 403);
        }
      }
    }

    // This reuses the canonical global MZN wallet (app_id IS NULL). The
    // database function resolves linked phone identities and never creates
    // an app-specific balance for DeliGo Pay.
    const { data: walletResult, error: walletError } = await admin
      .schema("payments")
      .rpc("ensure_global_user_wallet", {
        p_user_id: user.id,
        p_currency: "MZN",
      });

    if (walletError) throw walletError;
    const wallet = Array.isArray(walletResult) ? walletResult[0] : walletResult;
    if (!wallet?.id || wallet.status !== "active") {
      return json({ error: "wallet_unavailable" }, 409);
    }

    const { data: profile, error: profileError } = await core
      .from("profiles")
      .select("full_name,display_name,primary_phone")
      .eq("user_id", user.id)
      .maybeSingle();

    if (profileError) throw profileError;

    return json({
      ok: true,
      app: { slug: app.slug, name: app.name },
      user: {
        id: user.id,
        displayName: profile?.display_name ?? profile?.full_name ?? user.user_metadata?.full_name ?? null,
      },
      wallet: {
        id: wallet.id,
        currency: wallet.currency_code,
        availableBalanceMinor: wallet.available_balance_minor,
        pendingBalanceMinor: wallet.pending_balance_minor,
        reservedBalanceMinor: wallet.reserved_balance_minor,
        status: wallet.status,
      },
    });
  } catch (error) {
    console.error("deligo-pay-account", error);
    return json({ error: "account_initialization_failed" }, 500);
  }
});
