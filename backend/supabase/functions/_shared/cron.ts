// Signed calls to lite-indexer: how the cron job (migration 20261011000002) and the local stack's loop
// (backend/scripts/local/indexer-loop.ts) call it, and how the indexer checks a call (lite-indexer/index.ts handle).
//
// A call carries the moment it was made, x-cron-at (unix seconds, in decimal), and x-cron-signature, the HMAC-SHA256 of
// "lite-indexer:" followed by that moment under the cron secret (LITE_CRON_SECRET, the same value as the Vault secret
// lite_cron_secret), in lowercase hex. The secret itself is never sent. The indexer accepts a call whose moment is at
// most CRON_MAX_AGE_S behind its own clock and at most CRON_MAX_AHEAD_S ahead of it, signed under its secret; it then
// answers each moment once (lite.indexer_calls, migration 20261121000019). The signature is checked with WebCrypto's
// verify, which compares in constant time, never as a string.
//
// The cron job signs in SQL with pgcrypto: encode(extensions.hmac('lite-indexer:' || at, secret, 'sha256'), 'hex'),
// the same message and the same hex, which backend/tests/sql/indexer_cron_test.sql and
// backend/tests/unit/indexer_auth.test.ts both pin with one vector.
//
// This file imports nothing: the local loop imports it under --no-config with --allow-env=LITE_CRON_SECRET only.

export const CRON_AT_HEADER = "x-cron-at";
export const CRON_SIGNATURE_HEADER = "x-cron-signature";
/** How far behind the indexer's clock a call's moment may be: the pg_net worker sends a queued call within seconds,
 *  and a call later than this is refused (the next minute's call runs instead). */
export const CRON_MAX_AGE_S = 120;
/** How far ahead of the indexer's clock a call's moment may be: the database's and the indexer's clocks differ by a
 *  little. */
export const CRON_MAX_AHEAD_S = 30;

/** A moment in unix seconds: 10 or 11 digits, no leading zero. */
const AT = /^[1-9][0-9]{9,10}$/;
/** HMAC-SHA256 in lowercase hex. */
const SIGNATURE = /^[0-9a-f]{64}$/;

const enc = new TextEncoder();

/** The key for the last secret used, imported once (the indexer and the loop each use one secret). */
let cached: { secret: string; key: Promise<CryptoKey> } | null = null;

function keyFor(secret: string): Promise<CryptoKey> {
  if (!cached || cached.secret !== secret) {
    const key = crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign", "verify"]);
    cached = { secret, key };
  }
  return cached.key;
}

/** What a call made at `at` signs. */
function message(at: number): Uint8Array<ArrayBuffer> {
  return enc.encode(`lite-indexer:${at}`);
}

function hexBytes(hex: string): Uint8Array<ArrayBuffer> {
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(hex.slice(2 * i, 2 * i + 2), 16);
  return out;
}

/** The signature of a call made at `at` (unix seconds) under `secret`, in lowercase hex. */
export async function cronSignature(secret: string, at: number): Promise<string> {
  if (!secret) throw new Error("the cron secret is empty: nothing to sign with");
  const mac = new Uint8Array(await crypto.subtle.sign("HMAC", await keyFor(secret), message(at)));
  return Array.from(mac, (b) => b.toString(16).padStart(2, "0")).join("");
}

/** The headers of a call made now: its moment and that moment's signature under `secret`. */
export async function cronHeaders(secret: string, nowMs: number = Date.now()): Promise<Record<string, string>> {
  const at = Math.floor(nowMs / 1000);
  return { [CRON_AT_HEADER]: String(at), [CRON_SIGNATURE_HEADER]: await cronSignature(secret, at) };
}

/** The moment a call was signed for, when its headers carry one inside the window around `nowMs` and its signature under
 *  `secret`; null otherwise, and always null for an empty secret. The format and the window are checked first, so only
 *  a well-formed call in time reaches the HMAC, which WebCrypto compares in constant time. */
export async function verifyCronCall(headers: Headers, secret: string, nowMs: number): Promise<number | null> {
  if (!secret) return null;
  const atText = headers.get(CRON_AT_HEADER) ?? "";
  const signature = headers.get(CRON_SIGNATURE_HEADER) ?? "";
  if (!AT.test(atText) || !SIGNATURE.test(signature)) return null;
  const at = Number(atText);
  const now = Math.floor(nowMs / 1000);
  if (at < now - CRON_MAX_AGE_S || at > now + CRON_MAX_AHEAD_S) return null;
  const ok = await crypto.subtle.verify("HMAC", await keyFor(secret), hexBytes(signature) as BufferSource, message(at));
  return ok ? at : null;
}
