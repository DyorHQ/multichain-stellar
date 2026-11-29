// The API's database pool behind the hosted transaction pooler (db.ts sql()): when no connection of its pool is free, postgres.js writes the next query on a connection still running a query without parameters
// (pipelining), and the pooler never answers a query written that way. The hosted page of a launch hung so until the
// gateway's 150 s limit whenever a viewer was named (?address=, or a session): four reads or more at once.
//
// The pooler here is a stand-in that speaks Postgres's protocol: every query answers no rows, 20 ms after its Sync, and
// a query written on a connection before the one running on it has answered is never answered, as the hosted pooler
// does. With postgres.js as it comes, a read like the launch page's hangs on it; through the API's pool every query
// waits for a free connection and is answered, and transactions still run (postgres.js's own max_pipeline: 0 would
// break them). db_pipelining.test.ts checks the same pool against a stand-in Postgres that answers pipelined queries.
import postgres from "postgres";
import { assert, assertEquals } from "jsr:@std/assert@1";
import { setTestEnv } from "../fixtures/routes/harness.ts";

setTestEnv();
const { closeDb, POOL_OPTIONS, replaceSql, sql: apiPool, tlsOption } = await import("../../supabase/functions/_shared/db.ts");

/** The API's own pool (db.ts sql()), opened on `url`. */
function apiPoolOn(url: string): postgres.Sql {
  Deno.env.set("LITE_DB_URL", url);
  replaceSql(null);
  return apiPool();
}

/** Closes the API's pool and forgets the stand-in's URL. */
async function closeApiPool(): Promise<void> {
  await closeDb().catch(() => {});
  Deno.env.delete("LITE_DB_URL");
}

const encoder = new TextEncoder();

/** One backend message: its type, then its length (itself included) and body. */
function message(type: string, body: Uint8Array = new Uint8Array()): Uint8Array {
  const out = new Uint8Array(5 + body.length);
  out[0] = type.charCodeAt(0);
  new DataView(out.buffer).setInt32(1, 4 + body.length);
  out.set(body, 5);
  return out;
}

function int16(n: number): Uint8Array {
  const b = new Uint8Array(2);
  new DataView(b.buffer).setInt16(0, n);
  return b;
}

function int32(n: number): Uint8Array {
  const b = new Uint8Array(4);
  new DataView(b.buffer).setInt32(0, n);
  return b;
}

function concat(parts: Uint8Array[]): Uint8Array<ArrayBuffer> {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const p of parts) {
    out.set(p, at);
    at += p.length;
  }
  return out;
}

/** The stand-in pooler: how many queries were written behind another on their connection (`pipelined`), and how many
 *  it answered. */
interface Pooler {
  url: string;
  pipelined: number;
  answered: number;
  close(): void;
}

function pooler(): Pooler {
  const listener = Deno.listen({ hostname: "127.0.0.1", port: 0 });
  const conns: Deno.Conn[] = [];
  const state: Pooler = {
    url: `postgres://lite_api@127.0.0.1:${(listener.addr as Deno.NetAddr).port}/lite`,
    pipelined: 0,
    answered: 0,
    close() {
      listener.close();
      for (const c of conns) {
        try {
          c.close();
        } catch {
          // already closed by the client
        }
      }
    },
  };
  (async () => {
    for await (const conn of listener) {
      conns.push(conn);
      serve(conn, state).catch(() => {});
    }
  })().catch(() => {});
  return state;
}

/** One client connection: the startup, then the extended protocol's messages (and a simple query, as sql.begin sends
 *  BEGIN), each query answered 20 ms after its Sync, unless it was written while another one ran on the connection:
 *  that one, and everything after it, never is. */
