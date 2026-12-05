// lite-indexer: called every minute by pg_cron with a signed call (_shared/cron.ts: the moment of the call and its HMAC
// under the cron secret, never the secret), answered once per signed moment (handle below). Runs the jobs of
// jobs/<name>.ts in the order below within a 45 s budget (the cron job's HTTP call gives up after 55 s), and records
// each run in lite.job_runs once migration 05 has created it. docs/DESIGN-stellar-parity.md §6.1.
//
// Contracts v2 (docs/DESIGN-stellar-contracts-v2.md §20.5, §20.6) runs inside the same jobs: main_events reads both
// generations, each from a cursor of its own, so a deployment of either never clears the other's rows (v2_events.ts
// indexGenerations); watch reads v1's watched contracts and then v2's (launch tokens' rewards);
// graduate is v2's keeper (v2_keeper.ts), v1's graduations and, every 10 minutes, v2's fee sweeps; ttl's rotation
// includes v2's entries (_shared/ttl.ts).
//
// Last, hourly, housekeeping drops the rows nothing reads any more (sign-in challenges, swap quotes, plans, refresh
// tokens and settled upload tickets, each past its own retention), within a budget of its own (jobs/housekeeping.ts).
import "../_shared/node_globals.ts";
import { verifyCronCall } from "../_shared/cron.ts";
import { sql, tableExists } from "../_shared/db.ts";
import { checkEnv, env } from "../_shared/env.ts";
import { errorText, json, redactDeep, redactUrls } from "../_shared/http.ts";
import { earn } from "./jobs/earn.ts";
import { graduate } from "./jobs/graduate.ts";
import { housekeeping } from "./jobs/housekeeping.ts";
import { media } from "./jobs/media.ts";
import { ops } from "./jobs/ops.ts";
import { sponsorWatch } from "./jobs/sponsor_watch.ts";
import { purge } from "./jobs/purge.ts";
import { reconcile } from "./jobs/reconcile.ts";
import { refprices } from "./jobs/refprices.ts";
import { settlePending } from "./jobs/settle.ts";
import { ttl } from "./jobs/ttl.ts";
import { watchContracts } from "./jobs/watch.ts";
import { indexGenerations, watchV2 } from "./v2_events.ts";
import { keeperV2, keeperV2Fees } from "./v2_keeper.ts";

const MINUTE = 60_000;

/** Runs `parts` in order, each whatever the others do, and answers each one's result or error by name (its message, URLs
 *  stripped: errorText). Throws only when every part failed, so the run is recorded as failed then. */
export async function inTurn(parts: Record<string, () => Promise<unknown>>): Promise<Record<string, unknown>> {
  const out: Record<string, unknown> = {};
  const errors: unknown[] = [];
  for (const [name, run] of Object.entries(parts)) {
    try {
      out[name] = await run();
    } catch (err) {
      errors.push(err);
      out[name] = { error: errorText(err, 200) };
    }
  }
  if (errors.length === Object.keys(parts).length && errors.length > 0) throw errors[0];
  return out;
}

/** v1's watched launch tokens and pools (jobs/watch.ts), then v2's launch tokens. */
const watchBoth = () => inTurn({ v1: watchContracts, v2: () => watchV2() });

/** v2's keeper first (the live generation, §20.6), then v1's graduations, then v2's fee sweeps when due. */
const keepBoth = () => inTurn({ v2: () => keeperV2(), v1: graduate, fees: () => keeperV2Fees() });

export interface Job {
  name: string;
  /** Null: not written yet, skipped. */
  run: (() => Promise<unknown>) | null;
  /** At most once per this many milliseconds; unset, every run. */
  every?: number;
  /** Starts only in the run's first LATE_MS. */
  late?: boolean;
  /** Signs with the keeper's or the sponsor's key: skipped while LITE_KEEPER=off, so a package's local stack never
   *  races the shared keys (§6.17). */
  keeper?: boolean;
}

