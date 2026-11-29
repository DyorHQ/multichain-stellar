// Request limits shared by every instance of the lite function (docs/DESIGN-stellar-parity.md §6.18; API-lite.md
// "Limits"). Each request is counted, per UTC minute, in Postgres (lite.rate_counts, through lite.take_rates; migration
// 20261121000017), so a limit holds however many isolates serve the API and however short-lived each is:
// - per IP: the caller's address as clientIp gives it, grouped by ipBucket (an IPv6 caller by its /64);
// - per account: the signed-in address;
// - and, for the routes that cost DyorHQ an RPC simulation, a build, an upload or a public write, one ceiling per class
//   over every caller together (LITE_RATE_*_GLOBAL), so rotating IPs or accounts can't add up to unbounded work. A v2
//   launch's live state (GET /v1/launches/:token/state) has two classes of its own with only that ceiling, `state` for
//   signed-in requests and `state_public` for the rest, counted by its handler and only for the requests that
//   simulate (up to 11 simulations each, each of which can reach the RPC twice when it holds past 2 s: stellar.ts
//   hedged): callers behind one shared IP keep the page, and anonymous requests can't use up signed-in users' share.
//   Five more reads, when they reach the RPC or Horizon for their answer (GET /v1/assets, holdings, account,
//   earn/positions and launchpad/me), share two more such classes, `live` with a session and `live_public` without
//   one, counted the same way by their handlers (liveCount): once a request, just before its first read that reaches
//   the chain, and never for an answer given from what the API kept. The other GET routes that read the chain
//   (portfolio's Earn positions, an owner's launch page, recipient checks, transaction status, on-chain activity) have
//   no ceiling over every caller: they count in their base class alone. Public profiles' batched read
//   (GET /v1/profiles) has one more such class, `profile_read`, counted by its handler before it reads the database,
//   and without a token a per-IP class of its own besides, `profile_read_public`, so one caller can't use up the
//   ceiling everyone shares; the handle availability check (GET /v1/handle/:handle/available) a per-IP class of its
//   own, `handle_check`, counted the same way.
// Over any of them: 429 rate_limited. Every bucket a request counts in goes to the database in one statement: one more
// short statement per request, after the session check's own read of lite.testers on a session route, on the
// isolate's pool of 3 connections (db.ts); a launch-state request that simulates, and a read counted against `live` or
// `live_public`, makes one more for its ceiling. A ceiling's setting is read as the request is counted (takeRates):
// checkEnv refuses a malformed one at start, and one that still can't be read is handled like a counter that can't
// answer, below, never as a 500. The state and state_public ceilings are also read at the start of the launch-state
// handler, before anything is counted (refuseIfClosed): there 0, or a value that can't be read, closes that side of
// the route, every request on it refused, views answered from what was kept included. The live ceilings are read only
// as a request is counted: at 0 they refuse the reads that would reach the chain, never an answer from what was kept.
//
// The database never sees an IP or an address: each key is HMAC-SHA256 under LITE_JWT_SECRET, in hex ("*" for a
// class's ceiling), so rotating that secret starts the per-IP and per-account counts again (and sponsor.ts's per-IP
// daily sponsorship count, keyed the same way). The ceilings over every caller, kept under "*", keep counting through
// the minute, and so do the sponsorship limits counted from lite.sponsorships by kind, address and day (each kind's
// daily count and fees, each address's attempts and daily limits, the sponsor's daily ceiling): no key of theirs comes
// from the secret.
//
// In front of the database, each isolate keeps the same per-caller limits as token buckets of its own, which turn a
// flood from one caller away before it reaches Postgres. On a session route one more bucket of its own comes first,
// before the session check reads lite.testers and the refresh family (takeBeforeSession): 150 a minute per account the
// token names once its signature verifies (a quarter above the session class's 120), or 300 per IP group (the public
// routes' per-IP figure) for a token that doesn't.
//
// When the counter can't answer (the database is down, or the migration isn't applied), the classes marked failClosed
// (sign-in, quotes, plan builds, submits, upload tickets, metadata writes, claims, the launch-state requests that
// simulate, and the asset search, holdings, account, Earn positions and My Launchpad when they would reach the chain:
// every request that spends RPC work, a build, a write or DyorHQ's money; and public profiles' writes, reports, reads
// and handle checks) answer 429 rate_limited, and the rest (other reads, answers from what was kept, blocks, renewal,
// sign-out) go through. So migration 20261121000017 is applied before these functions are deployed: without it,
// signed-in Home and Earn reads, public ones that miss their copy, and asset searches that would read the chain answer
// 429 as sign-in does. A warning names the cause, never an IP or an address,
// at most once a minute per isolate. A ceiling whose setting can't be read is handled the same way, except that a
// request with no failClosed class is still counted in its other buckets, only without that ceiling; and a launch's
// state, whose state or state_public ceiling can't be read, refuses every request on that side, a view answered from
// what was kept included (refuseIfClosed, above), where a counter that can't answer would let that view through.
import { sql } from "./db.ts";
import { env } from "./env.ts";
import { ApiError, errorText, ipBucket, redactUrls } from "./http.ts";

