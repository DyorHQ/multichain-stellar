// Checks the settings the mainnet functions (lite and lite-indexer) will run with, without printing a value (DyorHQ on
// Stellar, plan step 2). Read-only: it reads its own environment and nothing else, so run it against the file you
// would hand to `supabase secrets set --env-file`:
//
//   deno run --env-file=<mainnet env file> --allow-env --config backend/supabase/functions/deno.json \
//     backend/scripts/mainnet-env-check.ts
//   deno run --allow-env --config backend/supabase/functions/deno.json backend/scripts/mainnet-env-check.ts --list
//
// One ✓ or ✗ line per setting, through the functions' own checks (_shared/env.ts), so it fails exactly where they would
// refuse to start or to sign. Exit 0 only when every needed line passes; the recommended ones are reported only.
// --list prints every variable by name, what it is and whether it is needed, and checks nothing.
import { Keypair } from "@stellar/stellar-sdk";
import { checkEnv, env } from "../supabase/functions/_shared/env.ts";
import { type CheckLine, renderCheck } from "./lib/preflight-v2.ts";

export const USAGE = "usage: mainnet-env-check.ts [--list]\nRead-only: it reads its own environment, prints no value, and never signs or sends.";

export type Need = "needed" | "recommended" | "never";

/** Every variable the mainnet functions read that the owner sets, by name. Rate ceilings and other tuning have
 *  defaults (env.ts) and are checked, when set, by the last line. */
export const MAINNET_FUNCTION_ENV: { name: string; need: Need; what: string }[] = [
  { name: "LITE_NETWORK", need: "needed", what: "mainnet" },
  { name: "LITE_DB_URL", need: "needed", what: "the lite_api role's connection (TLS on); never SUPABASE_DB_URL" },
  { name: "LITE_JWT_SECRET", need: "needed", what: "signs the API's sessions: a new random value for mainnet, never testnet's" },
  { name: "LITE_CRON_SECRET", need: "needed", what: "signs pg_cron's calls to lite-indexer: the same value as the Vault secret lite_cron_secret" },
  { name: "SPONSOR_SIGNER_URL", need: "needed", what: "the sponsor signing service's https address (backend/sponsor-signer)" },
  { name: "SPONSOR_SIGNER_TOKEN", need: "needed", what: "the secret shared with the signing service (its SIGNER_TOKEN), 32 characters or more" },
  { name: "SPONSOR_PUBLIC_KEY", need: "needed", what: "the sponsor hot account's address (the custody file's sponsorHot account)" },
  { name: "KEEPER_SECRET", need: "needed", what: "the keeper's key: its own account, never the sponsor's" },
  { name: "SPONSOR_SECRET", need: "never", what: "the sponsor's key lives only in its signing service on mainnet" },
  { name: "STELLAR_RPC_URL", need: "recommended", what: "a provider's RPC for the API (https, key in the path only); unset, the public one" },
  { name: "LITE_ALERT_WEBHOOK", need: "recommended", what: "where the sponsor watch sends alerts (https); unset, they are only logged" },
  { name: "LITE_SPONSOR_VAULT", need: "recommended", what: "the sponsor vault's address (the custody file's sponsorVault), watched for key changes" },
  { name: "LITE_SPONSOR_WATCH", need: "recommended", what: "leave unset (on); off stops the sponsor alerts" },
];

type Env = (name: string) => string | undefined;

function check(label: string, needed: boolean, fn: () => string): CheckLine {
  try {
    return { ok: true, label, detail: fn(), needed };
  } catch (err) {
    return { ok: false, label, detail: err instanceof Error ? err.message : "failed", needed };
  }
}

/** The lines for the environment as it is now (Deno.env, read through env.ts). `get` is only for the presence checks;
 *  no line carries a value but an address. */
export function mainnetEnvLines(get: Env = (n) => Deno.env.get(n)): CheckLine[] {
  const set = (name: string) => (get(name) ?? "").trim() !== "";
  const lines: CheckLine[] = [];
  const mainnet = get("LITE_NETWORK")?.trim() === "mainnet";
  lines.push({ ok: mainnet, label: "LITE_NETWORK", detail: mainnet ? "mainnet" : "must be mainnet", needed: true });
  if (!mainnet) return lines;
  lines.push(check("LITE_DB_URL", true, () => {
    void env.dbUrl;
    return "set, TLS on";
  }));
  lines.push(check("LITE_JWT_SECRET", true, () => {
    void env.jwtSecret;
    return "set";
  }));
  lines.push(check("LITE_CRON_SECRET", true, () => {
    if (!env.cronSecret) throw new Error("LITE_CRON_SECRET is not set: the indexer refuses every call");
    return "set";
  }));
  lines.push({ ok: !set("SPONSOR_SECRET"), label: "SPONSOR_SECRET", detail: set("SPONSOR_SECRET") ? "must not be set: remove it" : "not set", needed: true });
  let sponsor: string | null = null;
  lines.push(check("the sponsor signs through its signing service", true, () => {
    const s = env.sponsorSigning;
    if (s.kind !== "remote") throw new Error("SPONSOR_SIGNER_URL is not set");
    sponsor = s.publicKey;
    return `${new URL(s.url).host}, sponsor ${s.publicKey}`;
  }));
  lines.push(check("KEEPER_SECRET", true, () => {
    const keeper = Keypair.fromSecret(env.keeperSecret).publicKey();
    if (keeper === sponsor) throw new Error("the keeper's account is the sponsor's: give the keeper an account of its own");
    return `keeper ${keeper}`;
  }));
  lines.push(check("STELLAR_RPC_URL", false, () => {
    if (!env.network.rpcUrl || !set("STELLAR_RPC_URL")) throw new Error("not set: the API uses the public RPC");
    return "set, https";
  }));
  lines.push(check("LITE_ALERT_WEBHOOK", false, () => {
    if (!env.alertWebhook) throw new Error("not set: sponsor alerts are only logged");
    return "set, https";
  }));
  lines.push(check("LITE_SPONSOR_VAULT", false, () => {
    const vault = env.sponsorVault;
    if (!vault) throw new Error("not set: the vault's keys aren't watched");
    if (vault === sponsor) throw new Error("the vault is the sponsor hot account");
    return vault;
  }));
  lines.push(check("LITE_SPONSOR_WATCH", false, () => {
    if (!env.sponsorWatchEnabled) throw new Error("off: no sponsor alerts");
    return "on";
  }));
  lines.push(check("every other setting the functions check at start", true, () => {
    checkEnv({ sessions: true });
    return "ok";
  }));
  return lines;
}

export function main(args: string[], out: (line: string) => void = console.log): number {
  if (args.includes("--help") || args.some((a) => a !== "--list")) {
    out(USAGE);
    return args.includes("--help") ? 0 : 2;
  }
  if (args.includes("--list")) {
    for (const v of MAINNET_FUNCTION_ENV) out(`${v.name} (${v.need}): ${v.what}`);
    return 0;
  }
  const lines = mainnetEnvLines();
  for (const l of lines) out(renderCheck(l));
  return lines.every((l) => l.ok || !l.needed) ? 0 : 1;
}

if (import.meta.main) Deno.exit(main(Deno.args));
