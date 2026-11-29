// email-account-check: before Continue with email sends a one-time code, the Stellar app asks whether the address
// already has an older email-and-password account, so it can point the person to that account (More options › Email
// and password) instead of quietly making a new, empty one (the owner's decision, 2026-11-22).
//
// The app sends only e = SHA256("dyorhq/email-pepper/v1/email:" + normalized email), the hash email-pepper already
// receives, never the address. The database compares it with the same hash of each email in email_accounts (migration
// 34, email_account_known, service role only) after edge_rate_gate's budgets for scope 'email-account-check': 5 per e
// per 15 minutes, 10 per client network per 15 minutes and 30 per day (an IPv4 address or an IPv6 /48: this budget
// exists to stop one party rotating addresses), and 2,000 per day overall. Refused calls count nothing.
//
// What it reveals: for an email someone already has, whether it is bound to an older email-and-password account — yes
// or no, nothing about code-only accounts, wallets or balances. Nothing about the request is logged; the network is
// stored only as edge_rate_events' salted HMAC.
//
// The app treats anything but a 200 within 3 seconds (a 429, a 503, a timeout, no connection) as "unknown" and sends
// the code as it did before this check, so the app works before this function and migration 34 are deployed.
//
// Deploy (the owner's):  apply migration 34, then  supabase functions deploy email-account-check --no-verify-jwt
//          (called before sign-in, so there is no session). SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY are auto-injected.
//
//   POST { e: <64 lowercase hex> }
//     200 { older: true | false }
//     400 malformed input
//     429 { error: "too many attempts", retryAfter: <seconds>, limit: "email" | "network" | "global" }
//     503 temporarily unavailable
import { createClient } from "npm:@supabase/supabase-js@2";
import { clientNet } from "../_shared/net.ts";
import { cors, json, MAX_BODY, parseE, reply } from "./check.ts";

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "method not allowed" }, 405);

  const url = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !serviceKey) return json({ error: "server not configured" }, 500);

  let text: string;
  try { text = await req.text(); } catch { return json({ error: "expected { e }" }, 400); }
  const e = text.length > MAX_BODY ? null : parseE(text);
  if (e === null) return json({ error: "e must be 64 lowercase hex characters" }, 400);

  const db = createClient(url, serviceKey, { auth: { persistSession: false, autoRefreshToken: false } });
  try {
    const { data, error } = await db.rpc("email_account_known", { p_e: e, p_ip: clientNet(req, 48) });
    return reply(data, Boolean(error));
  } catch {
    return reply(null, true);
  }
});
