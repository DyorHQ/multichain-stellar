// The API's rate limits (_shared/ratelimit.ts, lite/index.ts guard; docs/DESIGN-stellar-parity.md §6.18): counted in
// the database, they hold across instances; a class's ceiling over every caller trips however the callers rotate their
// IPs; each UTC minute starts again; when the counter can't answer, sign-in and the routes that cost RPC work are
// refused while reads go through, with one warning a minute that names no IP; a ceiling whose setting can't be read is
// a 429 for those routes (never a 500) and is left out of any other's count; a v2 launch's live state counts in its
// base class alone through the guard, and its handler's two ceilings (signed in and not) are ceilings over every caller
// with no per-IP or per-account limit of their own, each closed at 0 without the other, both refused when the counter
// can't answer (the handler's counting itself: launchpad_v2.test.ts); a class closed by its setting (0, or unreadable)
// is refused before anything is counted (refuseIfClosed), and any other ceiling, or a class without one, passes; five
// reads that may reach the RPC or Horizon (the asset search, holdings, account, Earn positions, My Launchpad) count
// once a request against `live` (signed in) or `live_public` (not), each only a ceiling over every caller, full or 0
// refusing its own side only and both refused when the counter can't answer (what each route counts:
// live_reads.test.ts); metadata writes have a ceiling over every caller beside their per-account limit; before a
// session route's session check, this isolate turns one caller's flood away (150 a minute per account the token names
// once it verifies, a quarter above the session class's 120; 300 per IP group, an IPv6 caller by its /64, when it
// doesn't, a token whose claims name a real account but whose signature doesn't verify included, so that account's own
// token still answers), so the check's database reads stop for that caller, a revoked tester's and a signed-out
// session's floods included, on the viewer routes that carry a token as on the session routes, while a caller within
// its own limit gets the answers it got before, and the token's signature is verified once a request; the counter is
// sent HMAC keys only, never an IP or an address, in one statement per request with every request's buckets in the same
// order; the caller's IP is cf-connecting-ip whenever it is present (unknown unless it is an IP literal), else the
// nearest proxy's X-Forwarded-For entry when that is one, and comes from no other header, and an IPv6 caller counts by
// its /64; each isolate's own buckets forget the one used longest ago, never all of them.
//
// The database is the route harness's, with lite.take_rates answered by RateCounts (its copy of the SQL, which
// backend/tests/sql/rate_limits_test.sql runs on Postgres). A Deno test file is one isolate: forgetLocalCounts() stands
// for another instance serving the next request, and every test starts with a counter and isolate of its own.
import { Keypair } from "@stellar/stellar-sdk";
import { assert, assertEquals, assertNotEquals, assertRejects } from "jsr:@std/assert@1";
import { fakeSql, goOffline, JWT_SECRET, OTHER, RateCounts, type Responder, routeRows, setTestEnv, TOKEN, USER, userToken } from "../fixtures/routes/harness.ts";
import type { Bucket } from "../../supabase/functions/_shared/ratelimit.ts";

setTestEnv();
goOffline();
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { guard } = await import("../../supabase/functions/lite/index.ts");
const { BEFORE_SESSION_PER_ACCOUNT, BEFORE_SESSION_PER_IP, bucketsFor, forgetLocalCounts, liveCount, localCountSize, RATE_CLASSES, refuseIfClosed, takeRates } = await import(
  "../../supabase/functions/_shared/ratelimit.ts"
);
const { ApiError, clientIp, ipBucket, json, Router } = await import("../../supabase/functions/_shared/http.ts");
const { signJwt } = await import("../../supabase/functions/_shared/auth.ts");

const token = await userToken();
const signedIn = { authorization: `Bearer ${token}` };
const REFUSED = { error: { code: "rate_limited", message: "Too many requests. Wait a moment and try again.", detail: null } };

/** A new shared counter behind the harness's database (or `answer`), and a fresh isolate. */
function fresh(answer: Responder = routeRows): RateCounts {
  const counts = new RateCounts();
  replaceSql(fakeSql(answer, { rates: counts }));
  forgetLocalCounts();
  return counts;
}

/** A session token for `address`, as sign-in signs one (with `sid`, its refresh family, when given). */
function tokenFor(address: string, sid?: string): Promise<string> {
  return signJwt({ sub: address, net: "testnet", aud: "dyorhq-lite", iss: "dyorhq-lite", exp: 4_102_444_800, iat: 1_760_400_000, ...(sid ? { sid } : {}) });
}

/** `fn` with this isolate's clock held still, so its token buckets refill nothing while it runs. */
async function clockStill<T>(fn: () => Promise<T>): Promise<T> {
  const realNow = Date.now;
  const now = realNow();
  Date.now = () => now;
  try {
    return await fn();
  } finally {
    Date.now = realNow;
  }
}

/** An instance serving `spec` behind the API's guard, with a stand-in handler that counts the requests reaching it. */
function instance(spec: string) {
  const reached = { n: 0 };
  const router = new Router().before(guard).on(spec, () => {
    reached.n++;
    return Promise.resolve(json({ reached: true }));
  });
  const [method, route] = spec.split(" ");
  const send = (headers: Record<string, string>, path = route) =>
    router.handle(new Request(`http://127.0.0.1/functions/v1/lite${path}`, { method, headers, body: method === "GET" ? undefined : "{}" }));
  return { send, reached };
}