export const JOBS: Job[] = [
  { name: "main_events", run: () => indexGenerations() },
  { name: "watch", run: watchBoth },
  { name: "refprices", run: refprices },
  { name: "settle", run: settlePending },
  { name: "graduate", run: keepBoth, keeper: true },
  { name: "ttl", run: ttl, late: true, keeper: true },
  { name: "reconcile", run: reconcile, every: 10 * MINUTE, late: true },
  { name: "earn", run: earn, every: 10 * MINUTE, late: true },
  { name: "ops", run: ops, every: 10 * MINUTE, late: true },
  { name: "sponsor_watch", run: sponsorWatch, every: 10 * MINUTE, late: true },
  { name: "media", run: media, every: 10 * MINUTE, late: true },
  { name: "purge", run: purge, every: 24 * 60 * MINUTE, late: true },
  { name: "housekeeping", run: () => housekeeping(), every: 60 * MINUTE, late: true },
];

/** No job starts once BUDGET_MS have passed, and no late one once LATE_MS have. */
export const BUDGET_MS = 45_000;
export const LATE_MS = 40_000;

/** Runs every job that is due, in order, but the keeper's while LITE_KEEPER=off. Answers each job's result (or its
 *  error's message, URLs stripped: errorText; or why it was skipped) by name. */
export async function runJobs(jobs: Job[] = JOBS, now: () => number = Date.now): Promise<Record<string, unknown>> {
  const started = now();
  const out: Record<string, unknown> = {};
  const recording = await tableExists("lite.job_runs").catch(() => false);
  const keeper = env.keeperEnabled;
  for (const job of jobs) {
    if (!job.run) continue;
    if (job.keeper && !keeper) {
      out[job.name] = { skipped: "LITE_KEEPER=off" };
      continue;
    }
    const elapsed = now() - started;
    if (elapsed >= BUDGET_MS || (job.late && elapsed >= LATE_MS)) {
      out[job.name] = { skipped: `out of time after ${Math.round(elapsed / 1000)} s` };
      continue;
    }
    if (job.every && !(await due(job, job.every, recording, now()))) continue;
    const at = now();
    let ok = true;
    let result: unknown;
    try {
      result = await job.run();
    } catch (err) {
      ok = false;
      result = { error: errorText(err, 200) };
    }
    out[job.name] = result;
    if (recording) await recordRun(job.name, at, now() - at, ok, result);
  }
  out.ms = now() - started;
  return out;
}

/** A periodic job is due when its last recorded run is a period ago. Before lite.job_runs exists nothing records
 *  runs, so it runs in the first minute of each period instead. */
async function due(job: Job, every: number, recording: boolean, now: number): Promise<boolean> {
  if (recording) {
    try {
      const rows = await sql()`select max(started_at) as last from lite.job_runs where job = ${job.name}`;
      const last = rows[0]?.last as Date | null;
      // Half a minute's slack: the cron fires every minute, never exactly on the period.
      return !last || now - new Date(last).getTime() >= every - 30_000;
    } catch {
      // the clock decides, as before migration 05
    }
  }
  return now % every < MINUTE;
}

/** A job's result as it is stored in lite.job_runs and answered to the cron call: its JSON (bigints as decimal
 *  strings), every URL in its strings replaced by "<url>" (redactDeep). A job's own text can quote a URL, an RPC's key or
 *  the database's password in it, and both places are readable beyond this function: pg_net keeps the answers in
 *  net._http_response, and the project's logs and tables are shared. */
export function publicResult(result: unknown): unknown {
  const text = JSON.stringify(result ?? null, (_k, v) => (typeof v === "bigint" ? v.toString() : v));
  return redactDeep(JSON.parse(text ?? "null"));
}

/** One row per run, into lite.job_runs (job text, started_at timestamptz, ms integer, ok boolean, result jsonb), its
 *  result as publicResult gives it. A run that can't be recorded (its result included, should it not be JSON) is
 *  logged; the next job still runs. */
