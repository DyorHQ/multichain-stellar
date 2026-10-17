// Database access (postgres.js over LITE_DB_URL, the lite_api role; never the full-access SUPABASE_DB_URL). One small pool per isolate; `prepare: false` because Supabase
// routes Edge Function traffic through the transaction pooler.
import postgres from "postgres";
import { env } from "./env.ts";

let client: postgres.Sql | null = null;

/** The pool's settings. */
export const POOL_OPTIONS = { prepare: false, max: 3, idle_timeout: 20, connect_timeout: 10, onnotice: () => {} };

/** `pool` with one query at a time on each connection. When no connection of the pool is free, postgres.js writes the
 *  next query on a connection that is still running a query without parameters (pipelining), and the hosted transaction
 *  pooler never answers a query written that way: a read of four queries or more at once (a launch's page with a
 *  viewer), or requests side by side in one isolate, hung until the gateway's 150 s limit. postgres.js asks each query's
 *  `onexecute` whether another may be written behind it; every query the pool runs says no, so the next one waits for a
 *  free connection. Transactions keep their own (`sql.begin` runs on a connection reserved for it), and identifiers and
 *  value lists, which aren't queries, pass through. (postgres.js's `max_pipeline: 0` would stop pipelining too, but it
 *  also skips `sql.begin`'s own `onexecute`, so every transaction would fail with UNSAFE_TRANSACTION.) */
export function oneQueryPerConnection(pool: postgres.Sql): postgres.Sql {
  return new Proxy(pool, {
    apply(target, self, args) {
      const query = Reflect.apply(target, self, args);
      // A query is a promise (postgres.js's Query) whose options postgres.js reads when it runs.
      if (query instanceof Promise && typeof (query as { options?: unknown }).options === "object") {
        const options = (query as unknown as { options: Record<string, unknown> }).options;
        options.onexecute ??= () => false;
      }
      return query;
    },
  });
}

export function sql(): postgres.Sql {
  if (!client) {
    client = oneQueryPerConnection(postgres(env.dbUrl, POOL_OPTIONS));
  }
  return client;
}

/** Unit tests answer queries with a stand-in instead of a database (backend/tests/fixtures/routes/harness.ts). */
export function replaceSql(standIn: postgres.Sql | null): void {
  client = standIn;
}

export async function closeDb(): Promise<void> {
  if (client) {
    await client.end({ timeout: 2 });
    client = null;
  }
}

/** True when `name` ("lite.job_runs") exists. Code that runs before a later migration has been applied (hosted
 *  applies them by hand, in order) checks for that migration's tables first. */
export async function tableExists(name: string): Promise<boolean> {
  const rows = await sql()`select to_regclass(${name}) is not null as present`;
  return Boolean(rows[0]?.present);
}

export type Json = Record<string, unknown> | unknown[];

/** postgres.js returns numeric as string; amounts stay strings end to end (base units). */
export function num(v: unknown): string {
  return v === null || v === undefined ? "0" : String(v);
}
