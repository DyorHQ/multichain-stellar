// A local stack's env file (backend/scripts/local/make-local-env.ts, run by backend/scripts/local-stack.sh): the stack
// signs its sessions and its indexer calls with secrets of its own, LITE_JWT_SECRET and LITE_CRON_SECRET, made at its
// first start (32 random bytes, 43 base64url characters) and never copied from the source file, so two stacks, and a
// stack and the hosted backend, never share one. A stack started again keeps its own, byte for byte, so local-stack.sh
// sees an unchanged env file; an env file written while the secrets were still copies gets new ones, and so does a
// stack whose env file was deleted. The sponsor's and keeper's keys are copied as they are (the app pins the testnet
// sponsor). The source file here is a made-up one in a temporary directory, never the real .secrets, and no stack's
// state directory is read.
import { assert, assertEquals, assertNotEquals, assertStringIncludes, assertThrows } from "jsr:@std/assert@1";
import { Keypair } from "@stellar/stellar-sdk";
import { localEnv, OWN_SECRETS, OWN_SECRETS_LINE, parseEnv, SETTING_NAMES } from "../../scripts/local/make-local-env.ts";

const SCRIPT = new URL("../../scripts/local/make-local-env.ts", import.meta.url).pathname;
const LOCAL_STACK = new URL("../../scripts/local-stack.sh", import.meta.url).pathname;

// Secret values are compared with === or by their SHA-256 digest, never with assertEquals on the value, so a failure
// prints none.

const random = (bytes: number) =>
  btoa(String.fromCharCode(...crypto.getRandomValues(new Uint8Array(bytes)))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

async function digest(value: string): Promise<string> {
  const bytes = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value)));
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
}

/** A made-up hosted functions env file: every value is new on each call. */
function hostedSource(extra: Record<string, string> = {}, leaveOut: string[] = []) {
  const values: Record<string, string> = {
    LITE_NETWORK: "testnet",
    LITE_MIN_BUILD: "34",
    SPONSOR_SECRET: Keypair.random().secret(),
    KEEPER_SECRET: Keypair.random().secret(),
    LITE_JWT_SECRET: random(48),
    LITE_CRON_SECRET: random(48),
    LITE_DB_URL: `postgresql://lite_api.abcdefghijklmnopqrst:${random(18)}@aws-0-test.pooler.supabase.com:6543/postgres`,
    ...extra,
  };
  for (const name of leaveOut) delete values[name];
  const text = Object.entries(values).map(([name, v]) => `${name}=${v}`).join("\n") + "\n";
  return { values, text };
}

/** The values of the stack's own secrets in an env file. */
function ownOf(text: string): Record<string, string> {
  const env = parseEnv(text);
  return Object.fromEntries(OWN_SECRETS.map((name) => [name, env.get(name) ?? ""]));
}

/** Each secret's digest by name: what two env files are compared by. */
async function digests(own: Record<string, string>): Promise<Record<string, string>> {
  return Object.fromEntries(await Promise.all(Object.entries(own).map(async ([name, v]) => [name, await digest(v)])));
}

const SETTINGS = { LITE_DB_URL: "postgresql://lite_api@127.0.0.1:21602/lite", LITE_KEEPER: "off" };

// ------------------------------------------------------------------------------------------------ the env file

Deno.test("a new stack makes its own session and cron secrets, 43 base64url characters each, and copies neither from the source", () => {
  const src = hostedSource();
  const env = localEnv({ source: src.text, settings: SETTINGS });
  assertEquals(env.made, OWN_SECRETS);
  assertEquals(env.kept, []);
  const own = ownOf(env.text);
  for (const name of OWN_SECRETS) {
    assert(/^[A-Za-z0-9_-]{43}$/.test(own[name]), `${name} is 43 base64url characters`);
    assert(own[name] !== src.values[name], `${name} isn't the source's`);
  }
  assert(own.LITE_JWT_SECRET !== own.LITE_CRON_SECRET, "the two secrets differ");
  assert(!env.text.includes(src.values.LITE_JWT_SECRET), "the source's session secret is nowhere in the file");
  assert(!env.text.includes(src.values.LITE_CRON_SECRET), "the source's cron secret is nowhere in the file");
  assert(env.text.split("\n").includes(OWN_SECRETS_LINE), "the file says its secrets are its own");
  assertEquals(env.names.filter((name) => OWN_SECRETS.includes(name)), OWN_SECRETS);
});