async function recordRun(job: string, startedAt: number, ms: number, ok: boolean, result: unknown): Promise<void> {
  try {
    const value = publicResult(result);
    await sql()`insert into lite.job_runs (job, started_at, ms, ok, result) values (${job}, ${new Date(startedAt)}, ${ms}, ${ok}, ${sql().json(value as any)})`;
  } catch (err) {
    console.warn("job_runs: run not recorded", job, errorText(err, 120));
  }
}

/** Whether this is the first call signed for the moment `at`: the moment is recorded in lite.indexer_calls (migration
 *  20261121000019), and a call whose moment is recorded already is not the first, so a call sent again within its
 *  window never runs the jobs a second time. Moments recorded more than a day ago, long outside any call's window, are
 *  deleted in the same statement. Until that migration is applied (hosted applies migrations by hand) nothing is
 *  recorded, and the window alone applies. A database error throws: the caller refuses the call. */
export async function firstCall(at: number): Promise<boolean> {
  if (!(await tableExists("lite.indexer_calls"))) return true;
  const rows = await sql()`
    with expired as (delete from lite.indexer_calls where received_at < now() - interval '1 day')
    insert into lite.indexer_calls (at) values (${at}) on conflict (at) do nothing returning at`;
  return rows.length === 1;
}

/** One request to the indexer. A call signed under LITE_CRON_SECRET (_shared/cron.ts verifyCronCall) for a moment
 *  inside its window, and the first for that moment, runs the jobs (`run`) and answers their results (publicResult:
 *  URLs stripped); a run that throws is answered 500 and logged as one line, URLs stripped too. Anything else is
 *  403, without a job run: a call with no signature, a bad one or one out of time is refused before any query, and so is
 *  every call while LITE_CRON_SECRET is unset; a moment answered already is refused after its lookup. When the database
 *  can't say whether the call is the first, 503, still without a job run. The method isn't checked: a bare GET gets
 *  403 like any unsigned call, which local-stack.sh reads as "up". `now` is the clock the window is read on. */
export async function handle(
  req: Request,
  run: () => Promise<Record<string, unknown>> = () => runJobs(),
  now: () => number = Date.now,
): Promise<Response> {
  const secret = env.cronSecret;
  const at = secret ? await verifyCronCall(req.headers, secret, now()) : null;
  if (at === null) return json({ error: "forbidden" }, 403);
  let first: boolean;
  try {
    first = await firstCall(at);
  } catch (err) {
    console.warn("lite-indexer: call refused, couldn't record it", redactUrls(String((err as Error)?.message ?? err)).slice(0, 120));
    return json({ error: "unavailable" }, 503);
  }
  if (!first) return json({ error: "forbidden" }, 403);
  try {
    return json(publicResult(await run()));
  } catch (err) {
    console.error("unhandled", errorText(err, 500, true));
    return json({ error: "internal" }, 500);
  }
}

if (import.meta.main) {
  // Refuses to start on a missing or unsafe setting (env.ts checkEnv): without the lite_api role's connection, rather
  // than reaching the database another way, or with one that turns TLS off for a database off this machine; with an
  // unknown network, or a STELLAR_RPC_URL that isn't https (plain http only for a testnet RPC on this machine) or, off
  // testnet, carries a user name or password; with a LITE_MIN_BUILD that isn't a whole build number; or with a rate
  // ceiling (LITE_RATE_*_GLOBAL) or a daily media budget (LITE_MEDIA_*_PER_DAY) that isn't a whole number, or, where
  // Postgres is sent it as an int, is above one. No job reads LITE_JWT_SECRET, the API's session key, so it isn't
  // asked for here.
  checkEnv();
  // Wrapped, so the server's second argument (its connection info) never reaches `run`.
  Deno.serve((req) => handle(req));
}
