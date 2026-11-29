// The indexer's hourly housekeeping (lite-indexer/jobs/housekeeping.ts; docs/DESIGN-stellar-parity.md §6.1): each table
// is swept with its own statement, in batches of BATCH, until a batch comes back short, MAX_BATCHES have run or the
// run's BUDGET_MS have passed; a table cut short is named in `more`; refresh tokens and upload tickets wait for their
// migrations; a failing table is reported and the rest still run, and the run fails only when every table failed.
//
// The database is a stand-in that answers the job's own statements with a count of rows deleted, as Postgres would. What
// each statement deletes and keeps runs on Postgres in backend/tests/sql/housekeeping_test.sql, as lite_api; the last
// test here checks that the SQL test runs these very statements.
import { Keypair } from "@stellar/stellar-sdk";
import { assert, assertEquals, assertRejects } from "jsr:@std/assert@1";
import { fakeSql, goOffline, type Row, setTestEnv } from "../fixtures/routes/harness.ts";

setTestEnv();
goOffline();
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { UPLOAD_URL_SPENT_S } = await import("../../supabase/functions/_shared/media.ts");
const { createChallenge } = await import("../../supabase/functions/_shared/auth.ts");
const { BATCH, BUDGET_MS, housekeeping, MAX_BATCHES } = await import(
  "../../supabase/functions/lite-indexer/jobs/housekeeping.ts"
);

type Table = "authNonces" | "swapQuotes" | "plans" | "authRefresh" | "mediaUploads";
const TABLES: Table[] = ["authNonces", "swapQuotes", "plans", "authRefresh", "mediaUploads"];

/** Each table's delete, as the job sends it (whitespace collapsed, parameters as "?"): the retention it keeps. */
const STATEMENTS: Record<Table, string> = {
  authNonces:
    "delete from lite.auth_nonces where nonce in (select nonce from lite.auth_nonces where used_at is not null or expires_at < now() limit ?)",
  swapQuotes:
    "delete from lite.swap_quotes where id in (select id from lite.swap_quotes where expires_at < now() - interval '1 hour' limit ?)",
  plans:
    "delete from lite.plans where id in (select p.id from lite.plans p where p.expires_at < now() - interval '1 day' and not exists " +
    "(select 1 from lite.tx_log t where t.plan_id = p.id and t.status = 'pending') limit ?)",
  // _shared/auth.ts deleteExpiredRefresh, which a refresh's own cleanup sends too (session.test.ts checks both).
  authRefresh:
    "with settled as ( select e.family from (select distinct family from lite.auth_refresh where expires_at < now() - interval '7 days' " +
    "and revoked_at is not null) e where not exists (select 1 from lite.auth_refresh f where f.family = e.family and f.revoked_at is null " +
    "and f.expires_at >= now() - interval '7 days')) delete from lite.auth_refresh where id in (select id from lite.auth_refresh " +
    "where expires_at < now() - interval '7 days' and (revoked_at is null or family in (select family from settled)) limit ?)",
  mediaUploads:
    "delete from lite.media_uploads where path in (select path from lite.media_uploads where created_at < now() - interval '7 days' " +
    "and (status in ('verified', 'missing') or (status = 'rejected' and deleted_at is not null " +
    "and deleted_at >= created_at + make_interval(secs => ?))) limit ?)",
};
/** The parameters each delete is sent with. */
const PARAMS: Record<Table, unknown[]> = {
  authNonces: [BATCH],
  swapQuotes: [BATCH],
  plans: [BATCH],
  authRefresh: [BATCH],
  mediaUploads: [UPLOAD_URL_SPENT_S, BATCH],
};
const REFRESH_CHECK = "select to_regclass(?) is not null as present";
const TICKETS_CHECK =
  "select count(*) = 2 as present from pg_attribute where attrelid = to_regclass('lite.media_uploads') " +
  "and attname in ('status', 'deleted_at') and not attisdropped";
/** A driver's connection error, whose message names a made-up connection URL with a password in it. */
const DOWN = "connect ECONNREFUSED (postgres://lite_api:not-a-password@db.example.test:5432/postgres)";

/** The tables behind the job: how many rows each has left to delete (each delete takes up to BATCH of them), whether
 *  migrations 12 and 18 are applied, and which tables refuse. */