async function serve(conn: Deno.Conn, state: Pooler): Promise<void> {
  let buffer: Uint8Array<ArrayBuffer> = new Uint8Array();
  let started = false;
  /** A query is running: Parse came, and its Sync's ReadyForQuery hasn't gone back yet. */
  let running = false;
  let stalled = false;
  let pending: Uint8Array[] = [];
  let parameters = 0;
  /** The running query's command tag: BEGIN, COMMIT, ROLLBACK, or a SELECT of no rows. */
  let tag = "SELECT 0";
  const write = (bytes: Uint8Array) => conn.write(bytes).catch(() => 0);
  const chunk = new Uint8Array(64 * 1024);
  while (true) {
    const n = await conn.read(chunk).catch(() => null);
    if (n === null) return;
    buffer = concat([buffer, chunk.subarray(0, n)]);
    while (true) {
      if (!started) {
        if (buffer.length < 4) break;
        const length = new DataView(buffer.buffer, buffer.byteOffset).getInt32(0);
        if (buffer.length < length) break;
        buffer = buffer.slice(length);
        started = true;
        // AuthenticationOk, BackendKeyData, ReadyForQuery (idle).
        await write(concat([message("R", int32(0)), message("K", concat([int32(1), int32(2)])), message("Z", encoder.encode("I"))]));
        continue;
      }
      if (buffer.length < 5) break;
      const type = String.fromCharCode(buffer[0]);
      const length = new DataView(buffer.buffer, buffer.byteOffset).getInt32(1);
      if (buffer.length < 1 + length) break;
      const body = buffer.slice(5, 1 + length);
      buffer = buffer.slice(1 + length);
      if (stalled) continue;
      switch (type) {
        case "P": {
          if (running) {
            // Written behind the query running on this connection: never answered.
            state.pipelined++;
            stalled = true;
            continue;
          }
          running = true;
          // Statement name and text (two C strings), then the parameter types' count.
          const nameEnd = body.indexOf(0);
          const textEnd = body.indexOf(0, nameEnd + 1);
          parameters = new DataView(body.buffer, body.byteOffset).getInt16(textEnd + 1);
          const word = new TextDecoder().decode(body.subarray(nameEnd + 1, textEnd)).trim().split(/\s+/)[0].toUpperCase();
          tag = ["BEGIN", "COMMIT", "ROLLBACK"].includes(word) ? word : "SELECT 0";
          pending.push(message("1"));
          break;
        }
        case "Q": {
          // A simple query (sql.begin's BEGIN): its command tag and ReadyForQuery, 20 ms later.
          if (running) {
            state.pipelined++;
            stalled = true;
            continue;
          }
          running = true;
          const word = new TextDecoder().decode(body.subarray(0, body.indexOf(0))).trim().split(/\s+/)[0].toUpperCase();
          const out = concat([message("C", encoder.encode(`${["BEGIN", "COMMIT", "ROLLBACK"].includes(word) ? word : "SELECT 0"}\0`)), message("Z", encoder.encode("T"))]);
          setTimeout(() => {
            state.answered++;
            running = false;
            write(out);
          }, 20);
          break;
        }
        case "D":
          // A statement's parameters (text), and no rows' description; a portal's, none.
          if (body[0] === "S".charCodeAt(0)) {
            pending.push(message("t", concat([int16(parameters), ...Array.from({ length: parameters }, () => int32(25))])));
          }
          pending.push(message("n"));
          break;
        case "B":
          pending.push(message("2"));
          break;
        case "E":
          pending.push(message("C", encoder.encode(`${tag}\0`)));
          break;
        case "H": {
          const out = pending;
          pending = [];
          await write(concat(out));
          break;
        }
        case "S": {
          // Answered 20 ms later; whatever arrives meanwhile was written while this query ran.
          const out = concat([...pending, message("Z", encoder.encode("I"))]);
          pending = [];
          setTimeout(() => {
            state.answered++;
            running = false;
            write(out);
          }, 20);
          break;
        }
        case "X":
          conn.close();
          return;
      }
    }
  }
}

/** A read like a launch's page with a viewer (launchpad.ts launchDetail): the launch's row first, on its own, then its
 *  reference prices (a query without parameters) beside five more. Each of its queries, as it settles. */
async function pageRead(sql: postgres.Sql): Promise<Promise<unknown>[]> {
  await sql`select * from lite.launches where token = ${"C1"}`;
  const queries = [
    sql`select ref, usd from lite.ref_quotes`,
    sql`select * from lite.launch_trades where token = ${"C1"} limit 50`,
    sql`select ts, price from lite.launch_trades where token = ${"C1"} limit 300`,
    sql`select balance from lite.token_balances where token = ${"C1"} and address = ${"G1"}`,
    sql`select token, side from lite.launch_trades where trader = ${"G1"} and token = any(${["C1"]}::text[])`,
    sql`select bucket, close from lite.token_candles(${"C1"}, ${"300 seconds"}::interval, 300)`,
  ];
  queries.forEach((q) => q.catch(() => {}));
  return queries;
}