/** HMAC-SHA256(LITE_JWT_SECRET, "rate|" + raw) in hex, worked out here rather than by the code under test. */
async function hmacHex(raw: string): Promise<string> {
  const enc = new TextEncoder();
  const key = await crypto.subtle.importKey("raw", enc.encode(JWT_SECRET), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return Array.from(new Uint8Array(await crypto.subtle.sign("HMAC", key, enc.encode(`rate|${raw}`))), (b) => b.toString(16).padStart(2, "0")).join("");
}

/** console.warn's lines while `fn` runs. */
async function warnings(fn: () => Promise<void>): Promise<string[]> {
  const warn = console.warn;
  const lines: string[] = [];
  console.warn = (...args: unknown[]) => void lines.push(args.map(String).join(" "));
  try {
    await fn();
  } finally {
    console.warn = warn;
  }
  return lines;
}

Deno.test("a limit holds across instances: the 21st sign-in a minute from one IP is refused, whichever instance serves it", async () => {
  fresh();
  const a = instance("POST /v1/auth/challenge");
  const b = instance("POST /v1/auth/challenge");
  const from = { "cf-connecting-ip": "203.0.113.5" };
  for (let i = 0; i < 10; i++) assertEquals((await a.send(from)).status, 200, `instance A, request ${i + 1}`);
  forgetLocalCounts();
  for (let i = 0; i < 10; i++) assertEquals((await b.send(from)).status, 200, `instance B, request ${i + 1}`);
  forgetLocalCounts();
  const over = await a.send(from);
  assertEquals([over.status, await over.json()], [429, REFUSED]);
  assertEquals(a.reached.n + b.reached.n, 20);
});

Deno.test("a ceiling over every caller: with LITE_RATE_AUTH_GLOBAL=5 a sixth sign-in from a sixth IP is refused, and other classes still pass", async () => {
  const counts = fresh();
  Deno.env.set("LITE_RATE_AUTH_GLOBAL", "5");
  try {
    const challenge = instance("POST /v1/auth/challenge");
    for (let i = 1; i <= 5; i++) assertEquals((await challenge.send({ "cf-connecting-ip": `203.0.113.${10 + i}` })).status, 200, `IP ${i}`);
    const sixth = await challenge.send({ "cf-connecting-ip": "203.0.113.16" });
    assertEquals([sixth.status, await sixth.json()], [429, REFUSED]);
    assertEquals([challenge.reached.n, counts.refusals.at(-1), counts.count("auth", "*")], [5, "auth:global", 5]);
    const quote = instance("POST /v1/swap/quote");
    assertEquals((await quote.send({ ...signedIn, "cf-connecting-ip": "203.0.113.16" })).status, 200);
    assertEquals(quote.reached.n, 1);
  } finally {
    Deno.env.delete("LITE_RATE_AUTH_GLOBAL");
  }
});

Deno.test("each UTC minute starts again: a caller at its limit is refused until the next minute begins", async () => {
  const counts = fresh();
  counts.now = Date.UTC(2026, 10, 21, 10, 0, 30);
  const submit = instance("POST /v1/tx/submit");
  for (let i = 0; i < 20; i++) assertEquals((await submit.send(signedIn)).status, 200, `submit ${i + 1}`);
  forgetLocalCounts();
  counts.now = Date.UTC(2026, 10, 21, 10, 0, 59, 999);
  assertEquals((await submit.send(signedIn)).status, 429, "the same minute");
  forgetLocalCounts();
  counts.now = Date.UTC(2026, 10, 21, 10, 1, 0);
  assertEquals((await submit.send(signedIn)).status, 200, "the next minute");
  assertEquals([submit.reached.n, counts.refusals.filter((r) => r !== null)], [21, ["submit"]]);
});

Deno.test("when the counter can't answer, sign-in and quotes are refused and reads go through, with one warning a minute that names no IP", async () => {
  const counts = fresh();
  counts.down = true;
  const from = { "cf-connecting-ip": "203.0.113.30" };
  const challenge = instance("POST /v1/auth/challenge");
  const quote = instance("POST /v1/swap/quote");
  const config = instance("GET /v1/config");
  const account = instance("GET /v1/account");
  const lines = await warnings(async () => {
    const refused = [await challenge.send(from), await quote.send({ ...signedIn, ...from })];
    for (const res of refused) assertEquals([res.status, await res.json()], [429, REFUSED]);
    assertEquals((await config.send(from)).status, 200);
    assertEquals((await account.send(from, `/v1/account?address=${OTHER.publicKey()}`)).status, 200);
  });
  assertEquals([challenge.reached.n, quote.reached.n, config.reached.n, account.reached.n], [0, 0, 1, 1]);
  assertEquals(counts.calls.length, 4, "every request asked the counter");
  assertEquals(lines.length, 1, lines.join("\n"));
  assert(lines[0].startsWith("rate counter unavailable (ECONNREFUSED: connect ECONNREFUSED"), lines[0]);
  // The stand-in's error carries a connection URL with a password in it, as a driver's can: the warning strips it.
  assert(lines[0].includes("<url>"), lines[0]);
  for (const secret of ["203.0.113.", USER.publicKey(), OTHER.publicKey(), "postgres://", "not-a-password", "db.example.test"]) {
    assert(!lines[0].includes(secret), lines[0]);
  }

  // The function missing (the migration isn't applied) has a warning of its own; a fresh isolate gives it at once.
  counts.down = "42883";
  forgetLocalCounts();
  const missing = await warnings(async () => {
    assertEquals((await challenge.send(from)).status, 429);
    assertEquals((await config.send(from)).status, 200);
  });
  assertEquals(missing.length, 1, missing.join("\n"));
  assert(missing[0].startsWith("rate counter missing: lite.take_rates doesn't exist (migration 20261121000017 isn't applied)"), missing[0]);
});

Deno.test("a ceiling that can't be read as a request is counted: with LITE_RATE_AUTH_GLOBAL=600/min set after start, sign-in answers 429 rate_limited, never 500, with one warning a minute that names the setting and not its value", async () => {
  const counts = fresh();
  Deno.env.set("LITE_RATE_AUTH_GLOBAL", "600/min");
  try {
    const challenge = instance("POST /v1/auth/challenge");
    const quote = instance("POST /v1/swap/quote");
    const lines = await warnings(async () => {
      for (let i = 0; i < 3; i++) {
        const res = await challenge.send({ "cf-connecting-ip": `203.0.113.${60 + i}` });
        assertEquals([res.status, await res.json()], [429, REFUSED], `sign-in ${i + 1}`);
      }
      // Another class's ceiling still reads, and its routes still answer.
      assertEquals((await quote.send({ ...signedIn, "cf-connecting-ip": "203.0.113.63" })).status, 200);
    });
    assertEquals([challenge.reached.n, quote.reached.n], [0, 1]);
    assertEquals(counts.calls.map((c) => c.classes), [["quote", "session", "quote"]], "a refused sign-in never reaches the counter");
    assertEquals(lines.length, 1, lines.join("\n"));
    assert(lines[0].startsWith("rate ceiling unreadable for auth (LITE_RATE_AUTH_GLOBAL must be a whole number)"), lines[0]);
    assert(!lines[0].includes("600/min") && !lines[0].includes("203.0.113."), lines[0]);
  } finally {
    Deno.env.delete("LITE_RATE_AUTH_GLOBAL");
  }
});

Deno.test("a ceiling that can't be read in a class that isn't refused when the counter can't answer: the request goes through, counted in its other buckets without that ceiling", async () => {
  const counts = fresh();
  // No such class exists today: the public view's class is given a ceiling whose setting can't be read, as count()
  // refuses a malformed one, for this test alone.
  const view = RATE_CLASSES.view;
  RATE_CLASSES.view = {
    ...view,
    global: () => {
      throw new Error("LITE_RATE_TEST_GLOBAL must be a whole number");
    },
  };
  try {
    const account = instance("GET /v1/account");
    const lines = await warnings(async () => {
      for (let i = 0; i < 2; i++) assertEquals((await account.send({ "cf-connecting-ip": "203.0.113.70" }, `/v1/account?address=${OTHER.publicKey()}`)).status, 200);
    });
    assertEquals(account.reached.n, 2);
    const ip = await hmacHex("ip:203.0.113.70");
    assertEquals(counts.calls, [{ classes: ["view"], keys: [ip], limits: [120] }, { classes: ["view"], keys: [ip], limits: [120] }]);
    assertEquals(counts.count("view", ip), 2, "still counted per IP");
    assertEquals(lines.length, 1, lines.join("\n"));
    assert(lines[0].startsWith("rate ceiling unreadable for view (LITE_RATE_TEST_GLOBAL must be a whole number)"), lines[0]);
  } finally {
    RATE_CLASSES.view = view;
  }
});

Deno.test("a launch's live state: the guard counts it in its base class alone; its handler's ceilings, state (signed in, LITE_RATE_STATE_GLOBAL) and state_public (not, LITE_RATE_STATE_PUBLIC_GLOBAL), are each a ceiling over every caller with no per-IP or per-account limit; 0 closes its own side only; both are refused when the counter can't answer", async () => {
  const path = `/v1/launches/${TOKEN}/state`;
  let counts = fresh();
  const state = instance("GET /v1/launches/:token/state");
  const h = await hmacHex(`address:${USER.publicKey()}`);
  const ip = await hmacHex("ip:203.0.113.80");
  // Through the guard: the public view's 120 per IP, or the session's 120 per account, and nothing more. With a token
  // nothing is counted per IP: everyone signed in behind one shared IP keeps the page.
  assertEquals((await state.send({ "cf-connecting-ip": "203.0.113.80" }, path)).status, 200);
  assertEquals((await state.send({ ...signedIn, "cf-connecting-ip": "203.0.113.80" }, path)).status, 200);
  assertEquals(counts.calls, [
    { classes: ["view"], keys: [ip], limits: [120] },
    { classes: ["session"], keys: [h], limits: [120] },
  ]);

  // What the handler counts for a request that simulates (lite/index.ts): one ceiling, 1,200 a minute signed in and
  // 600 not by default, whatever the IP or the account.
  const owner = () => takeRates(bucketsFor(["state"], { ip: "203.0.113.81", address: USER.publicKey() }));
  const anyone = (n: number) => takeRates(bucketsFor(["state_public"], { ip: `203.0.113.${n}` }));
  counts = fresh();
  await owner();
  await anyone(82);
  assertEquals(counts.calls, [{ classes: ["state"], keys: ["*"], limits: [1200] }, { classes: ["state_public"], keys: ["*"], limits: [600] }]);

  // Over one ceiling, its own side alone is refused, from any IP.
  counts = fresh();
  Deno.env.set("LITE_RATE_STATE_PUBLIC_GLOBAL", "3");
  try {
    for (let i = 1; i <= 3; i++) await anyone(83 + i);
    await assertRejects(() => anyone(87), ApiError, "Too many requests");
    await owner();
    assertEquals([counts.refusals, counts.count("state_public", "*"), counts.count("state", "*")], [[null, null, null, "state_public:global", null], 3, 1]);

    // 0 closes its own side only, either way round.
    fresh();
    Deno.env.set("LITE_RATE_STATE_PUBLIC_GLOBAL", "0");
    await assertRejects(() => anyone(88), ApiError, "Too many requests");
    await owner();
    Deno.env.delete("LITE_RATE_STATE_PUBLIC_GLOBAL");
    Deno.env.set("LITE_RATE_STATE_GLOBAL", "0");
    await assertRejects(owner, ApiError, "Too many requests");
    await anyone(89);
  } finally {
    Deno.env.delete("LITE_RATE_STATE_GLOBAL");
    Deno.env.delete("LITE_RATE_STATE_PUBLIC_GLOBAL");
  }

  // The counter down: both refused, while the guard's count of the route goes through. One warning a minute.
  counts = fresh();
  counts.down = true;
  const lines = await warnings(async () => {
    await assertRejects(owner, ApiError, "Too many requests");
    await assertRejects(() => anyone(90), ApiError, "Too many requests");
    assertEquals((await state.send({ "cf-connecting-ip": "203.0.113.91" }, path)).status, 200);
    assertEquals((await state.send(signedIn, path)).status, 200);
  });
  assertEquals(lines.length, 1, lines.join("\n"));
  assert(lines[0].includes("launch-state reads that simulate answer 429 rate_limited"), lines[0]);
  assertEquals(state.reached.n, 4);
});

Deno.test("the live reads' ceilings: live (signed in, LITE_RATE_LIVE_GLOBAL, 2,400) and live_public (not, LITE_RATE_LIVE_PUBLIC_GLOBAL, 1,200) are each a ceiling over every caller with no per-IP or per-account limit, a request counted once however often its count is called; full or 0 refuses its own side only; both are refused when the counter can't answer", async () => {
  let counts = fresh();
  // One count a request: a second call answers what the first did, and asks the counter nothing more.
  const owner = liveCount(true, "203.0.113.110");
  await owner();
  await owner();
  await liveCount(false, "203.0.113.111")();
  assertEquals(counts.calls, [{ classes: ["live"], keys: ["*"], limits: [2400] }, { classes: ["live_public"], keys: ["*"], limits: [1200] }]);

  try {
    // Over one ceiling, its own side alone is refused, from any IP; a refused count stays refused, asked once.
    counts = fresh();
    Deno.env.set("LITE_RATE_LIVE_PUBLIC_GLOBAL", "2");
    for (let i = 1; i <= 2; i++) await liveCount(false, `203.0.113.${111 + i}`)();
    const over = liveCount(false, "203.0.113.114");
    await assertRejects(over, ApiError, "Too many requests");
    await assertRejects(over, ApiError, "Too many requests");
    await liveCount(true, "203.0.113.114")();
    assertEquals([counts.refusals, counts.count("live_public", "*"), counts.count("live", "*")], [[null, null, "live_public:global", null], 2, 1]);

    // 0 refuses its own side only, either way round.
    fresh();
    Deno.env.set("LITE_RATE_LIVE_PUBLIC_GLOBAL", "0");
    await assertRejects(liveCount(false, "203.0.113.115"), ApiError, "Too many requests");
    await liveCount(true, "203.0.113.115")();
    Deno.env.delete("LITE_RATE_LIVE_PUBLIC_GLOBAL");
    Deno.env.set("LITE_RATE_LIVE_GLOBAL", "0");
    await assertRejects(liveCount(true, "203.0.113.116"), ApiError, "Too many requests");
    await liveCount(false, "203.0.113.116")();
  } finally {
    Deno.env.delete("LITE_RATE_LIVE_GLOBAL");
    Deno.env.delete("LITE_RATE_LIVE_PUBLIC_GLOBAL");
  }

  // The counter down: both refused. One warning a minute, naming these five reads (and only them, among the reads).
  counts = fresh();
  counts.down = true;
  const lines = await warnings(async () => {
    await assertRejects(liveCount(true, "203.0.113.117"), ApiError, "Too many requests");
    await assertRejects(liveCount(false, "203.0.113.117"), ApiError, "Too many requests");
  });
  assertEquals(lines.length, 1, lines.join("\n"));
  assert(lines[0].includes("asset search, holdings, account, Earn positions and My Launchpad reads that would reach the chain"), lines[0]);
});

Deno.test("metadata writes: 10 a minute per account and a ceiling over every caller (LITE_RATE_METADATA_GLOBAL, 120 on testnet), counted in one statement; over the ceiling the next account's write is refused, and every write is refused when the counter can't answer", async () => {
  let counts = fresh();
  const h = await hmacHex(`address:${USER.publicKey()}`);
  const metadata = instance("POST /v1/launches/metadata");
  assertEquals((await metadata.send(signedIn)).status, 200);
  assertEquals(counts.calls, [{ classes: ["metadata", "session", "metadata"], keys: [h, h, "*"], limits: [10, 120, 120] }]);

  counts = fresh();
  Deno.env.set("LITE_RATE_METADATA_GLOBAL", "3");
  try {
    const writers = await Promise.all([4, 5, 6, 8].map((n) => tokenFor(Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(40 + n) as any).publicKey())));
    for (const [i, t] of writers.slice(0, 3).entries()) assertEquals((await metadata.send({ authorization: `Bearer ${t}` })).status, 200, `account ${i + 1}`);
    const fourth = await metadata.send({ authorization: `Bearer ${writers[3]}` });
    assertEquals([fourth.status, await fourth.json(), counts.refusals.at(-1), counts.count("metadata", "*")], [429, REFUSED, "metadata:global", 3]);
  } finally {
    Deno.env.delete("LITE_RATE_METADATA_GLOBAL");
  }

  counts = fresh();
  counts.down = true;
  await warnings(async () => assertEquals((await metadata.send(signedIn)).status, 429));
  assertEquals(metadata.reached.n, 4);
});