export type RateClass =
  | "public"
  | "view"
  | "session"
  | "auth"
  | "refresh"
  | "signout"
  | "quote"
  | "build"
  | "disperse"
  | "disperse_check"
  | "submit"
  | "upload"
  | "metadata"
  | "activate"
  | "faucet"
  | "state"
  | "state_public"
  | "live"
  | "live_public"
  | "profile"
  | "report"
  | "block"
  | "profile_read"
  | "profile_read_public"
  | "handle_check";

export interface RateLimits {
  /** Requests a minute per IP (ipBucket's group). */
  perIp?: number;
  /** Requests a minute per signed-in account. */
  perAddress?: number;
  /** Requests a minute over every caller together; read when the request is counted (takeRates), so a changed secret
   *  applies, and one that can't be read is handled there; the state classes' also at the start of their handler
   *  (refuseIfClosed). */
  global?: () => number;
  /** Whether the class's routes are refused when the counter, or one of the request's ceilings, can't answer. */
  failClosed: boolean;
}

/** Every class and its limits, a minute at a time. Each request counts in its base class (public, view or session:
 *  lite/index.ts guard) and in its route's own classes (lite/index.ts ROUTE_RATES). Sign-in's challenge and verify
 *  share `auth`. Activation and the faucet ask Friendbot or DyorHQ's sponsor for something: a few taps per account,
 *  more per IP for testers behind one network (the claim's lock and lite.reserve_sponsorship stay the hard limits).
 *  `state` and `state_public` (a v2 launch's live state, with a session and without one) are counted by the route's
 *  handler, not through ROUTE_RATES, and only for a request that simulates (launchpad_v2.ts launchStateV2): each has
 *  only its ceiling over every caller, since each caller is already limited by its base class (view per IP without a
 *  token, session per account with one), and a per-IP limit of its own would take the page from everyone behind one
 *  shared IP. Either one at 0 closes its side of the route, a view answered from what was kept included
 *  (refuseIfClosed). `live` and `live_public` are the same kind of class for five more reads that may reach the RPC
 *  or Horizon (GET /v1/assets, holdings, account, earn/positions, launchpad/me: liveCount), with a
 *  session and without one: only a ceiling over every caller, counted by the route's handler just before its first
 *  read that reaches the chain, never for an answer given from what was kept, so at 0 or full they refuse only the
 *  requests that would read the chain. `metadata` (POST /v1/launches/metadata, which writes a public JSON object and a
 *  row each time) has a ceiling over every caller beside its per-account limit, as upload tickets do.
 *  Public profiles (profiles.ts): `profile` (POST and DELETE /v1/profile: a handle or photo set, or the profile
 *  deleted) and `report` (POST /v1/reports, which also allows at most 20 a UTC day per reporter, counted in Postgres
 *  by its insert) are refused when the counter can't answer; `block` (POST /v1/blocks, DELETE /v1/blocks/:address)
 *  goes through then, since a block is the user's own protection from an account and writes one small row, at most
 *  1,000 per blocker. `profile_read` (GET /v1/profiles, with a session or without one) and `handle_check`
 *  (GET /v1/handle/:handle/available, 30 a minute per IP group, so handles can't be listed by asking one after
 *  another) are counted by their handlers, as `live` is, before the database is read, and refused when the counter
 *  can't answer: `profile_read` has only its ceiling over every caller (LITE_RATE_PROFILE_READ_GLOBAL), each caller
 *  being limited already by its base class; a request without a token also counts in `profile_read_public`, 60 a
 *  minute per IP group (half the view class's 120), so callers without a session, which nothing else ties to one
 *  account, need many IP groups to fill that ceiling, while a person browsing asks a few a minute. */
