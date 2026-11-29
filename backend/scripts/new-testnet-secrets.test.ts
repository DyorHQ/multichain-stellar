// new-testnet-secrets.ts --rotate-cron, run as a process without network permission, on a temporary directory holding
// a made-up testnet-functions.env (never the real .secrets): it replaces LITE_CRON_SECRET with a new random value and
// leaves every other line byte for byte, sets the file to mode 600, deletes a testnet-vault.sql left from before, and
// prints neither the old value nor the new one; --vault-sql then writes the new value. A file whose LITE_NETWORK isn't
// testnet is refused and left as it was. --rotate-jwt does the same for LITE_JWT_SECRET (as strong as a new file's,
// compared by digest, never printed) and names the steps that follow. --db-role adds a LITE_DB_URL that reaches the
// pooler over TLS.
import { assert, assertEquals, assertStringIncludes } from "jsr:@std/assert@1";
import { Keypair } from "@stellar/stellar-sdk";

const repo = new URL("../../", import.meta.url).pathname;

// Secrets are compared with ===, never with assertEquals, so a failure prints none.

const random = (bytes: number) =>
  btoa(String.fromCharCode(...crypto.getRandomValues(new Uint8Array(bytes)))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");

async function run(dir: string, args: string[]) {
  const env: Record<string, string> = { PATH: Deno.env.get("PATH") ?? "", HOME: Deno.env.get("HOME") ?? "", NO_COLOR: "1" };
  const denoDir = Deno.env.get("DENO_DIR");
  if (denoDir) env.DENO_DIR = denoDir;
  const cmd = new Deno.Command(Deno.execPath(), {
    args: [
      "run",
      "--allow-read",
      "--allow-env",
      `--allow-write=${dir}`,
      "--config",
      `${repo}backend/supabase/functions/deno.json`,
      `${repo}backend/scripts/new-testnet-secrets.ts`,
      "--dir",
      dir,
      ...args,
    ],
    env,
    clearEnv: true,
    stdout: "piped",
    stderr: "piped",
  });
  const r = await cmd.output();
  return { code: r.code, stdout: new TextDecoder().decode(r.stdout), stderr: new TextDecoder().decode(r.stderr) };
}

/** A made-up functions env file for `network`, mode 640, its cron secret `cron`, beside a testnet-vault.sql that holds
 *  that value. */
async function fixture(network: string, cron: string): Promise<{ dir: string; envFile: string; vaultSql: string; text: string }> {
  const dir = await Deno.makeTempDir({ prefix: "lite-secrets-test-" });
  const envFile = `${dir}/testnet-functions.env`;
  const vaultSql = `${dir}/testnet-vault.sql`;
  const text = [
    `LITE_NETWORK=${network}`,
    "LITE_MIN_BUILD=1",
    `SPONSOR_SECRET=${Keypair.random().secret()}`,
    `LITE_JWT_SECRET=${random(36)}`,
    `LITE_CRON_SECRET=${cron}`,
    "LITE_DB_URL=postgresql://lite_api.abcdefghijklmnopqrst:made-up@aws-0-test.pooler.supabase.com:6543/postgres",
    "",
  ].join("\n");
  await Deno.writeTextFile(envFile, text, { mode: 0o640 });
  await Deno.chmod(envFile, 0o640);
  await Deno.writeTextFile(vaultSql, `-- left from before: ${cron}\n`, { mode: 0o600 });
  return { dir, envFile, vaultSql, text };
}

const cronOf = (text: string) => text.match(/^LITE_CRON_SECRET=(.*)$/m)?.[1] ?? "";
const withoutCron = (text: string) => text.split("\n").filter((l) => !l.startsWith("LITE_CRON_SECRET=")).join("\n");
const jwtOf = (text: string) => text.match(/^LITE_JWT_SECRET=(.*)$/m)?.[1] ?? "";
const withoutJwt = (text: string) => text.split("\n").filter((l) => !l.startsWith("LITE_JWT_SECRET=")).join("\n");
/** SHA-256 of `value` in hex: what a test compares, so that no assertion holds a secret. */
const digest = async (value: string) =>
  Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value))), (b) => b.toString(16).padStart(2, "0")).join("");

