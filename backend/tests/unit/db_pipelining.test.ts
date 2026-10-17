// The API's pool never pipelines (db.ts): postgres.js writes a query on a connection still answering another when that
// other has no parameters, and the hosted transaction pooler never answers a query written so, so a request whose
// query took that connection hung until the gateway's 150 s limit, whichever route the query without parameters came
// from (a launch's page, the account's prices, Portfolio's reads of each held coin, all in one isolate). Here the real
// postgres.js of db.ts talks to a stand-in Postgres on loopback that answers every query 15 ms late and records each
// query written on a connection before the one before it was answered.
import { assertEquals } from "jsr:@std/assert@1";
import { setTestEnv } from "../fixtures/routes/harness.ts";

setTestEnv();
const { closeDb, replaceSql, sql } = await import("../../supabase/functions/_shared/db.ts");

const encoder = new TextEncoder();
const decoder = new TextDecoder();

/** A backend message: its type, then its length (itself included) and its body. */
function message(type: string, ...parts: Uint8Array[]): Uint8Array {
  const length = parts.reduce((n, p) => n + p.length, 4);
  const out = new Uint8Array(1 + length);
  out[0] = type.charCodeAt(0);
  new DataView(out.buffer).setInt32(1, length);
  let at = 5;
  for (const p of parts) {
    out.set(p, at);
    at += p.length;
  }
  return out;
}
const int32 = (n: number) => {
  const b = new Uint8Array(4);
  new DataView(b.buffer).setInt32(0, n);
  return b;
};
const int16 = (n: number) => new Uint8Array([(n >> 8) & 0xff, n & 0xff]);
const text = (s: string) => encoder.encode(`${s}\0`);

/** What the stand-in saw: each query's text, and the ones written on a connection still answering another. */
interface Seen {
  queries: string[];
  pipelined: string[];
}

/** A Postgres stand-in on 127.0.0.1: trust auth, every query answered with no rows, 15 ms late, one at a time per
 *  connection, as a backend answers them. */
