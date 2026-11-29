// Calls to lite-indexer (lite-indexer/index.ts handle, _shared/cron.ts; docs/DESIGN-stellar-parity.md §6.1): a call
// runs the jobs when it carries the moment it was made (x-cron-at) and the HMAC-SHA256 of that moment under
// LITE_CRON_SECRET (x-cron-signature), the moment is at most 120 s behind the indexer's clock and 30 s ahead of it, and
// no call for that moment was answered before (lite.indexer_calls, migration 20261121000019). Everything else is 403
// with no job run: the secret itself, any other signature, a moment out of time, a call sent again, every call while
// LITE_CRON_SECRET is unset. A call refused for its headers makes no query at all; when the database can't record the
// call, 503. The signature is the cron job's (migration 20261011000002, pgcrypto), pinned by one vector that
// backend/tests/sql/indexer_cron_test.sql checks too.
import { assert, assertEquals } from "jsr:@std/assert@1";
import { fakeSql, setTestEnv } from "../fixtures/routes/harness.ts";

setTestEnv();
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { firstCall, handle, runJobs } = await import("../../supabase/functions/lite-indexer/index.ts");
const { CRON_AT_HEADER, CRON_MAX_AGE_S, CRON_MAX_AHEAD_S, CRON_SIGNATURE_HEADER, cronHeaders, cronSignature, verifyCronCall } = await import(
  "../../supabase/functions/_shared/cron.ts"
);

// Secrets and signatures are compared with ===, never with assertEquals, so a failure prints neither.

const SECRET = "test-cron-secret-0123456789abcdef";
/** 2026-11-21 00:00 UTC: 1795219200 s. */
const NOW = Date.UTC(2026, 10, 21);
const AT = NOW / 1000;
/** HMAC-SHA256("lite-indexer:1795219200") under SECRET, in hex: what the cron job's SQL sends for that moment. */
const VECTOR = "42a28845c4f113a9208ea5985d1b9d367305c463dc44fd613b3d29b3ad7d9539";
/** firstCall's statement, as the stand-in database sees it. */
const CLAIM =
  "with expired as (delete from lite.indexer_calls where received_at < now() - interval '1 day') insert into lite.indexer_calls (at) values (?) on conflict (at) do nothing returning at";
/** A driver's error can carry its connection URL, password included. */
const DOWN = "connect ECONNREFUSED (postgres://lite_api:not-a-password@db.example.test:5432/postgres)";

async function withEnvAsync<T>(vars: Record<string, string | undefined>, fn: () => Promise<T>): Promise<T> {
  const before = Object.fromEntries(Object.keys(vars).map((k) => [k, Deno.env.get(k)]));
  const apply = (vs: Record<string, string | undefined>) => {
    for (const [k, v] of Object.entries(vs)) v === undefined ? Deno.env.delete(k) : Deno.env.set(k, v);
  };
  apply(vars);
  try {
    return await fn();
  } finally {
    apply(before);
  }
}

/** The database behind firstCall: lite.indexer_calls exists unless `absent` (then the claim fails, as in Postgres),
 *  and holds the moments in `claimed`. `down` makes the claim (or, with "lookup", the check for the table) throw.
 *  Every query is recorded. */
function callsDb(opts: { absent?: boolean; down?: "claim" | "lookup" } = {}) {
  const db = { queries: [] as string[], claimed: new Set<number>() };
  replaceSql(fakeSql((q, params) => {
    db.queries.push(q);
    if (q === "select to_regclass(?) is not null as present" && params[0] === "lite.indexer_calls") {
      if (opts.down === "lookup") throw new Error(DOWN);
      return [{ present: !opts.absent }];
    }
    if (q === CLAIM) {
      if (opts.absent) throw new Error('relation "lite.indexer_calls" does not exist');
      if (opts.down === "claim") throw new Error(DOWN);
      const at = Number(params[0]);
      if (db.claimed.has(at)) return [];
      db.claimed.add(at);
      return [{ at }];
    }
    throw new Error(`unexpected query: ${q}`);
  }));
  return db;
}

