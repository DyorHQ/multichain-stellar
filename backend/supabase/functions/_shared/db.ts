// Database access (postgres.js over LITE_DB_URL, the lite_api role; never the full-access SUPABASE_DB_URL). One small pool per isolate; `prepare: false` because Supabase
// routes Edge Function traffic through the transaction pooler, and no pipelining (`unpipelined`) because that pooler
// never answers a query written on a connection still answering another. A database off this machine is reached over
// TLS only (`tlsOption`); this machine's (a local stack's Postgres) as its URL says.
import postgres from "postgres";
import { databaseOnThisMachine, env } from "./env.ts";

let client: postgres.Sql | null = null;

/** The pool's settings besides TLS, which `tlsOption` adds for each URL. Kept free of TLS, so a test can open a pool
 *  with them on a plain-text stand-in on this machine. */
export const POOL_OPTIONS = { prepare: false, max: 3, idle_timeout: 20, connect_timeout: 10, onnotice: () => {} };

/** The TLS a pool on `url` asks for. A database on this machine (env.ts databaseOnThisMachine, which reads the host
 *  as postgres.js does): nothing, so its URL's own sslmode decides. Any other: TLS whatever the URL says, since
 *  postgres.js (3.4.7, src/index.js parseOptions) takes an explicit `ssl` over the URL's sslmode, and with `require` it
 *  refuses to go on in plain text when the server declines TLS (src/connection.js secure). `require` encrypts without
 *  checking the server's certificate; `verify-full` checks it, and is asked for when the URL asks for it (sslmode or
 *  ssl verify-full or verify-ca, or sslrootcert=system). A URL that doesn't parse gets `require`, never less. */
export function tlsOption(url: string): { ssl?: "require" | "verify-full" } {
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    return { ssl: "require" };
  }
  if (databaseOnThisMachine(url, parsed)) return {};
  const modes = [...parsed.searchParams.getAll("sslmode"), ...parsed.searchParams.getAll("ssl")].map((m) => m.trim().toLowerCase());
  const verify = modes.includes("verify-full") || modes.includes("verify-ca") || parsed.searchParams.getAll("sslrootcert").includes("system");
  return { ssl: verify ? "verify-full" : "require" };
}

export function sql(): postgres.Sql {
  if (!client) {
    const url = env.dbUrl;
    client = unpipelined(postgres(url, { ...POOL_OPTIONS, ...tlsOption(url) }));
  }
  return client;
}

/** The pool, each of its queries waiting for a connection of its own. postgres.js (3.4.7, src/connection.js execute)
 *  writes a query on a busy connection (pipelining) behind one without parameters: with `prepare: false` a query with
 *  parameters is described first, and its connection takes nothing more until it is answered. The pool is one per
 *  isolate, shared by every request the isolate serves, so whichever route ran a query without parameters, another
 *  request's query could be written behind it and hang until the gateway's limit. A query whose `onexecute` answers
 *  false (postgres.js's own hook, which sql.begin uses to keep its connection) leaves its connection full in the same
 *  way. A transaction's queries are its own (sql.begin's, on the connection it keeps) and stay as they are. */
function unpipelined(pool: postgres.Sql): postgres.Sql {
  const alone = <Q>(q: Q): Q => {
    if (q instanceof Promise && typeof (q as { options?: unknown }).options === "object") {
      (q as unknown as { options: { onexecute?: () => boolean } }).options.onexecute = () => false;
    }
    return q;
  };
  const unsafe: postgres.Sql["unsafe"] = (...args) => alone(pool.unsafe(...args));
  return new Proxy(pool, {
    apply: (target, self, args) => alone(Reflect.apply(target, self, args)),
    get: (target, key, receiver) => (key === "unsafe" ? unsafe : Reflect.get(target, key, receiver)),
  });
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