Deno.test("two new stacks from the same source get secrets that differ from each other's and from the source's", async () => {
  const src = hostedSource();
  const a = await digests(ownOf(localEnv({ source: src.text, settings: SETTINGS }).text));
  const b = await digests(ownOf(localEnv({ source: src.text, settings: { ...SETTINGS, LITE_DB_URL: "postgresql://lite_api@127.0.0.1:21702/lite" } }).text));
  for (const name of OWN_SECRETS) {
    const hosted = await digest(src.values[name]);
    assertNotEquals(a[name], b[name], `${name}: two stacks never share one`);
    assertNotEquals(a[name], hosted, `${name}: the first stack's isn't the source's`);
    assertNotEquals(b[name], hosted, `${name}: the second stack's isn't the source's`);
  }
});

Deno.test("a stack started again keeps its own secrets, and its env file comes out byte for byte the same", async () => {
  const src = hostedSource();
  const first = localEnv({ source: src.text, settings: SETTINGS });
  const again = localEnv({ source: src.text, previous: first.text, settings: SETTINGS });
  assertEquals(again.made, []);
  assertEquals(again.kept, OWN_SECRETS);
  assert(again.text === first.text, "the same bytes, so local-stack.sh sees no change on a running stack");
  // Other settings change the settings' lines only; the secrets stay.
  const short = localEnv({ source: src.text, previous: first.text, settings: { ...SETTINGS, LITE_JWT_TTL_S: "120" } });
  assertEquals(await digests(ownOf(short.text)), await digests(ownOf(first.text)));
});

Deno.test("an env file whose secrets are copies of the source's gets new ones, even after the source's values have changed", () => {
  const src = hostedSource();
  // Written while the secrets were copied: no line that says they are the stack's own.
  const copied = [
    "# Generated by backend/scripts/local/make-local-env.ts for backend/scripts/local-stack.sh. Local only:",
    "LITE_NETWORK=testnet",
    `SPONSOR_SECRET=${src.values.SPONSOR_SECRET}`,
    `LITE_JWT_SECRET=${src.values.LITE_JWT_SECRET}`,
    `LITE_CRON_SECRET=${src.values.LITE_CRON_SECRET}`,
    "",
  ].join("\n");
  const fresh = localEnv({ source: src.text, previous: copied, settings: SETTINGS });
  assertEquals(fresh.made, OWN_SECRETS);
  // The hosted values were replaced since: the old copies differ from the source now, and still aren't kept.
  const rotated = hostedSource({ SPONSOR_SECRET: src.values.SPONSOR_SECRET });
  const after = localEnv({ source: rotated.text, previous: copied, settings: SETTINGS });
  assertEquals(after.made, OWN_SECRETS);
  for (const name of OWN_SECRETS) assert(ownOf(after.text)[name] !== src.values[name], `${name}: the old copy is gone`);
  // A file that claims its secrets are its own but holds a value of the source (under any name, quoted or not) gets a
  // new one for that secret.
  const claims = `${OWN_SECRETS_LINE}\nLITE_JWT_SECRET=${src.values.LITE_JWT_SECRET}\nLITE_CRON_SECRET=${random(32)}\n`;
  const fixed = localEnv({ source: src.text, previous: claims, settings: SETTINGS });
  assertEquals([fixed.made, fixed.kept], [["LITE_JWT_SECRET"], ["LITE_CRON_SECRET"]]);
  const quoted = hostedSource({ LITE_JWT_SECRET: `"${random(40)}"` });
  const swapped = `${OWN_SECRETS_LINE}\nLITE_JWT_SECRET=${random(32)}\nLITE_CRON_SECRET=${parseEnv(quoted.text).get("LITE_JWT_SECRET")!.slice(1, -1)}\n`;
  assertEquals(localEnv({ source: quoted.text, previous: swapped, settings: SETTINGS }).made, ["LITE_CRON_SECRET"]);
});

Deno.test("a kept secret that is too short, isn't base64url, is quoted or repeats the other one is made again", () => {
  const src = hostedSource();
  const good = random(32);
  // random(31) is 42 characters, one short. The three after it are 43 characters or more, so only the base64url rule
  // can refuse them: one each with "+", "/" and "=".
  const long = random(32);
  for (const bad of [random(31), `${long.slice(0, 42)}+`, `${long.slice(0, 42)}/`, `${long}=`, `"${long}"`, "", good]) {
    const previous = `${OWN_SECRETS_LINE}\nLITE_JWT_SECRET=${good}\nLITE_CRON_SECRET=${bad}\n`;
    const env = localEnv({ source: src.text, previous, settings: SETTINGS });
    assertEquals([env.kept, env.made], [["LITE_JWT_SECRET"], ["LITE_CRON_SECRET"]]);
    assert(ownOf(env.text).LITE_JWT_SECRET === good, "the well-formed one is kept");
  }
});

