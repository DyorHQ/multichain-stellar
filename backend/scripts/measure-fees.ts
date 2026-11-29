// Measures the fee ceilings of user-paid transactions, per fee class (networks.ts FeeClass; docs/DESIGN-stellar-native.md
// §2.4, "Fee ceilings"), from public data, so a release re-measures them the same way on mainnet. Read-only: it signs
// and submits nothing, reads no secret and needs no database.
//
// What it measures. Every transaction found below since protocol 30 became active on the network (the first ledger
// whose Horizon protocol_version is ≥ 30, by binary search over /ledgers/{seq}: fees before it aren't comparable) is
// decoded (the inner transaction of a fee-bump) and classed by verify.ts feeClassOf, exactly as the verifiers class it,
// with the roles of contractAllowlist for every deployment on the network. Only a transaction whose one call the
// verifiers' call table takes is counted: the role's own functions (CALL_CLASSES), a Blend submit only of deposits and
// withdrawals, a router swap only along a route both verifiers take (routeListed: every token it goes through pinned but
// the ends), a restore; anything else (an executor called directly, a router's add_liquidity, an unpinned contract) is
// kept in --json with the reason, and not counted. Per class it reports the declared resource fee
// (sorobanData.resourceFee): n, date range, p90 and max, and the largest simulated legitimate case from
// backend/scripts/fee-simulations.<network>.json, and applies the rule:
//   ceiling resource fee = max(2 × p90 of the history, 2 × the worst legitimate case), rounded up to the next 10,000,
//   where the worst legitimate case is the largest simulated case or the largest counted transaction of the class
//   that restored archived data inline (a call that touches an archived balance restores it in the same transaction);
//   ceiling fee = that + one operation's inclusion cap; classic: resource 0, fee two operations' inclusion cap. The
//   inclusion cap is the one being set: 50 × the largest getFeeStats p99 sampled when --feestats ran, else the
//   network's maxInclusionPerOp in networks.ts (10,000 on testnet), and the run says which.
// Only successful transactions count. A case in the simulations file may be a simulation or a recorded transaction
// (with its hash): each class's deciding history case is printed with its hash, resource fee and date, to record there,
// and a case dated before the protocol's activation is marked a dated exception.
// It prints a table, a ready-to-paste caps object, every transaction of a token-touching class that restored an
// archived entry inline (archived entries in its footprint, or restored entries in its meta), Disperse's batches by
// payout count, and with --feestats N, getFeeStats sampled N times (the inclusion p90 and p99).
//
// Sources (public endpoints only, no keys):
// - Horizon (networks.ts horizonUrl): protocol 30's activation; the pinned sponsor's transactions (DyorHQ's setups and
//   the steps it fee-bumped), and the transactions signed by the accounts the sponsor set up or fee-bumped (DyorHQ's
//   users, who pay their own fees).
// - Stellar Expert's public API (api.stellar.expert/explorer/<network>): the history of each DyorHQ contract in the
//   roles (launchpad, launchpadV2, lpLocker, disperse).
// - The network's phone RPC (networks.ts phoneRpcUrl, the keyless one the app pins): getEvents over its retention
//   window for the Soroswap and Aquarius routers, the Blend pools and the pinned token SACs,
//   then getTransaction for a capped sample (third parties, and DyorHQ's users among them); getFeeStats.
//
// Testnet (about 6 minutes; the RPC sample stops at the --minutes budget):
//   deno run -A --config backend/supabase/functions/deno.json backend/scripts/measure-fees.ts --network testnet \
//     --json testnet-fees.json
//
// Mainnet, before release (once protocol 30 is active there: its vote is 2026-11-23; before that the script says so
// and stops):
//   1. Set networks.ts MAINNET.phoneRpcUrl to the keyless public RPC the app will pin: the script refuses a null one.
//   2. Write backend/scripts/fee-simulations.mainnet.json (this file's shape) from the release's e2e journeys' built
//      steps on mainnet, or pass --sims backend/scripts/fee-simulations.testnet.json to lean on testnet's.
//   3. deno run -A --config backend/supabase/functions/deno.json backend/scripts/measure-fees.ts --network mainnet \
//        --sponsor <the mainnet sponsor's public G… address> --feestats 60 --json mainnet-fees.json
//   4. Paste the printed MAINNET_USER_CAPS into networks.ts (MAINNET.feePolicy.userCaps, and maxInclusionPerOp from the
//      getFeeStats lines), then regenerate the pins (gen-pinned.ts) and the vectors (gen-vectors.ts).
//
// Flags: --network testnet|mainnet (default testnet); --json <out> writes the raw rows and the results; --feestats N
// samples getFeeStats N times (default 0), every --feestats-interval seconds (default 60), alongside the rest;
// --sponsor G… (default: the one pinned in PinnedContracts+<Network>.swift); --sims <file>; --sample N, the most
// transactions fetched per third-party contract (default 400); --minutes M, the time budget for the RPC sample (default
// 15); --min-protocol P (default 30).
import { Address, FeeBumpTransaction, scValToNative, StrKey, type Transaction, TransactionBuilder, xdr } from "@stellar/stellar-sdk";
import { DEPLOYMENT_NETWORKS } from "../supabase/functions/_shared/deployments/index.ts";
import {
  CALL_CLASSES,
  contractAllowlist,
  FEE_CLASSES,
  type FeeCap,
  type FeeClass,
  feeClassOfKind,
  networkByName,
  type NetworkConfig,
  withDeployment,
} from "../supabase/functions/_shared/networks.ts";
import { feeClassOf } from "../supabase/functions/_shared/verify.ts";

const ROOT = new URL("../../", import.meta.url).pathname;
const USAGE =
  "usage: measure-fees.ts [--network testnet|mainnet] [--json out.json] [--feestats N] [--feestats-interval S] [--sponsor G…] [--sims file] [--sample N] [--minutes M] [--min-protocol P]";

/** The rounding step of a resource ceiling, in stroops. */
const STEP = 10_000n;
/** The most user accounts whose Horizon history is read, and the most of the sponsor's transactions paged. */
const MAX_USERS = 300;
const MAX_SPONSOR_TXS = 5_000;
/** Classes whose call moves a token: an archived balance it touches is restored inline, in the same transaction. */
const TOKEN_TOUCHING: ReadonlySet<FeeClass> = new Set([
  "token", "swap", "aquarius", "earnDeposit", "earnWithdraw", "launchCreate", "launchTrade", "launchGraduate", "launchHarvest", "launchClaim",
  "disperse",
]);
const SOROBAN_OPS = new Set(["invokeHostFunction", "restoreFootprint", "extendFootprintTtl"]);
/** Blend's request types the verifiers take: Supply and Withdraw (verify.ts BLEND_SUPPLY, BLEND_WITHDRAW). */
const BLEND_TAKEN = new Set([0, 1]);

// ------------------------------------------------------------------------------------------------ arguments

function parseArgs(argv: string[]): Record<string, string> {
  const out: Record<string, string> = {};
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (!a.startsWith("--")) throw new Error(`unexpected argument "${a}"\n${USAGE}`);
    const eq = a.indexOf("=");
    const key = eq > 0 ? a.slice(2, eq) : a.slice(2);
    const value = eq > 0 ? a.slice(eq + 1) : argv[++i];
    if (value === undefined) throw new Error(`--${key} needs a value\n${USAGE}`);
    out[key] = value;
  }
  const known = ["network", "json", "feestats", "feestats-interval", "sponsor", "sims", "sample", "minutes", "min-protocol"];
  for (const k of Object.keys(out)) if (!known.includes(k)) throw new Error(`unknown flag --${k}\n${USAGE}`);
  return out;
}

function wholeNumber(v: string | undefined, fallback: number, name: string): number {
  if (v === undefined) return fallback;
  const n = Number(v);
  if (!Number.isSafeInteger(n) || n < 0) throw new Error(`--${name} must be a whole number`);
  return n;
}

// ------------------------------------------------------------------------------------------------ HTTP

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const log = (...xs: unknown[]) => console.error(`[${new Date().toISOString().slice(11, 19)}]`, ...xs);

/** Spaces requests to one host at least `gapMs` apart, across concurrent callers. */
function pacer(gapMs: number): () => Promise<void> {
  let next = 0;
  return async () => {
    const now = Date.now();
    const at = Math.max(now, next);
    next = at + gapMs;
    if (at > now) await sleep(at - now);
  };
}

