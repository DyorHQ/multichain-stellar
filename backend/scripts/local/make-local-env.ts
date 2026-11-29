// Writes a local stack's env file (backend/scripts/local-stack.sh). It holds three kinds of value:
//   - The stack's own secrets: LITE_JWT_SECRET (signs its sessions and upload tickets, and keys its hashed counters)
//     and LITE_CRON_SECRET (signs its indexer loop's calls). Each is 32 random bytes in base64url (43 characters), made
//     at the stack's first start and kept in its env file from then on (--keep), so a restart leaves its sessions
//     working; deleting that file after a stop gives the stack new ones. They are never copied from the source file, so
//     a token or a call signed by a local stack is never valid on the hosted backend, nor one stack's on another's.
//   - Copied verbatim from .secrets/testnet-functions.env: LITE_NETWORK, LITE_MIN_BUILD and SPONSOR_SECRET, which it
//     must have, and KEEPER_SECRET and LITE_ACTIVATION when it has them. SPONSOR_SECRET stays the testnet sponsor's key
//     because the app pins that sponsor (StellarCore's PinnedContracts+Testnet.swift, which TxVerifier checks): it
//     refuses an account setup, a setup trustline or a starter swap signed by any other sponsor, so a stack the
//     simulator uses has to sign as that one.
//   - The stack's settings, from this process's environment when set (they win over the source), and a LITE_DB_URL for
//     the stack's LOCAL Postgres (lite_api on 127.0.0.1, trust auth, no password). The source file's own LITE_DB_URL
//     (the hosted pooler) is never copied, so a process started with this file cannot reach the hosted database.
// Prints variable names only, never a value. The local stack runs on testnet only.
//
//   deno run --no-config --allow-read=<from>,<keep> --allow-write=<to> --allow-env=<the settings below> \
//     backend/scripts/local/make-local-env.ts [--from <file>] [--to <file>] [--keep <file>]
//
// --from defaults to .secrets/testnet-functions.env, --to to .local-stack/functions.env (the default stack's). --keep
// names the stack's current env file (local-stack.sh writes <state>/functions.env.next and keeps from
// <state>/functions.env). Its secrets are kept when that file says they are the stack's own (a line this script
// writes), each is well formed, and none is a value of the source file; anything else (no --keep, no file there, an
// env file written when the secrets were still copies) gets new ones. The same source, settings and kept file give the
// same bytes, which local-stack.sh relies on to see that a running stack's env is unchanged.
//
// It imports nothing, because local-stack.sh runs it with --no-config. parseEnv and localEnv are the whole logic, with
// no file or environment access, and backend/tests/unit/make_local_env.test.ts runs them; the command line is at the end.

const COPY = ["LITE_NETWORK", "LITE_MIN_BUILD", "SPONSOR_SECRET"];
const COPY_WHEN_PRESENT = ["KEEPER_SECRET", "LITE_ACTIVATION"];
/** The stack's own secrets, made here and never copied. */
export const OWN_SECRETS = ["LITE_JWT_SECRET", "LITE_CRON_SECRET"];
/** 32 bytes: 43 base64url characters, above auth.ts's 32-character minimum. */
const OWN_SECRET_BYTES = 32;
/** What a kept secret must look like: base64url, at least as long as one made here. */
const OWN_SECRET = /^[A-Za-z0-9_-]{43,}$/;
/** The line that says a file's secrets are its stack's own. A file without it (one written while the secrets were
 *  copied from the source) never has its secrets kept, even when the source's values have changed since. local-stack.sh
 *  holds the same line (its OWN_SECRETS_LINE) and refuses to start a stack again without the source from a file that
 *  lacks it. */