/** The session check's own database reads (auth.ts requireUser: lite.testers, and the refresh family for a token that
 *  names one) among `queries`. */
const sessionReads = (queries: string[]) => queries.filter((q) => q.includes("from lite.testers") || q.includes("from lite.auth_refresh"));

Deno.test("before the session check: one token's flood stops reaching the check's database reads once it is past 150 a minute in this isolate, while the session class's own 120 still answers first and nothing more is counted in Postgres", async () => {
  const queries: string[] = [];
  const counts = fresh((q, p) => (queries.push(q), routeRows(q, p)));
  const activity = instance("GET /v1/activity");
  const from = { ...signedIn, "cf-connecting-ip": "203.0.113.120" };
  const statuses = await clockStill(async () => {
    const out: number[] = [];
    for (let i = 0; i < 200; i++) out.push((await activity.send(from)).status);
    return out;
  });
  assertEquals(BEFORE_SESSION_PER_ACCOUNT, 150);
  // The answers a phone gets are the session class's, as before: 120 a minute, then 429.
  assertEquals(statuses, [...Array(120).fill(200), ...Array(80).fill(429)]);
  assertEquals(activity.reached.n, 120);
  // The check read lite.testers for the first 150 alone: the 50 after them were turned away before it.
  assertEquals(sessionReads(queries).length, 150);
  // Postgres counted the 120 the isolate let through, in the session class alone: the bucket before the check is
  // this isolate's own, never sent.
  const h = await hmacHex(`address:${USER.publicKey()}`);
  assertEquals([counts.calls.length, new Set(counts.calls.map((c) => JSON.stringify(c)))], [120, new Set([JSON.stringify({ classes: ["session"], keys: [h], limits: [120] })])]);

  // Another account behind the same IP keeps its own answers.
  const other = await tokenFor(OTHER.publicKey());
  assertEquals((await activity.send({ authorization: `Bearer ${other}`, "cf-connecting-ip": "203.0.113.120" })).status, 200);
});