function standIn(): { port: number; seen: Seen; close: () => void } {
  const listener = Deno.listen({ hostname: "127.0.0.1", port: 0 });
  const seen: Seen = { queries: [], pipelined: [] };
  const serve = async (conn: Deno.Conn) => {
    let started = false;
    let pending = 0;
    let status = "I";
    let described = false;
    let params = 0;
    let current = "";
    let answering = Promise.resolve();
    const send = (...messages: Uint8Array[]) => {
      answering = answering.then(async () => {
        for (const m of messages) await conn.write(m);
      });
    };
    const later = (answer: () => Uint8Array[]) => {
      answering = answering.then(async () => {
        await new Promise((r) => setTimeout(r, 15));
        for (const m of answer()) await conn.write(m);
      });
    };
    /** A query is written: one before it still unanswered makes it pipelined. */
    const written = (query: string) => {
      seen.queries.push(query);
      if (pending > 0) seen.pipelined.push(query);
      pending += 1;
    };
    /** Its answer's end: ReadyForQuery, in a transaction after BEGIN until COMMIT or ROLLBACK. */
    const ready = (query: string) => {
      const word = query.trim().split(/\s/)[0].toLowerCase();
      status = word === "begin" ? "T" : word === "commit" || word === "rollback" ? "I" : status;
      pending -= 1;
      return message("Z", encoder.encode(status));
    };
    /** The description of the query being written: parsed, its parameters (as text), no rows. */
    const description = () => {
      const types = Array.from({ length: params }, () => int32(25));
      return [message("1"), message("t", int16(params), ...types), message("n")];
    };
    const complete = (query: string) => {
      const word = query.trim().split(/\s/)[0].toUpperCase();
      return message("C", text(word === "SELECT" ? "SELECT 0" : word));
    };
    let buffer = new Uint8Array(0);
    const chunk = new Uint8Array(65_536);
    try {
      while (true) {
        const n = await conn.read(chunk);
        if (n === null) break;
        const joined = new Uint8Array(buffer.length + n);
        joined.set(buffer);
        joined.set(chunk.subarray(0, n), buffer.length);
        buffer = joined;
        while (true) {
          if (!started) {
            if (buffer.length < 8) break;
            const length = new DataView(buffer.buffer, buffer.byteOffset).getInt32(0);
            if (buffer.length < length) break;
            const code = new DataView(buffer.buffer, buffer.byteOffset).getInt32(4);
            buffer = buffer.slice(length);
            if (code === 80877103) {
              send(encoder.encode("N"));
              continue;
            }
            started = true;
            send(
              message("R", int32(0)),
              message("S", text("client_encoding"), text("UTF8")),
              message("S", text("server_version"), text("16.0")),
              message("K", int32(4242), int32(1)),
              message("Z", encoder.encode("I")),
            );
            continue;
          }
          if (buffer.length < 5) break;
          const type = String.fromCharCode(buffer[0]);
          const length = new DataView(buffer.buffer, buffer.byteOffset).getInt32(1);
          if (buffer.length < 1 + length) break;
          const body = buffer.slice(5, 1 + length);
          buffer = buffer.slice(1 + length);
          if (type === "P") {
            const nameEnd = body.indexOf(0);
            const queryEnd = body.indexOf(0, nameEnd + 1);
            current = decoder.decode(body.subarray(nameEnd + 1, queryEnd));
            params = (body[queryEnd + 1] << 8) | body[queryEnd + 2];
            described = false;
            written(current);
          } else if (type === "H") {
            // A query with parameters is described first: its parameters' types, then its rows (none).
            described = true;
            send(...description());
          } else if (type === "S") {
            const query = current;
            const head = described ? [] : description();
            later(() => [...head, message("2"), complete(query), ready(query)]);
          } else if (type === "Q") {
            const query = decoder.decode(body.subarray(0, body.indexOf(0)));
            written(query);
            later(() => [complete(query), ready(query)]);
          } else if (type === "X") {
            break;
          }
        }
      }
      await answering;
    } catch {
      // The client closed the connection.
    } finally {
      try {
        conn.close();
      } catch {
        // Already closed.
      }
    }
  };
  (async () => {
    for await (const conn of listener) serve(conn);
  })().catch(() => {});
  return { port: (listener.addr as Deno.NetAddr).port, seen, close: () => listener.close() };
}

Deno.test("the API's pool never writes a query on a connection still answering another, with parameters or without", async () => {
  const pg = standIn();
  Deno.env.set("LITE_DB_URL", `postgres://lite_api@127.0.0.1:${pg.port}/lite`);
  replaceSql(null);
  try {
    const db = sql();
    // More reads at once than the pool has connections (3): a launch's page beside the account's prices and
    // Portfolio's reads of each held coin, each with queries of both kinds, and a transaction.
    const reads: Promise<unknown>[] = [];
    for (let i = 0; i < 4; i++) {
      reads.push(db`select ref, usd from lite.ref_quotes`);
      reads.push(db`select token from lite.launches where token = ${`C${i}`}`);
      reads.push(db`select token, quote, last_price from lite.launches where last_price is not null limit 100`);
      reads.push(db`select balance from lite.token_balances where token = ${`C${i}`} and address = ${"G"}`);
    }
    reads.push(db.begin(async (tx) => {
      await tx`select ${1}::int as one`;
      await tx`select 2 as two`;
    }));
    reads.push(db.unsafe("select 3 as three"));
    await Promise.all(reads);
    assertEquals(pg.seen.queries.filter((q) => q.startsWith("select ref, usd")).length, 4, "every read answered");
    assertEquals(pg.seen.pipelined, [], "no query written behind another");
  } finally {
    await closeDb();
    pg.close();
    Deno.env.delete("LITE_DB_URL");
  }
});