/** Whether every query answers within `ms`. */
async function answersWithin(queries: Promise<unknown>[], ms: number): Promise<boolean> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const late = new Promise<false>((resolve) => timer = setTimeout(() => resolve(false), ms));
  const all = Promise.all(queries).then(() => true as const);
  const answered = await Promise.race([all, late]);
  clearTimeout(timer);
  return answered;
}

Deno.test({
  name: "postgres.js as it comes hangs a launch page's read behind the hosted-style pooler",
  sanitizeOps: false,
  sanitizeResources: false,
  async fn() {
    const pool = pooler();
    const sql = postgres(pool.url, POOL_OPTIONS);
    try {
      assertEquals(await answersWithin(await pageRead(sql), 2_000), false, "a query written behind another is never answered");
      assert(pool.pipelined > 0, "postgres.js wrote a query behind another on its connection");
    } finally {
      await sql.end({ timeout: 0 }).catch(() => {});
      pool.close();
    }
  },
});

Deno.test({
  name: "the API's pool writes one query at a time on each connection: the same read is answered at once",
  sanitizeOps: false,
  sanitizeResources: false,
  async fn() {
    const pool = pooler();
    const sql = apiPoolOn(pool.url);
    try {
      // Twice: while the pool opens its connections, then on open ones; then two reads side by side, as requests in
      // one isolate run.
      for (const round of [1, 2]) {
        const started = Date.now();
        assertEquals(await answersWithin(await pageRead(sql), 2_000), true, `round ${round}: every query is answered`);
        assert(Date.now() - started < 1_000, `round ${round}: in ${Date.now() - started} ms`);
      }
      const both = await Promise.all([pageRead(sql), pageRead(sql)]);
      assertEquals(await answersWithin(both.flat(), 2_000), true, "two reads side by side");
      assertEquals(pool.pipelined, 0, "no query was written behind another");
      assert(pool.answered >= 28, `${pool.answered} queries answered (each connection's own type query besides)`);
      // What isn't a query passes through: an identifier and a list of values embed in a query as before.
      const rows = await sql`select ${sql("token")} from lite.launches where token in ${sql(["C1", "C2"])}`;
      assertEquals(rows.length, 0);
    } finally {
      await closeApiPool();
      pool.close();
    }
  },
});

Deno.test({
  name: "transactions still run through the API's pool, beside other reads; max_pipeline: 0 would refuse them",
  sanitizeOps: false,
  sanitizeResources: false,
  async fn() {
    const pool = pooler();
    const sql = apiPoolOn(pool.url);
    const unpipelined = postgres(pool.url, { ...POOL_OPTIONS, max_pipeline: 0 } as typeof POOL_OPTIONS);
    try {
      const reads = await pageRead(sql);
      const written = sql.begin(async (tx) => {
        await tx`select 1 from lite.launches where token = ${"C1"} for update`;
        await tx`update lite.launches set trades = trades + 1 where token = ${"C1"}`;
        return "committed";
      });
      assertEquals(await written, "committed");
      assertEquals(await answersWithin(reads, 2_000), true);
      assertEquals(pool.pipelined, 0);
      const refused = await unpipelined.begin(async (tx) => await tx`select 1`).then(() => "committed", (e) => String(e?.code ?? e));
      assertEquals(refused, "UNSAFE_TRANSACTION", "postgres.js skips sql.begin's own hook under max_pipeline: 0");
    } finally {
      await closeApiPool();
      await unpipelined.end({ timeout: 0 }).catch(() => {});
      pool.close();
    }
  },
});

/** A made-up pooler URL off this machine. postgres.js connects on a pool's first query, so nothing here reaches it. */
const HOSTED = "postgresql://lite_api.abcdefghijklmnopqrst:made-up@aws-0-eu-west-1.pooler.supabase.com:6543/postgres";
/** Two made-up URLs whose hostname reads as localhost to `new URL`, while postgres.js's host list holds db.example.com
 *  (first in LISTED, second in FRAGMENT). */