Deno.test("before the session check: a revoked tester's flood (403) and a signed-out session's (401) are turned away past 150 a minute too, before the check reads the database, whose answers they got until then", async () => {
  const sid = "6f1c2a9e-0000-4000-8000-000000000009";
  const cases: [string, string, Responder, number, number][] = [
    // Access turned off: the tester's row is revoked (two reads: the live row, then whether one exists at all).
    ["a revoked tester", await tokenFor(USER.publicKey()), (q, p) => {
      if (q === "select 1 from lite.testers where address = ? and revoked_at is null") return [];
      if (q === "select 1 from lite.testers where address = ?") return [{ "?column?": 1 }];
      return routeRows(q, p);
    }, 403, 2],
    // Signed out: the token's refresh family has a revoked row (the tester read, then the family's).
    ["a signed-out session", await tokenFor(USER.publicKey(), sid), (q, p) => {
      if (q.startsWith("select bool_and(revoked_at is null) as live from lite.auth_refresh")) return [{ live: false }];
      return routeRows(q, p);
    }, 401, 2],
  ];
  for (const [name, bearer, answer, refused, readsEach] of cases) {
    const queries: string[] = [];
    const counts = fresh((q, p) => (queries.push(q), answer(q, p)));
    const activity = instance("GET /v1/activity");
    const statuses = await clockStill(async () => {
      const out: number[] = [];
      for (let i = 0; i < 200; i++) out.push((await activity.send({ authorization: `Bearer ${bearer}`, "cf-connecting-ip": "203.0.113.121" })).status);
      return out;
    });
    assertEquals(statuses, [...Array(150).fill(refused), ...Array(50).fill(429)], name);
    assertEquals([sessionReads(queries).length, activity.reached.n, counts.calls.length], [150 * readsEach, 0, 0], name);
  }
});

