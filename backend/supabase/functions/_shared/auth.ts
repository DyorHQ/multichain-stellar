// Sign-in for Lite: the phone signs a single-use challenge with its Stellar key (SEP-53 message signing), the API
// checks the signature and the tester allowlist, then issues a short-lived HS256 access JWT and a refresh token that
// renews it without asking the user again (docs/DESIGN-stellar-parity.md §5.9, §6.18). No password, no key ever leaves
// the phone. Where invites are required (mainnet), a first sign-in binds the address to a single-use invite code; on
// testnet it registers the address as a tester, still revocable.
import { Keypair, StrKey } from "@stellar/stellar-sdk";
import type postgres from "postgres";
import type { AuthResult } from "./contract.ts";
import { sql, tableExists } from "./db.ts";
import { env } from "./env.ts";
import { ApiError, bad, errorText, forbidden, unauthorized } from "./http.ts";

const enc = new TextEncoder();
const NONCE_TTL_MS = 5 * 60_000;
export const SEP53_PREFIX = "Stellar Signed Message:\n";
/** A refresh token: "lrt_" and 32 random bytes in base64url. */
const REFRESH_TOKEN = /^lrt_[A-Za-z0-9_-]{43}$/;

function b64url(bytes: Uint8Array): string {
  return btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function b64urlDecode(s: string): Uint8Array {
  const pad = s.length % 4 === 0 ? "" : "=".repeat(4 - (s.length % 4));
  const bin = atob(s.replace(/-/g, "+").replace(/_/g, "/") + pad);
  return Uint8Array.from(bin, (c) => c.charCodeAt(0));
}

export async function sha256(data: Uint8Array | string): Promise<Uint8Array> {
  const bytes = typeof data === "string" ? enc.encode(data) : data;
  return new Uint8Array(await crypto.subtle.digest("SHA-256", bytes as BufferSource));
}

export function hex(bytes: Uint8Array): string {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

export function assertAccountId(address: unknown): string {
  if (typeof address !== "string" || !StrKey.isValidEd25519PublicKey(address)) {
    throw bad("bad_address", "That isn't a Stellar account address (G…).");
  }
  return address;
}

/** The exact text the phone signs. Names the product, network, address and nonce so a signature can't be reused
 *  anywhere else. */
export function challengeMessage(network: string, address: string, nonce: string, issuedAt: string): string {
  return `DyorHQ Lite sign-in\nNetwork: ${network}\nAddress: ${address}\nNonce: ${nonce}\nIssued: ${issuedAt}`;
}

/** SEP-53: ed25519 over sha256("Stellar Signed Message:\n" + message). */
export async function verifySep53(address: string, message: string, signatureB64: string): Promise<boolean> {
  let sig: Uint8Array;
  try {
    sig = Uint8Array.from(atob(signatureB64), (c) => c.charCodeAt(0));
  } catch {
    return false;
  }
  if (sig.length !== 64) return false;
  const digest = await sha256(SEP53_PREFIX + message);
  return Keypair.fromPublicKey(address).verify(digest as any, sig as any);
}

export async function createChallenge(address: string): Promise<{ nonce: string; message: string; expiresAt: string }> {
  assertAccountId(address);
  const nonce = b64url(crypto.getRandomValues(new Uint8Array(24)));
  const issuedAt = new Date().toISOString();
  const message = challengeMessage(env.network.name, address, nonce, issuedAt);
  const expiresAt = new Date(Date.now() + NONCE_TTL_MS);
  // A new challenge first drops the address's challenges that can't sign in any more: used, or past their 5 minutes
  // (NONCE_TTL_MS). Every unused one still within its 5 minutes stays and still signs in, however long ago it was
  // issued: addresses are public and anyone may ask for a challenge for any of them, so a request for the same address
  // never ends a sign-in under way (a slow passkey or wallet prompt included). How many an address holds at a time is
  // bounded by the sign-in limits (the `auth` rate class, per IP and over every caller), each living 5 minutes; the
  // hourly housekeeping (lite-indexer/jobs/housekeeping.ts) drops the used and expired ones of every address.
  await sql()`
    delete from lite.auth_nonces
     where address = ${address} and (used_at is not null or expires_at < now())`;
  await sql()`insert into lite.auth_nonces (nonce, address, message, expires_at) values (${nonce}, ${address}, ${message}, ${expiresAt})`;
  return { nonce, message, expiresAt: expiresAt.toISOString() };
}

export interface VerifyInput {
  address: string;
  nonce: string;
  signature: string;
  inviteCode?: string;
}

/** A sign-in: an access token, and a refresh token that starts a new family. Before migration 12 has created
 *  lite.auth_refresh (hosted applies migrations by hand), the answer has no refresh token, as before. */
export async function verifyChallenge(input: VerifyInput): Promise<AuthResult> {
  const address = assertAccountId(input.address);
  if (typeof input.nonce !== "string" || typeof input.signature !== "string") throw bad("bad_arg", "nonce and signature are required.");
  // Consume the nonce first: whatever happens next, it can't be tried again.
  const rows = await sql()`
    update lite.auth_nonces set used_at = now()
     where nonce = ${input.nonce} and address = ${address} and used_at is null and expires_at > now()
    returning message`;
  if (rows.length === 0) throw unauthorized("That sign-in expired or was already used. Try again.");
  if (!(await verifySep53(address, rows[0].message as string, input.signature))) throw unauthorized("The signature doesn't match this address.");

  const tester = await ensureTester(address, input.inviteCode);
  if (!(await tableExists("lite.auth_refresh"))) return { ...(await accessToken(address)), tester };
  // The family is stored before the access token that names it is signed, so no token names a session that was never
  // stored.
  const family = crypto.randomUUID();
  const refresh = await newRefreshToken();
  await sql()`
    insert into lite.auth_refresh (family, address, token_hash, expires_at)
    values (${family}, ${address}, ${refresh.hash}, ${refresh.expiresAt})`;
  return { ...(await accessToken(address, family)), tester, refreshToken: refresh.token, refreshExpiresAt: refresh.expiresAt.toISOString() };
}

async function ensureTester(address: string, inviteCode: unknown): Promise<{ address: string; label: string | null }> {
  const existing = await sql()`select address, label, revoked_at from lite.testers where address = ${address}`;
  if (existing.length > 0) {
    if (existing[0].revoked_at) throw forbidden("access_revoked", "Access to Stellar was turned off for this account.");
    return { address, label: (existing[0].label as string) ?? null };
  }
  if (!inviteCode) {
    if (env.inviteRequired) throw forbidden("not_invited", "DyorHQ on Stellar is invite-only while we test it. Enter your invite code.");
    // No invite gate (testnet): the first sign-in registers the address, which can be revoked like any tester.
    await sql()`insert into lite.testers (address) values (${address}) on conflict (address) do nothing`;
    return { address, label: null };
  }
  // A code that is given is checked and used, invite gate or not.
  if (typeof inviteCode !== "string") throw forbidden("bad_invite", "That code isn't valid, has expired or was already used.");
  const codeHash = hex(await sha256(inviteCode.trim().toUpperCase()));
  return await sql().begin(async (tx) => {
    const inv = await tx`
      update lite.invites set uses = uses + 1
       where code_hash = ${codeHash} and uses < max_uses and expires_at > now()
      returning id, label`;
    if (inv.length === 0) throw forbidden("bad_invite", "That code isn't valid, has expired or was already used.");
    await tx`insert into lite.testers (address, invite_id, label) values (${address}, ${inv[0].id}, ${inv[0].label})`;
    return { address, label: inv[0].label as string };
  });
}

// ------------------------------------------------------------------------------------------------ refresh tokens

export interface RefreshInput {
  address: string;
  refreshToken: string;
}

const refreshInvalid = () => new ApiError(401, "refresh_invalid", "This session can't be renewed. Sign in again.");

/** A new refresh token, what is stored of it (its SHA-256, hex) and when it expires. */
async function newRefreshToken(): Promise<{ token: string; hash: string; expiresAt: Date }> {
  const token = `lrt_${b64url(crypto.getRandomValues(new Uint8Array(32)))}`;
  return { token, hash: hex(await sha256(token)), expiresAt: new Date(Date.now() + env.refreshTtlS * 1000) };
}

/** The stored form of a presented refresh token, or null when it can't be one. */
async function refreshHash(token: unknown): Promise<string | null> {
  return typeof token === "string" && REFRESH_TOKEN.test(token) ? hex(await sha256(token)) : null;
}

/** Revokes every row of `family` not revoked yet: the rows this statement sees. A successor that a renewal of the
 *  family still in flight inserts after the statement has chosen its rows is not among them; refreshSession refuses it,
 *  and revokes it then, the first time it is presented. */
function revokeFamily(q: postgres.Sql, family: string) {
  return q`update lite.auth_refresh set revoked_at = now() where family = ${family} and revoked_at is null`;
}

/** auth/refresh (§6.18): spends a refresh token and answers as a sign-in does, with its successor in the same family. A
 *  token spent before revokes its family (401 refresh_reused: a copy is in use elsewhere); one unknown, expired or
 *  revoked is refused (401 refresh_invalid) and revokes nothing; so is one whose family has any row revoked, the rule
 *  requireUser applies to the family's access tokens, and the rest of that family is revoked then: its session was
 *  ended (sign-out, a reused token) while a renewal of it was in flight, and this is the successor that renewal
 *  inserted after the revoking statement chose its rows. A tester who was turned off gets 403 access_revoked, and the
 *  family goes; for such a successor too, since requireUser also answers a turned-off tester before an ended session.
 *
 *  What that guarantees, every statement at Postgres's default READ COMMITTED level, with the revoke (one UPDATE) and
 *  the renewal (the spend's UPDATE, then its INSERT) in transactions of their own. A renewal in flight when the revoke
 *  runs holds the lock on the row it spent, so the revoke waits for it to commit and then revokes that row as well; the
 *  successor it inserted is newer than the revoke's snapshot and stays unrevoked. Once the revoke has committed, the
 *  family has a revoked row, and every spend that starts after that sees it and is refused, whichever of the family's
 *  tokens it presents: the successor can't be renewed, and presenting it revokes it. Only a spend that had already
 *  started (another renewal in flight) gets through, and its own successor is refused the same way. The revoked rows
 *  stay while any row of the family is unrevoked and not yet a week past its expiry (deleteExpiredRefresh), so a spend
 *  of any of the family's tokens, its transaction begun before that token expired, still finds them, and every access
 *  token of the family is refused (requireUser) for as long as any of its tokens could still be renewed. The row the
 *  in-flight renewal spent could still be spent then, so it is kept at least a week past that renewal, longer than the
 *  access tokens it handed out last: an hour (env.jwtTtlS), unless a testnet's LITE_JWT_TTL_S sets more than a week. */
export async function refreshSession(input: RefreshInput): Promise<AuthResult> {
  const address = assertAccountId(input.address);
  const hash = await refreshHash(input.refreshToken);
  // Before migration 12 no sign-in handed out a refresh token, so none can be valid.
  if (!hash || !(await tableExists("lite.auth_refresh"))) throw refreshInvalid();
  const next = await newRefreshToken();
  // One transaction spends, checks and replaces the token. A refusal returns rather than throws, so that a family it
  // revokes stays revoked. The spend takes only a token whose family has no row revoked (a lookup on the family's
  // index, inside the same statement), so a renewal sends no statement for that; only a refusal asks which case it was.
  const outcome = await sql().begin(async (tx) => {
    const spent = await tx`
      update lite.auth_refresh set used_at = now()
       where token_hash = ${hash} and address = ${address} and used_at is null and revoked_at is null and expires_at > now()
         and not exists (select 1 from lite.auth_refresh f
                          where f.family = auth_refresh.family and f.revoked_at is not null)
      returning id, family`;
    if (spent.length === 0) {
      const seen = await tx`
        select family, used_at, revoked_at is null and expires_at > now() as usable
          from lite.auth_refresh where token_hash = ${hash} and address = ${address}`;
      if (seen.length === 0) return "invalid";
      if (seen[0].used_at) {
        await revokeFamily(tx, seen[0].family as string);
        return "reused";
      }
      // Expired or revoked: refused, and nothing else changes.
      if (!seen[0].usable) return "invalid";
      // Unspent, unrevoked and unexpired, so refused only for a revoked row of its family: the session has ended, and
      // this token, left over from a renewal in flight at that moment, ends now with whatever else of it is left. A
      // tester turned off still hears that first (403), as from a spend that succeeds below and from requireUser: the
      // same statement as below, sent only on this rare refusal.
      await revokeFamily(tx, seen[0].family as string);
      const allowed = await tx`select label from lite.testers where address = ${address} and revoked_at is null`;
      return allowed.length === 0 ? "revoked" : "invalid";
    }
    const family = spent[0].family as string;
    const tester = await tx`select label from lite.testers where address = ${address} and revoked_at is null`;
    if (tester.length === 0) {
      await revokeFamily(tx, family);
      return "revoked";
    }
    const [successor] = await tx`
      insert into lite.auth_refresh (family, address, token_hash, expires_at)
      values (${family}, ${address}, ${next.hash}, ${next.expiresAt})
      returning id`;
    await tx`update lite.auth_refresh set replaced_by = ${successor.id} where id = ${spent[0].id}`;
    return { label: (tester[0].label as string) ?? null, family };
  });
  if (outcome === "invalid") throw refreshInvalid();
  if (outcome === "reused") throw new ApiError(401, "refresh_reused", "This session was already renewed, so it was ended. Sign in again.");
  if (outcome === "revoked") throw forbidden("access_revoked", "Access to Stellar was turned off for this account.");
  await dropExpired();
  return {
    // A renewal stays in its session: the new access token names the same family.
    ...(await accessToken(address, outcome.family)),
    tester: { address, label: outcome.label },
    refreshToken: next.token,
    refreshExpiresAt: next.expiresAt.toISOString(),
  };
}

/** auth/signout: revokes the family of `refreshToken`. A token that is unknown, malformed or revoked already changes
 *  nothing, and the caller can't tell; nor can it before migration 12, when no family exists. */
export async function revokeSession(refreshToken: unknown): Promise<void> {
  const hash = await refreshHash(refreshToken);
  if (!hash || !(await tableExists("lite.auth_refresh"))) return;
  await sql()`
    update lite.auth_refresh set revoked_at = now()
     where family = (select family from lite.auth_refresh where token_hash = ${hash}) and revoked_at is null`;
}

/** One delete of at most `limit` refresh tokens that nothing needs any more: the one statement both cleanups send, a
 *  refresh's (dropExpired, 500) and the hourly housekeeping's (lite-indexer/jobs/housekeeping.ts, BATCH), so the two
 *  keep one rule. A row goes a week after it expired; the week keeps a late reuse of a spent token recognisable. A
 *  revoked row stays longer, as long as its family still has an unrevoked row that isn't a week past its expiry yet: a
 *  family's revoked rows go no sooner than its unrevoked ones. They are what ends its session: while any of them is
 *  here, requireUser refuses the family's access tokens and refreshSession its refresh tokens. Without them, a token
 *  that a renewal in flight left unrevoked when the session ended could renew again, and its access tokens would pass.
 *  The hold lasts a week past that token's expiry rather than ending at it because each statement judges expiry by its
 *  own transaction's start (now()): a spend whose transaction began just before the token expired takes its snapshot a
 *  round trip later, and a cleanup that began just after the expiry and committed in between would otherwise have
 *  deleted the revoked rows, so the token would renew into a family that reads as live. A week is far longer than any
 *  refresh's transaction lasts. Such a family's revoked rows go once each of its rows is revoked (presenting the
 *  leftover token revokes it) or a week past its expiry; a family with nothing revoked, or ended as a whole, loses each
 *  row a week after its own expiry. Cheap for a family of many rows: the rows past the week are found on the expiry
 *  index, and the families that may lose revoked rows once per delete, from the revoked rows among them, each family
 *  looked at once on its index rather than once for each of its rows. */
export function deleteExpiredRefresh(limit: number) {
  return sql()`
    with settled as (
      select e.family
        from (select distinct family from lite.auth_refresh
               where expires_at < now() - interval '7 days' and revoked_at is not null) e
       where not exists (select 1 from lite.auth_refresh f
                          where f.family = e.family and f.revoked_at is null and f.expires_at >= now() - interval '7 days'))
    delete from lite.auth_refresh
     where id in (select id from lite.auth_refresh
                   where expires_at < now() - interval '7 days'
                     and (revoked_at is null or family in (select family from settled))
                   limit ${limit})`;
}

/** Opportunistic cleanup after a refresh: at most 500 refresh tokens (deleteExpiredRefresh). */
async function dropExpired(): Promise<void> {
  try {
    await deleteExpiredRefresh(500);
  } catch (err) {
    console.warn("auth_refresh: cleanup failed", errorText(err, 120));
  }
}

// ------------------------------------------------------------------------------------------------ JWT (HS256)

let hmacKey: CryptoKey | null = null;

/** The HMAC key under LITE_JWT_SECRET, read once per instance. env.jwtSecret refuses one under 32 characters, and the
 *  API refuses to start without one that long (checkEnv), so a short key is never used. */
async function key(): Promise<CryptoKey> {
  if (!hmacKey) {
    hmacKey = await crypto.subtle.importKey("raw", enc.encode(env.jwtSecret), { name: "HMAC", hash: "SHA-256" }, false, ["sign", "verify"]);
  }
  return hmacKey;
}

export async function signJwt(claims: Record<string, unknown>): Promise<string> {
  const header = b64url(enc.encode(JSON.stringify({ alg: "HS256", typ: "JWT" })));
  const body = b64url(enc.encode(JSON.stringify(claims)));
  const sig = new Uint8Array(await crypto.subtle.sign("HMAC", await key(), enc.encode(`${header}.${body}`)));
  return `${header}.${body}.${b64url(sig)}`;
}

/** The issuer and audience every access token carries; verifyJwt accepts no other. */
const ISSUER = "dyorhq-lite";

/** An access token for `address`, valid for env.jwtTtlS (an hour). `sid` is the session it belongs to: the refresh
 *  family its sign-in started, which every renewal keeps. Ending that family (sign-out, a reused refresh token, a tester
 *  turned off at renewal) ends the token at once too (requireUser). Without lite.auth_refresh there is no family, and
 *  the token carries no sid. */
async function accessToken(address: string, sid?: string): Promise<{ token: string; expiresAt: string }> {
  const iat = Math.floor(Date.now() / 1000);
  const exp = iat + env.jwtTtlS;
  const token = await signJwt({ sub: address, net: env.network.name, aud: ISSUER, iss: ISSUER, exp, iat, ...(sid ? { sid } : {}) });
  return { token, expiresAt: new Date(exp * 1000).toISOString() };
}

/** A JWT segment: base64url (no padding), decoded; null for anything else. */
const B64URL = /^[A-Za-z0-9_-]+$/;
function segment(s: string | undefined): Uint8Array | null {
  if (s === undefined || !B64URL.test(s)) return null;
  try {
    return b64urlDecode(s);
  } catch {
    return null;
  }
}

/** The JSON object `bytes` hold; null for anything else (not UTF-8 JSON, or JSON that is null, an array or a scalar). */
function jsonObject(bytes: Uint8Array | null): Record<string, unknown> | null {
  if (!bytes) return null;
  try {
    const v = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
    return v !== null && typeof v === "object" && !Array.isArray(v) ? v : null;
  } catch {
    return null;
  }
}

/** The claims of an access token this API signed, for this network, and not expired. Anything else is 401
 *  unauthorized, a token that doesn't parse included (a segment that isn't base64url, or JSON that isn't an object):
 *  never another error. */
export async function verifyJwt(token: string): Promise<Record<string, unknown>> {
  const parts = token.split(".");
  if (parts.length !== 3) throw unauthorized();
  const sig = segment(parts[2]);
  if (!sig) throw unauthorized();
  const ok = await crypto.subtle.verify("HMAC", await key(), sig as BufferSource, enc.encode(`${parts[0]}.${parts[1]}`));
  if (!ok) throw unauthorized();
  const header = jsonObject(segment(parts[0]));
  const claims = jsonObject(segment(parts[1]));
  if (!header || !claims || header.alg !== "HS256") throw unauthorized();
  if (typeof claims.exp !== "number" || claims.exp * 1000 < Date.now()) throw unauthorized("Your session expired. Sign in again.");
  if (claims.aud !== ISSUER || claims.iss !== ISSUER || claims.net !== env.network.name) throw unauthorized();
  return claims;
}

/** A check of a bearer token that answers its claims, or throws, as verifyJwt does. */
export type TokenCheck = (token: string) => Promise<Record<string, unknown>>;

/** A session id as accessToken writes it (crypto.randomUUID: lowercase). */
const SESSION_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

/** The signed-in, still-allowlisted address behind a request, whose session hasn't ended. `verify` checks the bearer
 *  token as verifyJwt does (by default it is verifyJwt): lite/routes/auth.ts passes one that keeps verifyJwt's answer
 *  for the request, so the guard's look at the token before the session check (tokenSubject) and this check verify its
 *  signature once between them. */
export async function requireUser(req: Request, verify: TokenCheck = verifyJwt): Promise<string> {
  const auth = req.headers.get("authorization") ?? "";
  const m = auth.match(/^Bearer (.+)$/);
  if (!m) throw unauthorized("Sign in on Stellar to continue.");
  const claims = await verify(m[1]);
  const address = assertAccountId(claims.sub);
  // A session id is checked for its shape before any statement sees it: Postgres would refuse a uuid parameter that
  // isn't one with an error of its own (a 500), not an answer.
  const sid = claims.sid;
  if (sid !== undefined && (typeof sid !== "string" || !SESSION_ID.test(sid))) throw unauthorized();
  // Revocation takes effect at once, not at token expiry.
  const rows = await sql()`select 1 from lite.testers where address = ${address} and revoked_at is null`;
  if (rows.length === 0) {
    // No tester row at all: the token was signed before this database lost its records (a local stack's database
    // rebuilt while its env file, and so its signing secret, stayed). 401, so the phone signs in again, which registers
    // it where sign-in may. Only a tester whose access was turned off is refused for good. A token another backend
    // signed never gets this far: a local stack signs with a secret of its own, never the hosted one
    // (backend/scripts/local/make-local-env.ts makes it, and local-stack.sh starts no stack from an env file that still
    // holds a copy), so verifyJwt refuses it.
    const known = await sql()`select 1 from lite.testers where address = ${address}`;
    if (known.length === 0) throw unauthorized("Sign in on Stellar to continue.");
    throw new ApiError(403, "access_revoked", "Access to Stellar was turned off for this account.");
  }
  // Ending a session (sign-out, a reused refresh token, a tester turned off at renewal) ends its access tokens at once
  // too: a token names its refresh family (sid), and a family with any of its rows revoked is 401 unauthorized, so the
  // phone renews or signs in again. Any row, not every row: revokeSession and revokeFamily are the only statements
  // that set revoked_at, and both revoke the whole family, but a renewal of that family still in flight when one runs
  // can insert its successor after the statement has chosen its rows. That successor is left unrevoked, so "some row
  // still unrevoked" would read the family as live and keep the renewal's access tokens working after sign-out; "no
  // row revoked" does not. The rest of the session follows the same rule, so it stays ended: refreshSession refuses
  // any token of a family with a revoked row, the leftover successor included, and revokes it when it is presented;
  // and the cleanup (deleteExpiredRefresh) keeps a family's revoked rows while any of its rows is unrevoked and not yet
  // a week past its expiry, so they are still here for as long as any token of the family could be renewed, and a week
  // past the expiry of the row the in-flight renewal spent. That outlasts every access token the renewal handed out
  // (an hour, env.jwtTtlS) unless a testnet's LITE_JWT_TTL_S sets more than a week. Without that, the revoked rows
  // would go a week after their own expiry and the family would read as live again for a leftover token renewed
  // meanwhile. A family this database doesn't hold for this address (a token signed before this database was rebuilt)
  // has no rows, bool_and gives null, and it signs in again here. This comes after the tester check, so a tester whose
  // access was turned off still gets 403, which the phone shows, rather than a 401 it would renew on (refreshSession
  // answers such a tester first too). It is one lookup on the family's index, for tokens that carry a sid; only a
  // sign-in with lite.auth_refresh in place issues one, so the table is there. The other way to end an access token
  // sooner, a shorter lifetime, was not taken: the phone renews 10 minutes before a token expires, or half-way through
  // one that lasts less than 20 (LiteSession.lead), so a quarter-hour token would be renewed every 7½ minutes instead
  // of every 50, multiplying refresh traffic, and any lifetime still leaves a token working for a while after
  // sign-out. A token without a sid (issued before sessions were named in it) is accepted until it expires, within its
  // lifetime (an hour).
  if (sid !== undefined) {
    const family = await sql()`select bool_and(revoked_at is null) as live from lite.auth_refresh where family = ${sid} and address = ${address}`;
    if (family[0]?.live !== true) throw unauthorized("This session has ended. Sign in again.");
  }
  return address;
}
