// RPC failures as clients see them: an RPC client's own error text (which can carry the RPC's URL, a keyed provider's
// included) is logged with its URLs stripped and never answered; a refused simulation keeps its contract error.
// Errors in logs: an unhandled error is logged as one line of text, its stack with every URL stripped but the stack
// frames' file URLs, never as the error object (whose own fields can hold a database statement and its parameters, or
// an HTTP client's request); a warning names only the error's message, URLs stripped; every log line in the functions
// that names a caught error goes through errorText or redactUrls.
import { Account, Contract, Keypair } from "@stellar/stellar-sdk";
import { assert, assertEquals, assertThrows } from "jsr:@std/assert@1";
import { setTestEnv } from "../fixtures/routes/harness.ts";

setTestEnv();
const { prepare, newTx, rpcServer } = await import("../../supabase/functions/_shared/stellar.ts");
const { env } = await import("../../supabase/functions/_shared/env.ts");
const { ApiError, errorResponse, errorText, redactDeep, redactUrls } = await import("../../supabase/functions/_shared/http.ts");

/** Runs `fn` with console.warn captured. */
async function warnings(fn: () => Promise<void>): Promise<string[]> {
  const warn = console.warn;
  const seen: string[] = [];
  console.warn = (...args: unknown[]) => void seen.push(args.join(" "));
  try {
    await fn();
  } finally {
    console.warn = warn;
  }
  return seen;
}

/** Runs `fn` with console.error captured: each call's arguments. */
async function errorLogs(fn: () => unknown): Promise<unknown[][]> {
  const error = console.error;
  const seen: unknown[][] = [];
  console.error = (...args: unknown[]) => void seen.push(args);
  try {
    await fn();
  } finally {
    console.error = error;
  }
  return seen;
}

/** A keyed provider URL, credentials and a key in its path; and a database URL with its password. */
const KEYED = "https://user:FAKEKEY0123456789@rpc.example/v1/FAKEKEY0123456789";
const DB_DOWN = "connect ECONNREFUSED (postgres://lite_api:not-a-password@db.example.test:5432/postgres)";
/** Text that must never be in a log line or a stored result. */
const SECRETS = ["FAKEKEY", "rpc.example", "not-a-password", "db.example.test", "GFAKEPARAM", "lite.testers"];

// The API's RPC client, made here at a keyed provider's URL: the first client made is the one every later call uses.
// STELLAR_RPC_URL stays unset: the environment checks it before any client is made (env.network), so a value it
// refuses never reaches the client.
rpcServer({ ...env.network, rpcUrl: KEYED });

/** errorResponse's answer to `err`, and what it logged; every logged argument must be text. */
async function unhandled(err: unknown): Promise<{ status: number; code: string; logged: string[] }> {
  let res: Response | null = null;
  const calls = await errorLogs(() => (res = errorResponse(err)));
  assertEquals(calls.length, 1, "one line per error");
  assert(calls[0].every((a) => typeof a === "string"), `only text is logged, never the error object: ${Deno.inspect(calls[0])}`);
  const body = await res!.json();
  return { status: res!.status, code: body.error.code, logged: calls[0] as string[] };
}

function assertNoSecret(text: string): void {
  for (const secret of SECRETS) assert(!text.includes(secret), `${secret} must not appear in: ${text}`);
}

Deno.test("an unhandled error is logged as one line: its kind, message and stack frames, URLs stripped, never its own fields", async () => {
  // As postgres.js leaves them in debug mode: the statement and its parameters as the error's own enumerable fields.
  const err = Object.assign(new TypeError(`error sending request for url (${KEYED})`), {
    query: "select 1 from lite.testers where address = $1",
    parameters: ["GFAKEPARAM0123456789"],
  });
  const { status, code, logged } = await unhandled(err);
  assertEquals([status, code], [500, "internal"]);
  const [label, text] = logged;
  assertEquals([logged.length, label], [2, "unhandled"]);
  assert(text.startsWith("TypeError: error sending request for url (<url>"), text);
  // The stack's frames keep their file URLs, so the line still says where it was thrown.
  assert(text.includes("file://") && text.includes("rpc_errors.test.ts"), text);
  assert(text.length <= 500, `at most 500 characters: ${text.length}`);
  assertNoSecret(Deno.inspect(logged));
});