class Retryable extends Error {}

async function withRetry<T>(what: string, attempt: () => Promise<T>): Promise<T> {
  for (let i = 0;; i++) {
    try {
      return await attempt();
    } catch (e) {
      const retry = e instanceof Retryable || e instanceof TypeError || e instanceof SyntaxError;
      if (!retry || i >= 5) throw new Error(`${what}: ${(e as Error).message}`);
      await sleep(1_500 * 2 ** i);
    }
  }
}

const HEADERS = { accept: "application/json", "user-agent": "fee-measure-script" };

/** GET a JSON document; null on 404 when `allow404`. */
async function getJson(url: string, pace: () => Promise<void>, allow404 = false): Promise<any | null> {
  return await withRetry(`GET ${url}`, async () => {
    await pace();
    const r = await fetch(url, { headers: HEADERS });
    if (r.status === 404 && allow404) {
      await r.body?.cancel();
      return null;
    }
    if (r.status === 429 || r.status >= 500) {
      await r.body?.cancel();
      throw new Retryable(`HTTP ${r.status}`);
    }
    if (!r.ok) throw new Error(`HTTP ${r.status} ${(await r.text()).slice(0, 200)}`);
    return await r.json();
  });
}

// ------------------------------------------------------------------------------------------------ setup

const opts = parseArgs(Deno.args);
const NETWORK = networkByName(opts.network ?? "testnet");
const MIN_PROTOCOL = wholeNumber(opts["min-protocol"], 30, "min-protocol");
const FEESTATS_N = wholeNumber(opts.feestats, 0, "feestats");
const FEESTATS_INTERVAL_S = wholeNumber(opts["feestats-interval"], 60, "feestats-interval");
const SAMPLE = wholeNumber(opts.sample, 400, "sample");
const BUDGET_MS = wholeNumber(opts.minutes, 15, "minutes") * 60_000;
const SIMS_FILE = opts.sims ?? `${ROOT}backend/scripts/fee-simulations.${NETWORK.name}.json`;
const T0 = Date.now();

if (!NETWORK.phoneRpcUrl) {
  throw new Error(`networks.ts: ${NETWORK.name}'s phoneRpcUrl is null. Set it to the keyless public RPC the app will pin, then measure.`);
}
const HORIZON = NETWORK.horizonUrl.replace(/\/$/, "");
const RPC_URL = NETWORK.phoneRpcUrl;
const SE = `https://api.stellar.expert/explorer/${NETWORK.explorer.replace(/\/$/, "").split("/").pop()}`;
const PASSPHRASE = NETWORK.passphrase;

const hPace = pacer(250);
const sePace = pacer(1_100);
const rpcPace = pacer(150);