export const RATE_CLASSES: Record<RateClass, RateLimits> = {
  public: { perIp: 300, failClosed: false },
  view: { perIp: 120, failClosed: false },
  session: { perAddress: 120, failClosed: false },
  auth: { perIp: 20, global: () => env.rateAuthGlobal, failClosed: true },
  refresh: { perIp: 30, failClosed: false },
  signout: { perIp: 20, failClosed: false },
  quote: { perAddress: 60, global: () => env.rateQuoteGlobal, failClosed: true },
  build: { perAddress: 60, global: () => env.rateBuildGlobal, failClosed: true },
  disperse: { perAddress: 20, failClosed: true },
  disperse_check: { perAddress: 30, failClosed: true },
  submit: { perAddress: 20, failClosed: true },
  upload: { perAddress: 10, global: () => env.rateUploadGlobal, failClosed: true },
  metadata: { perAddress: 10, global: () => env.rateMetadataGlobal, failClosed: true },
  activate: { perIp: 30, perAddress: 5, failClosed: true },
  faucet: { perIp: 30, perAddress: 3, failClosed: true },
  state: { global: () => env.rateStateGlobal, failClosed: true },
  state_public: { global: () => env.rateStatePublicGlobal, failClosed: true },
  live: { global: () => env.rateLiveGlobal, failClosed: true },
  live_public: { global: () => env.rateLivePublicGlobal, failClosed: true },
  profile: { perAddress: 10, failClosed: true },
  report: { perAddress: 5, failClosed: true },
  block: { perAddress: 30, failClosed: false },
  profile_read: { global: () => env.rateProfileReadGlobal, failClosed: true },
  profile_read_public: { perIp: 60, failClosed: true },
  handle_check: { perIp: 30, failClosed: true },
};

/** A class's ceiling over every caller: its key in the database. */
export const GLOBAL = "*";

/** One count a request makes: in class `cls`, for `raw` (an IP group or an account, never sent as it is; GLOBAL for the
 *  class's ceiling), at most `limit` a minute. A ceiling's limit is its setting's reader (RateLimits.global), called
 *  only when the request is counted (takeRates). */
export interface Bucket {
  cls: RateClass;
  raw: string;
  limit: number | (() => number);
}

/** A bucket with its limit read. */
type Counted = Bucket & { limit: number };

/** The buckets a request counts in: for each class once, a per-IP bucket (ipBucket of `ip`) when the class has a
 *  per-IP limit, a per-account bucket when it has one and the account is known, and its ceiling when it has one. No
 *  setting is read here: a ceiling carries its reader, so nothing here throws on a malformed one. */
export function bucketsFor(classes: RateClass[], who: { ip: string; address?: string | null }): Bucket[] {
  const out: Bucket[] = [];
  for (const cls of new Set(classes)) {
    const l = RATE_CLASSES[cls];
    if (l.perIp !== undefined) out.push({ cls, raw: `ip:${ipBucket(who.ip)}`, limit: l.perIp });
    if (l.perAddress !== undefined && who.address) out.push({ cls, raw: `address:${who.address}`, limit: l.perAddress });
    if (l.global) out.push({ cls, raw: GLOBAL, limit: l.global });
  }
  return out;
}