/** Sends one request with these headers to the indexer, LITE_CRON_SECRET set to `secret` (undefined: unset) and the
 *  clock at `now`; the jobs stand-in counts its runs. */
async function send(
  headers: Record<string, string>,
  opts: { secret?: string | undefined; now?: number; method?: string } = {},
): Promise<{ status: number; body: unknown; ran: number }> {
  let ran = 0;
  const run = () => {
    ran++;
    return Promise.resolve({ ran: true });
  };
  const secret = "secret" in opts ? opts.secret : SECRET;
  const method = opts.method ?? "POST";
  const req = new Request("http://indexer.test/lite-indexer", { method, headers, body: method === "POST" ? "{}" : undefined });
  const res = await withEnvAsync({ LITE_CRON_SECRET: secret }, () => handle(req, run, () => opts.now ?? NOW));
  return { status: res.status, body: await res.json(), ran };
}

const FORBIDDEN = { error: "forbidden" };

/** Calls refused for their headers alone, each with what is wrong with it. */
async function refusedVariants(): Promise<[string, Record<string, string>][]> {
  const good = await cronHeaders(SECRET, NOW);
  const sig = good[CRON_SIGNATURE_HEADER];
  return [
    ["signed under another secret", await cronHeaders(SECRET + "x", NOW)],
    ["the next second's signature", { [CRON_AT_HEADER]: String(AT), [CRON_SIGNATURE_HEADER]: await cronSignature(SECRET, AT + 1) }],
    ["its last hex digit changed", { ...good, [CRON_SIGNATURE_HEADER]: sig.slice(0, -1) + (sig.endsWith("0") ? "1" : "0") }],
    ["the signature in uppercase hex", { ...good, [CRON_SIGNATURE_HEADER]: sig.toUpperCase() }],
    ["63 hex digits", { ...good, [CRON_SIGNATURE_HEADER]: sig.slice(0, 63) }],
    ["65 hex digits", { ...good, [CRON_SIGNATURE_HEADER]: sig + "0" }],
    ["the secret as the signature", { ...good, [CRON_SIGNATURE_HEADER]: SECRET }],
    ["a moment that isn't a number", { ...good, [CRON_AT_HEADER]: "now" }],
    ["a moment with a leading zero", { ...good, [CRON_AT_HEADER]: `0${AT}` }],
    ["a moment in milliseconds", { ...good, [CRON_AT_HEADER]: String(NOW) }],
    ["no signature", { [CRON_AT_HEADER]: good[CRON_AT_HEADER] }],
    ["no moment", { [CRON_SIGNATURE_HEADER]: sig }],
    ["no headers", {}],
  ];
}

Deno.test("a call signed for now runs the jobs once and answers their results", async () => {
  const db = callsDb();
  const r = await send(await cronHeaders(SECRET, NOW));
  assertEquals([r.status, r.body, r.ran], [200, { ran: true }, 1]);
  assertEquals([...db.claimed], [AT]);
});

Deno.test("the cron secret itself is refused: a call that sends it gets 403 and runs nothing; so does a bare GET", async () => {
  const db = callsDb();
  const sent = await send({ "x-cron-secret": SECRET });
  assertEquals([sent.status, sent.body, sent.ran], [403, FORBIDDEN, 0]);
  // local-stack.sh reads this 403 as "the indexer is up".
  const bare = await send({}, { method: "GET" });
  assertEquals([bare.status, bare.body, bare.ran], [403, FORBIDDEN, 0]);
  assertEquals(db.queries, []);
});

Deno.test("with LITE_CRON_SECRET unset or blank, even a call signed with the right secret gets 403", async () => {
  const db = callsDb();
  const headers = await cronHeaders(SECRET, NOW);
  for (const secret of [undefined, "   "]) {
    const r = await send(headers, { secret });
    assertEquals([JSON.stringify(secret), r.status, r.body, r.ran], [JSON.stringify(secret), 403, FORBIDDEN, 0]);
  }
  assertEquals(db.queries, []);
  // The same call with the secret set runs, so the refusals above were the missing secret's.
  assertEquals((await send(headers)).status, 200);
});