Deno.test("an HTTP client's error is logged by its kind and message, never its request's URL or headers", async () => {
  // As axios (the Stellar SDK's HTTP client) builds them: the request's config, with its URL and headers, on the error.
  const err = Object.assign(new Error("Request failed with status code 503"), {
    name: "AxiosError",
    code: "ERR_BAD_RESPONSE",
    config: { url: KEYED, method: "post", headers: { Authorization: "Bearer FAKEKEY0123456789" } },
    request: { path: "/v1/FAKEKEY0123456789" },
    response: { status: 503, config: { url: KEYED } },
  });
  const { status, logged } = await unhandled(err);
  assertEquals(status, 500);
  assert(logged[1].includes("Request failed with status code 503"), logged[1]);
  assertNoSecret(Deno.inspect(logged));
});

Deno.test("a database error is logged by its message: never the statement, its parameters, the row it names or the database's URL", async () => {
  class PostgresError extends Error {}
  // As postgres.js builds them: the server's fields (detail names the row's values) and the query, all on the error.
  const refused = Object.assign(new PostgresError('duplicate key value violates unique constraint "testers_pkey"'), {
    severity: "ERROR",
    code: "23505",
    detail: "Key (address)=(GFAKEPARAM0123456789) already exists.",
    query: "insert into lite.testers (address) values ($1)",
    parameters: ["GFAKEPARAM0123456789"],
    args: ["GFAKEPARAM0123456789"],
  });
  const one = await unhandled(refused);
  assert(one.logged[1].includes('duplicate key value violates unique constraint "testers_pkey"'), one.logged[1]);
  assertNoSecret(Deno.inspect(one.logged));
  // A driver's connection error quotes the connection URL, password included.
  const down = await unhandled(new Error(DB_DOWN));
  assert(down.logged[1].startsWith("Error: connect ECONNREFUSED (<url>"), down.logged[1]);
  assertNoSecret(Deno.inspect(down.logged));
});

Deno.test("anything thrown that isn't an error is answered 500 and logged as text, URLs stripped, without throwing again", async () => {
  for (const thrown of [`plain ${KEYED} text`, Object.create(null), null, undefined, 42, { message: `an object's message ${KEYED}` }]) {
    const { status, code, logged } = await unhandled(thrown);
    assertEquals([status, code], [500, "internal"], Deno.inspect(thrown));
    assertNoSecret(logged.join(" "));
  }
});

Deno.test("errorText: the message alone by default, the stack when asked, URLs stripped, at most max characters", () => {
  // Text without a URL comes out as it went in, as the indexer's job results and the warnings showed it before.
  assertEquals(errorText(new Error("RPC down")), "RPC down");
  assertEquals(errorText(new Error("tx_bad_seq: sequence 12 isn't 13")), "tx_bad_seq: sequence 12 isn't 13");
  assertEquals(errorText(new Error(`fetch ${KEYED} failed`)), "fetch <url> failed");
  assertEquals(errorText(new Error("x".repeat(300))), "x".repeat(200));
  assertEquals(errorText(new Error("abcdef"), 3), "abc");
  assertEquals(errorText(new Error(DB_DOWN), 120), "connect ECONNREFUSED (<url>");
  // Anything else thrown: its text; an object's string message; a fixed phrase when it can't be turned into text.
  assertEquals([errorText("down"), errorText(42), errorText(null), errorText(undefined)], ["down", "42", "null", "undefined"]);
  assertEquals(errorText({ message: `rpc ${KEYED}` }), "rpc <url>");
  assertEquals(errorText(Object.create(null)), "an error that can't be described");
  const hostile = {
    get message(): string {
      throw new Error("no");
    },
  };
  assertEquals(errorText(hostile), "an error that can't be described");
  // The stack form starts with the kind and the message and keeps the frames' file URLs; the message form keeps none.
  const err = new RangeError("see file:///tmp/notes.txt");
  const stack = errorText(err, 500, true);
  assert(stack.startsWith("RangeError: see file:///tmp/notes.txt\n") && stack.includes("rpc_errors.test.ts"), stack);
  assertEquals(errorText(err), "see <url>");
  assertEquals(errorText(err, 500, true), stack);
  // The stack form of something without a stack is its message, URLs stripped.
  assertEquals(errorText({ message: `m ${KEYED}` }, 500, true), "m <url>");
});

Deno.test("redactUrls keeps a stack frame's file URL only when asked, and strips any other URL inside it", () => {
  const frame = "at handle (file:///srv/functions/http.ts:34:3) after https://k@rpc.example/v1";
  assertEquals(redactUrls(frame), "at handle (<url> after <url>");
  assertEquals(redactUrls(frame, { keepFileUrls: true }), "at handle (file:///srv/functions/http.ts:34:3) after <url>");
  assertEquals(redactUrls("file:///srv/https://k@rpc.example/v1", { keepFileUrls: true }), "file:///srv/<url>");
  assertEquals(redactUrls("postgres://u:pw@db:5432/x and FILE:///a.ts", { keepFileUrls: true }), "<url> and FILE:///a.ts");
  assertEquals(redactUrls("no url here", { keepFileUrls: true }), "no url here");
});