Deno.test("before the session check: a token that doesn't verify is limited per IP group, at 300 a minute, with no database read at all; another IP group keeps its own answers", async () => {
  const queries: string[] = [];
  fresh((q, p) => (queries.push(q), routeRows(q, p)));
  const activity = instance("GET /v1/activity");
  const expired = await signJwt({ sub: USER.publicKey(), net: "testnet", aud: "dyorhq-lite", iss: "dyorhq-lite", exp: 1_760_400_100, iat: 1_760_400_000 });
  const statuses = await clockStill(async () => {
    const out: number[] = [];
    for (let i = 0; i < 320; i++) {
      // A junk token, an expired one and none at all share the IP group's bucket.
      const authorization = i % 3 === 0 ? "Bearer not-a-token" : i % 3 === 1 ? `Bearer ${expired}` : undefined;
      out.push((await activity.send({ ...(authorization ? { authorization } : {}), "cf-connecting-ip": "203.0.113.122" })).status);
    }
    return out;
  });
  assertEquals(BEFORE_SESSION_PER_IP, 300);
  assertEquals(statuses, [...Array(300).fill(401), ...Array(20).fill(429)]);
  assertEquals(queries, [], "the check reads nothing for a token that doesn't verify");
  assertEquals((await activity.send({ authorization: "Bearer not-a-token", "cf-connecting-ip": "203.0.113.123" })).status, 401);
  // A valid token from the flooded IP group is keyed by its account, not the IP: it still answers.
  assertEquals((await activity.send({ ...signedIn, "cf-connecting-ip": "203.0.113.122" })).status, 200);

  // An IPv6 caller counts by its /64: two addresses in one /64 share its 300, while the next /64 keeps its own.
  forgetLocalCounts();
  const sixes = await clockStill(async () => {
    const out: number[] = [];
    for (let i = 0; i < 301; i++) {
      out.push((await activity.send({ authorization: "Bearer not-a-token", "cf-connecting-ip": i % 2 === 0 ? "2001:db8:1:2::a" : "2001:db8:1:2::b" })).status);
    }
    return out;
  });
  assertEquals(sixes, [...Array(300).fill(401), 429]);
  assertEquals((await activity.send({ authorization: "Bearer not-a-token", "cf-connecting-ip": "2001:db8:1:3::a" })).status, 401);
});