Deno.test("a call signed otherwise, malformed or missing a header gets 403 and runs nothing", async () => {
  callsDb();
  for (const [what, headers] of await refusedVariants()) {
    const r = await send(headers);
    assertEquals([what, r.status, r.body, r.ran], [what, 403, FORBIDDEN, 0]);
  }
});

Deno.test("a call refused for its headers or for a missing secret makes no query at all", async () => {
  const db = callsDb();
  for (const [, headers] of await refusedVariants()) await send(headers);
  await send({ "x-cron-secret": SECRET });
  await send(await cronHeaders(SECRET, NOW), { secret: undefined });
  await send(await cronHeaders(SECRET, NOW - (CRON_MAX_AGE_S + 1) * 1000));
  assertEquals(db.queries, []);
});

Deno.test("the window: a moment up to 120 s behind the indexer's clock and 30 s ahead of it runs; a second more is 403", async () => {
  assertEquals([CRON_MAX_AGE_S, CRON_MAX_AHEAD_S], [120, 30]);
  callsDb();
  // Each moment differs, so answering a moment once plays no part here.
  for (const [offset, status] of [[-120, 200], [-121, 403], [30, 200], [31, 403], [-3_600, 403], [3_600, 403]]) {
    const r = await send(await cronHeaders(SECRET, NOW + offset * 1000));
    assertEquals([offset, r.status, r.ran], [offset, status, status === 200 ? 1 : 0]);
  }
  // The same holds with the indexer's clock moved instead of the call's.
  const headers = await cronHeaders(SECRET, NOW);
  assertEquals((await send(headers, { now: NOW + 121_000 })).status, 403);
  assertEquals((await send(headers, { now: NOW - 31_000 })).status, 403);
});

Deno.test("each signed moment is answered once: the same call again gets 403 and runs nothing", async () => {
  const db = callsDb();
  const headers = await cronHeaders(SECRET, NOW);
  const first = await send(headers);
  const again = await send(headers);
  assertEquals([first.status, again.status, again.body, first.ran + again.ran], [200, 403, FORBIDDEN, 1]);
  assertEquals(db.queries.filter((q) => q === CLAIM).length, 2);
  // The next minute's call runs.
  assertEquals((await send(await cronHeaders(SECRET, NOW + 60_000), { now: NOW + 60_000 })).status, 200);
});

Deno.test("before migration 19 the window alone applies; a database that can't record the call gets 503, with no job run", async () => {
  callsDb({ absent: true });
  const headers = await cronHeaders(SECRET, NOW);
  const r = await send(headers);
  assertEquals([r.status, r.ran], [200, 1]);
  assertEquals(await firstCall(AT), true);
  const warn = console.warn;
  const warnings: string[] = [];
  console.warn = (...args: unknown[]) => void warnings.push(args.join(" "));
  try {
    for (const down of ["claim", "lookup"] as const) {
      callsDb({ down });
      const failed = await send(headers);
      assertEquals([down, failed.status, failed.body, failed.ran], [down, 503, { error: "unavailable" }, 0]);
    }
  } finally {
    console.warn = warn;
  }
  assertEquals(warnings.length, 2);
  assert(warnings.every((w) => !w.includes("not-a-password") && w.includes("<url>")), "the log line keeps no connection URL");
});

