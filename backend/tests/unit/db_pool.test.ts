// The API's database pool behind the hosted transaction pooler (db.ts POOL_OPTIONS): postgres.js writes a query on a
// connection still running another (pipelining) when every connection of its pool is busy and one of them runs a query
// without parameters, and the pooler never answers a query written that way. The hosted page of a launch hung so until
// the gateway's 150 s limit whenever a viewer was named (?address=, or a session): four reads or more at once.
//
// The pooler here is a stand-in that speaks Postgres's protocol: every query answers no rows, 20 ms after its Sync, and
// a query written on a connection before the one running on it has answered is never answered, as the hosted pooler
// does. With postgres.js's own default (pipelining up to 100 queries) a read like the launch page's hangs on it; with
// the pool's settings every query waits for a free connection and is answered.
import postgres from "postgres";
import { assert, assertEquals } from "jsr:@std/assert@1";
import { setTestEnv } from "../fixtures/routes/harness.ts";

setTestEnv();
const { POOL_OPTIONS } = await import("../../supabase/functions/_shared/db.ts");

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

/** One client connection: the startup, then the extended protocol's messages, each query answered 20 ms after its Sync,
 *  unless it was written while another one ran on the connection: that one, and everything after it, never is. */
async function serve(conn: Deno.Conn, state: Pooler): Promise<void> {
  let buffer: Uint8Array<ArrayBuffer> = new Uint8Array();
  let started = false;
  /** A query is running: Parse came, and its Sync's ReadyForQuery hasn't gone back yet. */
  let running = false;
  let stalled = false;
  let pending: Uint8Array[] = [];
  let parameters = 0;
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
          pending.push(message("1"));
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
          pending.push(message("C", encoder.encode("SELECT 0\0")));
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
  name: "postgres.js's default pipelining hangs a launch page's read behind the hosted-style pooler",
  sanitizeOps: false,
  sanitizeResources: false,
  async fn() {
    const pool = pooler();
    const pipelining = { ...POOL_OPTIONS, max_pipeline: 100 };
    const sql = postgres(pool.url, pipelining);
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
    assertEquals(POOL_OPTIONS.max_pipeline, 0);
    assertEquals(POOL_OPTIONS.prepare, false, "the transaction pooler keeps no prepared statements");
    const pool = pooler();
    const sql = postgres(pool.url, POOL_OPTIONS);
    try {
      // Twice: while the pool opens its connections, then on open ones.
      for (const round of [1, 2]) {
        const started = Date.now();
        assertEquals(await answersWithin(await pageRead(sql), 2_000), true, `round ${round}: every query is answered`);
        assert(Date.now() - started < 1_000, `round ${round}: in ${Date.now() - started} ms`);
      }
      assertEquals(pool.pipelined, 0, "no query was written behind another");
      assert(pool.answered >= 14, `${pool.answered} queries answered (each connection's own type query besides)`);
    } finally {
      await sql.end({ timeout: 0 }).catch(() => {});
      pool.close();
    }
  },
});