/** The claims of a JWT, read without checking its signature (base64url JSON). */
function unverifiedClaims(jwt: string): Record<string, unknown> {
  const part = jwt.split(".")[1].replace(/-/g, "+").replace(/_/g, "/");
  return JSON.parse(atob(part.padEnd(part.length + ((4 - (part.length % 4)) % 4), "=")));
}

Deno.test("before the session check: a token whose signature doesn't verify is limited by its IP group at 300 a minute, never by the account it names, though its claims name a real account and an expiry still to come: 401 until then, and that account's own token from another IP still answers", async () => {
  const queries: string[] = [];
  fresh((q, p) => (queries.push(q), routeRows(q, p)));
  const activity = instance("GET /v1/activity");
  // USER's own token with another signature: its header and claims as this API signed them (USER, expiring in 2100).
  const [header, payload, signature] = token.split(".");
  const badSignature = `${header}.${payload}.${signature.startsWith("A") ? "B" : "A"}${signature.slice(1)}`;
  assertNotEquals(badSignature, token);
  const claims = unverifiedClaims(badSignature);
  assertEquals([claims.sub, Number(claims.exp) > Date.now() / 1000], [USER.publicKey(), true]);
  const statuses = await clockStill(async () => {
    const out: number[] = [];
    for (let i = 0; i < 320; i++) out.push((await activity.send({ authorization: `Bearer ${badSignature}`, "cf-connecting-ip": "203.0.113.125" })).status);
    return out;
  });
  assertEquals(statuses, [...Array(300).fill(401), ...Array(20).fill(429)]);
  assertEquals(queries, [], "the check reads nothing for a token whose signature doesn't verify");
  // USER's own token, from another IP: its account's bucket was never touched, so it answers as before.
  const own = await clockStill(async () => {
    const out: number[] = [];
    for (let i = 0; i < 5; i++) out.push((await activity.send({ ...signedIn, "cf-connecting-ip": "203.0.113.126" })).status);
    return out;
  });
  assertEquals(own, Array(5).fill(200));
  assertEquals(activity.reached.n, 5);
});

Deno.test("before the session check: a viewer route that carries a token (GET /v1/holdings, the phone's 30 s poll) takes from the same bucket: one token's flood stops reaching the check's reads at 150 while the session class's 120 decides the answers, and a 'Bearer not-a-token' flood is limited by its IP group at 300", async () => {
  const queries: string[] = [];
  const counts = fresh((q, p) => (queries.push(q), routeRows(q, p)));
  const holdings = instance("GET /v1/holdings");
  const statuses = await clockStill(async () => {
    const out: number[] = [];
    for (let i = 0; i < 200; i++) out.push((await holdings.send({ ...signedIn, "cf-connecting-ip": "203.0.113.127" })).status);
    return out;
  });
  // The answers are the session class's (120 a minute per account), as on any session route.
  assertEquals(statuses, [...Array(120).fill(200), ...Array(80).fill(429)]);
  assertEquals(holdings.reached.n, 120);
  // The session check read lite.testers for the first 150 alone: the 50 after them were turned away before it.
  assertEquals(sessionReads(queries).length, 150);
  assertEquals(counts.calls.length, 120, "Postgres counted only the requests the isolate let through");

  // A token that doesn't verify, on the same route: 401 from the check, with no read, until the IP group's 300.
  queries.length = 0;
  fresh((q, p) => (queries.push(q), routeRows(q, p)));
  const junk = await clockStill(async () => {
    const out: number[] = [];
    for (let i = 0; i < 320; i++) out.push((await holdings.send({ authorization: "Bearer not-a-token", "cf-connecting-ip": "203.0.113.128" })).status);
    return out;
  });
  assertEquals(junk, [...Array(300).fill(401), ...Array(20).fill(429)]);
  assertEquals(queries, [], "the check reads nothing for a token that doesn't verify");
  // Without a token the route is a public view, counted in the view class: that flood didn't touch it.
  assertEquals((await holdings.send({ "cf-connecting-ip": "203.0.113.128" }, `/v1/holdings?address=${USER.publicKey()}`)).status, 200);
});