Deno.test("the jobs' results are answered with every URL stripped; a run that throws is 500, logged as one line of text", async () => {
  // pg_net keeps every answer in net._http_response, so the answer never quotes an RPC's, a provider's or the
  // database's URL, a key or password in it, whichever job wrote it.
  callsDb();
  const keyed = "https://user:FAKEKEY0123456789@rpc.example/v1";
  const keyedError = () => Object.assign(new Error(`error sending request for url (${keyed})`), { config: { url: keyed } });
  const call = async (at: number, run: () => Promise<Record<string, unknown>>) => {
    const req = new Request("http://indexer.test/lite-indexer", { method: "POST", headers: await cronHeaders(SECRET, at), body: "{}" });
    return await withEnvAsync({ LITE_CRON_SECRET: SECRET }, () => handle(req, run, () => at));
  };
  const jobs = () =>
    runJobs([
      { name: "watch", run: () => Promise.reject(keyedError()) },
      { name: "refprices", run: () => Promise.resolve({ errors: [`quotes: ${keyed}`], n: 2n }) },
      { name: "graduate", run: () => Promise.resolve({ v2: { error: `${keyed} failed` } }) },
    ], () => NOW);
  const warn = console.warn;
  const error = console.error;
  const errors: unknown[][] = [];
  console.warn = () => {};
  console.error = (...args: unknown[]) => void errors.push(args);
  let answered: Response;
  let failed: Response;
  try {
    answered = await call(NOW, jobs);
    failed = await call(NOW + 60_000, () => Promise.reject(keyedError()));
  } finally {
    console.warn = warn;
    console.error = error;
  }
  const text = await answered.text();
  assertEquals([answered.status, JSON.parse(text)], [200, {
    watch: { error: "error sending request for url (<url>" },
    refprices: { errors: ["quotes: <url>"], n: "2" },
    graduate: { v2: { error: "<url> failed" } },
    ms: 0,
  }]);
  assertEquals([failed.status, await failed.json()], [500, { error: "internal" }]);
  assertEquals(errors.length, 1);
  assert(errors[0].every((a) => typeof a === "string"), `only text is logged: ${Deno.inspect(errors[0])}`);
  assert((errors[0][1] as string).startsWith("Error: error sending request for url (<url>"), String(errors[0][1]));
  for (const leak of ["FAKEKEY", "rpc.example"]) assert(!text.includes(leak) && !Deno.inspect(errors).includes(leak), leak);
});

Deno.test("the signature is HMAC-SHA256 of 'lite-indexer:' and the moment in lowercase hex, as the cron job's SQL makes it", async () => {
  assertEquals([CRON_AT_HEADER, CRON_SIGNATURE_HEADER], ["x-cron-at", "x-cron-signature"]);
  assert(await cronSignature(SECRET, AT) === VECTOR, "the vector backend/tests/sql/indexer_cron_test.sql checks too");
  const headers = await cronHeaders(SECRET, NOW + 999);
  assert(headers[CRON_AT_HEADER] === String(AT) && headers[CRON_SIGNATURE_HEADER] === VECTOR, "a call made during that second");
  assertEquals(await verifyCronCall(new Headers({ "x-cron-at": String(AT), "x-cron-signature": VECTOR }), SECRET, NOW), AT);
  assertEquals(await verifyCronCall(new Headers({ "x-cron-at": String(AT), "x-cron-signature": VECTOR }), "", NOW), null);
});

Deno.test("the signature is checked with WebCrypto's verify, which compares in constant time", async () => {
  const subtle = crypto.subtle;
  const original = subtle.verify;
  const own = Object.hasOwn(subtle, "verify");
  let verifies = 0;
  subtle.verify = function (this: SubtleCrypto, ...args: Parameters<SubtleCrypto["verify"]>) {
    const algorithm = args[0];
    if (algorithm === "HMAC" || (typeof algorithm === "object" && algorithm.name === "HMAC")) verifies++;
    return original.apply(this, args);
  } as SubtleCrypto["verify"];
  try {
    const good = await cronHeaders(SECRET, NOW);
    assertEquals(await verifyCronCall(new Headers(good), SECRET, NOW), AT);
    assertEquals(verifies, 1);
    const wrong = { ...good, [CRON_SIGNATURE_HEADER]: good[CRON_SIGNATURE_HEADER].replace(/^./, (c) => (c === "0" ? "1" : "0")) };
    assertEquals(await verifyCronCall(new Headers(wrong), SECRET, NOW), null);
    assertEquals(verifies, 2);
    // A malformed call never gets that far.
    assertEquals(await verifyCronCall(new Headers({ ...good, [CRON_SIGNATURE_HEADER]: "x" }), SECRET, NOW), null);
    assertEquals(verifies, 2);
  } finally {
    if (own) subtle.verify = original;
    else delete (subtle as { verify?: unknown }).verify;
  }
});