class Tables {
  left: Record<Table, number> = { authNonces: 0, swapQuotes: 0, plans: 0, authRefresh: 0, mediaUploads: 0 };
  refreshTable = true;
  ticketStates = true;
  failing = new Set<Table>();
  /** Every statement refuses, the checks included. */
  down = false;
  /** Runs after each delete (a clock the test moves). */
  afterDelete: (table: Table) => void = () => {};
  /** Every delete sent, by table, with its parameters. */
  deletes: [Table, unknown[]][] = [];
  queries: string[] = [];

  constructor() {
    replaceSql(fakeSql((q, ps) => this.answer(q, ps)));
  }

  private answer(q: string, ps: unknown[]): Row[] {
    this.queries.push(q);
    if (this.down) throw new Error(DOWN);
    if (q === REFRESH_CHECK) {
      assertEquals(ps, ["lite.auth_refresh"]);
      return [{ present: this.refreshTable }];
    }
    if (q === TICKETS_CHECK) return [{ present: this.ticketStates }];
    const table = TABLES.find((t) => STATEMENTS[t] === q);
    if (!table) throw new Error(`unexpected query: ${q}`);
    if (this.failing.has(table)) throw new Error(DOWN);
    const n = Math.min(BATCH, this.left[table]);
    this.left[table] -= n;
    this.deletes.push([table, ps]);
    this.afterDelete(table);
    return Object.assign([], { count: n });
  }

  /** How many deletes each table got. */
  batches(): Record<Table, number> {
    const out = { authNonces: 0, swapQuotes: 0, plans: 0, authRefresh: 0, mediaUploads: 0 };
    for (const [t] of this.deletes) out[t]++;
    return out;
  }
}

/** A clock that stands still unless the test moves it. */
function clock(): { now: () => number; advance: (ms: number) => void } {
  let t = Date.UTC(2026, 10, 21, 13);
  return { now: () => t, advance: (ms) => void (t += ms) };
}

Deno.test("each table is swept with its own statement, a delete after each full batch, until one comes back short", async () => {
  const db = new Tables();
  db.left = { authNonces: BATCH + 3, swapQuotes: 2, plans: 0, authRefresh: 1, mediaUploads: 4 };
  const out = await housekeeping(clock().now);
  assertEquals(out, { authNonces: BATCH + 3, swapQuotes: 2, plans: 0, authRefresh: 1, mediaUploads: 4 });
  assertEquals(db.deletes, [
    ["authNonces", PARAMS.authNonces],
    ["authNonces", PARAMS.authNonces],
    ["swapQuotes", PARAMS.swapQuotes],
    ["plans", PARAMS.plans],
    ["authRefresh", PARAMS.authRefresh],
    ["mediaUploads", PARAMS.mediaUploads],
  ]);
  // The refresh tokens' table and the tickets' state are looked up before their deletes, and nothing else is asked.
  assertEquals(db.queries, [
    STATEMENTS.authNonces,
    STATEMENTS.authNonces,
    STATEMENTS.swapQuotes,
    STATEMENTS.plans,
    REFRESH_CHECK,
    STATEMENTS.authRefresh,
    TICKETS_CHECK,
    STATEMENTS.mediaUploads,
  ]);
  assertEquals([BATCH, MAX_BATCHES, BUDGET_MS, UPLOAD_URL_SPENT_S], [1000, 20, 10_000, 7500]);
});

Deno.test("a table that keeps coming back full stops after MAX_BATCHES deletes and is named in more; the others still run", async () => {
  const db = new Tables();
  db.left = { authNonces: 0, swapQuotes: 0, plans: MAX_BATCHES * BATCH + 1, authRefresh: 2, mediaUploads: 0 };
  const out = await housekeeping(clock().now);
  assertEquals(out, {
    authNonces: 0,
    swapQuotes: 0,
    plans: MAX_BATCHES * BATCH,
    authRefresh: 2,
    mediaUploads: 0,
    more: ["plans"],
  });
  assertEquals(db.batches(), { authNonces: 1, swapQuotes: 1, plans: MAX_BATCHES, authRefresh: 1, mediaUploads: 1 });
  // Exactly MAX_BATCHES full batches: the last one is full, so rows may be left, and the next run looks again.
  const exact = new Tables();
  exact.left.swapQuotes = MAX_BATCHES * BATCH;
  assertEquals((await housekeeping(clock().now)).more, ["swapQuotes"]);
  // One row fewer: the last batch comes back short, and the table is done.
  const done = new Tables();
  done.left.swapQuotes = MAX_BATCHES * BATCH - 1;
  assertEquals((await housekeeping(clock().now)).more, undefined);
});