const LISTED = "postgresql://lite_api:made-up@db.example.com,x@localhost:6543/postgres?sslmode=disable";
const FRAGMENT = "postgresql://lite_api:made-up@localhost#,db.example.com:6543/postgres";

Deno.test({
  name: "the API's pool requires TLS for a database off this machine, whatever its URL says; this machine's keeps its URL's",
  sanitizeOps: false,
  sanitizeResources: false,
  async fn() {
    assertEquals(tlsOption(HOSTED), { ssl: "require" });
    assertEquals(tlsOption(`${HOSTED}?sslmode=require`), { ssl: "require" });
    assertEquals(tlsOption(`${HOSTED}?sslmode=disable`), { ssl: "require" }, "the code's TLS, not the URL's");
    assertEquals(tlsOption(`${HOSTED}?ssl=false`), { ssl: "require" });
    assertEquals(tlsOption(`${HOSTED}?sslmode=verify-full`), { ssl: "verify-full" });
    assertEquals(tlsOption(`${HOSTED}?sslmode=verify-ca`), { ssl: "verify-full" });
    assertEquals(tlsOption(`${HOSTED}?ssl=verify-full`), { ssl: "verify-full" });
    assertEquals(tlsOption(`${HOSTED}?sslrootcert=system`), { ssl: "verify-full" });
    assertEquals(tlsOption("postgresql://lite_api@aws-0-eu-west-1.pooler.supabase.com,127.0.0.1:6543/postgres"), { ssl: "require" });
    // `new URL` reads localhost as these two's hostname; postgres.js dials db.example.com among their hosts (env.ts
    // databaseOnThisMachine), so they get TLS.
    assertEquals(tlsOption(LISTED), { ssl: "require" });
    assertEquals(tlsOption(FRAGMENT), { ssl: "require" });
    assertEquals(tlsOption("not a url"), { ssl: "require" }, "a URL that doesn't parse gets TLS, never less");
    for (const local of ["postgres://lite_api@127.0.0.1:5432/lite", "postgres://lite_api@localhost:5432/lite?sslmode=require", "postgresql://lite_api@[::1]:5432/lite"]) {
      assertEquals(tlsOption(local), {}, `this machine's database: its URL decides (${local})`);
    }

    // The API's own pool (db.ts sql()) takes it: postgres.js's own default would be no TLS at all.
    const bare = postgres(HOSTED, POOL_OPTIONS);
    try {
      assertEquals(bare.options.ssl, false, "postgres.js alone: plain text");
      assertEquals(apiPoolOn(HOSTED).options.ssl, "require");
      await closeApiPool();
      assertEquals(apiPoolOn(`${HOSTED}?sslmode=verify-full`).options.ssl, "verify-full");
      await closeApiPool();
      assertEquals(apiPoolOn("postgres://lite_api@127.0.0.1:5432/lite").options.ssl, false, "this machine's, as its URL says");
      await closeApiPool();
      assertEquals(apiPoolOn("postgres://lite_api@127.0.0.1:5432/lite?sslmode=require").options.ssl, "require");
      await closeApiPool();
      assertEquals(apiPoolOn(FRAGMENT).options.ssl, "require", "a host list that reaches off this machine gets TLS");
    } finally {
      await closeApiPool();
      await bare.end({ timeout: 0 }).catch(() => {});
    }
  },
});

