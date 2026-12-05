// Tests for mainnet-env-check.ts: a complete mainnet environment passes, each missing or wrong setting fails on its own
// line through the functions' own checks, and no line ever prints a secret.
import { assert, assertEquals } from "jsr:@std/assert@1";
import { Buffer } from "node:buffer";
import { Keypair } from "@stellar/stellar-sdk";
import { MAINNET_FUNCTION_ENV, main, mainnetEnvLines } from "./mainnet-env-check.ts";

const kp = (n: number) => Keypair.fromRawEd25519Seed(Buffer.alloc(32, n));
const SPONSOR = kp(61);
const KEEPER = kp(62);
const TOKEN = "mainnet-check-token-".repeat(3);
const JWT = "mainnet-check-session-secret-".repeat(2);
const CRON = "mainnet-check-cron-secret-".repeat(2);
const SOROSWAP = "mainnet-check-soroswap-".repeat(2);

const GOOD: Record<string, string> = {
  LITE_NETWORK: "mainnet",
  LITE_DB_URL: "postgresql://lite_api@db.example.test:5432/postgres?sslmode=require",
  LITE_JWT_SECRET: JWT,
  LITE_CRON_SECRET: CRON,
  SPONSOR_SIGNER_URL: "https://sponsor-signer.example.test",
  SPONSOR_SIGNER_TOKEN: TOKEN,
  SPONSOR_PUBLIC_KEY: SPONSOR.publicKey(),
  KEEPER_SECRET: KEEPER.secret(),
  SOROSWAP_API_KEY: SOROSWAP,
  STELLAR_RPC_URL: "https://rpc.example.test/mainnet",
  LITE_ALERT_WEBHOOK: "https://alerts.example.test/hook",
};
const NAMES = [...new Set([...Object.keys(GOOD), ...MAINNET_FUNCTION_ENV.map((v) => v.name)])];

function withEnv<T>(vars: Record<string, string | undefined>, fn: () => T): T {
  const before = Object.fromEntries(NAMES.map((k) => [k, Deno.env.get(k)]));
  try {
    for (const k of NAMES) Deno.env.delete(k);
    for (const [k, v] of Object.entries(vars)) if (v !== undefined) Deno.env.set(k, v);
    return fn();
  } finally {
    for (const [k, v] of Object.entries(before)) v === undefined ? Deno.env.delete(k) : Deno.env.set(k, v);
  }
}

function run(vars: Record<string, string | undefined>): { code: number; out: string[] } {
  const out: string[] = [];
  const code = withEnv(vars, () => main([], (l) => out.push(l)));
  for (const secret of [TOKEN, JWT, CRON, SOROSWAP, KEEPER.secret(), SPONSOR.secret()]) assert(!out.join("\n").includes(secret), "a line printed a secret");
  return { code, out };
}

const failing = (out: string[]) => out.filter((l) => l.startsWith("✗"));

Deno.test("a complete mainnet environment passes, one line per setting", () => {
  const { code, out } = run(GOOD);
  assertEquals(failing(out), []);
  assertEquals(code, 0);
  assert(out.includes(`✓ the sponsor signs through its signing service: sponsor-signer.example.test, sponsor ${SPONSOR.publicKey()}`));
  assert(out.includes(`✓ KEEPER_SECRET: keeper ${KEEPER.publicKey()}`));
});

Deno.test("each needed setting that is missing or wrong fails the check", () => {
  const cases: [Record<string, string | undefined>, string][] = [
    [{ LITE_NETWORK: "testnet" }, "✗ LITE_NETWORK: must be mainnet"],
    [{ LITE_DB_URL: undefined }, "✗ LITE_DB_URL: LITE_DB_URL is not set"],
    [{ LITE_JWT_SECRET: undefined }, "✗ LITE_JWT_SECRET"],
    [{ LITE_CRON_SECRET: undefined }, "✗ LITE_CRON_SECRET: LITE_CRON_SECRET is not set"],
    [{ SPONSOR_SECRET: SPONSOR.secret() }, "✗ SPONSOR_SECRET: must not be set: remove it"],
    [{ SPONSOR_SIGNER_URL: undefined }, "✗ the sponsor signs through its signing service: SPONSOR_SIGNER_URL is not set"],
    [{ SPONSOR_SIGNER_URL: "http://sponsor-signer.example.test" }, "✗ the sponsor signs through its signing service: SPONSOR_SIGNER_URL must be https"],
    [{ SPONSOR_SIGNER_TOKEN: "short" }, "✗ the sponsor signs through its signing service: SPONSOR_SIGNER_TOKEN must be at least 32 characters"],
    [{ KEEPER_SECRET: undefined }, "✗ KEEPER_SECRET: KEEPER_SECRET is not set"],
    [{ KEEPER_SECRET: SPONSOR.secret() }, "✗ KEEPER_SECRET: the keeper's account is the sponsor's"],
    [{ SOROSWAP_API_KEY: undefined }, "✗ SOROSWAP_API_KEY: not set: swaps skip the Soroswap aggregator and its partner fee"],
    [{ SOROSWAP_API_KEY: "s".repeat(5) }, "✗ SOROSWAP_API_KEY: " + "SOROSWAP_API_KEY doesn't look like an API key"],
  ];
  for (const [change, want] of cases) {
    const { code, out } = run({ ...GOOD, ...change });
    assertEquals(code, 1, want);
    assert(failing(out).some((l) => l.startsWith(want)), `${want}: got ${failing(out).join(" | ")}`);
  }
});

Deno.test("the recommended settings are reported, never fatal", () => {
  const { code, out } = run({ ...GOOD, STELLAR_RPC_URL: undefined, LITE_ALERT_WEBHOOK: undefined, LITE_SPONSOR_WATCH: "off" });
  assertEquals(code, 0);
  assertEquals(failing(out).length, 3);
  assert(failing(out).every((l) => l.endsWith("(reported only)")));
});

Deno.test("--list names every variable and checks nothing; anything else is usage", () => {
  const out: string[] = [];
  assertEquals(withEnv({}, () => main(["--list"], (l) => out.push(l))), 0);
  assertEquals(out.length, MAINNET_FUNCTION_ENV.length);
  assert(out.some((l) => l.startsWith("SPONSOR_SECRET (never)")));
  assertEquals(main(["--network", "mainnet"], () => {}), 2);
  assertEquals(mainnetEnvLines(() => undefined).length, 1);
});
