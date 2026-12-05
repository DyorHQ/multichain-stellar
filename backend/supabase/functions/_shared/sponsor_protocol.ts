// What the API and the sponsor signing service (backend/sponsor-signer) say to each other (DyorHQ on Stellar, plan
// step 2). On mainnet the sponsor's hot key lives in that service, outside Supabase; the API asks it to sign one of the
// three things DyorHQ pays for, and it signs only those, within its own limits:
//   - activate: an account's setup, the sponsor's own transaction (it creates the account with 0 XLM and pays its
//     reserves and its USDC trustline's), already signed by the user. The answer is that transaction with the
//     sponsor's signature added.
//   - setup_trustline: the setup trustline of an account that exists without it, the user's transaction (own fee 0)
//     with the sponsor's sponsoring operation in it, already signed by the user. The answer is the sponsor's fee-bump of
//     it, the inner transaction carrying the sponsor's signature too.
//   - starter: the account's one starter swap into XLM, the user's transaction (own fee 0), already signed by the user.
//     The answer is the sponsor's fee-bump of it.
// A request is one JSON body, sent once, with two headers: the moment it was made (Unix seconds) and the HMAC-SHA256,
// hex, of `<moment>.<body>` under the secret the two share (SPONSOR_SIGNER_TOKEN). The service refuses a request whose
// moment is more than SKEW_S away from its own clock, so a copied request stops working within a minute; signing the
// same transaction twice gives the same signature, so a replay inside that minute gains nothing.
//
// No Stellar SDK here: the service and the API each read the envelopes with their own copy of the same pinned SDK.

export const SIGN_PATH = "/v1/sign";
export const HEALTH_PATH = "/v1/health";
export const TIMESTAMP_HEADER = "x-dyorhq-timestamp";
export const SIGNATURE_HEADER = "x-dyorhq-signature";
/** How far a request's moment may be from the service's clock, either way. */
export const SKEW_S = 60;
/** The most a request body may hold: the largest envelope DyorHQ asks it to sign is a few KB. */
export const MAX_BODY_BYTES = 64 * 1024;

export const SIGN_KINDS = ["activate", "setup_trustline", "starter"] as const;
export type SignKind = typeof SIGN_KINDS[number];

export interface SignRequest {
  /** The network the API runs on; the service refuses any but its own. */
  network: "testnet" | "mainnet";
  kind: SignKind;
  /** The transaction to sign or fee-bump, base64 XDR, as the user signed it. */
  envelope: string;
  /** setup_trustline and starter: the fee-bump's bid per operation, in stroops (decimal). */
  feeRate?: string;
  /** The most the transaction that reaches the network may declare, in stroops (decimal). */
  maxFee: string;
  /** The user's account (the account set up, or the swap's). */
  user: string;
  /** The plan and step it belongs to, and the sponsorship the API reserved for it (lite.sponsorships), so the service
   *  can find both in the database before it signs. */
  planId: string;
  stepId: string;
  sponsorship: string;
}

export interface SignResponse {
  /** The signed transaction (activate) or the signed fee-bump (setup_trustline, starter), base64 XDR. */
  envelope: string;
}

export interface SignRefusal {
  error: string;
  message: string;
}

const encoder = new TextEncoder();

function hex(bytes: ArrayBuffer): string {
  return [...new Uint8Array(bytes)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

async function hmacKey(token: string): Promise<CryptoKey> {
  return await crypto.subtle.importKey("raw", encoder.encode(token), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
}

/** The signature header for `body` sent at `timestamp` (Unix seconds). */
export async function requestSignature(token: string, timestamp: number, body: string): Promise<string> {
  return hex(await crypto.subtle.sign("HMAC", await hmacKey(token), encoder.encode(`${timestamp}.${body}`)));
}

/** Compares two strings in time that depends only on their lengths. */
export function sameText(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

/** Whether a request's headers prove it came from the API, now: its moment within SKEW_S of `nowS` and its signature
 *  the HMAC of that moment and `body` under `token`. */
export async function requestIsSigned(token: string, timestampHeader: string | null, signatureHeader: string | null, body: string, nowS: number): Promise<boolean> {
  if (!timestampHeader || !signatureHeader || !/^\d{1,12}$/.test(timestampHeader) || !/^[0-9a-f]{64}$/.test(signatureHeader)) return false;
  const timestamp = Number(timestampHeader);
  if (Math.abs(nowS - timestamp) > SKEW_S) return false;
  return sameText(await requestSignature(token, timestamp, body), signatureHeader);
}