let rpcId = 0;
async function rpc(method: string, params: unknown): Promise<any> {
  return await withRetry(`RPC ${method}`, async () => {
    await rpcPace();
    const r = await fetch(RPC_URL, {
      method: "POST",
      headers: { ...HEADERS, "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: ++rpcId, method, params }),
    });
    if (r.status === 429 || r.status >= 500) {
      await r.body?.cancel();
      throw new Retryable(`HTTP ${r.status}`);
    }
    if (!r.ok) throw new Error(`HTTP ${r.status} ${(await r.text()).slice(0, 200)}`);
    const j = await r.json();
    if (j.error) {
      // -32603 (internal) and rate-limit style errors are retried; a bad request isn't.
      if (j.error.code === -32603 || /rate|limit|busy|timeout/i.test(String(j.error.message))) throw new Retryable(JSON.stringify(j.error));
      throw new Error(JSON.stringify(j.error));
    }
    return j.result;
  });
}

/** The roles of every deployment on the network, merged: the classes are per role and function, so a role's calls are
 *  the same whichever deployment's contract takes them (testnet's Disperse exists only in testnet-qa, for one). Also
 *  every contract the network's deployment files record, so an unpinned call to one of DyorHQ's own non-token
 *  contracts (moments, a graduator, qa-exec-fail) is never taken for a launch token's. */
function rolesOf(base: NetworkConfig): { roles: Record<string, string[]>; deployments: string[]; skipped: string[]; known: Set<string> } {
  const roles: Record<string, string[]> = {};
  const deployments: string[] = [];
  const skipped: string[] = [];
  const add = (allow: Record<string, string[]>) => {
    for (const [role, ids] of Object.entries(allow)) roles[role] = [...new Set([...(roles[role] ?? []), ...ids])];
  };
  for (const [name, network] of Object.entries(DEPLOYMENT_NETWORKS)) {
    if (network !== base.name) continue;
    let net: NetworkConfig;
    try {
      net = withDeployment(base, name);
    } catch (e) {
      skipped.push(`${name} (${(e as Error).message})`);
      continue;
    }
    if (!net.deployment && !net.deploymentV2) {
      skipped.push(`${name} (nothing deployed)`);
      continue;
    }
    deployments.push(name);
    add(contractAllowlist(net));
  }
  add(contractAllowlist(base));
  const known = new Set<string>();
  const dir = `${ROOT}backend/supabase/functions/_shared/deployments/`;
  const collect = (v: unknown): void => {
    if (typeof v === "string" && StrKey.isValidContract(v)) known.add(v);
    else if (Array.isArray(v)) v.forEach(collect);
    else if (v && typeof v === "object") Object.values(v).forEach(collect);
  };
  for (const entry of Deno.readDirSync(dir)) {
    if (!entry.isFile || !entry.name.endsWith(".json")) continue;
    const raw = JSON.parse(Deno.readTextFileSync(dir + entry.name));
    if (raw?.network === base.name) collect(raw);
  }
  return { roles, deployments, skipped, known };
}

/** The sponsor: --sponsor, or the one pinned for the network in the app (PinnedContracts+<Network>*.swift). */
function sponsorsOf(base: NetworkConfig): string[] {
  if (opts.sponsor) {
    if (!StrKey.isValidEd25519PublicKey(opts.sponsor)) throw new Error("--sponsor must be a G… public key");
    return [opts.sponsor];
  }
  const dir = `${ROOT}ios/Packages/StellarKit/Sources/StellarCore/Network/`;
  const prefix = `PinnedContracts+${base.name === "testnet" ? "Testnet" : "Mainnet"}`;
  const found = new Set<string>();
  for (const entry of Deno.readDirSync(dir)) {
    if (!entry.isFile || !entry.name.startsWith(prefix) || !entry.name.endsWith(".swift")) continue;
    const m = Deno.readTextFileSync(dir + entry.name).match(/\bsponsor:\s*"(G[A-Z2-7]{55})"/);
    if (m && StrKey.isValidEd25519PublicKey(m[1])) found.add(m[1]);
  }
  return [...found];
}

const { roles: ROLES, deployments: DEPLOYMENTS_USED, skipped: DEPLOYMENTS_SKIPPED, known: KNOWN_DYOR } = rolesOf(NETWORK);
const SPONSORS = sponsorsOf(NETWORK);
const OWN_CONTRACT_ROLES = ["launchpad", "launchpadV2", "lpLocker", "disperse"] as const;

// ------------------------------------------------------------------------------------------------ decoding

interface Row {
  hash: string;
  /** sponsor: the sponsor's Horizon history; user: an account DyorHQ set up; expert: a DyorHQ contract's history on
   *  Stellar Expert; rpc: a third-party contract's events. */
  source: "sponsor" | "user" | "expert" | "rpc";
  /** The account or contract (role) whose history found it. */
  via: string;
  /** DyorHQ's own: found through the sponsor, its users or its contracts. */
  own: boolean;
  ledger: number;
  date: string;
  successful: boolean | null;
  feeBump: boolean;
  /** The (inner) transaction's fee, and the fee-bump's where there is one, in stroops. */
  fee: string;
  outerFee: string;
  /** The declared sorobanData.resourceFee; null for a classic transaction. */
  resourceFee: string | null;
  /** feeClassOf's class, where the verifiers' call table takes the call; null otherwise. */
  cls: FeeClass | null;
  rejected: string | null;
  contract: string | null;
  fn: string | null;
  /** Footprint entries the transaction restores inline (sorobanData ext archivedSorobanEntries). */
  archivedEntries: number;
  /** ledgerEntryRestored changes in the result meta; null where no meta was available. */
  restoredInMeta: number | null;
  /** A Disperse call's payout count. */
  payouts: number | null;
  /** The inner transaction's source account. */
  txSource: string;
  feeSource: string;
}

interface Envelope {
  tx: Transaction;
  feeBump: boolean;
  outerFee: string;
  feeSource: string;
}

function decode(envelopeB64: string): Envelope {
  const t = TransactionBuilder.fromXDR(envelopeB64, PASSPHRASE);
  if (t instanceof FeeBumpTransaction) return { tx: t.innerTransaction, feeBump: true, outerFee: t.fee, feeSource: t.feeSource };
  return { tx: t as Transaction, feeBump: false, outerFee: (t as Transaction).fee, feeSource: (t as Transaction).source };
}

function sorobanDataOf(tx: Transaction): xdr.SorobanTransactionData | null {
  const env = tx.toEnvelope();
  if (env.switch() !== xdr.EnvelopeType.envelopeTypeTx()) return null;
  const ext = env.v1().tx().ext();
  return ext.switch() === 1 ? ext.sorobanData() : null;
}

function archivedEntriesOf(data: xdr.SorobanTransactionData): number {
  const ext = data.ext();
  return ext.switch() === 1 ? ext.resourceExt().archivedSorobanEntries().length : 0;
}

/** How many ledger entries the meta says were restored; null without meta. */
function restoredInMeta(metaB64: string | null | undefined): number | null {
  if (!metaB64) return null;
  try {
    const meta = xdr.TransactionMeta.fromXDR(metaB64, "base64");
    let n = 0;
    const count = (changes: xdr.LedgerEntryChange[]) => {
      for (const c of changes) if (c.switch() === xdr.LedgerEntryChangeType.ledgerEntryRestored()) n++;
    };
    const arm = meta.switch() as unknown as number;
    const v: any = arm === 4 ? meta.v4() : arm === 3 ? meta.v3() : arm === 2 ? meta.v2() : null;
    if (!v) return 0;
    count(v.txChangesBefore());
    for (const op of v.operations()) count(op.changes());
    count(v.txChangesAfter());
    return n;
  } catch {
    return null;
  }
}

/** The one contract call, where the transaction makes one. */
function callOf(tx: Transaction): { contract: string; fn: string; args: xdr.ScVal[] } | null {
  const op = (tx.operations as any[]).find((o) => o.type === "invokeHostFunction");
  if (!op || op.func.switch() !== xdr.HostFunctionType.hostFunctionTypeInvokeContract()) return null;
  const ic = op.func.invokeContract() as xdr.InvokeContractArgs;
  return { contract: Address.fromScAddress(ic.contractAddress()).toString(), fn: ic.functionName().toString(), args: ic.args() };
}

/** A Blend submit's request types (its fourth argument), or null when it isn't a list of requests. */
function blendRequestTypes(args: xdr.ScVal[]): number[] | null {
  if (args.length !== 4) return null;
  try {
    const reqs = scValToNative(args[3]);
    if (!Array.isArray(reqs)) return null;
    return reqs.map((r: any) => Number(r?.request_type));
  } catch {
    return null;
  }
}

/** Why the verifiers' call table refuses this transaction's call, or null when it takes it (or it makes none). The
 *  class itself is always feeClassOf's. */
function refusal(tx: Transaction, call: ReturnType<typeof callOf>, own: boolean): string | null {
  const ops = tx.operations as any[];
  const soroban = ops.filter((o) => SOROBAN_OPS.has(o.type));
  if (!soroban.length) return null;
  if (ops.length > 1) return "a Soroban operation among others";
  const op = soroban[0];
  if (op.type === "restoreFootprint") return null;
  if (op.type === "extendFootprintTtl") return "extendFootprintTtl (no user step extends)";
  if (!call) return "not a contract call (an upload or a creation)";
  const pinned = Object.entries(ROLES).filter(([, ids]) => ids.includes(call.contract)).map(([role]) => role);
  if (!pinned.length) {
    if (KNOWN_DYOR.has(call.contract)) return `a DyorHQ contract no user step calls (${call.fn})`;
    // An unpinned contract is classed as a launch token's (feeClassOf): counted only from DyorHQ's own sources.
    return own && Object.hasOwn(CALL_CLASSES.launchTokenV2, call.fn) ? null : `an unpinned contract (${call.fn})`;
  }
  const takes = pinned.filter((role) => Object.hasOwn(CALL_CLASSES, role) && Object.hasOwn(CALL_CLASSES[role], call.fn));
  if (!takes.length) return `${pinned.join("/")}.${call.fn}`;
  if (takes.includes("blendPool")) {
    const types = blendRequestTypes(call.args);
    if (!types || !types.length || types.some((t) => !BLEND_TAKEN.has(t))) return "blendPool.submit with requests other than deposits and withdrawals";
  }
  // A router swap only along a route the verifiers take (verify.ts routeListed): every token it goes through pinned,
  // but the token sold and the token bought, which a user's intent names. A third party's route through other tokens
  // is one the app could never sign, so it decides no ceiling.
  if (takes.includes("soroswapRouter") || takes.includes("aquariusRouter")) {
    const route = routeOf(call);
    if (!route) return `${call.fn} whose route can't be read`;
    const listed = new Set(Object.values(ROLES).flat());
    const off = route.tokens.find((t) => !listed.has(t) && t !== route.sold && t !== route.bought);
    if (off) return `${call.fn} through a token the verifiers don't list (${off})`;
  }
  return null;
}

/** A router swap's route as the verifiers read it: Soroswap's path, or Aquarius's token in and each hop's pair and token
 *  out; the token sold is the first, the token bought the last hop's. Null for any other call, or one it can't read. */
function routeOf(call: { fn: string; args: xdr.ScVal[] }): { tokens: string[]; sold: string; bought: string } | null {
  const address = (v: unknown): string | null => (typeof v === "string" && /^[GC][A-Z2-7]{55}$/.test(v) ? v : null);
  try {
    if (call.fn === "swap_exact_tokens_for_tokens" && call.args.length === 5) {
      const path = (scValToNative(call.args[2]) as unknown[]).map(address);
      if (!path.length || path.some((t) => t === null)) return null;
      const tokens = path as string[];
      return { tokens, sold: tokens[0], bought: tokens[tokens.length - 1] };
    }
    if (call.fn === "swap_chained" && call.args.length === 5) {
      const tokenIn = address(scValToNative(call.args[2]));
      const chain = call.args[1].vec();
      if (!tokenIn || !chain?.length) return null;
      const tokens = [tokenIn];
      let bought: string | null = null;
      for (const h of chain) {
        const hop = h.vec();
        if (!hop || hop.length !== 3) return null;
        const pair = (scValToNative(hop[0]) as unknown[]).map(address);
        bought = address(scValToNative(hop[2]));
        if (pair.some((t) => t === null) || !bought) return null;
        tokens.push(...(pair as string[]), bought);
      }
      return { tokens, sold: tokenIn, bought: bought! };
    }
  } catch {
    return null;
  }
  return null;
}

interface Found {
  source: Row["source"];
  via: string;
  own: boolean;
  hash: string;
  ledger: number;
  date: string;
  successful: boolean | null;
  meta?: string | null;
}

function rowOf(envelopeB64: string, f: Found): Row {
  const env = decode(envelopeB64);
  const data = sorobanDataOf(env.tx);
  const call = callOf(env.tx);
  const rejected = refusal(env.tx, call, f.own);
  return {
    hash: f.hash,
    source: f.source,
    via: f.via,
    own: f.own,
    ledger: f.ledger,
    date: f.date,
    successful: f.successful,
    feeBump: env.feeBump,
    fee: env.tx.fee,
    outerFee: env.outerFee,
    resourceFee: data ? data.resourceFee().toString() : null,
    cls: rejected ? null : feeClassOf(env.tx, ROLES),
    rejected,
    contract: call?.contract ?? null,
    fn: call?.fn ?? null,
    archivedEntries: data ? archivedEntriesOf(data) : 0,
    restoredInMeta: restoredInMeta(f.meta),
    payouts: call && call.fn === "disperse" && call.args[2]?.switch() === xdr.ScValType.scvVec() ? call.args[2].vec()!.length : null,
    txSource: env.tx.source,
    feeSource: env.feeSource,
  };
}

function resultOk(resultB64: string | null | undefined): boolean | null {
  if (!resultB64) return null;
  try {
    const name = xdr.TransactionResult.fromXDR(resultB64, "base64").result().switch().name;
    return name === "txSuccess" || name === "txFeeBumpInnerSuccess";
  } catch {
    return null;
  }
}

const rows = new Map<string, Row>();
let decodeFailures = 0;

/** Keeps the first row per hash, but DyorHQ's own source wins over a third-party one. */
function keep(envelopeB64: string, f: Found): Row | null {
  const had = rows.get(f.hash);
  if (had && (had.own || !f.own)) return had;
  try {
    const row = rowOf(envelopeB64, f);
    if (had && had.restoredInMeta !== null && row.restoredInMeta === null) row.restoredInMeta = had.restoredInMeta;
    rows.set(f.hash, row);
    return row;
  } catch (e) {
    decodeFailures++;
    log(`decode failed ${f.hash}: ${(e as Error).message}`);
    return null;
  }
}

// ------------------------------------------------------------------------------------------------ protocol activation

interface Activation {
  ledger: number;
  closedAt: string;
  /** False when Horizon's oldest ledger is already on the protocol: activation is at or before it. */
  exact: boolean;
}

async function activationOf(minProtocol: number): Promise<{ activation: Activation | null; latest: number; latestProtocol: number }> {
  const root = await getJson(`${HORIZON}/`, hPace);
  const cache = new Map<number, { protocol: number; closedAt: string }>();
  const at = async (seq: number) => {
    if (!cache.has(seq)) {
      const l = await getJson(`${HORIZON}/ledgers/${seq}`, hPace);
      cache.set(seq, { protocol: Number(l.protocol_version), closedAt: String(l.closed_at) });
    }
    return cache.get(seq)!;
  };
  let lo = Number(root.history_elder_ledger);
  let hi = Number(root.history_latest_ledger);
  const latestProtocol = (await at(hi)).protocol;
  if (latestProtocol < minProtocol) return { activation: null, latest: hi, latestProtocol };
  const latest = hi;
  if ((await at(lo)).protocol >= minProtocol) return { activation: { ledger: lo, closedAt: (await at(lo)).closedAt, exact: false }, latest, latestProtocol };
  // at(lo) < min ≤ at(hi): the protocol only rises.
  while (hi - lo > 1) {
    const mid = Math.floor((lo + hi) / 2);
    if ((await at(mid)).protocol >= minProtocol) hi = mid;
    else lo = mid;
  }
  return { activation: { ledger: hi, closedAt: (await at(hi)).closedAt, exact: true }, latest, latestProtocol };
}

// ------------------------------------------------------------------------------------------------ DyorHQ's own: Horizon

/** Pages an account's transactions, newest first, down to `fromLedger`; stops after `cap` records. */
async function horizonHistory(account: string, fromLedger: number, cap: number, each: (r: any) => void): Promise<number> {
  let url: string | null = `${HORIZON}/accounts/${account}/transactions?limit=200&order=desc&include_failed=true`;
  let n = 0;
  while (url && n < cap) {
    const page = await getJson(url, hPace, true);
    if (!page) return n;
    const records: any[] = page._embedded?.records ?? [];
    for (const r of records) {
      if (Number(r.ledger) < fromLedger) return n;
      each(r);
      n++;
    }
    if (records.length < 200) return n;
    url = page._links?.next?.href ?? null;
  }
  return n;
}

/** The accounts a sponsor transaction set up or paid for: a fee-bump's inner source, a sponsored account, a created
 *  account, an operation's source. */
function usersIn(envelopeB64: string, sponsor: string): string[] {
  const t = TransactionBuilder.fromXDR(envelopeB64, PASSPHRASE);
  const inner = t instanceof FeeBumpTransaction ? t.innerTransaction : (t as Transaction);
  const found = new Set<string>([inner.source]);
  for (const op of inner.operations as any[]) {
    if (op.source) found.add(op.source);
    if (op.type === "beginSponsoringFutureReserves") found.add(op.sponsoredId);
    if (op.type === "createAccount") found.add(op.destination);
  }
  found.delete(sponsor);
  return [...found].filter((a) => StrKey.isValidEd25519PublicKey(a));
}

interface SourceStats {
  name: string;
  scanned: number;
  kept: number;
  note?: string;
}

async function collectHorizon(fromLedger: number): Promise<SourceStats[]> {
  const stats: SourceStats[] = [];
  const users = new Set<string>();
  for (const sponsor of SPONSORS) {
    let kept = 0;
    // The whole history (capped) finds every account the sponsor set up; only transactions since activation count.
    const scanned = await horizonHistory(sponsor, 0, MAX_SPONSOR_TXS, (r) => {
      try {
        for (const u of usersIn(r.envelope_xdr, sponsor)) users.add(u);
      } catch { /* decoded again below, where a failure is counted */ }
      if (Number(r.ledger) < fromLedger) return;
      const row = keep(r.envelope_xdr, {
        source: "sponsor", via: sponsor, own: true, hash: r.hash, ledger: Number(r.ledger), date: String(r.created_at),
        successful: Boolean(r.successful), meta: r.result_meta_xdr ?? null,
      });
      if (row) kept++;
    });
    stats.push({ name: `Horizon: sponsor ${sponsor}`, scanned, kept });
    log(`sponsor ${sponsor.slice(0, 6)}…: ${scanned} transactions, ${kept} since activation, ${users.size} accounts it set up or paid for`);
  }
  const list = [...users].slice(0, MAX_USERS);
  let scanned = 0, kept = 0;
  for (const [i, user] of list.entries()) {
    scanned += await horizonHistory(user, fromLedger, 2_000, (r) => {
      // Only what the account itself signed or paid for: a payment it received is someone else's transaction.
      let env: Envelope;
      try {
        env = decode(r.envelope_xdr);
      } catch {
        decodeFailures++;
        return;
      }
      if (env.tx.source !== user && env.feeSource !== user) return;
      const row = keep(r.envelope_xdr, {
        source: "user", via: user, own: true, hash: r.hash, ledger: Number(r.ledger), date: String(r.created_at),
        successful: Boolean(r.successful), meta: r.result_meta_xdr ?? null,
      });
      if (row) kept++;
    });
    if ((i + 1) % 50 === 0) log(`users: ${i + 1}/${list.length} read, ${kept} transactions kept`);
  }
  stats.push({
    name: `Horizon: ${list.length} accounts the sponsor set up or paid for`,
    scanned,
    kept,
    note: users.size > MAX_USERS ? `${users.size - MAX_USERS} more accounts not read (cap ${MAX_USERS})` : undefined,
  });
  log(`users: ${list.length} accounts, ${kept} transactions since activation`);
  return stats;
}

// ------------------------------------------------------------------------------------------------ DyorHQ's own: Stellar Expert

async function collectExpert(fromLedger: number): Promise<SourceStats[]> {
  const stats: SourceStats[] = [];
  for (const role of OWN_CONTRACT_ROLES) {
    for (const contract of ROLES[role] ?? []) {
      let url: string | null = `${SE}/tx?account%5B%5D=${contract}&order=desc&limit=100`;
      let scanned = 0, kept = 0;
      pages: while (url) {
        const page = await getJson(url, sePace, true);
        if (!page) break;
        const records: any[] = page._embedded?.records ?? [];
        for (const r of records) {
          const ledger = Number(r.ledger);
          if (ledger < fromLedger) break pages;
          scanned++;
          const row = keep(r.body, {
            source: "expert", via: role, own: true, hash: r.hash, ledger, date: new Date(Number(r.ts) * 1000).toISOString(),
            successful: resultOk(r.result), meta: r.meta ?? null,
          });
          if (row) kept++;
        }
        if (records.length < 100) break;
        const next: string | undefined = page._links?.next?.href;
        url = next ? (next.startsWith("http") ? next : `https://api.stellar.expert${next}`) : null;
      }
      stats.push({ name: `Stellar Expert: ${role} ${contract}`, scanned, kept });
      log(`expert ${role} ${contract.slice(0, 6)}…: ${scanned} transactions since activation`);
    }
  }
  return stats;
}

// ------------------------------------------------------------------------------------------------ third parties: RPC

interface Event {
  txHash: string;
  ledger: number;
  topic: string[];
  value: string;
}

const symbolTopic = (s: string) => xdr.ScVal.scvSymbol(s).toXDR("base64");

/** getEvents for `contractIds` from `startLedger` to the latest ledger, page by page (a page covers at most `limit`
 *  events, and the RPC scans a bounded ledger range per request: about 10,000 ledgers on SDF's), up to `maxPages`. */
async function scanEvents(contractIds: string[], startLedger: number, opts: { topics?: string[][]; maxPages: number; limit: number }): Promise<Event[]> {
  const out: Event[] = [];
  let cursor: string | null = null;
  for (let page = 0; page < opts.maxPages; page++) {
    const filter: Record<string, unknown> = { type: "contract", contractIds };
    if (opts.topics) filter.topics = opts.topics;
    const params: Record<string, unknown> = { filters: [filter], pagination: cursor ? { cursor, limit: opts.limit } : { limit: opts.limit } };
    if (!cursor) params.startLedger = startLedger;
    const r = await rpc("getEvents", params);
    for (const e of r.events ?? []) out.push({ txHash: e.txHash, ledger: Number(e.ledger), topic: e.topic ?? [], value: e.value });
    // The cursor is a TOID: its upper 32 bits are the ledger the scan reached.
    const reached = r.cursor ? Number(BigInt(String(r.cursor).split("-")[0]) >> 32n) : null;
    if (!r.cursor || r.cursor === cursor || reached === null || reached >= Number(r.latestLedger) - 1) break;
    cursor = r.cursor;
  }
  return out;
}

/** The first ledger an event scan may start at: activation, or just inside the RPC's sliding retention window. */
async function scanStart(fromLedger: number): Promise<number> {
  const health = await rpc("getHealth", {});
  return Math.max(fromLedger, Number(health.oldestLedger) + 60);
}

function native(b64: string): unknown {
  try {
    return scValToNative(xdr.ScVal.fromXDR(b64, "base64"));
  } catch {
    return undefined;
  }
}

/** An event's name: its first topic, and the second where the first is the contract's own name (Soroswap's router). */
function eventKind(e: Event): string {
  const first = String(native(e.topic[0] ?? "") ?? "?");
  return first === "SoroswapRouter" && e.topic[1] ? `${first}/${String(native(e.topic[1]))}` : first;
}

interface Candidate {
  hash: string;
  ledger: number;
  /** Lower is fetched first. */
  rank: number;
}

/** Evenly spread over time: `n` of `cands` by ledger, then in a fixed shuffled order, so a run cut short isn't biased
 *  toward one end of the window. */
function spread(cands: Candidate[], n: number): Candidate[] {
  const sorted = [...cands].sort((a, b) => a.rank - b.rank || a.ledger - b.ledger);
  const ranks = [...new Set(sorted.map((c) => c.rank))];
  const picks: Candidate[] = [];
  for (const rank of ranks) {
    const tier = sorted.filter((c) => c.rank === rank);
    const room = n - picks.length;
    if (room <= 0) break;
    const chosen = tier.length > room ? Array.from({ length: room }, (_, i) => tier[Math.floor((i * tier.length) / room)]) : tier;
    let seed = 0x2545f491;
    const rand = () => (seed = (Math.imul(seed, 1103515245) + 12345) >>> 0) / 2 ** 32;
    for (let i = chosen.length - 1; i > 0; i--) {
      const j = Math.floor(rand() * (i + 1));
      [chosen[i], chosen[j]] = [chosen[j], chosen[i]];
    }
    picks.push(...chosen);
  }
  return picks;
}

interface TargetStats extends SourceStats {
  events: number;
  candidates: number;
  fetched: number;
  inClass: number;
  rejectedTop: string[];
  truncated: boolean;
}

const deadline = () => Date.now() - T0 > BUDGET_MS - 60_000;

/** getTransaction for `cands` (4 at a time), keeping every decoded row; stops at `want` rows of `classes`, at `cap`
 *  fetches, or at the time budget. */
async function fetchSample(name: string, via: string, cands: Candidate[], cap: number, want: number, classes: FeeClass[]): Promise<TargetStats> {
  const picks = spread(cands.filter((c) => !rows.has(c.hash)), cap);
  let idx = 0, fetched = 0, inClass = 0, kept = 0, truncated = false;
  const reasons = new Map<string, number>();
  const worker = async () => {
    while (idx < picks.length && inClass < want) {
      if (deadline()) {
        truncated = true;
        return;
      }
      const c = picks[idx++];
      let t: any;
      try {
        t = await rpc("getTransaction", { hash: c.hash });
      } catch (e) {
        log(`${name}: getTransaction ${c.hash} failed: ${(e as Error).message}`);
        continue;
      }
      fetched++;
      if (!t || t.status === "NOT_FOUND" || !t.envelopeXdr) continue;
      const row = keep(t.envelopeXdr, {
        source: "rpc", via, own: false, hash: c.hash, ledger: Number(t.ledger), date: new Date(Number(t.createdAt) * 1000).toISOString(),
        successful: t.status === "SUCCESS", meta: t.resultMetaXdr ?? null,
      });
      if (!row) continue;
      kept++;
      if (row.cls && classes.includes(row.cls)) inClass++;
      else {
        const why = row.rejected ?? `class ${row.cls}`;
        reasons.set(why, (reasons.get(why) ?? 0) + 1);
      }
      if (fetched % 100 === 0) log(`${name}: fetched ${fetched}/${picks.length}, ${inClass} in class`);
    }
  };
  await Promise.all([worker(), worker(), worker(), worker()]);
  const rejectedTop = [...reasons].sort((a, b) => b[1] - a[1]).slice(0, 4).map(([k, v]) => `${k}: ${v}`);
  log(`${name}: ${cands.length} candidate transactions, fetched ${fetched}, ${inClass} in class${truncated ? " (time budget reached)" : ""}`);
  return { name, scanned: fetched, kept, events: 0, candidates: cands.length, fetched, inClass, rejectedTop, truncated };
}

/** Distinct transactions of `events`, each with the lowest rank `rankOf` gives any of its events (null: skip it). */
function candidatesOf(events: Event[], rankOf: (e: Event) => number | null): Candidate[] {
  const by = new Map<string, Candidate>();
  for (const e of events) {
    const rank = rankOf(e);
    if (rank === null) continue;
    const had = by.get(e.txHash);
    if (!had) by.set(e.txHash, { hash: e.txHash, ledger: e.ledger, rank });
    else had.rank = Math.min(had.rank, rank);
  }
  return [...by.values()];
}

async function collectThirdParties(fromLedger: number): Promise<{ stats: TargetStats[]; window: { from: number; to: number } }> {
  const health = await rpc("getHealth", {});
  const first = Math.max(fromLedger, Number(health.oldestLedger) + 60);
  const stats: TargetStats[] = [];
  const c = NETWORK.contracts;
  /** Scans `ids`' events, ranks their transactions with `ranker(events)` (null: not a candidate), samples them. */
  const one = async (name: string, via: string, ids: string[], classes: FeeClass[], cap: number, ranker: (events: Event[]) => (e: Event) => number | null) => {
    if (!ids.length) return;
    if (deadline()) {
      stats.push({ name, scanned: 0, kept: 0, events: 0, candidates: 0, fetched: 0, inClass: 0, rejectedTop: [], truncated: true });
      return;
    }
    try {
      const events = await scanEvents(ids, await scanStart(fromLedger), { maxPages: 24, limit: 10_000 });
      const kinds = new Map<string, number>();
      for (const e of events) kinds.set(eventKind(e), (kinds.get(eventKind(e)) ?? 0) + 1);
      log(`${name}: ${events.length} events (${[...kinds].sort((a, b) => b[1] - a[1]).slice(0, 5).map(([k, v]) => `${k} ${v}`).join(", ")})`);
      const s = await fetchSample(name, via, candidatesOf(events, ranker(events)), cap, Math.ceil(cap * 0.75), classes);
      stats.push({ ...s, events: events.length });
    } catch (e) {
      log(`${name}: ${(e as Error).message}`);
      stats.push({ name, scanned: 0, kept: 0, events: 0, candidates: 0, fetched: 0, inClass: 0, rejectedTop: [`failed: ${(e as Error).message}`], truncated: false });
    }
  };

  // Soroswap: most router traffic is an aggregator's nested swaps to a few recipients; a direct caller usually swaps to
  // itself, a rarely seen G… address, so those transactions are fetched first.
  await one("RPC: Soroswap router", "soroswapRouter", c.soroswapRouter ? [c.soroswapRouter] : [], ["swap"], SAMPLE, (events) => {
    const toOf = (e: Event) => {
      const v = native(e.value) as any;
      return typeof v?.to === "string" ? v.to : "";
    };
    const swaps = events.filter((e) => eventKind(e).endsWith("/swap"));
    const perTo = new Map<string, Set<string>>();
    for (const e of swaps) {
      const to = toOf(e);
      if (!perTo.has(to)) perTo.set(to, new Set());
      perTo.get(to)!.add(e.txHash);
    }
    return (e) => {
      if (!eventKind(e).endsWith("/swap")) return null;
      const to = toOf(e);
      return to.startsWith("G") && (perTo.get(to)?.size ?? 0) <= 40 ? 0 : 1;
    };
  });

  await one("RPC: Aquarius router", "aquariusRouter", c.aquariusRouter ? [c.aquariusRouter] : [], ["aquarius"], SAMPLE, (events) => {
    const swaps = events.some((e) => /swap/i.test(eventKind(e)));
    return (e) => (!swaps || /swap/i.test(eventKind(e)) ? 0 : null);
  });

  await one("RPC: Blend pools", "blendPool", c.blendPools.map((p) => p.id), ["earnDeposit", "earnWithdraw"], SAMPLE, () => (e) =>
    /^(supply|withdraw|supply_collateral|withdraw_collateral)$/.test(eventKind(e)) ? 0 : null);


  // The token SACs: a classic payment emits the same transfer event as a contract call, and the XLM SAC's events are far
  // too many to scan, so each SAC is read in slices across the window, transfers only. An approval is no sample: the app
  // signs none (CALL_CLASSES takes no token approve), so every transaction it would bring is refused and takes the
  // place of a transfer.
  const topics = [[symbolTopic("transfer"), "*", "*", "*"]];
  for (const asset of NETWORK.assets) {
    const name = `RPC: ${asset.id} token`;
    if (deadline()) {
      stats.push({ name, scanned: 0, kept: 0, events: 0, candidates: 0, fetched: 0, inClass: 0, rejectedTop: [], truncated: true });
      continue;
    }
    try {
      const slices = 8;
      const events: Event[] = [];
      const start = await scanStart(fromLedger);
      const latest = Number((await rpc("getLatestLedger", {})).sequence);
      for (let i = 0; i < slices; i++) {
        const at = Math.max(start + Math.floor(((latest - start) * i) / slices), await scanStart(fromLedger));
        events.push(...await scanEvents([asset.contract], at, { topics, maxPages: 1, limit: 1_000 }));
      }
      const cands = candidatesOf(events, () => 0);
      const s = await fetchSample(name, "token", cands, Math.ceil(SAMPLE * 0.4), Math.ceil(SAMPLE * 0.3), ["token"]);
      stats.push({ ...s, events: events.length });
    } catch (e) {
      log(`${name}: ${(e as Error).message}`);
    }
  }
  return { stats, window: { from: first, to: Number((await rpc("getLatestLedger", {})).sequence) } };
}

// ------------------------------------------------------------------------------------------------ getFeeStats

interface FeeSample {
  at: string;
  latestLedger: number;
  soroban: Record<string, string>;
  classic: Record<string, string>;
}

async function sampleFeeStats(n: number, intervalS: number): Promise<FeeSample[]> {
  const out: FeeSample[] = [];
  for (let i = 0; i < n; i++) {
    if (i) await sleep(intervalS * 1_000);
    try {
      const r = await rpc("getFeeStats", {});
      out.push({ at: new Date().toISOString(), latestLedger: Number(r.latestLedger), soroban: r.sorobanInclusionFee, classic: r.inclusionFee });
    } catch (e) {
      log(`getFeeStats: ${(e as Error).message}`);
    }
  }
  return out;
}

// ------------------------------------------------------------------------------------------------ simulations

interface SimCase {
  class: FeeClass;
  kind?: string;
  label: string;
  resourceFee: bigint;
  date: string;
  /** A recorded transaction's hash: a history case kept here (one that decided a class, or fell out of the RPC's
   *  window); absent for a simulation. */
  hash?: string;
}

function readSims(path: string): { measured: string; source: string; cases: SimCase[] } {
  let raw: any;
  try {
    raw = JSON.parse(Deno.readTextFileSync(path));
  } catch (e) {
    throw new Error(`${path}: ${(e as Error).message}. Write it (see the header) or pass --sims.`);
  }
  if (!Array.isArray(raw?.cases)) throw new Error(`${path}: no "cases" list`);
  const cases = raw.cases.map((c: any, i: number): SimCase => {
    const cls = c.kind ? feeClassOfKind(String(c.kind)) : c.class;
    if (!FEE_CLASSES.includes(cls)) throw new Error(`${path}: case ${i} has no fee class`);
    if (c.class && c.class !== cls) throw new Error(`${path}: case ${i} (${c.label}) says ${c.class}, but its kind ${c.kind} is ${cls}`);
    if (!/^\d+$/.test(String(c.resourceFee))) throw new Error(`${path}: case ${i}'s resourceFee is not a whole number of stroops`);
    if (c.hash !== undefined && !/^[0-9a-f]{64}$/.test(String(c.hash))) throw new Error(`${path}: case ${i}'s hash is not a transaction hash`);
    return { class: cls, kind: c.kind, label: String(c.label), resourceFee: BigInt(c.resourceFee), date: String(c.date), ...(c.hash ? { hash: String(c.hash) } : {}) };
  });
  return { measured: String(raw.measured), source: String(raw.source), cases };
}

// ------------------------------------------------------------------------------------------------ results

const roundUp = (x: bigint) => ((x + STEP - 1n) / STEP) * STEP;
const maxOf = (xs: bigint[]) => xs.reduce((a, b) => (b > a ? b : a));

/** Nearest-rank percentile of a sorted list. */
function percentile(sorted: bigint[], p: number): bigint | null {
  if (!sorted.length) return null;
  return sorted[Math.max(0, Math.ceil((p / 100) * sorted.length) - 1)];
}

interface ClassResult {
  cls: FeeClass;
  n: number;
  nOwn: number;
  from: string | null;
  to: string | null;
  p90: bigint | null;
  max: bigint | null;
  maxHash: string | null;
  ownP90: bigint | null;
  sim: SimCase | null;
  /** The largest counted transaction of the class that restored archived data inline. */
  restore: { fee: bigint; hash: string } | null;
  historyTerm: bigint | null;
  simTerm: bigint | null;
  restoreTerm: bigint | null;
  cap: FeeCap | null;
  decidedBy: "history" | "simulation" | "inline restore" | "both" | "fixed rule" | "no data";
  current: FeeCap;
}

function resultsOf(counted: Row[], sims: SimCase[], inclusion: bigint): ClassResult[] {
  return FEE_CLASSES.map((cls) => {
    const mine = counted.filter((r) => r.cls === cls);
    const fees = mine.map((r) => BigInt(r.resourceFee ?? "0")).sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
    const own = mine.filter((r) => r.own).map((r) => BigInt(r.resourceFee ?? "0")).sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
    const dates = mine.map((r) => r.date).sort();
    const max = fees.length ? fees[fees.length - 1] : null;
    const p90 = percentile(fees, 90);
    const simCases = sims.filter((s) => s.class === cls);
    const sim = simCases.length ? simCases.reduce((a, b) => (b.resourceFee > a.resourceFee ? b : a)) : null;
    const restoring = mine.filter((r) => TOKEN_TOUCHING.has(cls) && (r.archivedEntries > 0 || (r.restoredInMeta ?? 0) > 0));
    const restore = restoring.length
      ? restoring.map((r) => ({ fee: BigInt(r.resourceFee ?? "0"), hash: r.hash })).reduce((a, b) => (b.fee > a.fee ? b : a))
      : null;
    const historyTerm = cls === "classic" || p90 === null ? null : 2n * p90;
    const simTerm = cls === "classic" || !sim ? null : 2n * sim.resourceFee;
    const restoreTerm = cls === "classic" || !restore ? null : 2n * restore.fee;
    let cap: FeeCap | null = null;
    let decidedBy: ClassResult["decidedBy"] = "no data";
    if (cls === "classic") {
      cap = { maxFee: 2n * inclusion, maxResourceFee: 0n };
      decidedBy = "fixed rule";
    } else if (historyTerm !== null || simTerm !== null || restoreTerm !== null) {
      const terms = [historyTerm, simTerm, restoreTerm].filter((t): t is bigint => t !== null);
      const top = maxOf(terms);
      const resource = roundUp(top);
      cap = { maxResourceFee: resource, maxFee: resource + inclusion };
      const deciding = [historyTerm === top ? "history" : null, simTerm === top ? "simulation" : null, restoreTerm === top ? "inline restore" : null]
        .filter((t) => t !== null);
      decidedBy = deciding.length > 1 ? "both" : deciding[0] as ClassResult["decidedBy"];
    }
    return {
      cls, n: mine.length, nOwn: own.length, from: dates[0] ?? null, to: dates.at(-1) ?? null, p90, max,
      maxHash: max === null ? null : mine.find((r) => BigInt(r.resourceFee ?? "0") === max)!.hash, ownP90: percentile(own, 90), sim,
      restore, historyTerm, simTerm, restoreTerm, cap, decidedBy, current: (NETWORK.feePolicy.userCaps ?? networkByName("mainnet").feePolicy.userCaps!)[cls],
    };
  });
}

const fmt = (n: bigint | number | null | undefined) => (n === null || n === undefined ? "–" : n.toString().replace(/\B(?=(\d{3})+(?!\d))/g, ","));
const lit = (n: bigint) => `${n.toString().replace(/\B(?=(\d{3})+(?!\d))/g, "_")}n`;
const day = (iso: string | null) => (iso ? iso.slice(0, 10) : "–");

// ------------------------------------------------------------------------------------------------ run

log(`network ${NETWORK.name}: Horizon ${HORIZON}, RPC ${RPC_URL}, Stellar Expert ${SE}`);
log(`roles from deployments ${DEPLOYMENTS_USED.join(", ") || "none"}${DEPLOYMENTS_SKIPPED.length ? ` (skipped: ${DEPLOYMENTS_SKIPPED.join("; ")})` : ""}`);
if (!SPONSORS.length) log(`no sponsor pinned for ${NETWORK.name}: pass --sponsor G… to read DyorHQ's sponsor and its users`);
const sims = readSims(SIMS_FILE);
const feeStatsRun = sampleFeeStats(FEESTATS_N, FEESTATS_INTERVAL_S);

const { activation, latest, latestProtocol } = await activationOf(MIN_PROTOCOL);
if (!activation) {
  console.log(`# Fee ceilings: ${NETWORK.name}\n\nProtocol ${MIN_PROTOCOL} is not active on ${NETWORK.name}: Horizon's latest ledger ${latest} is on protocol ${latestProtocol}. Fees before it aren't comparable: re-run once it is.`);
  Deno.exit(1);
}
log(`protocol ${MIN_PROTOCOL} active from ledger ${activation.ledger} (${activation.closedAt})${activation.exact ? "" : ", at or before Horizon's oldest ledger"}`);

const [horizonStats, expertStats, thirdParty] = await Promise.all([
  collectHorizon(activation.ledger),
  collectExpert(activation.ledger),
  collectThirdParties(activation.ledger),
]);
const feeSamples = await feeStatsRun;

const all = [...rows.values()].filter((r) => r.ledger >= activation.ledger);
// Successful transactions only: a failed one's declared fee says nothing of what a legitimate call needs.
const failed = all.filter((r) => r.cls !== null && r.successful !== true);
const counted = all.filter((r) => r.cls !== null && r.successful === true);
// The inclusion cap being set: 50 × the largest p99 sampled, or the network's own when getFeeStats wasn't sampled.
const sampledP99 = feeSamples.flatMap((s) => [s.soroban?.p99, s.classic?.p99]).filter((v): v is string => /^\d+$/.test(String(v))).map(BigInt);
const INCLUSION = sampledP99.length ? 50n * maxOf(sampledP99) : NETWORK.feePolicy.maxInclusionPerOp;
const INCLUSION_FROM = sampledP99.length ? `50 × the largest getFeeStats p99 sampled (${fmt(maxOf(sampledP99))})` : `networks.ts maxInclusionPerOp (no --feestats)`;
const results = resultsOf(counted, sims.cases, INCLUSION);
/** Whether a case predates the protocol's activation: kept as a dated exception until it is re-measured. */
const dated = (s: SimCase) => s.date < activation.closedAt.slice(0, 10);
const byClass = new Map(results.map((r) => [r.cls, r]));

// ---------------------------------------------------------------- report

const out: string[] = [];
const say = (s = "") => out.push(s);
say(`# Fee ceilings: ${NETWORK.name}, measured ${new Date().toISOString().slice(0, 16)}Z`);
say();
say(`- Protocol ${MIN_PROTOCOL} active from ledger **${activation.ledger}** (closed ${activation.closedAt})${activation.exact ? "" : ", at or before Horizon's oldest ledger"}; Horizon's latest ledger ${latest}. Only transactions since then count.`);
say(`- Roles: contractAllowlist of deployments ${DEPLOYMENTS_USED.join(", ") || "none"}, merged.${DEPLOYMENTS_SKIPPED.length ? ` Skipped: ${DEPLOYMENTS_SKIPPED.join("; ")}.` : ""}`);
say(`- RPC window: ledgers ${thirdParty.window.from} → ${thirdParty.window.to}. Simulations: ${SIMS_FILE.replace(ROOT, "")} (${sims.cases.length} cases, measured ${sims.measured}).`);
say(`- Transactions decoded: ${all.length} (${all.filter((r) => r.own).length} DyorHQ's own); counted in a class: ${counted.length} successful (${failed.length} failed, not counted); not taken by the call table: ${all.length - counted.length - failed.length}; decode failures: ${decodeFailures}.`);
say(`- Inclusion cap: **${fmt(INCLUSION)}** per operation, from ${INCLUSION_FROM}: each ceiling's fee is its resource ceiling plus it, and classic's is two operations at it.`);
say();
say("| source | read | kept |  |");
say("|---|---:|---:|---|");
for (const s of [...horizonStats, ...expertStats]) say(`| ${s.name} | ${s.scanned} | ${s.kept} | ${s.note ?? ""} |`);
for (const s of thirdParty.stats) {
  const extra = [`${s.events} events, ${s.candidates} txs`, `${s.inClass} in class`, s.truncated ? "time budget reached" : "", s.rejectedTop.length ? `others: ${s.rejectedTop.join("; ")}` : ""].filter(Boolean);
  say(`| ${s.name} | ${s.fetched} | ${s.kept} | ${extra.join(" · ")} |`);
}
say();
say(`Resource fees in stroops (declared sorobanData.resourceFee). Rule: resource = max(2 × p90, 2 × the largest simulated or recorded case, 2 × the largest inline restore), rounded up to the next 10,000; fee = resource + ${fmt(INCLUSION)}.`);
say();
say("| class | n (own) | dates | p90 (own p90) | max | largest simulated | 2 × p90 | 2 × simulated | 2 × inline restore | ceiling resource / fee | decided by | networks.ts now |");
say("|---|---:|---|---:|---:|---|---:|---:|---:|---:|---|---:|");
for (const r of results) {
  const sim = r.sim ? `${fmt(r.sim.resourceFee)} (${r.sim.label}, ${r.sim.date}${r.sim.hash ? `, ${r.sim.hash}` : ""}${dated(r.sim) ? ", dated exception: before the protocol" : ""})` : "–";
  const cap = r.cap ? `${fmt(r.cap.maxResourceFee)} / ${fmt(r.cap.maxFee)}` : "no data";
  const p90 = r.cls === "classic" ? "–" : `${fmt(r.p90)}${r.nOwn && r.nOwn !== r.n ? ` (${fmt(r.ownP90)})` : ""}`;
  say(`| ${r.cls} | ${r.n} (${r.nOwn}) | ${day(r.from)} → ${day(r.to)} | ${p90} | ${r.cls === "classic" ? "–" : fmt(r.max)} | ${sim} | ${fmt(r.historyTerm)} | ${fmt(r.simTerm)} | ${fmt(r.restoreTerm)} | ${cap} | ${r.decidedBy} | ${fmt(r.current.maxResourceFee)} / ${fmt(r.current.maxFee)} |`);
}
say();
const capsName = `${NETWORK.name.toUpperCase()}_USER_CAPS`;
say("```ts");
say(`const ${capsName}: Record<FeeClass, FeeCap> = {`);
for (const r of results) {
  const cap = r.cap ?? r.current;
  const why = r.cls === "classic"
    ? "two operations at the inclusion cap"
    : !r.cap
    ? "not measured (no history, no simulation): networks.ts's current value kept"
    : r.decidedBy === "simulation"
    ? `2 × ${r.sim!.hash ? "recorded" : "simulated"} ${fmt(r.sim!.resourceFee)} (${r.sim!.label}${dated(r.sim!) ? `, ${r.sim!.date}: a dated exception` : ""})`
    : r.decidedBy === "inline restore"
    ? `2 × a transaction that restored archived data inline, ${fmt(r.restore!.fee)} (${r.restore!.hash})`
    : `2 × p90 ${fmt(r.p90)} (n ${r.n}, ${day(r.from)} → ${day(r.to)})`;
  say(`  ${r.cls}: { maxFee: ${lit(cap.maxFee)}, maxResourceFee: ${lit(cap.maxResourceFee)} }, // ${why}`);
}
say("};");
say("```");

// The history cases that decide a class: recorded in the simulations file, with their hash, so the next run keeps
// them when they fall out of the RPC's window.
const deciding = results.flatMap((r) => {
  const row = r.decidedBy === "inline restore" || r.decidedBy === "both" && r.restoreTerm === r.historyTerm
    ? counted.find((x) => x.hash === r.restore?.hash)
    : r.decidedBy === "history" ? counted.find((x) => x.cls === r.cls && BigInt(x.resourceFee ?? "0") === r.p90) : undefined;
  return row ? [{ class: r.cls, label: `${r.decidedBy === "history" ? "the p90 transaction" : "a transaction that restored archived data inline"} (${row.source}${row.own ? ", DyorHQ's" : ""})`, resourceFee: String(row.resourceFee), date: day(row.date), hash: row.hash }] : [];
});
say();
say("## Deciding history cases (to record in the simulations file)");
say();
if (!deciding.length) say("None: every class is decided by a simulation or the fixed rule.");
else for (const d of deciding) say(`    ${JSON.stringify(d)},`);

// Inline restores.
const restoring = counted.filter((r) => r.cls && TOKEN_TOUCHING.has(r.cls) && (r.archivedEntries > 0 || (r.restoredInMeta ?? 0) > 0))
  .sort((a, b) => (a.cls! < b.cls! ? -1 : a.cls! > b.cls! ? 1 : Number(BigInt(b.resourceFee ?? "0") - BigInt(a.resourceFee ?? "0"))));
say();
say("## Inline restores in token-touching classes");
say();
if (!restoring.length) say("None found: no counted transaction of a token-touching class declared archived footprint entries or had restored entries in its meta.");
else {
  say("| class | hash | date | source | resource fee | × class p90 | archived entries (footprint) | restored (meta) |");
  say("|---|---|---|---|---:|---:|---:|---:|");
  for (const r of restoring) {
    const p90 = byClass.get(r.cls!)!.p90;
    const ratio = p90 && p90 > 0n ? (Number(BigInt(r.resourceFee ?? "0")) / Number(p90)).toFixed(1) : "–";
    say(`| ${r.cls} | ${r.hash} | ${day(r.date)} | ${r.source}${r.own ? " (own)" : ""} | ${fmt(BigInt(r.resourceFee ?? "0"))} | ${ratio} | ${r.archivedEntries} | ${r.restoredInMeta ?? "–"} |`);
  }
}
const restores = counted.filter((r) => r.cls === "restore");
if (restores.length) say(`\nrestoreFootprint transactions counted: ${restores.length} (${restores.map((r) => `${r.hash.slice(0, 12)}… ${fmt(BigInt(r.resourceFee ?? "0"))}`).join(", ")}).`);

// Disperse.
const disperse = counted.filter((r) => r.cls === "disperse");
say();
say("## Disperse batches");
say();
if (!disperse.length) say("No Disperse transactions since activation.");
else {
  say("| payouts | n | resource fee min / max | with archived entries |");
  say("|---:|---:|---:|---|");
  const counts = [...new Set(disperse.map((r) => r.payouts ?? -1))].sort((a, b) => a - b);
  for (const k of counts) {
    const g = disperse.filter((r) => (r.payouts ?? -1) === k);
    const fees = g.map((r) => BigInt(r.resourceFee ?? "0")).sort((a, b) => (a < b ? -1 : 1));
    const arch = g.filter((r) => r.archivedEntries > 0 || (r.restoredInMeta ?? 0) > 0);
    say(`| ${k < 0 ? "?" : k} | ${g.length} | ${fmt(fees[0])} / ${fmt(fees.at(-1)!)} | ${arch.map((r) => `${r.hash} (${fmt(BigInt(r.resourceFee ?? "0"))}, ${r.archivedEntries} archived, ${r.restoredInMeta ?? "–"} restored)`).join("; ") || "–"} |`);
  }
}

// Inclusion.
const feeSummary: Record<string, unknown> = {};
if (feeSamples.length) {
  say();
  say(`## Inclusion (getFeeStats, ${feeSamples.length} samples every ${FEESTATS_INTERVAL_S} s, ${feeSamples[0].at.slice(11, 19)} → ${feeSamples.at(-1)!.at.slice(11, 19)} UTC)`);
  say();
  say("| kind | p90 min / median / max | p99 min / median / max | 50 × max p99 |");
  say("|---|---|---|---:|");
  for (const kind of ["soroban", "classic"] as const) {
    const stat = (k: string) => feeSamples.map((s) => BigInt(s[kind]?.[k] ?? "0")).sort((a, b) => (a < b ? -1 : a > b ? 1 : 0));
    const p90 = stat("p90"), p99 = stat("p99");
    const mid = (xs: bigint[]) => xs[Math.floor(xs.length / 2)];
    feeSummary[kind] = { p90: { min: p90[0], median: mid(p90), max: p90.at(-1) }, p99: { min: p99[0], median: mid(p99), max: p99.at(-1) } };
    say(`| ${kind} | ${fmt(p90[0])} / ${fmt(mid(p90))} / ${fmt(p90.at(-1)!)} | ${fmt(p99[0])} / ${fmt(mid(p99))} / ${fmt(p99.at(-1)!)} | ${fmt(50n * p99.at(-1)!)} |`);
  }
}

const notMeasured = results.filter((r) => r.cls !== "classic" && !r.n);
if (notMeasured.length) {
  say();
  say(`No history since activation for: ${notMeasured.map((r) => `${r.cls}${r.sim ? " (simulation only)" : " (nothing: current value kept)"}`).join(", ")}.`);
}
const thin = results.filter((r) => r.cls !== "classic" && r.n > 0 && r.n < 10);
if (thin.length) say(`Fewer than 10 transactions (p90 is about the max): ${thin.map((r) => `${r.cls} ${r.n}`).join(", ")}.`);
say(`\nRun took ${Math.round((Date.now() - T0) / 1000)} s.`);
console.log(out.join("\n"));

if (opts.json) {
  const replacer = (_k: string, v: unknown) => (typeof v === "bigint" ? v.toString() : v);
  const doc = {
    network: NETWORK.name,
    measuredAt: new Date().toISOString(),
    minProtocol: MIN_PROTOCOL,
    activation,
    endpoints: { horizon: HORIZON, rpc: RPC_URL, stellarExpert: SE },
    deployments: { used: DEPLOYMENTS_USED, skipped: DEPLOYMENTS_SKIPPED },
    roles: ROLES,
    sponsors: SPONSORS,
    rpcWindow: thirdParty.window,
    sources: [...horizonStats, ...expertStats, ...thirdParty.stats],
    simulations: { file: SIMS_FILE.replace(ROOT, ""), measured: sims.measured, source: sims.source, cases: sims.cases },
    results,
    inlineRestores: restoring.map((r) => r.hash),
    feeStats: { samples: feeSamples, summary: feeSummary },
    rows: all,
  };
  Deno.writeTextFileSync(opts.json, JSON.stringify(doc, replacer, 1));
  log(`wrote ${opts.json}`);
}