Deno.test("the source needs LITE_NETWORK, LITE_MIN_BUILD and SPONSOR_SECRET, and no session or cron secret", () => {
  const without = hostedSource({}, ["LITE_JWT_SECRET", "LITE_CRON_SECRET", "KEEPER_SECRET"]);
  const env = localEnv({ source: without.text, settings: SETTINGS });
  assertEquals(env.made, OWN_SECRETS);
  assert(!env.names.includes("KEEPER_SECRET"), "KEEPER_SECRET only when the source has it");
  for (const name of ["LITE_NETWORK", "LITE_MIN_BUILD", "SPONSOR_SECRET"]) {
    const src = hostedSource({}, [name]);
    const e = assertThrows(() => localEnv({ source: src.text, from: "/tmp/source.env" }), Error);
    assertEquals(e.message, `/tmp/source.env has no ${name}`);
  }
});

Deno.test("the sponsor's and keeper's keys, the network and the minimum build are copied as they are", () => {
  const src = hostedSource({ LITE_ACTIVATION: "friendbot" });
  const env = parseEnv(localEnv({ source: src.text, settings: SETTINGS }).text);
  for (const name of ["LITE_NETWORK", "LITE_MIN_BUILD", "SPONSOR_SECRET", "KEEPER_SECRET", "LITE_ACTIVATION"]) {
    assert(env.get(name) === src.values[name], `${name} is copied verbatim`);
  }
  // The stack's own LITE_ACTIVATION wins over the source's.
  const sponsored = parseEnv(localEnv({ source: src.text, settings: { ...SETTINGS, LITE_ACTIVATION: "sponsored" } }).text);
  assertEquals(sponsored.get("LITE_ACTIVATION"), "sponsored");
});

Deno.test("the source's LITE_DB_URL is never copied, a setting of another shape is refused, and the stack runs on testnet only", () => {
  const src = hostedSource();
  const plain = localEnv({ source: src.text });
  assert(!plain.text.includes(src.values.LITE_DB_URL), "the hosted database URL is nowhere in the file");
  assertEquals(parseEnv(plain.text).get("LITE_DB_URL"), "postgresql://lite_api@127.0.0.1:54329/lite");
  assertEquals(parseEnv(localEnv({ source: src.text, settings: SETTINGS }).text).get("LITE_DB_URL"), SETTINGS.LITE_DB_URL);
  for (const [name, v] of [["LITE_DB_URL", "postgresql://lite_api@db.example.com:5432/lite"], ["LITE_JWT_TTL_S", "30"], ["LITE_KEEPER", "yes"]]) {
    const e = assertThrows(() => localEnv({ source: src.text, settings: { [name]: v } }), Error);
    assertEquals(e.message, `${name} isn't one this stack takes`);
  }
  const mainnet = hostedSource({ LITE_NETWORK: "mainnet" });
  const e = assertThrows(() => localEnv({ source: mainnet.text, from: "src.env", settings: { LITE_JWT_TTL_S: "120" } }), Error);
  assertStringIncludes(e.message, "LITE_NETWORK in src.env isn't testnet");
  assertStringIncludes(e.message, "(short sessions are refused on mainnet)");
  assertEquals(localEnv({ source: hostedSource({ LITE_NETWORK: '"testnet"' }).text }).made, OWN_SECRETS);
});

// ------------------------------------------------------------------------------------------------ as local-stack.sh runs it

/** A child deno's whole environment: what deno itself needs, and `extra`. */
function childEnv(extra: Record<string, string> = {}): Record<string, string> {
  const env: Record<string, string> = { PATH: Deno.env.get("PATH") ?? "", HOME: Deno.env.get("HOME") ?? "", NO_COLOR: "1", ...extra };
  const denoDir = Deno.env.get("DENO_DIR");
  if (denoDir) env.DENO_DIR = denoDir;
  return env;
}

/** make-local-env.ts as local-stack.sh's make_env runs it: no config, reading only the source and the stack's env file,
 *  writing only the next one, with the stack's settings and nothing else in its environment. */
async function makeEnv(dir: string, src: string) {
  const keep = `${dir}/functions.env`;
  const to = `${dir}/functions.env.next`;
  const env = childEnv(SETTINGS);
  const r = await new Deno.Command(Deno.execPath(), {
    args: [
      "run",
      "--no-config",
      `--allow-read=${src},${keep}`,
      `--allow-write=${to}`,
      `--allow-env=${SETTING_NAMES.join(",")}`,
      SCRIPT,
      "--from",
      src,
      "--to",
      to,
      "--keep",
      keep,
    ],
    env,
    clearEnv: true,
    stdout: "piped",
    stderr: "piped",
  }).output();
  return { code: r.code, stdout: new TextDecoder().decode(r.stdout), stderr: new TextDecoder().decode(r.stderr), keep, to };
}

