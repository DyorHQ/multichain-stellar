// The sponsor signing service's settings, from its environment (README.md lists them). Every limit has a default per
// network; the defaults match the API's (backend/supabase/functions/_shared/networks.ts and env.ts), and
// backend/tests/unit/sponsor_signer_service.test.ts keeps them in step. No message quotes a secret.
import { Keypair, Networks, StrKey } from "@stellar/stellar-sdk";
import { SIGN_KINDS, SignKind } from "../supabase/functions/_shared/sponsor_protocol.ts";

export type Network = "testnet" | "mainnet";

export interface SignerConfig {
  network: Network;
  passphrase: string;
  /** The secret the API signs its requests with (SPONSOR_SIGNER_TOKEN on the API's side). */
  token: string;
  /** The sponsor's hot key: signs the setups, the setup trustlines and the fee-bumps. */
  key: Keypair;
  /** The USDC an account's setup trusts: code and issuer. */
  usdc: { code: string; issuer: string };
  /** The most the transaction that reaches the network may declare, per kind, in stroops. */
  maxFee: Record<SignKind, bigint>;
  /** The network's base reserve, in stroops: what each sponsored entry holds. */
  baseReserve: bigint;
  /** Sponsorships per UTC day: setups (an account's setup and a setup trustline) and starter swaps. */
  setupsPerDay: number;
  startersPerDay: number;
  /** Everything the sponsor may commit per UTC day, fees and reserves, in stroops. */
  dailyStroops: bigint;
  /** The contracts a starter swap may call (a swap router's); empty, only an SDEX path payment into XLM. */
  starterContracts: Set<string>;
  /** The latest a transaction it signs may stay valid, in seconds from now: plans give theirs 10 minutes. */
  maxValiditySec: number;
  /** Where the day's counts are kept, across restarts. */
  statePath: string;
  /** The read-only database role that finds each request's plan step and reserved sponsorship (records.ts). Required on
   *  mainnet. */
  dbUrl: string | null;
  port: number;
}

/** Per network: the setup's USDC, the caps on what it signs (activationMaxFee, maxFee, starterInnerFeeMax), the base
 *  reserve and the daily limits (env.ts sponsorActivationsPerDay, sponsorStartersPerDay, sponsorDailyCeiling). */
export const DEFAULTS: Record<Network, {
  usdc: string;
  maxFee: Record<SignKind, bigint>;
  baseReserve: bigint;
  setupsPerDay: number;
  startersPerDay: number;
  dailyStroops: bigint;
}> = {
  testnet: {
    usdc: "USDC:GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5",
    maxFee: { activate: 100_000n, setup_trustline: 6_000_000n, starter: 1_000_000n },
    baseReserve: 5_000_000n,
    setupsPerDay: 1000,
    startersPerDay: 1000,
    dailyStroops: 50_000_000_000n,
  },
  mainnet: {
    usdc: "USDC:GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN",
    maxFee: { activate: 100_000n, setup_trustline: 6_000_000n, starter: 1_000_000n },
    baseReserve: 5_000_000n,
    setupsPerDay: 200,
    startersPerDay: 200,
    dailyStroops: 5_000_000_000n,
  },
};

const SIGNER_TOKEN_MIN = 32;

type Env = (name: string) => string | undefined;

function reader(get: Env) {
  const read = (name: string) => {
    const v = get(name);
    return v && v.trim() !== "" ? v.trim() : undefined;
  };
  const required = (name: string) => {
    const v = read(name);
    if (!v) throw new Error(`${name} is not set`);
    return v;
  };
  const whole = (name: string, fallback: number) => {
    const v = read(name);
    if (v === undefined) return fallback;
    if (!/^\d{1,9}$/.test(v)) throw new Error(`${name} must be a whole number`);
    return Number(v);
  };
  const stroops = (name: string, fallback: bigint) => {
    const v = read(name);
    if (v === undefined) return fallback;
    if (!/^\d{1,18}$/.test(v)) throw new Error(`${name} must be a whole number of stroops`);
    return BigInt(v);
  };
  return { read, required, whole, stroops };
}

/** The settings from `get` (Deno.env.get), checked: throws naming the variable, never its value. */
export function loadConfig(get: Env = (n) => Deno.env.get(n)): SignerConfig {
  const { read, required, whole, stroops } = reader(get);
  const network = required("SIGNER_NETWORK");
  if (network !== "testnet" && network !== "mainnet") throw new Error("SIGNER_NETWORK is testnet or mainnet");
  const d = DEFAULTS[network];
  const token = required("SIGNER_TOKEN");
  if (token.length < SIGNER_TOKEN_MIN) throw new Error(`SIGNER_TOKEN must be at least ${SIGNER_TOKEN_MIN} characters`);
  const secret = required("SIGNER_SECRET");
  if (!StrKey.isValidEd25519SecretSeed(secret)) throw new Error("SIGNER_SECRET is not a Stellar secret key");
  const key = Keypair.fromSecret(secret);
  const expected = read("SIGNER_PUBLIC_KEY");
  if (expected && expected !== key.publicKey()) throw new Error("SIGNER_SECRET is not the key of SIGNER_PUBLIC_KEY");
  const usdcSpec = read("SIGNER_USDC") ?? d.usdc;
  const [code, issuer] = usdcSpec.split(":");
  if (!code || !issuer || !StrKey.isValidEd25519PublicKey(issuer)) throw new Error("SIGNER_USDC must be CODE:ISSUER");
  const contracts = (read("SIGNER_STARTER_CONTRACTS") ?? "").split(",").map((c) => c.trim()).filter(Boolean);
  for (const c of contracts) if (!StrKey.isValidContract(c)) throw new Error("SIGNER_STARTER_CONTRACTS must list contract ids (C...)");
  const maxFee = { ...d.maxFee };
  for (const kind of SIGN_KINDS) maxFee[kind] = stroops(`SIGNER_MAX_FEE_${kind.toUpperCase()}`, d.maxFee[kind]);
  const dbUrl = read("SIGNER_DB_URL") ?? null;
  if (network === "mainnet" && !dbUrl) throw new Error("SIGNER_DB_URL is not set (mainnet checks every request against the API's records)");
  if (dbUrl && !/^postgres(ql)?:\/\//.test(dbUrl)) throw new Error("SIGNER_DB_URL must be a postgres URL");
  return {
    network,
    passphrase: network === "mainnet" ? Networks.PUBLIC : Networks.TESTNET,
    token,
    key,
    usdc: { code, issuer },
    maxFee,
    baseReserve: stroops("SIGNER_BASE_RESERVE", d.baseReserve),
    setupsPerDay: whole("SIGNER_SETUPS_PER_DAY", d.setupsPerDay),
    startersPerDay: whole("SIGNER_STARTERS_PER_DAY", d.startersPerDay),
    dailyStroops: stroops("SIGNER_DAILY_STROOPS", d.dailyStroops),
    starterContracts: new Set(contracts),
    maxValiditySec: whole("SIGNER_MAX_VALIDITY_S", 900),
    statePath: read("SIGNER_STATE_PATH") ?? "./sponsor-signer-state.json",
    dbUrl,
    port: whole("PORT", 8788),
  };
}