Deno.test("no delete starts once BUDGET_MS have passed: the table cut short and those not started are named in more", async () => {
  // The first batch takes the whole budget: no other delete, and no other query.
  const db = new Tables();
  db.left.authNonces = 5 * BATCH;
  const c = clock();
  db.afterDelete = () => c.advance(BUDGET_MS);
  const out = await housekeeping(c.now);
  assertEquals(out, { authNonces: BATCH, swapQuotes: 0, plans: 0, authRefresh: 0, mediaUploads: 0, more: TABLES });
  assertEquals(db.queries, [STATEMENTS.authNonces]);
  // Time runs out during the plans' only batch, which comes back short: plans are done, the two after them wait.
  const late = new Tables();
  late.left.plans = 10;
  const c2 = clock();
  late.afterDelete = (t) => t === "plans" && c2.advance(BUDGET_MS);
  assertEquals(await housekeeping(c2.now), {
    authNonces: 0,
    swapQuotes: 0,
    plans: 10,
    authRefresh: 0,
    mediaUploads: 0,
    more: ["authRefresh", "mediaUploads"],
  });
  assertEquals(late.batches(), { authNonces: 1, swapQuotes: 1, plans: 1, authRefresh: 0, mediaUploads: 0 });
});

Deno.test("before migrations 12 and 18, refresh tokens and upload tickets are skipped and nothing is deleted from them", async () => {
  const db = new Tables();
  db.refreshTable = false;
  db.ticketStates = false;
  db.left = { authNonces: 1, swapQuotes: 1, plans: 1, authRefresh: 9, mediaUploads: 9 };
  const out = await housekeeping(clock().now);
  assertEquals(out, {
    authNonces: 1,
    swapQuotes: 1,
    plans: 1,
    authRefresh: { skipped: "migration 12 isn't applied" },
    mediaUploads: { skipped: "migration 18 isn't applied" },
  });
  assertEquals(db.batches(), { authNonces: 1, swapQuotes: 1, plans: 1, authRefresh: 0, mediaUploads: 0 });
});

Deno.test("a table whose delete fails is reported with its error and the others still run; when every one fails, so does the run", async () => {
  const db = new Tables();
  db.failing.add("plans");
  db.left = { authNonces: 1, swapQuotes: 2, plans: 3, authRefresh: 4, mediaUploads: 5 };
  const out = await housekeeping(clock().now);
  const { plans, ...others } = out;
  assertEquals(others, { authNonces: 1, swapQuotes: 2, authRefresh: 4, mediaUploads: 5 });
  // The error is answered without the URL in it: the result is recorded in lite.job_runs and answered to the cron.
  const error = (plans as { error: string }).error;
  assert(error.startsWith("connect ECONNREFUSED (<url>"), error);
  assert(!error.includes("not-a-password") && !error.includes("db.example.test"), error);
  // Every table failing, the lookups included: the run fails, so lite.job_runs records it as failed, and its error is
  // redacted too, since runJobs records and answers it as it is.
  const down = new Tables();
  down.down = true;
  const err = await assertRejects(() => housekeeping(clock().now), Error, "ECONNREFUSED");
  assert(err.message.startsWith("connect ECONNREFUSED (<url>"), err.message);
  assert(!err.message.includes("not-a-password") && !err.message.includes("db.example.test"), err.message);
  assertEquals(down.queries.length, TABLES.length);
});

Deno.test("housekeeping_test.sql runs the job's statements and createChallenge's cleanup as they are sent", async () => {
  const sent: string[] = [];
  replaceSql(fakeSql((q) => {
    sent.push(q);
    return [];
  }));
  await createChallenge(Keypair.random().publicKey());
  const cleanup = sent.find((q) => q.startsWith("delete from lite.auth_nonces where address = ?"));
  assertEquals(
    cleanup,
    "delete from lite.auth_nonces where address = ? and (used_at is not null or expires_at < now())",
  );
  const file = await Deno.readTextFile(new URL("../sql/housekeeping_test.sql", import.meta.url));
  const text = file.replace(/--[^\n]*/g, "").replace(/\s+/g, " ");
  for (const statement of [...Object.values(STATEMENTS), cleanup!]) {
    // Each parameter is a literal or a variable there.
    const pattern = statement.split("?").map((part) => part.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join(
      "[A-Za-z0-9_]+",
    );
    assertEquals(new RegExp(pattern).test(text), true, `housekeeping_test.sql doesn't run: ${statement}`);
  }
});