Deno.test("run as local-stack.sh runs it: mode 600, names but no values printed, the same bytes when started again, new secrets once the file is deleted", async () => {
  const dir = await Deno.makeTempDir({ prefix: "lite-local-env-test-" });
  try {
    const src = hostedSource();
    const source = `${dir}/testnet-functions.env`;
    await Deno.writeTextFile(source, src.text, { mode: 0o600 });
    // A file already at the target with a wider mode is narrowed before anything is written into it.
    await Deno.writeTextFile(`${dir}/functions.env.next`, "left from before\n", { mode: 0o644 });
    await Deno.chmod(`${dir}/functions.env.next`, 0o644);

    const first = await makeEnv(dir, source);
    assertEquals(first.code, 0, "make-local-env.ts failed (its output is not shown: it could hold a value)");
    assertEquals((await Deno.stat(first.to)).mode! & 0o777, 0o600);
    const text = await Deno.readTextFile(first.to);
    const own = ownOf(text);
    for (const out of [first.stdout, first.stderr]) {
      for (const v of [...Object.values(src.values), ...Object.values(own)]) {
        assert(v.length < 8 || !out.includes(v), "no value is printed");
      }
    }
    for (const name of ["SPONSOR_SECRET", "KEEPER_SECRET", ...OWN_SECRETS, "LITE_DB_URL"]) assertStringIncludes(first.stdout, name);
    assertStringIncludes(first.stdout, "this stack's own secrets: LITE_JWT_SECRET made, LITE_CRON_SECRET made");
    assert(parseEnv(text).get("SPONSOR_SECRET") === src.values.SPONSOR_SECRET, "the sponsor's key is copied");
    for (const name of OWN_SECRETS) assertNotEquals(await digest(own[name]), await digest(src.values[name]), name);

    // local-stack.sh moves the new file into place; started again, the stack keeps its secrets and the bytes match.
    await Deno.rename(first.to, first.keep);
    const again = await makeEnv(dir, source);
    assertEquals(again.code, 0);
    assert((await Deno.readTextFile(again.to)) === text, "started again: the same bytes");
    assertStringIncludes(again.stdout, "this stack's own secrets: LITE_JWT_SECRET kept, LITE_CRON_SECRET kept");

    // The env file deleted after a stop: new secrets.
    await Deno.remove(first.keep);
    const fresh = await makeEnv(dir, source);
    assertEquals(fresh.code, 0);
    const next = await digests(ownOf(await Deno.readTextFile(fresh.to)));
    const before = await digests(own);
    for (const name of OWN_SECRETS) assertNotEquals(next[name], before[name], `${name} is new`);
  } finally {
    await Deno.remove(dir, { recursive: true });
  }
});

Deno.test("importing make-local-env.ts runs nothing: it reads and writes no file and prints nothing", async () => {
  // This file imports it too, under deno test -A: were its command line run on import, it would read the real source
  // file and overwrite the default stack's env file with its defaults. A child deno with no permission at all and no
  // prompt imports it here; had the import run the command line, its first read would be refused and it would exit 1
  // with a message.
  const dir = await Deno.makeTempDir({ prefix: "lite-local-env-import-" });
  try {
    const importer = `${dir}/importer.ts`;
    await Deno.writeTextFile(importer, `import ${JSON.stringify(new URL("../../scripts/local/make-local-env.ts", import.meta.url).href)};\n`);
    const r = await new Deno.Command(Deno.execPath(), {
      args: ["run", "--no-config", "--no-prompt", importer],
      env: childEnv(),
      clearEnv: true,
      stdout: "piped",
      stderr: "piped",
    }).output();
    // Compared by length: the output is not shown.
    assertEquals(r.code, 0, "the import exited with an error");
    assertEquals(r.stdout.length, 0, "the import printed to stdout");
    assertEquals(r.stderr.length, 0, "the import printed to stderr");
  } finally {
    await Deno.remove(dir, { recursive: true });
  }
});

Deno.test("local-stack.sh lets make-local-env.ts read exactly its settings, hands it the stack's env file to keep from, and without the source starts no stack from an env file whose secrets aren't its own", async () => {
  const sh = await Deno.readTextFile(LOCAL_STACK);
  assertEquals(sh.match(/^SETTING_NAMES="([^"]*)"$/m)?.[1]?.split(","), SETTING_NAMES);
  assertStringIncludes(sh, `--allow-read="$SOURCE_ENV,$LOCAL_ENV"`);
  assertStringIncludes(sh, `--keep "$LOCAL_ENV"`);
  // The line make-local-env.ts writes is the one local-stack.sh looks for, as a whole line, before it reuses an env file
  // without the source; an env file written while the secrets were copies has no such line.
  assertEquals(sh.match(/^OWN_SECRETS_LINE="([^"]*)"$/m)?.[1], OWN_SECRETS_LINE);
  assertStringIncludes(sh, `if ! grep -qxF "$OWN_SECRETS_LINE" "$LOCAL_ENV"; then`);
});
