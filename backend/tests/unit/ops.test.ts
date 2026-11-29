// The indexer's ops job (lite-indexer/jobs/ops.ts; docs/DESIGN-stellar-parity.md §6.11): every 10 minutes it reads the
// sponsor's and the keeper's XLM from Horizon and warns when either holds less than its threshold (LITE_SPONSOR_MIN_XLM,
// LITE_KEEPER_MIN_XLM, 100 XLM each unless set). The warning names which account (its role and public key), what it
// holds and the threshold, and never a secret; at or above the threshold nothing is said. A balance Horizon can't answer
// fails the run with that error, recorded as the job's failure (lite.job_runs ok false), never as a low balance; an
// account Horizon doesn't know (a testnet reset removes it) holds nothing, and is warned about. Run records older than a
// week are dropped.
import { Keypair } from "@stellar/stellar-sdk";
import { assert, assertEquals, assertRejects } from "jsr:@std/assert@1";
import { fakeSql, type Row, setTestEnv, SPONSOR } from "../fixtures/routes/harness.ts";

setTestEnv();
const KEEPER = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(4) as any);
Deno.env.set("KEEPER_SECRET", KEEPER.secret());
for (const name of ["LITE_SPONSOR_MIN_XLM", "LITE_KEEPER_MIN_XLM", "LITE_KEEPER"]) Deno.env.delete(name);
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { ops } = await import("../../supabase/functions/lite-indexer/jobs/ops.ts");
const { runJobs } = await import("../../supabase/functions/lite-indexer/index.ts");

/** What Horizon holds for each account: its XLM as Horizon writes it, "missing" (404), "down" (500 with Horizon's
 *  problem JSON) or "garbled" (502 with a body that isn't JSON, as a proxy in front of Horizon might answer). */
let accounts: Record<string, string> = {};
globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
  const req = input instanceof Request ? input : new Request(String(input), init);
  const url = new URL(req.url);
  const id = url.pathname.split("/")[2];
  if (url.host !== "horizon-testnet.stellar.org" || !url.pathname.startsWith("/accounts/")) return new Response("offline", { status: 503 });
  const xlm = accounts[id] ?? "missing";
  if (xlm === "down") return Response.json({ type: "https://stellar.org/horizon-errors/server_error", title: "Internal Server Error", status: 500 }, { status: 500 });
  if (xlm === "garbled") return new Response("<html><body>Bad gateway</body></html>", { status: 502 });
  if (xlm === "missing") return Response.json({ title: "Resource Missing", status: 404 }, { status: 404 });
  return Response.json({
    id,
    account_id: id,
    sequence: "1",
    subentry_count: 0,
    num_sponsoring: 0,
    num_sponsored: 0,
    signers: [],
    balances: [{ balance: xlm, buying_liabilities: "0.0000000", selling_liabilities: "0.0000000", asset_type: "native" }],
  });
}) as typeof fetch;

/** The database: lite.job_runs exists, holds 2 runs over a week old, and keeps every run recorded. */
const recorded: unknown[][] = [];
replaceSql(fakeSql((q, p) => {
  if (q === "select to_regclass(?) is not null as present") return [{ present: true }];
  if (q === "delete from lite.job_runs where started_at < now() - interval '7 days'") return Object.assign([] as Row[], { count: 2 });
  if (q === "select max(started_at) as last from lite.job_runs where job = ?") return [{ last: null }];
  if (q.startsWith("insert into lite.job_runs")) {
    recorded.push(p);
    return [];
  }
  throw new Error(`unexpected query: ${q}`);
}));

/** Runs `fn` with these variables set (undefined: unset) and console.warn captured; answers its result (or error) and
 *  the warnings. */
async function watched<T>(vars: Record<string, string | undefined>, fn: () => Promise<T>): Promise<{ out: T | Error; warnings: string[] }> {
  const before = Object.fromEntries(Object.keys(vars).map((k) => [k, Deno.env.get(k)]));
  const apply = (vs: Record<string, string | undefined>) => {
    for (const [k, v] of Object.entries(vs)) v === undefined ? Deno.env.delete(k) : Deno.env.set(k, v);
  };
  const warn = console.warn;
  const warnings: string[] = [];
  console.warn = (...args: unknown[]) => void warnings.push(args.map(String).join(" "));
  apply(vars);
  try {
    return { out: await fn().catch((err) => err as Error), warnings };
  } finally {
    console.warn = warn;
    apply(before);
  }
}

const S = SPONSOR.publicKey();
const K = KEEPER.publicKey();
/** No warning, and no result, holds either secret key. */
function noSecret(...texts: string[]): void {
  for (const text of texts) assert(!text.includes(SPONSOR.secret()) && !text.includes(KEEPER.secret()), "a secret key was printed");
}