export const OWN_SECRETS_LINE = "# LITE_JWT_SECRET and LITE_CRON_SECRET are this stack's own: made here, kept across starts.";
/** The stack's settings and what each may be: none is a secret. */
const SETTINGS: Record<string, RegExp> = {
  // The stack's own Postgres: lite_api on the loopback address, never a hosted database.
  LITE_DB_URL: /^postgresql:\/\/lite_api@127\.0\.0\.1:[0-9]{4,5}\/lite$/,
  LITE_DEPLOYMENT: /^(testnet|testnet-qa)$/,
  LITE_ACTIVATION: /^(friendbot|sponsored)$/,
  LITE_KEEPER: /^(on|off)$/,
  // env.ts's minimums: 60 s and 120 s.
  LITE_JWT_TTL_S: /^([6-9][0-9]|[1-9][0-9]{2,6})$/,
  LITE_REFRESH_TTL_S: /^(1[2-9][0-9]|[2-9][0-9]{2}|[1-9][0-9]{3,7})$/,
  LITE_INVITE_REQUIRED: /^[01]$/,
  LITE_LOCAL_STORAGE_DIR: /^\/[^\n]+$/,
  LITE_PUBLIC_BASE: /^http:\/\/127\.0\.0\.1:[0-9]{4,5}\/lite$/,
  // The sponsor's daily cap per IP: a local stack's requests all come from 127.0.0.1.
  LITE_SPONSOR_PER_IP_PER_DAY: /^[0-9]{1,9}$/,
  // Rehearses mainnet's one starter swap into XLM on testnet (env.ts starterSwap).
  LITE_STARTER_SWAP: /^[01]$/,
  // The starter's cap, lowered so its SDEX fallback is taken (local-stack.sh --starter-fallback; env.ts network).
  LITE_STARTER_INNER_FEE_MAX: /^[1-9][0-9]{0,8}$/,
};
/** The settings this script reads from its environment: local-stack.sh's SETTING_NAMES, its --allow-env list. */
export const SETTING_NAMES = Object.keys(SETTINGS);
const DEFAULT_DB_URL = "postgresql://lite_api@127.0.0.1:54329/lite";