Deno.test("--rotate-cron replaces only LITE_CRON_SECRET, keeps the file mode 600, deletes a stale Vault file and prints no value", async () => {
  const old = random(24);
  const f = await fixture("testnet", old);
  try {
    const r = await run(f.dir, ["--rotate-cron"]);
    assertEquals(r.code, 0, "the rotation failed (its output is not shown: it could hold a value)");
    const after = await Deno.readTextFile(f.envFile);
    const next = cronOf(after);
    assert(next !== old, "the cron secret changed");
    assert(/^[A-Za-z0-9_-]{32,}$/.test(next), "the new cron secret is 32 or more base64url characters");
    assert(withoutCron(after) === withoutCron(f.text), "every other line is byte for byte the same");
    assert(after.split("\n").length === f.text.split("\n").length, "no line added or removed");
    assertEquals((await Deno.stat(f.envFile)).mode! & 0o777, 0o600);
    assertEquals(await Deno.stat(f.vaultSql).then(() => true, () => false), false, "the stale testnet-vault.sql is gone");
    for (const out of [r.stdout, r.stderr]) assert(!out.includes(old) && !out.includes(next), "neither value is printed");
    assertStringIncludes(r.stdout, "LITE_CRON_SECRET replaced in");
    assertStringIncludes(r.stdout, "hosted-deploy.sh secrets, then functions, then vault, then cron");

    // The Vault file written next holds the new value, never the old one.
    const vault = await run(f.dir, ["--vault-sql", "abcdefghijklmnopqrst"]);
    assertEquals(vault.code, 0, "--vault-sql failed");
    const sql = await Deno.readTextFile(f.vaultSql);
    assert(sql.includes(`'${next}'`) && !sql.includes(old), "testnet-vault.sql holds the new value");
    assert(!vault.stdout.includes(next) && !vault.stderr.includes(next), "--vault-sql prints no value");
  } finally {
    await Deno.remove(f.dir, { recursive: true });
  }
});

Deno.test("--rotate-cron refuses a file whose LITE_NETWORK isn't testnet and changes nothing", async () => {
  const old = random(24);
  const f = await fixture("mainnet", old);
  try {
    const r = await run(f.dir, ["--rotate-cron"]);
    assert(r.code !== 0, "a mainnet file is refused");
    assertStringIncludes(r.stderr, "LITE_NETWORK isn't testnet; refused, nothing changed");
    assert((await Deno.readTextFile(f.envFile)) === f.text, "the file is unchanged");
    assertEquals((await Deno.stat(f.envFile)).mode! & 0o777, 0o640);
    assert((await Deno.readTextFile(f.vaultSql)).includes(old), "the Vault file is left alone");
    for (const out of [r.stdout, r.stderr]) assert(!out.includes(old), "the value is not printed");
  } finally {
    await Deno.remove(f.dir, { recursive: true });
  }
});

Deno.test("--rotate-jwt replaces only LITE_JWT_SECRET with one as strong as a new file's, keeps the file mode 600, prints no part of either value, and names the steps that follow", async () => {
  const f = await fixture("testnet", random(24));
  const old = jwtOf(f.text);
  try {
    const r = await run(f.dir, ["--rotate-jwt"]);
    assertEquals(r.code, 0, "the rotation failed (its output is not shown: it could hold a value)");
    const after = await Deno.readTextFile(f.envFile);
    const next = jwtOf(after);
    assert((await digest(next)) !== (await digest(old)), "the session secret changed");
    // A new file's: 36 random bytes in base64url, 48 characters; the API takes 32 or more (env.ts jwtSecret).
    assert(/^[A-Za-z0-9_-]{48}$/.test(next), "the new session secret is 48 base64url characters");
    assert((await digest(withoutJwt(after))) === (await digest(withoutJwt(f.text))), "every other line is byte for byte the same");
    assert(after.split("\n").length === f.text.split("\n").length, "no line added or removed");
    assertEquals((await Deno.stat(f.envFile)).mode! & 0o777, 0o600);
    // Neither value, nor any 8 characters of either, is in what it printed.
    const pieces = (v: string) => Array.from({ length: v.length - 7 }, (_, i) => v.slice(i, i + 8));
    for (const out of [r.stdout, r.stderr]) {
      assert(![...pieces(old), ...pieces(next)].some((p) => out.includes(p)), "no part of either value is printed");
    }
    assertStringIncludes(r.stdout, "LITE_JWT_SECRET replaced in");
    assertStringIncludes(r.stdout, "hosted-deploy.sh secrets, then functions");
    // The Vault file holds the cron secret, which this leaves alone.
    assert((await Deno.readTextFile(f.vaultSql)) === `-- left from before: ${cronOf(f.text)}\n`, "the Vault file is left alone");
  } finally {
    await Deno.remove(f.dir, { recursive: true });
  }
});