Deno.test("a sponsor or keeper below its threshold is warned about, naming which account, what it holds and the threshold, never a secret", async () => {
  accounts = { [S]: "99.9999999", [K]: "250.0000000" };
  const low = await watched({}, () => ops());
  assert(!(low.out instanceof Error), String(low.out));
  assertEquals(low.warnings, [`ops: the sponsor ${S} holds 99.9999999 XLM, under 100 XLM: top it up`]);
  assertEquals(low.out, {
    sponsor: { address: S, xlm: "99.9999999", min: 100, low: true },
    keeper: { address: K, xlm: "250", min: 100, low: false },
    prunedRuns: 2,
  });
  noSecret(...low.warnings, JSON.stringify(low.out));
  // The keeper's own threshold: under 500 XLM it is the one warned about, by its role and key.
  const keeper = await watched({ LITE_KEEPER_MIN_XLM: "500" }, () => ops());
  assertEquals(keeper.warnings, [
    `ops: the sponsor ${S} holds 99.9999999 XLM, under 100 XLM: top it up`,
    `ops: the keeper ${K} holds 250 XLM, under 500 XLM: top it up`,
  ]);
  noSecret(...keeper.warnings);
  // An account Horizon doesn't know (a testnet reset removed it) holds nothing: warned about as well.
  accounts = { [S]: "1000.0000000" };
  const gone = await watched({}, () => ops());
  assertEquals(gone.warnings, [`ops: the keeper ${K} holds 0 XLM, under 100 XLM: top it up`]);
});

Deno.test("at or above its threshold an account isn't warned about", async () => {
  accounts = { [S]: "100.0000000", [K]: "100.0000001" };
  const even = await watched({}, () => ops());
  assertEquals(even.warnings, []);
  assertEquals(even.out, {
    sponsor: { address: S, xlm: "100", min: 100, low: false },
    keeper: { address: K, xlm: "100.0000001", min: 100, low: false },
    prunedRuns: 2,
  });
  // The thresholds as set: 40 and 60 XLM.
  accounts = { [S]: "40.0000000", [K]: "60.0000000" };
  assertEquals((await watched({ LITE_SPONSOR_MIN_XLM: "40", LITE_KEEPER_MIN_XLM: "60" }, () => ops())).warnings, []);
});

Deno.test("a balance Horizon can't answer fails the run with an error saying whose and why, recorded as the job's failure, never as a low balance; the other account is still read and warned about", async () => {
  accounts = { [S]: "down", [K]: "500.0000000" };
  const down = await watched({}, () => ops());
  assert(down.out instanceof Error, "the run fails");
  assertEquals(down.out.message, `couldn't read the sponsor's XLM (${S}): Horizon answered 500`);
  // Logged as what it is, never as a low balance.
  assertEquals(down.warnings, [`ops: couldn't read the sponsor's XLM (${S}): Horizon answered 500`]);
  // An answer that isn't Horizon's JSON: still an error, never a balance.
  accounts = { [S]: "500.0000000", [K]: "garbled" };
  const garbled = await watched({}, () => ops());
  assert(garbled.out instanceof Error, "the run fails");
  assertEquals(garbled.out.message, `couldn't read the keeper's XLM (${K}): Horizon's answer couldn't be read`);
  assert(!garbled.warnings.some((w) => w.includes("top it up")), "no low-balance warning");
  // The keeper is still read, and warned about when it is low, whatever the sponsor's read did.
  accounts = { [S]: "down", [K]: "5.0000000" };
  const both = await watched({}, () => ops());
  assert(both.out instanceof Error, "the run fails");
  assertEquals(both.warnings.sort(), [
    `ops: couldn't read the sponsor's XLM (${S}): Horizon answered 500`,
    `ops: the keeper ${K} holds 5 XLM, under 100 XLM: top it up`,
  ]);
  // Through the indexer's run: the job's result is that error, and its run is recorded as failed.
  accounts = { [S]: "down", [K]: "500.0000000" };
  recorded.length = 0;
  const run = await watched({}, () => runJobs([{ name: "ops", run: ops, every: 10 * 60_000 }]));
  assert(!(run.out instanceof Error), String(run.out));
  assertEquals((run.out as Record<string, unknown>).ops, { error: `couldn't read the sponsor's XLM (${S}): Horizon answered 500` });
  assertEquals(recorded.length, 1);
  assertEquals([recorded[0][0], recorded[0][3]], ["ops", false]);
  assert(!run.warnings.some((w) => w.includes("top it up")), "no low-balance warning");
  noSecret(...down.warnings, ...both.warnings, ...run.warnings, JSON.stringify(run.out), JSON.stringify(recorded));
});