/** An env file's variables, each value as written (quotes included); blank lines and comments are skipped. */
export function parseEnv(text: string): Map<string, string> {
  const values = new Map<string, string>();
  for (const raw of text.split("\n")) {
    const line = raw.trim();
    if (!line || line.startsWith("#")) continue;
    const m = line.match(/^(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$/);
    if (m) values.set(m[1], m[2]);
  }
  return values;
}

/** A value without one pair of surrounding quotes, as a process reading the env file sees it. */
function unquote(value: string): string {
  return value.replace(/^(["'])(.*)\1$/, "$2");
}

function b64url(bytes: Uint8Array): string {
  return btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export interface LocalEnvInput {
  /** The source file's text (.secrets/testnet-functions.env). */
  source: string;
  /** The stack's current env file's text, when it has one (--keep). */
  previous?: string;
  /** The stack's settings as this process's environment holds them; unset and empty ones are left out. */
  settings?: Record<string, string | undefined>;
  /** What the source is called in a refusal (its path); never a value. */
  from?: string;
  /** `n` random bytes; crypto.getRandomValues by default. */
  random?: (n: number) => Uint8Array;
}

export interface LocalEnv {
  /** The env file, ending in a newline. */
  text: string;
  /** The variables it sets, in order. */
  names: string[];
  /** The stack's own secrets made by this call, and those kept from `previous`. */
  made: string[];
  kept: string[];
}

/** The stack's env file. Throws, naming variables and never a value, when the source lacks a variable it must have,
 *  a setting isn't one this stack takes, or the source isn't for testnet. */
export function localEnv(input: LocalEnvInput): LocalEnv {
  const from = input.from ?? "the source file";
  const values = parseEnv(input.source);
  const missing = COPY.filter((name) => !values.get(name));
  if (missing.length) throw new Error(`${from} has no ${missing.join(", ")}`);

  const settings = new Map<string, string>();
  for (const [name, shape] of Object.entries(SETTINGS)) {
    const v = input.settings?.[name];
    if (v === undefined || v === "") continue;
    if (!shape.test(v)) throw new Error(`${name} isn't one this stack takes`);
    settings.set(name, v);
  }
  // The local stack is testnet-only (Friendbot activation, testnet contracts), and so are its QA settings.
  if (unquote(values.get("LITE_NETWORK")!) !== "testnet") {
    const short = settings.has("LITE_JWT_TTL_S") || settings.has("LITE_REFRESH_TTL_S");
    throw new Error(
      `LITE_NETWORK in ${from} isn't testnet, and the local stack runs on testnet only${short ? " (short sessions are refused on mainnet)" : ""}`,
    );
  }

  // A kept secret is none of the source's values, under any name and with or without quotes: an env file that still
  // holds a copy of a hosted secret gets a new one.
  const sourceValues = new Set([...values.values()].flatMap((v) => [v, unquote(v)]));
  const previous = input.previous !== undefined && input.previous.split("\n").some((line) => line.trim() === OWN_SECRETS_LINE)
    ? parseEnv(input.previous)
    : new Map<string, string>();
  const random = input.random ?? ((n: number) => crypto.getRandomValues(new Uint8Array(n)));
  const own = new Map<string, string>();
  const made: string[] = [];
  const kept: string[] = [];
  for (const name of OWN_SECRETS) {
    const v = previous.get(name);
    if (v !== undefined && OWN_SECRET.test(v) && !sourceValues.has(v) && ![...own.values()].includes(v)) {
      own.set(name, v);
      kept.push(name);
    } else {
      own.set(name, b64url(random(OWN_SECRET_BYTES)));
      made.push(name);
    }
  }

  const copied = [...COPY, ...COPY_WHEN_PRESENT.filter((name) => values.get(name) && !settings.has(name))];
  const lines: [string, string][] = [
    ...copied.map((name): [string, string] => [name, values.get(name)!]),
    ...OWN_SECRETS.map((name): [string, string] => [name, own.get(name)!]),
    ...settings,
  ];
  if (!settings.has("LITE_DB_URL")) lines.push(["LITE_DB_URL", DEFAULT_DB_URL]);
  const text = [
    "# Generated by backend/scripts/local/make-local-env.ts for backend/scripts/local-stack.sh. Local only:",
    "# LITE_DB_URL is the stack's own Postgres; regenerate instead of editing.",
    OWN_SECRETS_LINE,
    ...lines.map(([name, v]) => `${name}=${v}`),
    "",
  ].join("\n");
  return { text, names: lines.map(([name]) => name), made, kept };
}

// ------------------------------------------------------------------------------------------------ command line

function fail(message: string): never {
  console.error(`make-local-env: ${message}; nothing written`);
  Deno.exit(1);
}

async function main(): Promise<void> {
  const root = new URL("../../../", import.meta.url).pathname;
  let source = `${root}.secrets/testnet-functions.env`;
  let target = `${root}.local-stack/functions.env`;
  let keep: string | undefined;
  for (let i = 0; i < Deno.args.length; i += 2) {
    const [flag, value] = [Deno.args[i], Deno.args[i + 1]];
    if (flag === "--from" && value) source = value;
    else if (flag === "--to" && value) target = value;
    else if (flag === "--keep" && value) keep = value;
    else fail("usage: make-local-env.ts [--from <file>] [--to <file>] [--keep <file>]");
  }

  let sourceText: string;
  try {
    sourceText = await Deno.readTextFile(source);
  } catch (e) {
    fail(`can't read ${source} (${e instanceof Error ? e.name : "error"})`);
  }
  // No file to keep from (a new stack, or one whose env file was deleted) means new secrets.
  let previous: string | undefined;
  if (keep !== undefined) {
    try {
      previous = await Deno.readTextFile(keep);
    } catch (e) {
      if (!(e instanceof Deno.errors.NotFound)) fail(`can't read ${keep} (${e instanceof Error ? e.name : "error"})`);
    }
  }
  const settings: Record<string, string | undefined> = {};
  for (const name of SETTING_NAMES) settings[name] = Deno.env.get(name);

  let env: LocalEnv;
  try {
    env = localEnv({ source: sourceText, previous, settings, from: source });
  } catch (e) {
    fail(e instanceof Error ? e.message : "refused");
  }

  // Create or truncate with mode 600, and chmod an existing file, before any secret is written into it.
  const file = await Deno.open(target, { write: true, create: true, truncate: true, mode: 0o600 });
  try {
    await Deno.chmod(target, 0o600);
    const bytes = new TextEncoder().encode(env.text);
    let written = 0;
    while (written < bytes.length) written += await file.write(bytes.subarray(written));
  } finally {
    file.close();
  }
  console.log(`wrote ${target} (mode 600): ${env.names.join(", ")}`);
  const own = [...env.made.map((name) => `${name} made`), ...env.kept.map((name) => `${name} kept`)];
  console.log(`this stack's own secrets: ${own.join(", ")}`);
}

if (import.meta.main) await main();