Deno.test({
  name: "TLS required: a server that declines TLS never gets the startup message, so the role's name never goes in plain text",
  sanitizeOps: false,
  sanitizeResources: false,
  async fn() {
    // A stand-in on this machine that records every byte, answers the first message (8 bytes: the SSLRequest) with
    // N (no TLS here), and closes on whatever comes next. postgres.js (3.4.7) with `require` goes on to TLS anyway and
    // fails; were it to fall back to plain text, as it does with `prefer`, its StartupMessage (the user, lite_api)
    // would arrive here.
    const listener = Deno.listen({ hostname: "127.0.0.1", port: 0 });
    const received: number[] = [];
    const conns: Deno.Conn[] = [];
    (async () => {
      for await (const conn of listener) {
        conns.push(conn);
        (async () => {
          const chunk = new Uint8Array(4096);
          let answered = false;
          while (true) {
            const n = await conn.read(chunk).catch(() => null);
            if (n === null) break;
            received.push(...chunk.subarray(0, n));
            if (!answered && received.length >= 8) {
              answered = true;
              await conn.write(encoder.encode("N")).catch(() => 0);
              if (received.length === 8) continue;
            }
            break;
          }
          try {
            conn.close();
          } catch {
            // already closed by the client
          }
        })().catch(() => {});
      }
    })().catch(() => {});
    const url = `postgres://lite_api@127.0.0.1:${(listener.addr as Deno.NetAddr).port}/lite`;
    const sql = postgres(url, { ...POOL_OPTIONS, max: 1, ssl: "require", connect_timeout: 2 });
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      // Bounded: a postgres.js that sent its StartupMessage without asking for TLS gets N back as an answer it can't
      // read and tries again on a new connection, over and over, so its query would never settle.
      const outcome = await Promise.race([
        sql`select 1`.then(() => "answered", () => "refused"),
        new Promise<string>((resolve) => {
          timer = setTimeout(() => resolve("no answer"), 5000);
        }),
      ]);
      assertEquals(received.slice(0, 8), [0, 0, 0, 8, 0x04, 0xd2, 0x16, 0x2f], "the first message is the SSLRequest");
      const text = new TextDecoder("latin1").decode(new Uint8Array(received));
      assert(!text.includes("lite_api"), "no StartupMessage in plain text");
      assertEquals(outcome, "refused");
    } finally {
      clearTimeout(timer);
      await sql.end({ timeout: 0 }).catch(() => {});
      listener.close();
      for (const c of conns) {
        try {
          c.close();
        } catch {
          // already closed
        }
      }
    }
  },
});

Deno.test("every script and e2e pool asks for TLS the way the API's pool does", async () => {
  // The owner's scripts, the e2e runs and the vector generator open pools of their own with postgres.js; each call's
  // options spread db.ts tlsOption, so a database off this machine is reached over TLS from them too. Read as text:
  // running them would reach a database.
  const root = new URL("../../", import.meta.url);
  const pools = new Map<string, string[]>();
  for (const dir of ["scripts", "tests/e2e", "tests/vectors"]) {
    const walk = async (at: URL, rel: string): Promise<void> => {
      for await (const entry of Deno.readDir(at)) {
        if (entry.name.startsWith(".")) continue; // never a hidden folder or file (local secrets live in those)
        if (entry.isDirectory) await walk(new URL(`${entry.name}/`, at), `${rel}${entry.name}/`);
        else if (entry.name.endsWith(".ts")) {
          const text = await Deno.readTextFile(new URL(entry.name, at));
          // A call: `postgres(` with nothing word-like or a regex anchor before it (invite-tester.ts checks the URL's
          // scheme with /^postgres(ql)?:/, which opens nothing). Each call's text runs to its closing parenthesis.
          const calls: string[] = [];
          for (const m of text.matchAll(/(?<![\w^.])postgres\(/g)) {
            let depth = 0;
            let end = m.index;
            for (; end < text.length; end++) {
              if (text[end] === "(") depth++;
              else if (text[end] === ")" && --depth === 0) break;
            }
            calls.push(text.slice(m.index, end + 1));
          }
          if (calls.length) pools.set(`${rel}${entry.name}`, calls);
        }
      }
    };
    await walk(new URL(`${dir}/`, root), `${dir}/`);
  }
  for (const file of ["scripts/invite-tester.ts", "tests/e2e/lite_e2e.ts", "tests/e2e/lite_e2e_v2.ts", "tests/vectors/gen-vectors.ts"]) {
    assert(pools.has(file), `${file} opens a pool`);
  }
  for (const [file, calls] of pools) {
    for (const call of calls) assert(/\{[^]*\.\.\.tlsOption\(/.test(call), `${file}: ${call} asks for TLS (...tlsOption(url))`);
  }
});
