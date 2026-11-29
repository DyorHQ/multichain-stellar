// email-account-check's request and reply, apart from the network and the database so they can be tested.

const HEX64 = /^[0-9a-f]{64}$/;
export const MAX_BODY = 512;

export const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

export function json(body: unknown, status = 200, extra: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...cors, "Content-Type": "application/json", "Cache-Control": "no-store", ...extra },
  });
}

// e from the request body: { "e": <64 lowercase hex> } and nothing longer than MAX_BODY; null when malformed.
export function parseE(text: string): string | null {
  if (text.length > MAX_BODY) return null;
  let body: unknown;
  try { body = JSON.parse(text); } catch { return null; }
  if (!body || typeof body !== "object" || Array.isArray(body)) return null;
  const e = (body as { e?: unknown }).e;
  return typeof e === "string" && HEX64.test(e) ? e : null;
}

// The database's answer (email_account_known, migration 34) as the reply the app reads:
//   { older: bool }                         -> 200 { older }
//   { retryAfter, limit }                   -> 429 { error, retryAfter, limit: "email" | "network" | "global" }
//   anything else, or the call failing      -> 503 (the app then sends the code, as before this check)
export function reply(data: unknown, failed: boolean): Response {
  if (failed || !data || typeof data !== "object") return json({ error: "temporarily unavailable" }, 503);
  const result = data as { older?: unknown; retryAfter?: unknown; limit?: unknown };
  if (typeof result.retryAfter === "number" && Number.isFinite(result.retryAfter)) {
    const retryAfter = Math.min(86_400, Math.max(1, Math.ceil(result.retryAfter)));
    const limit = result.limit === "subject" ? "email" : result.limit === "network" || result.limit === "global" ? result.limit : undefined;
    return json({ error: "too many attempts", retryAfter, ...(limit ? { limit } : {}) }, 429, { "Retry-After": String(retryAfter) });
  }
  if (typeof result.older !== "boolean") return json({ error: "temporarily unavailable" }, 503);
  return json({ older: result.older });
}