Deno.test("a session request's token signature is verified once, though the guard reads the token before the session check and the check reads it again: for a token that verifies, and for one refused after its signature (expired)", async () => {
  fresh();
  const activity = instance("GET /v1/activity");
  const expired = await signJwt({ sub: USER.publicKey(), net: "testnet", aud: "dyorhq-lite", iss: "dyorhq-lite", exp: 1_760_400_100, iat: 1_760_400_000 });
  const subtle = crypto.subtle;
  const verify = subtle.verify;
  let verifies = 0;
  subtle.verify = ((...args: Parameters<SubtleCrypto["verify"]>) => {
    verifies++;
    return verify.apply(subtle, args);
  }) as SubtleCrypto["verify"];
  try {
    assertEquals((await activity.send({ ...signedIn, "cf-connecting-ip": "203.0.113.124" })).status, 200);
    assertEquals(verifies, 1, "a token that verifies");
    verifies = 0;
    const refused = await activity.send({ authorization: `Bearer ${expired}`, "cf-connecting-ip": "203.0.113.124" });
    assertEquals([refused.status, (await refused.json()).error.message, verifies], [401, "Your session expired. Sign in again.", 1], "an expired token");
  } finally {
    subtle.verify = verify;
  }
  assertEquals(activity.reached.n, 1);
});

Deno.test("a class closed by its setting is refused before anything is counted: its ceiling at 0, or one that can't be read (logged once a minute); any other ceiling, and a class without one, pass", async () => {
  const counts = fresh();
  try {
    refuseIfClosed("state_public");
    refuseIfClosed("view");
    Deno.env.set("LITE_RATE_STATE_PUBLIC_GLOBAL", "0");
    const closed = await assertRejects(async () => refuseIfClosed("state_public"), ApiError, "Too many requests");
    assertEquals([closed.status, closed.code], [429, "rate_limited"]);
    refuseIfClosed("state");
    Deno.env.set("LITE_RATE_STATE_PUBLIC_GLOBAL", "lots");
    const lines = await warnings(async () => {
      for (let i = 0; i < 2; i++) await assertRejects(async () => refuseIfClosed("state_public"), ApiError, "Too many requests");
    });
    assertEquals(lines.length, 1, lines.join("\n"));
    assert(lines[0].startsWith("rate ceiling unreadable for state_public") && lines[0].includes("LITE_RATE_STATE_PUBLIC_GLOBAL"), lines[0]);
    assert(!lines[0].includes("lots"), "the value isn't logged");
  } finally {
    Deno.env.delete("LITE_RATE_STATE_PUBLIC_GLOBAL");
  }
  assertEquals(counts.calls, [], "nothing counted");
});

Deno.test("the counter is sent HMAC keys only: never an IP, an IPv6 prefix or an address", async () => {
  const counts = fresh();
  await instance("POST /v1/auth/challenge").send({ "cf-connecting-ip": "203.0.113.20" });
  await instance("POST /v1/auth/challenge").send({ "cf-connecting-ip": "2001:db8:7:8::1" });
  await instance("POST /v1/account/activate").send({ ...signedIn, "cf-connecting-ip": "203.0.113.21" });
  await instance("POST /v1/disperse").send({ ...signedIn, "x-forwarded-for": "203.0.113.22" });
  await instance("GET /v1/account").send({}, `/v1/account?address=${OTHER.publicKey()}`);
  assertEquals(counts.calls.length, 5);
  for (const call of counts.calls) {
    for (const key of call.keys) assert(key === "*" || /^[0-9a-f]{64}$/.test(key), key);
  }
  const sent = JSON.stringify(counts.calls);
  for (const secret of ["203.0.113.", "2001:db8", "unknown", USER.publicKey(), OTHER.publicKey()]) assert(!sent.includes(secret), secret);
});

Deno.test("one statement per request: per-caller buckets by class and key, then ceilings by class", async () => {
  const counts = fresh();
  const h = await hmacHex(`address:${USER.publicKey()}`);
  await instance("POST /v1/swap/quote").send({ ...signedIn, "cf-connecting-ip": "203.0.113.40" });
  assertEquals(counts.calls, [{ classes: ["quote", "session", "quote"], keys: [h, h, "*"], limits: [60, 120, 600] }]);

  const ip = await hmacHex("ip:203.0.113.41");
  await instance("POST /v1/auth/challenge").send({ "cf-connecting-ip": "203.0.113.41" });
  assertEquals(counts.calls[1], { classes: ["auth", "public", "auth"], keys: [ip, ip, "*"], limits: [20, 300, 600] });

  await instance("POST /v1/disperse").send({ ...signedIn, "cf-connecting-ip": "203.0.113.41" });
  assertEquals(counts.calls[2], { classes: ["build", "disperse", "session", "build"], keys: [h, h, h, "*"], limits: [60, 20, 120, 600] });

  // Activation counts per IP and per account in its own class: the two keys in their own order.
  await instance("POST /v1/account/activate").send({ ...signedIn, "cf-connecting-ip": "203.0.113.41" });
  const [first, second] = [ip, h].sort();
  assertEquals(counts.calls[3], {
    classes: ["activate", "activate", "session"],
    keys: [first, second, h],
    limits: [first === ip ? 30 : 5, first === ip ? 5 : 30, 120],
  });
  assertEquals(counts.calls.length, 4);
});