const tooMany = () => new ApiError(429, "rate_limited", "Too many requests. Wait a moment and try again.");

// ------------------------------------------------------------------------------------------------ in this isolate

/** The per-caller buckets this isolate has seen, oldest use first. */
const local = new Map<string, { tokens: number; at: number }>();
const LOCAL_MAX = 10_000;

/** Takes one request from this isolate's token bucket `key` (refilled at `limit` a minute); 429 when it is empty. Past
 *  LOCAL_MAX buckets, the one used longest ago is forgotten. */
function takeLocalKey(key: string, limit: number): void {
  const now = Date.now();
  const bucket = local.get(key) ?? { tokens: limit, at: now };
  bucket.tokens = Math.min(limit, bucket.tokens + ((now - bucket.at) / 60_000) * limit);
  bucket.at = now;
  local.delete(key);
  local.set(key, bucket);
  while (local.size > LOCAL_MAX) local.delete(local.keys().next().value!);
  if (bucket.tokens < 1) throw tooMany();
  bucket.tokens -= 1;
}

/** Takes one request from this isolate's token bucket for `b`, keyed by its class and caller. */
function takeLocal(b: Counted): void {
  takeLocalKey(`${b.cls}:${b.raw}`, b.limit);
}

/** Requests a minute one account may send to the session routes before its session is checked (takeBeforeSession): a
 *  quarter above the session class's own per-account limit (150 for its 120), so an account within its own limit is
 *  never turned away here, and the session class, counted after the check, stays the limit every phone meets. */
export const BEFORE_SESSION_PER_ACCOUNT = Math.ceil((RATE_CLASSES.session.perAddress! * 5) / 4);

/** Requests a minute one IP group may send to the session routes with a token that doesn't verify (none, a malformed
 *  one, one this API didn't sign, an expired one), before the check refuses each with 401: as many as the public routes
 *  allow an IP (300). The check reads no database for such a token, and phones behind one shared IP may each send a few
 *  reads with an expired token before their one renewal (POST /v1/auth/refresh, 30 a minute per IP). Unlike the
 *  per-account bucket, a phone within its own limits can meet this one: it is shared by everyone behind that IP group
 *  in this isolate, so behind a busy or flooded shared IP (a carrier's NAT) a phone whose token expired may get 429
 *  instead of the 401 it renews on. The phone renews before its token expires (LiteSession.lead), so that is rare. */
export const BEFORE_SESSION_PER_IP = RATE_CLASSES.public.perIp!;

/** The in-isolate bucket a request to a session route takes before its session is checked (lite/index.ts guard), so a
 *  flood from one caller is turned away before the check's own database reads (lite.testers, and the refresh family
 *  for a token that names one): keyed by the account the token names once its signature and claims verify
 *  (`subject`: auth.ts verifyJwt, CPU only), so a token the check would then refuse (a tester whose access was turned
 *  off, a session that was signed out) is limited all the same; and by the IP group for a token that doesn't verify.
 *  Its own key, never sent to Postgres: a request it lets through is counted against the account's limits as before,
 *  and nothing is counted twice. 429 rate_limited when it is empty; nothing else is looked at then. */
export function takeBeforeSession(who: { subject: string | null; ip: string }): void {
  if (who.subject) takeLocalKey(`before_session:account:${who.subject}`, BEFORE_SESSION_PER_ACCOUNT);
  else takeLocalKey(`before_session:ip:${ipBucket(who.ip)}`, BEFORE_SESSION_PER_IP);
}

let warnedAt = -Infinity;
/** When each class's unreadable ceiling was last warned about. */
const ceilingWarnedAt = new Map<RateClass, number>();

/** What a fresh isolate starts with: no local buckets and no warning given yet. Tests call it to stand for another
 *  isolate (or a later one) serving the next request. */
export function forgetLocalCounts(): void {
  local.clear();
  warnedAt = -Infinity;
  ceilingWarnedAt.clear();
}