/** How long `fn` takes, in milliseconds. */
function took(fn: () => unknown): number {
  const start = performance.now();
  fn();
  return performance.now() - start;
}

Deno.test("a very long text is searched for URLs in time in proportion to its length, and errorText reads at most 4,000 characters of it", () => {
  // A long run of letters with no "://" after it (a database error quoting the value it refused, a URL parser quoting
  // its input): each letter could start a scheme, and none may cost more than a scheme's own few letters.
  const letters = "a".repeat(100_000);
  const plain = took(() => assertEquals(redactUrls(letters), letters));
  assert(plain < 200, `100,000 letters searched in ${plain.toFixed(0)} ms`);
  // A file URL inside a file URL inside ...: the outer one stays, everything inside it is one URL, replaced once.
  const nested = took(() => assertEquals(redactUrls("file://".repeat(20_000), { keepFileUrls: true }), "file://<url>"));
  assert(nested < 200, `140,000 characters of nested file URLs searched in ${nested.toFixed(0)} ms`);
  // A scheme is at most 32 characters: letters run on before a longer one stay, the URL and its key are still replaced.
  assertEquals(redactUrls(`${"a".repeat(40)}https://k@rpc.example/v1`), `${"a".repeat(13)}<url>`);
  assertEquals(redactUrls(`1${KEYED}`), "1<url>");
  // errorText, the message and the stack form alike, reads the first 4,000 characters, whatever max allows.
  for (const stack of [false, true]) {
    const described = took(() => assert(errorText(new Error(letters), 500, stack).length <= 500));
    assert(described < 50, `a 100,000-letter error described in ${described.toFixed(0)} ms`);
  }
  assertEquals(errorText(new Error(letters), Infinity), "a".repeat(4_000));
  // A URL the 4,000th character cuts through is still replaced, key and all.
  assertEquals(errorText(new Error(`${"x".repeat(3_990)} ${KEYED}`), Infinity), `${"x".repeat(3_990)} <url>`);
});

Deno.test("redactDeep strips URLs from every string of a result, at any depth, and leaves every other value as it is", () => {
  const at = new Date(0);
  const result = { a: `${KEYED} failed`, n: 3, ok: true, none: null, big: 2n, at, list: ["ok", { e: DB_DOWN }, [`x ${KEYED}`]] };
  assertEquals(redactDeep(result), { a: "<url> failed", n: 3, ok: true, none: null, big: 2n, at, list: ["ok", { e: "connect ECONNREFUSED (<url>" }, ["x <url>"]] });
  assertEquals(redactDeep(`only ${KEYED}`), "only <url>");
  assertEquals(result.a, `${KEYED} failed`, "the value given is left as it was");
  // Why values and not JSON text: a URL right before an escaped quote takes the backslash with it, and the text left no
  // longer parses.
  const quoted = { e: `refused "${KEYED}" here` };
  assertThrows(() => JSON.parse(redactUrls(JSON.stringify(quoted))));
  assertEquals(JSON.parse(JSON.stringify(redactDeep(quoted))), { e: 'refused "<url>" here' });
});