Deno.test("the client IP: cf-connecting-ip when present (unknown unless it is an IP literal), else the right-most X-Forwarded-For entry when it is one; no other header ever counts", () => {
  const ip = (headers: Record<string, string>) => clientIp(new Request("http://127.0.0.1/lite/v1/auth/challenge", { method: "POST", headers }));
  const callerSet = {
    "x-real-ip": "198.51.100.66",
    "true-client-ip": "198.51.100.67",
    forwarded: "for=198.51.100.68",
    "x-client-ip": "198.51.100.69",
    "x-cluster-client-ip": "198.51.100.70",
    "fastly-client-ip": "198.51.100.71",
  };
  assertEquals(ip({ ...callerSet, "cf-connecting-ip": "203.0.113.7", "x-forwarded-for": "198.51.100.72, 203.0.113.9" }), "203.0.113.7");
  assertEquals(ip({ ...callerSet, "x-forwarded-for": "198.51.100.72, 203.0.113.9" }), "203.0.113.9");
  assertEquals(ip(callerSet), "unknown");
  // A cf-connecting-ip that isn't one IP literal is "unknown", never the X-Forwarded-For fallback.
  for (const junk of ["x", "1.2.3.4, 5.6.7.8", "::1%lo0", "a".repeat(46), "203.0.113.7:443", "256.1.1.1", "01.2.3.4", "[2001:db8::1]", "2001:db8::1::2", "1.2.3.4::"]) {
    assertEquals(ip({ "cf-connecting-ip": junk, "x-forwarded-for": "203.0.113.9" }), "unknown", junk);
  }
  assertEquals(ip({ "x-forwarded-for": "203.0.113.9, not-an-ip" }), "unknown");
  for (const literal of ["::1", "2001:db8:1:2::a", "::ffff:198.51.100.7", "2001:0db8:0000:0000:0000:ff00:0042:8329", "0000:0000:0000:0000:0000:ffff:255.255.255.255"]) {
    assertEquals(ip({ "cf-connecting-ip": literal }), literal, literal);
  }
  // IPv4 alone, an IPv4-mapped address as its IPv4 address, any other IPv6 address by its /64.
  assertEquals(ipBucket("203.0.113.7"), "203.0.113.7");
  assertEquals(ipBucket("::ffff:198.51.100.7"), "198.51.100.7");
  assertEquals(ipBucket("2001:db8:1:2::a"), "2001:db8:1:2::/64");
  assertEquals(ipBucket("2001:db8:1:2:ffff::b"), "2001:db8:1:2::/64");
  assertEquals(ipBucket("2001:0DB8:0001:0002:0:0:0:c"), "2001:db8:1:2::/64");
  assertNotEquals(ipBucket("2001:db8:1:3::a"), ipBucket("2001:db8:1:2::a"));
  assertEquals(ipBucket("unknown"), "unknown");
});

Deno.test("through the guard, made-up IP headers share one count: other headers beside one cf-connecting-ip, junk cf-connecting-ip values and one /64 are each refused on the 21st sign-in", async () => {
  const ways: [string, (i: number) => Record<string, string>][] = [
    ["other headers beside one cf-connecting-ip", (i) => ({
      "cf-connecting-ip": "203.0.113.50",
      "x-forwarded-for": `198.51.100.${i}`,
      "x-real-ip": `198.51.100.${i}`,
      "true-client-ip": `198.51.100.${i}`,
      forwarded: `for=198.51.100.${i}`,
    })],
    ["junk cf-connecting-ip values", (i) => ({ "cf-connecting-ip": `junk-${i}`, "x-forwarded-for": `198.51.100.${i}` })],
    ["IPv6 addresses inside one /64", (i) => ({ "cf-connecting-ip": `2001:db8:5:6:${(i + 1).toString(16)}::${i}` })],
  ];
  for (const [name, headers] of ways) {
    fresh();
    const challenge = instance("POST /v1/auth/challenge");
    for (let i = 0; i < 20; i++) assertEquals((await challenge.send(headers(i))).status, 200, `${name}: ${i + 1}`);
    assertEquals((await challenge.send(headers(20))).status, 429, `${name}: the 21st`);
    assertEquals(challenge.reached.n, 20, name);
  }
});

Deno.test("this isolate's own buckets: past 10,000 the one used longest ago is forgotten, never all of them", async () => {
  // A database that refuses nothing, so every refusal here is the isolate's own.
  replaceSql(fakeSql(routeRows));
  forgetLocalCounts();
  // One request a minute each, so neither refills while the test runs.
  const mine: Bucket[] = [{ cls: "submit", raw: `address:${USER.publicKey()}`, limit: 1 }];
  const theirs: Bucket[] = [{ cls: "submit", raw: `address:${OTHER.publicKey()}`, limit: 1 }];
  for (const b of [mine, theirs]) {
    await takeRates(b);
    await assertRejects(() => takeRates(b), ApiError, "Too many requests");
  }
  for (let i = 0; i < 9_998; i++) await takeRates(bucketsFor(["view"], { ip: `198.18.${i >> 8}.${i & 255}` }));
  assertEquals(localCountSize(), 10_000);
  // `theirs` is used again (and refused): `mine` is now the one used longest ago, and the next new bucket replaces it.
  await assertRejects(() => takeRates(theirs), ApiError, "Too many requests");
  await takeRates(bucketsFor(["view"], { ip: "198.19.0.1" }));
  assertEquals(localCountSize(), 10_000);
  await takeRates(mine);
  await assertRejects(() => takeRates(theirs), ApiError, "Too many requests");
});