/** How many local buckets this isolate holds (tests). */
export function localCountSize(): number {
  return local.size;
}

// ------------------------------------------------------------------------------------------------ in the database

let hmac: { secret: string; key: CryptoKey } | null = null;
const enc = new TextEncoder();

/** HMAC-SHA256(LITE_JWT_SECRET, "rate|" + raw) in hex: the key a count is kept under, without the IP or address. */
export async function rateKey(raw: string): Promise<string> {
  if (raw === GLOBAL) return GLOBAL;
  const secret = env.jwtSecret;
  if (hmac?.secret !== secret) {
    hmac = { secret, key: await crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]) };
  }
  const mac = new Uint8Array(await crypto.subtle.sign("HMAC", hmac.key, enc.encode(`rate|${raw}`)));
  return Array.from(mac, (x) => x.toString(16).padStart(2, "0")).join("");
}

/** Logs why the counter couldn't answer, at most once a minute per isolate: the error's SQLSTATE and its message, URLs
 *  stripped, never a parameter (no IP, no address, no key). */
function warnUnavailable(err: unknown): void {
  const now = Date.now();
  if (now - warnedAt < 60_000) return;
  warnedAt = now;
  const code = (err as { code?: unknown })?.code;
  const outcome =
    "sign-in, quotes, builds, submits, upload tickets, metadata writes, claims, profile writes, reports, profile reads, handle checks, asset search, holdings, account, Earn positions and My Launchpad reads that would reach the chain, and launch-state reads that simulate answer 429 rate_limited; other reads, blocks, renewal and sign-out go through";
  if (code === "42883") {
    console.warn(`rate counter missing: lite.take_rates doesn't exist (migration 20261121000017 isn't applied); ${outcome} until it is`);
    return;
  }
  const message = redactUrls(String((err as Error)?.message ?? err)).slice(0, 200);
  console.warn(`rate counter unavailable (${typeof code === "string" ? code : "no code"}: ${message}); ${outcome}`);
}

/** Logs a ceiling whose setting can't be read, at most once a minute per isolate and class: the class and the
 *  reader's error (errorText: count() names the variable, never its value), and what its requests get. */
function warnUnreadable(cls: RateClass, err: unknown): void {
  const now = Date.now();
  if (now - (ceilingWarnedAt.get(cls) ?? -Infinity) < 60_000) return;
  ceilingWarnedAt.set(cls, now);
  console.warn(
    `rate ceiling unreadable for ${cls} (${errorText(err)}); a request with a class that is refused when the counter can't answer gets 429 rate_limited, any other is counted without this ceiling`,
  );
}

/** `buckets` with every limit read: a ceiling's setting is read here, as the request is counted. One that can't be read
 *  (a malformed LITE_RATE_*_GLOBAL; checkEnv refuses one at start, so this is one changed after) is handled like a
 *  counter that can't answer: logged (warnUnreadable), then the request is refused (429 rate_limited) when `closed` (any
 *  of its classes is failClosed), and otherwise counted without that ceiling. */
function readLimits(buckets: Bucket[], closed: boolean): Counted[] {
  const out: Counted[] = [];
  for (const b of buckets) {
    if (typeof b.limit === "number") {
      out.push({ cls: b.cls, raw: b.raw, limit: b.limit });
      continue;
    }
    let limit: number;
    try {
      limit = b.limit();
    } catch (err) {
      warnUnreadable(b.cls, err);
      if (closed) throw tooMany();
      continue;
    }
    out.push({ cls: b.cls, raw: b.raw, limit });
  }
  return out;
}

/** Refuses (429 rate_limited) when `cls`'s ceiling over every caller is set to 0, or can't be read (logged as
 *  readLimits logs it): its routes closed by the setting, before anything else is looked at. For a class whose requests
 *  are not all counted: a launch's state (lite/index.ts), where a view answered from what was kept counts nothing, so
 *  only this closes it at 0. A class without a ceiling is never refused here. */