Deno.test("every log line in the functions that names a caught error describes it through errorText or redactUrls", async () => {
  // Read as text: each console call whose code (its string literals left out) mentions a caught error, by the name a
  // catch gives it, must pass it through errorText(...) or redactUrls(...), never log it, its message or its fields as
  // they are. Its code (an ApiError's, or a SQLSTATE) is the one field that may be named.
  const root = new URL("../../supabase/functions/", import.meta.url);
  const offenders: string[] = [];
  let calls = 0;
  const walk = async (at: URL, rel: string): Promise<void> => {
    for await (const entry of Deno.readDir(at)) {
      if (entry.name.startsWith(".")) continue;
      if (entry.isDirectory) await walk(new URL(`${entry.name}/`, at), `${rel}${entry.name}/`);
      else if (entry.name.endsWith(".ts")) {
        const text = await Deno.readTextFile(new URL(entry.name, at));
        const caught = new Set([...text.matchAll(/catch \((\w+)\)|\.catch\(\(?(\w+)\)? =>/g)].map((m) => m[1] ?? m[2]));
        if (caught.size === 0) continue;
        for (const m of text.matchAll(/console\.(error|warn|log|info|debug)\(/g)) {
          calls++;
          const call = balanced(text, m.index + m[0].length - 1);
          let rest = codeOf(call);
          for (const fn of ["errorText(", "redactUrls("]) {
            for (let i = rest.indexOf(fn); i >= 0; i = rest.indexOf(fn)) rest = rest.slice(0, i) + rest.slice(i + balanced(rest, i + fn.length - 1).length + fn.length - 1);
          }
          const named = [...caught].filter((name) => new RegExp(`\\b${name}\\b(?!\\.code\\b)`).test(rest));
          if (named.length) offenders.push(`${rel}${entry.name}: ${call.slice(0, 160)}`);
        }
      }
    }
  };
  await walk(root, "");
  assert(calls > 40, `the walk found the console calls (${calls})`);
  assertEquals(offenders, []);
});

/** `text` with its string literals' own text left out: quoted strings go, a template keeps only its ${...} parts. */
function codeOf(text: string): string {
  return text.replace(/"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|`(?:[^`\\]|\\.)*`/g, (t) => (t.startsWith("`") ? (t.match(/\$\{[^}]*\}/g) ?? []).join(" ") : '""'));
}

/** The text of the parenthesised group that opens at `text[open]`, parentheses included. */
function balanced(text: string, open: number): string {
  let depth = 0;
  for (let i = open; i < text.length; i++) {
    if (text[i] === "(") depth++;
    else if (text[i] === ")" && --depth === 0) return text.slice(open, i + 1);
  }
  return text.slice(open);
}

Deno.test("rpc_unavailable: the client never sees the RPC client's text; the log has it with the URL stripped", async () => {
  const source = new Account(Keypair.random().publicKey(), "0");
  const tx = newTx(source, 30).addOperation(new Contract("CA3D5KRYM6CB7OWQ6TWYRR3Z4T7GNZLKERYNZGGA5SOAOPIFY6YQGAXE").call("x")).build();
  // The RPC's request fails as a failed fetch can, quoting the URL it was sent to: the provider's, key and all. (A
  // closed port would say only "fetch failed".)
  const fetchWas = globalThis.fetch;
  globalThis.fetch = ((input: string | URL | Request) =>
    Promise.reject(new TypeError(`error sending request for url (${input instanceof Request ? input.url : String(input)})`))) as typeof fetch;
  let caught: unknown;
  try {
    await prepare(tx);
  } catch (err) {
    caught = err;
  } finally {
    globalThis.fetch = fetchWas;
  }
  assert(caught instanceof ApiError, `expected ApiError, got ${caught}`);
  // The RPC client's own text quotes the keyed URL, so what follows checks something: it stays on the server.
  assert(String((caught.detail as { raw?: unknown } | undefined)?.raw).includes("FAKEKEY"), "the RPC client's text quotes the keyed URL");
  let text = "";
  const logged = await warnings(async () => {
    text = await errorResponse(caught).text();
  });
  const body = JSON.parse(text);
  assertEquals([body.error.code, body.error.detail], ["rpc_unavailable", null]);
  assert(!text.includes("FAKEKEY"), "the RPC URL never reaches the client");
  assertEquals(logged.length, 1);
  assert(logged[0].startsWith("rpc_unavailable:") && !logged[0].includes("FAKEKEY"), logged[0]);
});

Deno.test("an unconfirmed send keeps its hash for the client, never the RPC client's text", async () => {
  const err = new ApiError(502, "rpc_unavailable", "Stellar RPC didn't confirm it received this transaction.", { hash: "ab".repeat(32), raw: "connect to https://key@rpc.example/v1 failed" });
  let body: any;
  await warnings(async () => {
    body = await errorResponse(err).json();
  });
  assertEquals(body.error.detail, { hash: "ab".repeat(32) });
});

Deno.test("simulation_failed keeps its raw contract error, which the phone reads", async () => {
  const err = new ApiError(422, "simulation_failed", "The contract refused this (code 8).", { raw: "HostError: Error(Contract, #8)" });
  const body = await errorResponse(err).json();
  assertEquals(body.error.detail, { raw: "HostError: Error(Contract, #8)" });
});

Deno.test("a STELLAR_RPC_URL that doesn't parse is refused before any RPC client is made, and the refusal never quotes it", () => {
  Deno.env.set("STELLAR_RPC_URL", "http://user:FAKEKEY0123456789@[zz/v2");
  try {
    const e = assertThrows(() => env.network, Error, "STELLAR_RPC_URL is not a URL");
    assertNoSecret(e.message);
  } finally {
    Deno.env.delete("STELLAR_RPC_URL");
  }
});

Deno.test("redactUrls strips every URL, credentials and all", () => {
  assertEquals(redactUrls("Invalid URL: 'http://user:KEY@[zz/v2' and https://rpc.example/abc?key=1 end"), "Invalid URL: '<url>' and <url> end");
});