Deno.test("--rotate-jwt refuses a file whose LITE_NETWORK isn't testnet, or that holds LITE_JWT_SECRET other than once, and changes nothing", async () => {
  const mainnet = await fixture("mainnet", random(24));
  const twice = await fixture("testnet", random(24));
  const none = await fixture("testnet", random(24));
  try {
    const r = await run(mainnet.dir, ["--rotate-jwt"]);
    assert(r.code !== 0, "a mainnet file is refused");
    assertStringIncludes(r.stderr, "LITE_NETWORK isn't testnet; refused, nothing changed");
    assert((await digest(await Deno.readTextFile(mainnet.envFile))) === (await digest(mainnet.text)), "the file is unchanged");
    assertEquals((await Deno.stat(mainnet.envFile)).mode! & 0o777, 0o640);
    for (const out of [r.stdout, r.stderr]) assert(!out.includes(jwtOf(mainnet.text)), "the value is not printed");
    // Two lines (which would the functions take?) or none: refused, the file as it was.
    const doubled = `${twice.text}LITE_JWT_SECRET=${random(36)}\n`;
    await Deno.writeTextFile(twice.envFile, doubled);
    await Deno.writeTextFile(none.envFile, withoutJwt(none.text));
    for (const [f, text, lines] of [[twice, doubled, 2], [none, withoutJwt(none.text), 0]] as const) {
      const out = await run(f.dir, ["--rotate-jwt"]);
      assert(out.code !== 0, `${lines} lines: refused`);
      assertStringIncludes(out.stderr, `has ${lines} LITE_JWT_SECRET lines, not one; nothing changed`);
      assert((await digest(await Deno.readTextFile(f.envFile))) === (await digest(text)), `${lines} lines: the file is unchanged`);
    }
  } finally {
    for (const f of [mainnet, twice, none]) await Deno.remove(f.dir, { recursive: true });
  }
});

Deno.test("--db-role adds a LITE_DB_URL that asks for TLS (sslmode=require), which the functions take, and prints no password", async () => {
  const f = await fixture("testnet", random(24));
  const withoutDb = f.text.split("\n").filter((l) => !l.startsWith("LITE_DB_URL=")).join("\n");
  await Deno.writeTextFile(f.envFile, withoutDb);
  try {
    const r = await run(f.dir, ["--db-role", "abcdefghijklmnopqrst", "aws-0-test.pooler.supabase.com"]);
    assertEquals(r.code, 0, "--db-role failed (its output is not shown: it could hold a value)");
    const after = await Deno.readTextFile(f.envFile);
    const url = after.match(/^LITE_DB_URL=(.*)$/m)?.[1] ?? "";
    const shape = /^postgresql:\/\/lite_api\.abcdefghijklmnopqrst:[A-Za-z0-9_-]{43}@aws-0-test\.pooler\.supabase\.com:6543\/postgres\?sslmode=require$/;
    assert(shape.test(url), "the URL is the lite_api role through the pooler, with sslmode=require");
    const password = decodeURIComponent(new URL(url).password);
    for (const out of [r.stdout, r.stderr]) assert(!out.includes(password), "the password is not printed");
    // The functions' own check takes it (env.ts dbUrl), and their pool asks for TLS on it (db.ts tlsOption).
    const before = Deno.env.get("LITE_DB_URL");
    Deno.env.set("LITE_DB_URL", url);
    try {
      const { env } = await import("../supabase/functions/_shared/env.ts");
      const { tlsOption } = await import("../supabase/functions/_shared/db.ts");
      assert(env.dbUrl === url, "env.dbUrl takes it as written");
      assertEquals(tlsOption(url), { ssl: "require" });
    } finally {
      before === undefined ? Deno.env.delete("LITE_DB_URL") : Deno.env.set("LITE_DB_URL", before);
    }
  } finally {
    await Deno.remove(f.dir, { recursive: true });
  }
});