export function refuseIfClosed(cls: RateClass): void {
  const global = RATE_CLASSES[cls].global;
  if (!global) return;
  let limit: number;
  try {
    limit = global();
  } catch (err) {
    warnUnreadable(cls, err);
    throw tooMany();
  }
  if (limit === 0) throw tooMany();
}

/** Counts a request in every one of `buckets`, or refuses it (429 rate_limited). Each ceiling's setting is read first
 *  (readLimits: one that can't be read refuses a request with any failClosed class, and is left out of any other's
 *  count). Then this isolate's own buckets; then one statement counts them all in Postgres: the per-caller buckets
 *  ordered by class and key, then the ceilings ordered by class, the same order in every isolate, so two requests never
 *  wait on each other's rows in opposite order. If that statement fails, a request with any failClosed class is
 *  refused and any other goes through. */
export async function takeRates(requested: Bucket[]): Promise<void> {
  if (requested.length === 0) return;
  const closed = requested.some((b) => RATE_CLASSES[b.cls].failClosed);
  const buckets = readLimits(requested, closed);
  if (buckets.length === 0) return;
  for (const b of buckets) if (b.raw !== GLOBAL) takeLocal(b);
  let refusal: unknown;
  try {
    const keyed = await Promise.all(buckets.map(async (b) => ({ cls: b.cls, key: await rateKey(b.raw), limit: b.limit })));
    const order = (x: { cls: string; key: string }, y: { cls: string; key: string }) =>
      x.cls < y.cls ? -1 : x.cls > y.cls ? 1 : x.key < y.key ? -1 : x.key > y.key ? 1 : 0;
    const ordered = [...keyed.filter((b) => b.key !== GLOBAL).sort(order), ...keyed.filter((b) => b.key === GLOBAL).sort(order)];
    const [row] = await sql()`
      select refusal, retry_after from lite.take_rates(${ordered.map((b) => b.cls)}::text[], ${ordered.map((b) => b.key)}::text[],
                                                       ${ordered.map((b) => b.limit)}::int[])`;
    refusal = row?.refusal;
  } catch (err) {
    warnUnavailable(err);
    if (closed) throw tooMany();
    return;
  }
  if (refusal !== null && refusal !== undefined) throw tooMany();
}

/** A request's count against its live-read ceiling (liveCount), handed to a read that may reach the RPC or Horizon. */
export type LiveCount = () => Promise<void>;

/** The count of a read that reaches the RPC or Horizon for its answer against its ceiling over every caller: `live`
 *  (LITE_RATE_LIVE_GLOBAL) with a session, `live_public` (LITE_RATE_LIVE_PUBLIC_GLOBAL) without one. The five routes
 *  that use it, and only they (the other GETs that read the chain count in their base class alone): GET /v1/assets
 *  whenever it reads the chain (the account's trustlines, an issuer's listing, an exact CODE:G…'s supply, an issuer's
 *  stellar.toml, a contract the registry, the listed launches and the launch index don't answer: routes/assets.ts);
 *  GET /v1/holdings and GET /v1/account (every owner's view, and a public view whose 15 s copy this isolate doesn't
 *  hold); GET /v1/earn/positions where the network has Blend pools; GET /v1/launchpad/me when a coin the user created
 *  has no curve this isolate kept the last 30 s. The route's handler makes one per request and hands it to the reads,
 *  each of which calls it just before it reaches the chain and never for an answer it gives from what was kept (an
 *  isolate's copy, the public 15 s copy, an index read, the registry, the asset directory's table). However often it
 *  is called, the request is counted once: later calls answer what the first did. Over the ceiling, at 0, or with the
 *  counter down: 429 rate_limited, and the request reads nothing more of the chain: a read that would have counted
 *  never starts, so a refused request has read nothing of the chain at all. */
export function liveCount(signedIn: boolean, ip: string): LiveCount {
  let taken: Promise<void> | null = null;
  return () => (taken ??= takeRates(bucketsFor([signedIn ? "live" : "live_public"], { ip })));
}
