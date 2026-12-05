// The transaction verifier. The phone runs the same rules (StellarKit/TxVerifier.swift) before it signs anything,
// and the API runs this copy on every step it builds, so a builder bug is caught before a user ever sees it.
//
// Rules (docs/DESIGN-stellar-parity.md §4.4, §4.9, §5.2; docs/DESIGN-stellar-native.md §2.4): the right network and
// source; short time bounds; the fee caps, or a fee of 0 (a step DyorHQ's fee-bump pays); the memo the user confirmed;
// only the operation types the intent names; the sponsor only in an account activation and as the sponsor of a
// trustline's reserve; payments and new accounts only to the address the user confirmed; contract calls only to allowlisted
// contracts and functions, each bound by its call rule; Soroban auth only through the source account, of the call itself
// only, with nothing beneath it but spends of the user's own tokens; a positive minimum wherever a trade encodes one;
// restores only as their own intent, of allowlisted data; and the user's total outflow per asset (classic payments +
// every token transfer and burn in the authorized invocation tree) never above what the intent declares.
//
// Contracts v2 (docs/DESIGN-stellar-contracts-v2.md §20.4): the live generation's contracts are pinned by role, and
// the launch tokens it creates at runtime are allowed only by their pinned WASM hash. A call to launchpad-v2 or the
// lp-locker is judged by that contract's own rules, since v1's launchpad uses some of the same function names with
// other arguments: a launch binds its terms to the pins (the executors, the locker, the token's WASM and the durations)
// and pays exactly its terms' fee, at most the pinned bound, to the launchpad, and the creator-fee recipient,
// exemptions, creator fee and sharing are the ones the intent shows; refunds and claims act for the user; a call anyone
// may make carries none of the user's authorization.
//
// Disperse (docs/DESIGN-stellar-native.md §3.4): a call to the pinned Disperse contract is judged by its own rule. It
// pays for the user, the payouts are the ones the user confirmed, in order, and the user's authorization holds exactly
// one transfer of the token per payout, to that payout's address, of that payout's amount.
//
// Limit orders (DyorHQ on Stellar, plan step 3): a native offer on the Stellar DEX (ManageSellOffer or ManageBuyOffer)
// is judged against the intent's `order`: the transaction holds that one operation and nothing else, of the same kind,
// assets, amount, exact price fraction and offer id. A new or changed order trades only listed classic assets (the
// pins'); a cancel (amount 0) may close any offer of the user's own. An open order moves nothing out of the account,
// so it declares no outflow; the network itself holds the amount sold as the account's selling liabilities.
//
// Both verifiers judge the same vectors (backend/tests/vectors/gen-vectors.ts) and give the same reasons: the Swift
// one's are these with a capital letter and a full stop.
import { Address, Asset, scValToNative, Transaction, xdr } from "@stellar/stellar-sdk";
import { DeploymentV2, LAUNCH_DURATION_KEYS, LaunchDurationsV2 } from "./deployments/index.ts";
import { env } from "./env.ts";
import { CALL_CLASSES, contractAllowlist, type FeeCap, type FeeClass, type NetworkConfig, V2_ONLY_ROLES } from "./networks.ts";
export { CALL_CLASSES, FEE_CLASSES } from "./networks.ts";
export type { FeeCap, FeeClass } from "./networks.ts";

export interface Intent {
  kind: string;
  /** Plain-language hint. The phone builds its own text from the fields below and never shows this one alone. */
  summary: string;
  /** Max outflow from the user's account per asset contract id, base units. */
  spend: Record<string, string>;
  /** Minimum the user receives per asset contract id, base units: bound where an operation or a call encodes it. */
  receive?: Record<string, string>;
  /** Contract calls the transaction may make. */
  calls?: { contract: string; fn: string }[];
  /** Classic operation types the transaction may contain. */
  ops?: string[];
  /** Classic assets ("CODE:ISSUER") that may get a trustline. */
  trust?: string[];
  /** Extra structured facts for display (amounts, tickers, venue). */
  display?: Record<string, string | number | boolean | null>;
  /** The destination the user typed or confirmed: a G… or C… address. Payments, new accounts and token transfers must
   *  go there. */
  to?: string;
  /** The memo the user typed or confirmed; the transaction carries exactly this one, or none when it is absent. */
  memo?: { type: "text" | "id" | "hash"; value: string };
  /** A dispersal's recipients as the user confirmed them, in order: each address (G… or C…) and what it receives, in
   *  base units. The call's list and the transfers the user authorizes must be exactly these. */
  payouts?: { to: string; amount: string }[];
  /** A limit order (orders.ts): the one offer operation the transaction may hold, bound field by field. */
  order?: OrderIntent;
}

/** A native offer on the Stellar DEX as the user confirmed it. `selling` and `buying` are classic specs ("native" or
 *  CODE:ISSUER); `amount` is base units of `selling` (ManageSellOffer) or of `buying` (ManageBuyOffer), "0" to cancel;
 *  `price` is the exact fraction the network stores (ManageSellOffer: `buying` per `selling`; ManageBuyOffer: `selling`
 *  per `buying`); `offerId` is "0" for a new order, or the id of the user's own open offer to change or cancel. */
export interface OrderIntent {
  op: "manageSellOffer" | "manageBuyOffer";
  selling: string;
  buying: string;
  amount: string;
  price: { n: number; d: number };
  offerId: string;
}

/** The network's fee caps, in stroops (networks.ts FeePolicy; the app pins the same values). */
export interface FeeCaps {
  maxFee: bigint;
  maxInclusionPerOp: bigint;
  /** A user-paid transaction's ceilings by what it calls; without them (undefined), maxFee alone bounds it. Null: the
   *  network has no user fee ceilings (testnet), so a user-paid transaction is checked for what it calls only: no
   *  maxFee, class ceiling or inclusion cap on it (TxVerifier, FeePolicy.userCeilings false). */
  userCaps?: Record<FeeClass, FeeCap> | null;
  /** The most the sponsor's own account activation may declare (networks.ts activationMaxFee); maxFee when absent. */
  activationMaxFee?: bigint;
}

/** What `tx` calls (FeeClass): a classic transaction, a restore, or its one call's class (CALL_CLASSES), by the called
 *  contract's pinned role in `roles` and the function, the roles in name order. A contract no role pins (a launch token,
 *  a contract v2 made at runtime) is classed as a launch token's call: `claim` a claim, `transfer` a token call. A
 *  Blend `submit` whose every request withdraws is a withdrawal. A call no role takes is refused by the call rules
 *  (verifyTransaction); it is classed as a token call here. TxVerifier.feeClass is the same rule. */
export function feeClassOf(tx: Transaction, roles: Record<string, string[]>): FeeClass {
  const op = (tx.operations as any[]).find((o) => SOROBAN_OPS.has(o.type));
  if (!op) return "classic";
  if (op.type === "restoreFootprint") return "restore";
  if (op.type !== "invokeHostFunction" || op.func.switch() !== xdr.HostFunctionType.hostFunctionTypeInvokeContract()) return "token";
  const ic = op.func.invokeContract() as xdr.InvokeContractArgs;
  const contract = Address.fromScAddress(ic.contractAddress()).toString();
  const fn = ic.functionName().toString();
  const own = Object.entries(roles).filter(([, ids]) => ids.includes(contract)).map(([role]) => role).sort();
  for (const role of own.length ? own : ["launchTokenV2"]) {
    const cls = Object.hasOwn(CALL_CLASSES, role) && Object.hasOwn(CALL_CLASSES[role], fn) ? CALL_CLASSES[role][fn] : null;
    if (cls === "earnDeposit" && withdrawsOnly(ic.args())) return "earnWithdraw";
    if (cls) return cls;
  }
  return "token";
}

/** Blend's RequestType (pool v2) for what the app offers: a deposit (Supply) and a withdrawal. */
const BLEND_SUPPLY = 0;
const BLEND_WITHDRAW = 1;

/** One request of a Blend `submit`, as read: the asset it names (null when that isn't a G… or C… address), its amount
 *  (null when it isn't an integer within i64) and its type. */
interface BlendRequest {
  asset: string | null;
  amount: bigint | null;
  type: number;
}

/** A Blend `submit`'s requests (its fourth argument: Request { address, amount, request_type }, keys in order), or null
 *  when the argument isn't a list of exactly such structs. TxVerifier.blendSubmitRequests reads them the same way. */
function blendRequests(v: xdr.ScVal | undefined): BlendRequest[] | null {
  if (!v || v.switch() !== xdr.ScValType.scvVec() || !v.vec()) return null;
  const requests: BlendRequest[] = [];
  for (const item of v.vec()!) {
    if (item.switch() !== xdr.ScValType.scvMap() || !item.map()) return null;
    const entries = item.map()!;
    const keys = entries.map((e) => (e.key().switch() === xdr.ScValType.scvSymbol() ? e.key().sym().toString() : null));
    if (keys.length !== 3 || keys[0] !== "address" || keys[1] !== "amount" || keys[2] !== "request_type") return null;
    const type = entries[2].val();
    if (type.switch() !== xdr.ScValType.scvU32()) return null;
    requests.push({ asset: addrOf(entries[0].val()), amount: intOf(entries[1].val()), type: type.u32() });
  }
  return requests;
}

/** A Blend `submit`'s request types, or null when its requests aren't a list of exactly Blend's Request structs. */
function blendRequestTypes(v: xdr.ScVal | undefined): number[] | null {
  return blendRequests(v)?.map((r) => r.type) ?? null;
}

/** A Blend `submit` whose every request is a withdrawal. */
function withdrawsOnly(args: xdr.ScVal[]): boolean {
  const types = args.length === 4 ? blendRequestTypes(args[3]) : null;
  return types !== null && types.length > 0 && types.every((t) => t === BLEND_WITHDRAW);
}

/** v2's pins (DESIGN-stellar-contracts-v2 §20.1): the live generation's singletons, the WASM hash of the launch tokens
 *  it creates at runtime, its durations and the launch-fee bound, as the app pins them (PinnedContracts). */
export interface V2Pins {
  launchpad: string;
  locker: string;
  /** The executors a launch's terms may name: the deployment's own. testnet-qa's qa-exec-fail is one only on
   *  testnet-qa, whose test contracts the app never pins (finding F4). */
  executors: string[];
  runtimeWasmHashes: { launchTokenV2: string };
  durations: { launch: LaunchDurationsV2 };
  /** The most a launch's fee may be, in stroops (decision O6, finding F18). */
  maxLaunchFeeStroops: bigint;
}

/** What v2's pins are made from: a v2 deployment (deployments/index.ts), or the copy a vector carries. */
export type V2PinSource = Pick<DeploymentV2, "contracts" | "runtimeWasmHashes"> & {
  qa?: DeploymentV2["qa"];
  durations: { launch: LaunchDurationsV2 };
};

export function v2Pins(d: V2PinSource, maxLaunchFeeStroops: bigint): V2Pins {
  const c = d.contracts;
  return {
    launchpad: c.launchpadV2,
    locker: c.lpLocker,
    executors: [c.execSoroswap, c.execAquarius, d.qa?.qaExecFail].filter((e): e is string => Boolean(e)),
    runtimeWasmHashes: { ...d.runtimeWasmHashes },
    durations: { launch: d.durations.launch },
    maxLaunchFeeStroops,
  };
}

/** `net`'s v2 pins; null where v2 isn't deployed, and then every call is judged by v1's rules. */
export function v2PinsOf(net: NetworkConfig): V2Pins | null {
  return net.deploymentV2 ? v2Pins(net.deploymentV2, net.maxLaunchFeeStroops) : null;
}

export interface VerifyContext {
  user: string;
  sponsor: string;
  passphrase: string;
  /** Allowed contract ids for every call the intent names (pinned in the app binary), launch tokens included. */
  allowedContracts: Set<string>;
  now?: number;
  /** The fee caps; the network's (env.network.feePolicy) when absent. */
  feePolicy?: FeeCaps;
  /** The launch-token WASM hash (hex) a restore may bring back; the deployment's when absent. */
  launchTokenWasmHash?: string;
  /** v2's pins; the network's (v2PinsOf(env.network)) when absent. */
  v2?: V2Pins | null;
  /** Contracts v2 created at runtime, each with the WASM hash (hex) the chain says it runs. One counts as allowlisted
   *  only when that hash is one of v2's pinned runtime hashes. */
  runtimeContracts?: Record<string, string>;
  /** The pinned Disperse contract; the network's (env.network.contracts.disperse) when absent, null where there is
   *  none. A call to it is judged by Disperse's own rule. */
  disperse?: string | null;
  /** The pinned contracts by role (contractAllowlist), which decide what each contract may be called with and a
   *  transaction's fee class; the network's when absent. */
  roles?: Record<string, string[]>;
  /** The v1 launch tokens the app has verified by their WASM (TxVerifier.verifiedLaunchTokens), which may be called
   *  as launch tokens. When absent (the server's own check), an allowed contract no role pins is a launch token of
   *  either generation: the server adds the launch tokens its indexer saw the launchpads create to allowedContracts. */
  launchTokens?: Set<string>;
  /** The assets a changeTrust may enable, by contract id, as the phone's own form implies them (PlanBindings.enables):
   *  a swap's bought token, an Earn withdrawal's asset, the token the user chose to enable; none for a send. A trustline
   *  holds the user's reserve and costs a fee, so a step may not enable one the action doesn't need. Absent or null
   *  binds nothing (the server's own check of what it built from the request). */
  enables?: Set<string> | null;
  /** The classic assets a limit order may trade, by spec ("native" or CODE:ISSUER): the pinned listed ones. The
   *  network's listed classic assets (listedClassicSpecs) when absent. */
  listedClassic?: Set<string>;
}

/** `net`'s listed classic assets, by spec: what a new or changed limit order may name on either side. */
export function listedClassicSpecs(net: NetworkConfig): Set<string> {
  return new Set(net.assets.filter((a) => a.classic && a.listed !== false).map((a) => a.classic as string));
}

/** The token-spend functions (SEP-41 and the SAC), with the position of the account the tokens leave, of the amount,
 *  and their arity: transfer(from, to, amount) · burn(from, amount) · transfer_from(spender, from, to, amount) ·
 *  burn_from(spender, from, amount). An approval is none of them: the app signs no allowance, at any depth. */
const TOKEN_SPENDS: Record<string, { from: number; amount: number; arity: number }> = {
  transfer: { from: 0, amount: 2, arity: 3 },
  burn: { from: 0, amount: 1, arity: 2 },
  transfer_from: { from: 1, amount: 3, arity: 4 },
  burn_from: { from: 1, amount: 2, arity: 3 },
};
const MAX_VALIDITY_S = 30 * 60;
const MAX_I64 = 2n ** 63n - 1n;
const MIN_I64 = -(2n ** 63n);

const DESTINATION = "the destination is not the one you confirmed";
const FOR_ANOTHER = "the call acts for another account";
const ARGUMENTS = "the call's arguments are not as expected";
/** A restore that brings back nothing, or names data it only reads (TxVerifier.restoreShape). */
const RESTORE_SHAPE = "a restore must bring back archived data and nothing else";
const MINIMUM = "the minimum received is lower than quoted";
const AMOUNT = "amount out of range";
const ANYONE = "a call anyone may make carries your authorization";
const CLAIM_SPENDS = "a claim must not spend anything";
const TICKER = "the ticker is not 2 to 10 letters or digits";
const LAUNCH_VENUE = "the launch terms name a venue this app doesn't pin";
const LAUNCH_TERMS = "the launch terms are not the ones this app pins";
const LAUNCH_FEE_LIMIT = "the launch fee is above the limit";
const LAUNCH_FEE_TO = "the launch fee goes to another address than the launchpad";
const LAUNCH_FEE_AMOUNT = "the launch fee is not the one in the terms";
const CREATION = "the transaction asks to authorize contract creation";
/** An authorization entry whose root is not the call being judged (a second call the user would authorize). */
const EXTRA_AUTH = "the transaction asks you to authorize a call other than this one";
/** A node beneath the call's own authorization that is not a spend of the user's own tokens. */
const OTHER_AUTH = "the transaction asks you to authorize a call that is not a spend of your tokens";
const NO_MINIMUM = "the transaction sets no minimum received";
const ROUTE = "the swap route goes through a token this app doesn't list";
const LAUNCH_RECIPIENT = "the creator fees go to another address than the one you confirmed";
const LAUNCH_SETTINGS = "the launch settings are not the ones shown";
/** v1's launch once v2 is pinned: its rule binds none of what v2's does (recipient, settings, minimum). */
const V1_CLOSED = "this generation no longer takes new launches";
/** A dispersal whose list is not, payout for payout, the one the intent carries. */
const PAYOUTS = "the payouts are not the ones you confirmed";
/** A dispersal whose authorization is not exactly one transfer of the token per payout, in the list's order. */
const PAYOUT_AUTH = "the transaction doesn't authorize exactly one transfer per payout";
/** A payout to the token's own contract or to Disperse itself: neither can ever send it back. */
const PAYOUT_LOST = "a payout goes to the token or to Disperse itself, where it would be lost";
/** An offer operation that isn't, field for field, the order the intent carries. */
const ORDER = "the order is not the one you confirmed";
/** A new or changed order of an asset the pins don't list. */
const ORDER_ASSET = "the order trades an asset this app doesn't list";
/** A limit order step with anything beside its one offer operation. */
const ORDER_ALONE = "a limit order must be the transaction's only operation";
/** A contract call (or a restore) with other operations beside it: the network takes it alone, so anything else in the
 *  transaction is not what the review shows. */
const SOROBAN_ALONE = "a contract call must be the transaction's only operation";
/** A restore step that does anything but bring archived data back (a trustline would hold the user's reserve). */
const RESTORE_ONLY = "a restore may only bring back archived data";
/** A Blend request the app never makes (a borrow, a repayment, collateral): only deposits and withdrawals are signed. */
const BLEND_REQUESTS = "a Blend request other than a deposit or a withdrawal";
/** A Blend withdrawal request of an asset the intent doesn't show the user receiving (withdrawsAsShown). */
const BLEND_WITHDRAW_ASSET = "the withdrawal asks for another asset than the one you confirmed";
/** A trustline the user's action doesn't need (`enables`): it would hold the user's reserve and fee. */
const TRUST_NOT_NEEDED = "the transaction enables a token this action doesn't need";
/** A trustline added or changed at any limit but the maximum, the only one the server builds: a lower limit would cap
 *  what the account can hold, and the app has no way to raise it again. TxVerifier.trustLimit is the same. */
const TRUST_LIMIT = "a trustline's limit must be the maximum";
/** The largest limit a trustline can have (an int64), as changeTrust sets it when no limit is given. */
const MAX_TRUST_LIMIT = 9_223_372_036_854_775_807n;
/** A fee of 0 on a trustline that isn't exactly the sponsor's sandwich around one changeTrust (verifyFeePayer). */
const SETUP_SHAPE = "a setup trustline must be the sponsor's sandwich around one changeTrust";
const SOROBAN_OPS = new Set(["invokeHostFunction", "restoreFootprint", "extendFootprintTtl"]);

// Contract structs as their ScVal maps name their fields (contracts/launchpad-v2/src/storage.rs,
// contracts/common/src/types.rs). A struct is read only when it has exactly these fields.
const LAUNCH_PARAMS = ["quote", "name", "symbol", "uri", "creator_fee_bps", "venue", "holder_sharing", "creator_fee_recipient", "snipe_exempt", "initial_buy", "min_tokens_out", "nonce"];
const LAUNCH_TERMS_FIELDS = [
  "supply", "fee_bps", "protocol_share_bps", "max_creator_fee_bps", "snipe_schedule", "snipe_step_secs", "launch_fee", "fee_asset", "quote", "phantom",
  "threshold", "venue", "fallback", "venue_locked", "locker", "token_wasm_hash", "durations",
];
const VENUE_INFO = ["id", "kind", "executor", "params", "enabled"];
/** contracts/disperse/src/lib.rs Payout. */
const PAYOUT_FIELDS = ["to", "amount"];

export class VerifyError extends Error {}

function fail(msg: string): never {
  throw new VerifyError(msg);
}

function stroops(decimal: string): bigint {
  if (decimal.startsWith("-")) return -stroops(decimal.slice(1));
  const [i, f = ""] = decimal.split(".");
  return BigInt(i) * 10_000_000n + BigInt((f + "0000000").slice(0, 7));
}

/** Base units written as a decimal string: digits only, within i64. Anything else is null. */
function units(text: unknown): bigint | null {
  if (typeof text !== "string" || !/^[0-9]+$/.test(text)) return null;
  const n = BigInt(text);
  return n <= MAX_I64 ? n : null;
}

function assetId(a: Asset, passphrase: string): string {
  return a.contractId(passphrase);
}

/** A G… or C… address; null for any other value, muxed and pool addresses included. */
function addrOf(v: xdr.ScVal | undefined): string | null {
  if (!v || v.switch() !== xdr.ScValType.scvAddress()) return null;
  return scAddressString(v.address());
}

function scAddressString(a: xdr.ScAddress): string | null {
  const t = a.switch();
  if (t !== xdr.ScAddressType.scAddressTypeAccount() && t !== xdr.ScAddressType.scAddressTypeContract()) return null;
  return Address.fromScAddress(a).toString();
}

/** Whether `v` is the G… or C… address the user confirmed. */
function isConfirmed(v: xdr.ScVal | undefined, intent: Intent): boolean {
  const a = addrOf(v);
  return a !== null && a === intent.to;
}

/** An integer argument (i128, u128, i64, u64, u32 or i32) that fits an i64; null otherwise. */
function intOf(v: xdr.ScVal | undefined): bigint | null {
  if (!v) return null;
  switch (v.switch().name) {
    case "scvI128":
    case "scvU128":
    case "scvI64":
    case "scvU64":
    case "scvU32":
    case "scvI32": {
      const n = BigInt(scValToNative(v));
      return n >= MIN_I64 && n <= MAX_I64 ? n : null;
    }
    default:
      return null;
  }
}

function vecOf(v: xdr.ScVal | undefined): xdr.ScVal[] | null {
  if (!v || v.switch() !== xdr.ScValType.scvVec()) return null;
  return v.vec() ?? null;
}

/** The minimum the intent quotes for `asset`, or null when it quotes none. */
function minimumFor(intent: Intent, asset: string | null): bigint | null {
  if (asset === null || !intent.receive || !Object.hasOwn(intent.receive, asset)) return null;
  return units(intent.receive[asset]);
}

/** The intent's one quoted minimum, for a call whose output asset isn't among its arguments (a curve sell). */
function soleMinimum(intent: Intent): bigint | null {
  const entries = Object.values(intent.receive ?? {});
  return entries.length === 1 ? units(entries[0]) : null;
}

/** The call's minimum is positive and at least the intent's quote: a minimum of 0 protects nothing, whatever the
 *  intent says. */
function atLeast(min: bigint | null, quoted: bigint | null) {
  if (min === null) fail(ARGUMENTS);
  if (min <= 0n) fail(NO_MINIMUM);
  if (quoted === null || min < quoted) fail(MINIMUM);
}

/** A swap's tokens (a Soroswap path, an Aquarius chain's hops) run their code inside the user's swap, so each must be
 *  on the allowlist; only the token sold, when the intent spends it, and the token bought, when the intent quotes its
 *  minimum, may be outside it (the user's own choice, which the phone binds to its form). */
function routeListed(rc: RuleContext, tokens: string[], sold: string, bought: string) {
  const ends = new Set<string>();
  if (Object.hasOwn(rc.intent.spend, sold)) ends.add(sold);
  if (rc.intent.receive && Object.hasOwn(rc.intent.receive, bought)) ends.add(bought);
  for (const t of tokens) if (!rc.listed(t) && !ends.has(t)) fail(ROUTE);
}

/** A display field of the intent, when it has it. */
function shown(intent: Intent, key: string): string | number | boolean | null | undefined {
  return intent.display && Object.hasOwn(intent.display, key) ? intent.display[key] : undefined;
}

/** A displayed whole number equal to the call's `n`. */
function sameNumber(v: unknown, n: bigint | null): boolean {
  return typeof v === "number" && Number.isSafeInteger(v) && n !== null && BigInt(v) === n;
}

function boolOf(v: xdr.ScVal | undefined): boolean | null {
  return v && v.switch() === xdr.ScValType.scvBool() ? v.b() : null;
}

/** A contract struct (a map with symbol keys) that has exactly the fields `keys`, by name; null for anything else. */
function structOf(v: xdr.ScVal | undefined, keys: readonly string[]): Map<string, xdr.ScVal> | null {
  if (!v || v.switch() !== xdr.ScValType.scvMap()) return null;
  const fields = new Map<string, xdr.ScVal>();
  for (const field of v.map() ?? []) {
    const key = field.key();
    if (key.switch() !== xdr.ScValType.scvSymbol()) return null;
    // A symbol built here is text, one decoded from XDR bytes.
    const name = Buffer.from(key.sym() as string | Buffer).toString();
    if (fields.has(name)) return null;
    fields.set(name, field.val());
  }
  return fields.size === keys.length && keys.every((k) => fields.has(k)) ? fields : null;
}

/** A durations struct (u64 seconds, the fields `keys`) equal, field by field, to `pinned`. */
function sameDurations<K extends string>(v: xdr.ScVal | undefined, keys: readonly K[], pinned: Record<K, number>): boolean {
  const got = structOf(v, keys);
  return got !== null && keys.every((k) => {
    const d = got.get(k)!;
    return d.switch() === xdr.ScValType.scvU64() && BigInt(d.u64().toString()) === BigInt(pinned[k]);
  });
}

/** 32 bytes as lowercase hex (a WASM hash); null for any other value. */
function hash32(v: xdr.ScVal | undefined): string | null {
  if (!v || v.switch() !== xdr.ScValType.scvBytes() || v.bytes().length !== 32) return null;
  return Buffer.from(v.bytes()).toString("hex");
}

/** A launch's ticker: 2 to 10 ASCII letters or digits, as the contracts take it (Soroswap reads a pair's
 *  symbols as UTF-8). */
function isTicker(v: xdr.ScVal | undefined): boolean {
  if (!v || v.switch() !== xdr.ScValType.scvString()) return false;
  const bytes = Buffer.from(v.str() as string | Buffer);
  return bytes.length >= 2 && bytes.length <= 10 && bytes.every((b) => (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122));
}

interface RuleContext {
  user: string;
  intent: Intent;
  allowedContracts: Set<string>;
  /** Whether a contract is on the allowlist: pinned, a launch token, or a v2 runtime contract with a pinned WASM. */
  listed: (contract: string) => boolean;
  /** The XLM Stellar Asset Contract: a v2 launch pays its fee in it. */
  xlm: string;
  v2: V2Pins | null;
  /** The call being judged, its contract and the operation's authorizations. */
  contract: string;
  call: xdr.InvokeContractArgs;
  auth: xdr.SorobanAuthorizationEntry[];
}

/** A call rule: what the call's arguments must say for this action (§5.2). Each was written from the contract's own
 *  signature: contracts/launchpad (the deployed v1 WASM), contracts/launchpad-v2, contracts/launch-token-v2 and
 *  contracts/lp-locker (v2), contracts/disperse, the Soroswap and Aquarius routers' published ABIs, Blend's pool and
 *  SEP-41. A function without a rule is not signed. */
type CallRule = (args: xdr.ScVal[], rc: RuleContext) => void;

function arity(args: xdr.ScVal[], n: number) {
  if (args.length !== n) fail(ARGUMENTS);
}

function actsFor(rc: RuleContext, ...accounts: (xdr.ScVal | undefined)[]) {
  for (const a of accounts) if (addrOf(a) !== rc.user) fail(FOR_ANOTHER);
}

function anAddress(v: xdr.ScVal | undefined): string {
  const a = addrOf(v);
  if (a === null) fail(ARGUMENTS);
  return a;
}

/** A call anyone may make needs nobody's authorization: it must carry none of the user's (§20.4). */
function anyone(rc: RuleContext) {
  if (rc.auth.length) fail(ANYONE);
}

/** A claim pays the user and takes nothing: its intent declares no spend (§20.4). */
function spendsNothing(rc: RuleContext) {
  if (Object.keys(rc.intent.spend).length) fail(CLAIM_SPENDS);
}

/** The intent declares at least `amount` of `asset`, with the reasons the outflow check gives. */
function declares(rc: RuleContext, asset: string, amount: bigint) {
  if (!Object.hasOwn(rc.intent.spend, asset)) fail(`the transaction spends an asset this action doesn't declare (${asset})`);
  const cap = units(rc.intent.spend[asset]);
  if (cap === null || amount > cap) fail(`the transaction spends more than this action declares (${asset})`);
}

/** The token transfers from the user inside the authorization of the call itself, in the order the call makes them. */
function ownTransfers(rc: RuleContext): { token: string | null; to: string | null; amount: bigint | null }[] {
  const call = rc.call.toXDR("base64");
  const out: { token: string | null; to: string | null; amount: bigint | null }[] = [];
  const walk = (inv: xdr.SorobanAuthorizedInvocation) => {
    const f = inv.function();
    if (f.switch() === xdr.SorobanAuthorizedFunctionType.sorobanAuthorizedFunctionTypeContractFn()) {
      const c = f.contractFn();
      const args = c.args();
      if (c.functionName().toString() === "transfer" && args.length === 3 && addrOf(args[0]) === rc.user) {
        out.push({ token: scAddressString(c.contractAddress()), to: addrOf(args[1]), amount: intOf(args[2]) });
      }
    }
    for (const sub of inv.subInvocations()) walk(sub);
  };
  for (const entry of rc.auth) {
    const root = entry.rootInvocation().function();
    const own = root.switch() === xdr.SorobanAuthorizedFunctionType.sorobanAuthorizedFunctionTypeContractFn() &&
      root.contractFn().toXDR("base64") === call;
    if (own) walk(entry.rootInvocation());
  }
  return out;
}

/** A Blend withdrawal asks for what the review shows (TxVerifier's withdrawsAsShown is the same rule): every withdrawal
 *  request names an asset the intent receives, for an amount above 0, and the withdrawal requests of each asset the
 *  intent receives ask, together, for at least the minimum it shows for that asset. Blend takes no minimum of its own:
 *  it pays a withdrawal request in full, or the whole supply when the request is larger, so the request is what binds
 *  the review's minimum. A request of 1 stroop, or of another asset in the user's position, under a review that shows
 *  the amount, is refused; so is an intent that shows a receive no request asks for. A deposit's intent receives
 *  nothing, and its requests ask for nothing here (what it spends is the outflow its authorization holds). */
function withdrawsAsShown(rc: RuleContext, requests: BlendRequest[]) {
  const receive = rc.intent.receive ?? {};
  const asked = new Map<string, bigint>();
  for (const r of requests) {
    if (r.type !== BLEND_WITHDRAW) continue;
    if (r.asset === null || r.amount === null || r.amount <= 0n) fail(ARGUMENTS);
    if (!Object.hasOwn(receive, r.asset)) fail(BLEND_WITHDRAW_ASSET);
    const sum = (asked.get(r.asset) ?? 0n) + r.amount;
    if (sum > MAX_I64) fail(AMOUNT);
    asked.set(r.asset, sum);
  }
  for (const asset of Object.keys(receive)) {
    const min = minimumFor(rc.intent, asset);
    if (min === null || (asked.get(asset) ?? 0n) < min) fail(MINIMUM);
  }
}

const CALL_RULES: Record<string, CallRule> = {
  // SEP-41 / SAC transfer(from, to, amount): a send, to the address the user confirmed.
  transfer: (args, rc) => {
    arity(args, 3);
    actsFor(rc, args[0]);
    if (!isConfirmed(args[1], rc.intent)) fail(DESTINATION);
  },
  // Soroswap router swap_exact_tokens_for_tokens(amount_in, amount_out_min, path, to, deadline).
  swap_exact_tokens_for_tokens: (args, rc) => {
    arity(args, 5);
    if (addrOf(args[3]) !== rc.user) fail("swap output goes to another account");
    const path = vecOf(args[2])?.map(addrOf);
    if (!path || path.length === 0 || path.some((t) => t === null)) fail(ARGUMENTS);
    const tokens = path as string[];
    const out = tokens[tokens.length - 1];
    routeListed(rc, tokens, tokens[0], out);
    atLeast(intOf(args[1]), minimumFor(rc.intent, out));
  },
  // Aquarius router swap_chained(user, swaps_chain, token_in, in_amount, out_min); each hop is
  // (tokens, pool_index, token_out), so the last hop's token_out is what the user receives.
  swap_chained: (args, rc) => {
    arity(args, 5);
    actsFor(rc, args[0]);
    const chain = vecOf(args[1]);
    const tokenIn = addrOf(args[2]);
    if (!chain || chain.length === 0 || tokenIn === null) fail(ARGUMENTS);
    const tokens = [tokenIn];
    let out: string | null = null;
    for (const h of chain) {
      const hop = vecOf(h);
      const pair = hop && hop.length === 3 ? vecOf(hop[0])?.map(addrOf) : null;
      out = hop && hop.length === 3 ? addrOf(hop[2]) : null;
      if (!pair || pair.some((t) => t === null) || out === null) fail(ARGUMENTS);
      tokens.push(...(pair as string[]), out);
    }
    routeListed(rc, tokens, tokenIn, out!);
    atLeast(intOf(args[4]), minimumFor(rc.intent, out));
  },
  // Launchpad launch(creator, quote, name, symbol, uri, creator_fee_bps, initial_buy, min_tokens_out). Refused once v2
  // is pinned: new launches are v2's, whose rule binds what the user typed; v1's launches keep trading and claiming.
  launch: (args, rc) => {
    if (rc.v2) fail(V1_CLOSED);
    arity(args, 8);
    actsFor(rc, args[0]);
  },
  // Launchpad buy(buyer, token, quote_in, min_tokens_out).
  buy: (args, rc) => {
    arity(args, 4);
    actsFor(rc, args[0]);
    const token = addrOf(args[1]);
    if (token === null) fail(ARGUMENTS);
    atLeast(intOf(args[3]), minimumFor(rc.intent, token));
  },
  // Launchpad sell(seller, token, tokens_in, min_quote_out): the quote asset isn't an argument, so the intent quotes
  // exactly one minimum.
  sell: (args, rc) => {
    arity(args, 4);
    actsFor(rc, args[0]);
    if (addrOf(args[1]) === null) fail(ARGUMENTS);
    atLeast(intOf(args[3]), soleMinimum(rc.intent));
  },
  // Launchpad graduate(token) and claim_creator_fees(token): anyone may call them, and they pay only the launch's own
  // creator, pair and treasury, never from the caller.
  graduate: (args) => {
    arity(args, 1);
    if (addrOf(args[0]) === null) fail(ARGUMENTS);
  },
  claim_creator_fees: (args) => {
    arity(args, 1);
    if (addrOf(args[0]) === null) fail(ARGUMENTS);
  },
  // Blend pool submit(from, spender, to, requests).
  submit: (args, rc) => {
    arity(args, 4);
    actsFor(rc, args[0], args[1], args[2]);
    // Only what the app offers: deposits and withdrawals, never a borrow (a debt in the user's name) or anything else.
    const requests = blendRequests(args[3]);
    if (!requests || requests.length === 0 || requests.some((r) => r.type !== BLEND_SUPPLY && r.type !== BLEND_WITHDRAW)) fail(BLEND_REQUESTS);
    withdrawsAsShown(rc, requests);
  },
  // Launch token v2 claim(holder): the holder's rewards in the quote and the token, paid to the holder.
  claim: (args, rc) => {
    arity(args, 1);
    actsFor(rc, args[0]);
    spendsNothing(rc);
  },
};

/** A call anyone may make, of one address: a launch token or a pool. */
const byAnyone: CallRule = (args, rc) => {
  arity(args, 1);
  anAddress(args[0]);
  anyone(rc);
};

/** launchpad-v2's functions (contracts/launchpad-v2/src/lib.rs). buy and sell keep v1's arguments and rules. */
const LAUNCHPAD_V2_RULES: Record<string, CallRule> = {
  // launch(creator, p: LaunchParams, expected: LaunchTerms): the terms are this app's pins, and the creator pays
  // exactly their fee, at most the pinned bound, to the launchpad (§20.4, decision O6, finding F18).
  launch: (args, rc) => {
    arity(args, 3);
    actsFor(rc, args[0]);
    const v2 = rc.v2!;
    const p = structOf(args[1], LAUNCH_PARAMS);
    const t = structOf(args[2], LAUNCH_TERMS_FIELDS);
    const venue = structOf(t?.get("venue"), VENUE_INFO);
    const fallback = structOf(t?.get("fallback"), VENUE_INFO);
    const fee = intOf(t?.get("launch_fee"));
    const initialBuy = intOf(p?.get("initial_buy"));
    const minOut = intOf(p?.get("min_tokens_out"));
    if (!p || !t || !venue || !fallback || fee === null || fee < 0n || initialBuy === null || minOut === null) fail(ARGUMENTS);
    if (!isTicker(p.get("symbol"))) fail(TICKER);
    for (const v of [venue, fallback]) {
      const executor = addrOf(v.get("executor"));
      if (executor === null || !v2.executors.includes(executor)) fail(LAUNCH_VENUE);
    }
    const pinned = addrOf(t.get("locker")) === v2.locker &&
      hash32(t.get("token_wasm_hash")) === v2.runtimeWasmHashes.launchTokenV2 &&
      sameDurations(t.get("durations"), LAUNCH_DURATION_KEYS, v2.durations.launch) &&
      addrOf(t.get("fee_asset")) === rc.xlm;
    if (!pinned) fail(LAUNCH_TERMS);
    if (fee > v2.maxLaunchFeeStroops) fail(LAUNCH_FEE_LIMIT);
    // The fee is the first XLM the launch takes; anything else it takes (the initial buy) goes to the launchpad too.
    const transfers = ownTransfers(rc);
    const feeAt = fee > 0n ? transfers.findIndex((x) => x.token === rc.xlm) : -1;
    if (fee > 0n) {
      if (feeAt < 0) fail(LAUNCH_FEE_AMOUNT);
      if (transfers[feeAt].to !== rc.contract) fail(LAUNCH_FEE_TO);
      if (transfers[feeAt].amount !== fee) fail(LAUNCH_FEE_AMOUNT);
    }
    if (transfers.some((x, i) => i !== feeAt && x.to !== rc.contract)) fail(DESTINATION);
    if (initialBuy > 0n) atLeast(minOut, soleMinimum(rc.intent));
    // What the user chose: the creator fees go to the address they confirmed (intent.to), or to themselves when it is
    // absent, for the launch's whole life; the displayed exemptions, creator fee and sharing are the call's.
    const recipient = p.get("creator_fee_recipient")!;
    const isVoid = recipient.switch() === xdr.ScValType.scvVoid();
    const payee = rc.intent.to ?? rc.user;
    const recipientOk = rc.intent.to === undefined ? isVoid || addrOf(recipient) === rc.user : !isVoid && addrOf(recipient) === rc.intent.to;
    if (!recipientOk || shown(rc.intent, "recipient") !== payee) fail(LAUNCH_RECIPIENT);
    const exempt = vecOf(p.get("snipe_exempt"))?.map(addrOf) ?? null;
    const listedExempt = shown(rc.intent, "snipeExempt");
    const exemptShown = typeof listedExempt === "string" ? (listedExempt === "" ? [] : listedExempt.split(",")) : null;
    const settingsOk = exempt !== null && exemptShown !== null && exempt.length === exemptShown.length &&
      exempt.every((a, i) => a !== null && a === exemptShown[i]) &&
      sameNumber(shown(rc.intent, "creatorFeeBps"), intOf(p.get("creator_fee_bps"))) &&
      boolOf(p.get("holder_sharing")) !== null && shown(rc.intent, "holderSharing") === boolOf(p.get("holder_sharing"));
    if (!settingsOk) fail(LAUNCH_SETTINGS);
  },
  buy: CALL_RULES.buy,
  sell: CALL_RULES.sell,
  // refund(holder, token, tokens_in): the holder's own tokens are burned, and the intent declares the burn.
  refund: (args, rc) => {
    arity(args, 3);
    actsFor(rc, args[0]);
    const token = anAddress(args[1]);
    const tokens = intOf(args[2]);
    if (tokens === null || tokens <= 0n) fail(ARGUMENTS);
    declares(rc, token, tokens);
  },
  graduate: byAnyone,
  graduate_fallback: byAnyone,
  mark_stuck: byAnyone,
  rescue: byAnyone,
  claim_creator_fees: byAnyone,
  execute_recipient_change: byAnyone,
  // claim_owed(account, asset): anyone may pay an account what recipient changes left it; the app asks for the user's.
  claim_owed: (args, rc) => {
    arity(args, 2);
    actsFor(rc, args[0]);
    anAddress(args[1]);
    spendsNothing(rc);
    anyone(rc);
  },
  // transfer_creator_fee_recipient(token, new): the current recipient hands the fees to the address the user confirmed.
  transfer_creator_fee_recipient: (args, rc) => {
    arity(args, 2);
    anAddress(args[0]);
    if (!isConfirmed(args[1], rc.intent)) fail(DESTINATION);
  },
  // cancel_recipient_change(token, caller): the current recipient's veto, as the user.
  cancel_recipient_change: (args, rc) => {
    arity(args, 2);
    actsFor(rc, args[1]);
    anAddress(args[0]);
  },
};

/** lp-locker's functions (contracts/lp-locker/src/lib.rs): harvest(pool), once per interval, by anyone. */
const LOCKER_RULES: Record<string, CallRule> = {
  harvest: byAnyone,
};

/** Disperse's function (contracts/disperse/src/lib.rs). */
const DISPERSE_RULES: Record<string, CallRule> = {
  // disperse(from, token, payouts: Vec<Payout{to, amount}>): the user pays the payouts they confirmed, in order, and
  // authorizes exactly one transfer of the token per payout, to its address and of its amount, with nothing beneath it.
  disperse: (args, rc) => {
    arity(args, 3);
    actsFor(rc, args[0]);
    const token = anAddress(args[1]);
    const list = vecOf(args[2]);
    if (!list || list.length === 0) fail(ARGUMENTS);
    const payouts: { to: string; amount: bigint }[] = [];
    for (const item of list) {
      const p = structOf(item, PAYOUT_FIELDS);
      const to = addrOf(p?.get("to"));
      const amount = intOf(p?.get("amount"));
      if (!p || to === null || amount === null || amount <= 0n) fail(ARGUMENTS);
      if (to === token || to === scAddressString(rc.call.contractAddress())) fail(PAYOUT_LOST);
      payouts.push({ to, amount });
    }
    const confirmed = rc.intent.payouts;
    if (!Array.isArray(confirmed) || confirmed.length !== payouts.length) fail(PAYOUTS);
    let total = 0n;
    payouts.forEach((p, i) => {
      const want = confirmed[i];
      if (!want || typeof want.to !== "string" || want.to !== p.to || units(want.amount) !== p.amount) fail(PAYOUTS);
      total += p.amount;
    });
    // The call's own authorization, once, and beneath it one transfer per payout and nothing else.
    const call = rc.call.toXDR("base64");
    const own = rc.auth.filter((entry) => {
      const root = entry.rootInvocation().function();
      return root.switch() === xdr.SorobanAuthorizedFunctionType.sorobanAuthorizedFunctionTypeContractFn() && root.contractFn().toXDR("base64") === call;
    });
    if (own.length !== 1) fail(PAYOUT_AUTH);
    const subs = own[0].rootInvocation().subInvocations();
    if (subs.length !== payouts.length) fail(PAYOUT_AUTH);
    subs.forEach((sub, i) => {
      const f = sub.function();
      if (f.switch() !== xdr.SorobanAuthorizedFunctionType.sorobanAuthorizedFunctionTypeContractFn() || sub.subInvocations().length !== 0) fail(PAYOUT_AUTH);
      const c = f.contractFn();
      const a = c.args();
      const same = scAddressString(c.contractAddress()) === token && c.functionName().toString() === "transfer" && a.length === 3 &&
        addrOf(a[0]) === rc.user && addrOf(a[1]) === payouts[i].to && intOf(a[2]) === payouts[i].amount;
      if (!same) fail(PAYOUT_AUTH);
    });
    declares(rc, token, total);
  },
};

/** The rule tables of the roles with rules of their own; every other role's functions are in CALL_RULES. Which functions
 *  a role may be called with is CALL_CLASSES's. */
const RULES_BY_ROLE: Record<string, Record<string, CallRule>> = {
  disperse: DISPERSE_RULES,
  launchpadV2: LAUNCHPAD_V2_RULES,
  lpLocker: LOCKER_RULES,
};

/** The fee checks: a step DyorHQ's fee-bump pays (fee 0) asks its payer for a resource fee within maxFee; the sponsor's
 *  own account activation (`activation`) declares at most activationMaxFee, and nothing else binds it. A user-paid step,
 *  with user fee ceilings (mainnet), declares at most its fee class's ceiling (`cls`), its resource fee at most that
 *  class's, and an inclusion bid of at most maxInclusionPerOp per operation; without them (testnet, `userCaps` null),
 *  it is checked for what it calls only, with a resource fee within its own fee. TxVerifier.checkFees is the same
 *  rule. */
function checkFees(tx: Transaction, soroban: xdr.SorobanTransactionData | null, policy: FeeCaps, cls: FeeClass, activation = false) {
  const fee = BigInt(tx.fee);
  const ops = BigInt(tx.operations.length);
  if (fee === 0n) {
    const resourceFee = soroban ? BigInt(soroban.resourceFee().toString()) : 0n;
    if (resourceFee < 0n || resourceFee > policy.maxFee) fail("the resource fee is out of range");
    return;
  }
  // The sponsor's activation: DyorHQ's own transaction of four operations, held to activationMaxFee alone (its bid per
  // operation is DyorHQ's to pay, so the inclusion cap, which protects the user's XLM, doesn't apply).
  if (activation) {
    if (fee > policy.maxFee || fee > (policy.activationMaxFee ?? policy.maxFee) || soroban) fail("the network fee is above the limit");
    return;
  }
  // No user fee ceilings: a resource fee within the transaction's own fee, and nothing else.
  if (policy.userCaps === null) {
    if (soroban) {
      const resourceFee = BigInt(soroban.resourceFee().toString());
      if (resourceFee < 0n || resourceFee > fee) fail("the resource fee is out of range");
    }
    return;
  }
  const cap = policy.userCaps?.[cls];
  if (fee > policy.maxFee || (cap && fee > cap.maxFee)) fail("the network fee is above the limit");
  if (soroban) {
    const resourceFee = BigInt(soroban.resourceFee().toString());
    if (resourceFee < 0n || resourceFee > fee || (cap && resourceFee > cap.maxResourceFee)) fail("the resource fee is out of range");
    if (fee - resourceFee > policy.maxInclusionPerOp * ops) fail("the inclusion fee is above the limit");
  } else if (fee > policy.maxInclusionPerOp * ops) {
    fail("the inclusion fee is above the limit");
  }
}

function sorobanDataOf(tx: Transaction): xdr.SorobanTransactionData | null {
  const envelope = tx.toEnvelope();
  if (envelope.switch() !== xdr.EnvelopeType.envelopeTypeTx()) return null;
  const ext = envelope.v1().tx().ext();
  return ext.switch() === 1 ? ext.sorobanData() : null;
}

/** The transaction's memo is the intent's, compared as bytes (text), as a decimal (id) or as hex (hash); a
 *  transaction without a memo matches an intent without one. */
function memoMatches(tx: Transaction, want: Intent["memo"]): boolean {
  const m = tx.memo;
  if (m.type === "none") return !want;
  if (!want || want.type !== m.type || typeof want.value !== "string") return false;
  switch (m.type) {
    case "text":
      return Buffer.from(m.value as string | Buffer).equals(Buffer.from(want.value, "utf8"));
    case "id":
      return m.value === want.value;
    case "hash":
      return (m.value as Buffer).toString("hex") === want.value.toLowerCase();
    default:
      return false;
  }
}

/** A footprint entry a restore may bring back: the data of an allowlisted contract (a launch token of either
 *  generation included), or a pinned launch-token WASM. */
function restorable(key: xdr.LedgerKey, allowed: (contract: string) => boolean, code: Set<string>): boolean {
  switch (key.switch()) {
    case xdr.LedgerEntryType.contractData(): {
      const contract = key.contractData().contract();
      if (contract.switch() !== xdr.ScAddressType.scAddressTypeContract()) return false;
      return allowed(Address.fromScAddress(contract).toString());
    }
    case xdr.LedgerEntryType.contractCode():
      return code.has(Buffer.from(key.contractCode().hash()).toString("hex"));
    default:
      return false;
  }
}

/** The amount a node spends of the user's own tokens: a token-spend function, with its own arity, whose tokens leave
 *  the user. Null for any other node. */
function ownSpend(c: xdr.InvokeContractArgs, user: string): xdr.ScVal | null {
  const fn = c.functionName().toString();
  if (!Object.hasOwn(TOKEN_SPENDS, fn)) return null;
  const { from, amount, arity } = TOKEN_SPENDS[fn];
  const args = c.args();
  return args.length === arity && addrOf(args[from]) === user ? args[amount] : null;
}

/** Adds every token outflow the user authorizes in one authorization entry, and refuses anything else in it. The
 *  user's authorization moves their tokens, but it also lets a contract act for them in any other way (a Blend
 *  withdrawal to a third party, a creator-fee recipient change), which no outflow shows. So the entry's root must be
 *  the call being judged, byte for byte, which its own rule binds, and every node beneath it, at any depth, a spend
 *  of the user's own tokens (transfer, burn, transfer_from or burn_from from the user), counted toward the
 *  outflow the intent declares. */
function walkAuth(entry: xdr.SorobanAuthorizationEntry, call: string, user: string, add: (id: string, n: bigint) => void) {
  const root = entry.rootInvocation();
  const f = root.function();
  if (f.switch() !== xdr.SorobanAuthorizedFunctionType.sorobanAuthorizedFunctionTypeContractFn()) fail(CREATION);
  const c = f.contractFn();
  if (c.toXDR("base64") !== call) fail(EXTRA_AUTH);
  // The call itself may be a spend (a token send); its rule has checked its arguments.
  const fn = c.functionName().toString();
  if (Object.hasOwn(TOKEN_SPENDS, fn)) {
    const { from, amount } = TOKEN_SPENDS[fn];
    const args = c.args();
    if (args.length > amount && addrOf(args[from]) === user) {
      const n = intOf(args[amount]);
      if (n === null) fail(AMOUNT);
      add(scAddressString(c.contractAddress())!, n);
    }
  }
  for (const sub of root.subInvocations()) walkSpends(sub, user, add);
}

function walkSpends(inv: xdr.SorobanAuthorizedInvocation, user: string, add: (id: string, n: bigint) => void) {
  const f = inv.function();
  if (f.switch() !== xdr.SorobanAuthorizedFunctionType.sorobanAuthorizedFunctionTypeContractFn()) fail(CREATION);
  const c = f.contractFn();
  const contract = scAddressString(c.contractAddress());
  if (contract === null) fail(CREATION);
  const spent = ownSpend(c, user);
  if (spent === null) fail(OTHER_AUTH);
  const n = intOf(spent);
  if (n === null) fail(AMOUNT);
  add(contract, n);
  for (const sub of inv.subInvocations()) walkSpends(sub, user, add);
}

export function verifyTransaction(tx: Transaction, intent: Intent, ctx: VerifyContext): { outflow: Record<string, string> } {
  const now = ctx.now ?? Math.floor(Date.now() / 1000);
  const policy = ctx.feePolicy ?? env.network.feePolicy;
  if (tx.networkPassphrase !== ctx.passphrase) fail("wrong network");
  const sourceOk = tx.source === ctx.user || (intent.kind === "activate" && tx.source === ctx.sponsor);
  if (!sourceOk) fail("the transaction is not from your account");
  const max = Number(tx.timeBounds?.maxTime ?? 0);
  if (!max || max > now + MAX_VALIDITY_S) fail("the transaction has no short expiry");
  if (tx.operations.length === 0 || tx.operations.length > 8) fail("unexpected number of operations");
  if (tx.operations.length > 1 && tx.operations.some((op: any) => SOROBAN_OPS.has(op.type))) fail(SOROBAN_ALONE);
  const soroban = sorobanDataOf(tx);
  const roleMap = ctx.roles ?? contractAllowlist(env.network);
  checkFees(tx, soroban, policy, feeClassOf(tx, roleMap), intent.kind === "activate" && tx.source === ctx.sponsor);
  if (!memoMatches(tx, intent.memo)) fail("the memo is not the one you confirmed");

  const outflow = new Map<string, bigint>();
  const add = (id: string, n: bigint) => {
    const sum = (outflow.get(id) ?? 0n) + n;
    if (n < 0n || sum > MAX_I64) fail(AMOUNT);
    outflow.set(id, sum);
  };
  const allowedOps = new Set(intent.ops ?? []);
  const allowedCalls = intent.calls ?? [];
  const v2 = ctx.v2 !== undefined ? ctx.v2 : v2PinsOf(env.network);
  const disperse = ctx.disperse !== undefined ? ctx.disperse : env.network.contracts.disperse;
  // A contract v2 created at runtime counts only when the WASM it runs is one of the pinned runtime hashes.
  const runtimeHashes = new Set(v2 ? Object.values(v2.runtimeWasmHashes).filter(Boolean) : []);
  const runtime = ctx.runtimeContracts ?? {};
  const allowed = (contract: string) =>
    ctx.allowedContracts.has(contract) || (Object.hasOwn(runtime, contract) && runtimeHashes.has(runtime[contract]));
  // A contract's roles, which decide what it may be called with (CALL_CLASSES): its pinned ones (v2's only once v2 is
  // pinned), Disperse and v2's singletons only as the pins name them, v2's runtime contracts by their pinned WASM, and a
  // verified v1 launch token. TxVerifier.roles(of:) is the same.
  const rolesOf = (contract: string): string[] => {
    const own = Object.entries(roleMap)
      .filter(([role, ids]) => ids.includes(contract) && !["disperse", "launchpadV2", "lpLocker"].includes(role) && (v2 || !V2_ONLY_ROLES.has(role)))
      .map(([role]) => role);
    if (disperse && contract === disperse) own.push("disperse");
    if (v2 && contract === v2.launchpad) own.push("launchpadV2");
    if (v2 && contract === v2.locker) own.push("lpLocker");
    for (const [role, hash] of Object.entries(v2?.runtimeWasmHashes ?? {})) {
      if (hash && Object.hasOwn(runtime, contract) && runtime[contract] === hash) own.push(role);
    }
    if (ctx.launchTokens) {
      if (ctx.launchTokens.has(contract)) own.push("launchToken");
    } else if (own.length === 0 && ctx.allowedContracts.has(contract)) {
      own.push("launchToken", ...(v2 ? ["launchTokenV2"] : []));
    }
    return own.sort();
  };
  const base = {
    user: ctx.user,
    intent,
    allowedContracts: ctx.allowedContracts,
    xlm: Asset.native().contractId(ctx.passphrase),
    v2,
  };

  for (const op of tx.operations as any[]) {
    const opSource: string = op.source ?? tx.source;
    if (opSource !== ctx.user && opSource !== ctx.sponsor) fail("an operation runs from a third account");
    if (opSource === ctx.sponsor) {
      // The sponsor acts in an account's setup (it creates the account and sponsors its reserves) and in a setup
      // trustline (it sponsors the reserve); anywhere else, the sponsor in a transaction is refused.
      if (intent.kind !== "activate" && intent.kind !== "trust") fail("the sponsor appears outside an account setup or a trustline");
      const sponsorOps = intent.kind === "activate" ? ["beginSponsoringFutureReserves", "createAccount"] : ["beginSponsoringFutureReserves"];
      if (!sponsorOps.includes(op.type)) fail("the sponsor account runs an unexpected operation");
    }
    if (op.type !== "invokeHostFunction" && !allowedOps.has(op.type)) fail(`operation ${op.type} is not part of this action`);
    if (intent.kind === "restore" && op.type !== "restoreFootprint") fail(RESTORE_ONLY);
    switch (op.type) {
      case "payment":
        if (op.destination !== intent.to) fail(DESTINATION);
        add(assetId(op.asset, ctx.passphrase), stroops(op.amount));
        break;
      case "pathPaymentStrictSend":
        if (op.destination !== ctx.user) fail("swap output goes to another account");
        add(assetId(op.sendAsset, ctx.passphrase), stroops(op.sendAmount));
        {
          // The intent must quote the minimum: a path payment without one is refused, not let through.
          const min = stroops(op.destMin);
          if (min <= 0n) fail(NO_MINIMUM);
          const want = minimumFor(intent, assetId(op.destAsset, ctx.passphrase));
          if (want === null || min < want) fail(MINIMUM);
        }
        break;
      case "changeTrust": {
        const line = op.line as Asset;
        const spec = line.isNative() ? "native" : `${line.getCode()}:${line.getIssuer()}`;
        if (!(intent.trust ?? []).includes(spec)) fail(`unexpected trustline ${spec}`);
        if (ctx.enables && !ctx.enables.has(assetId(line, ctx.passphrase))) fail(TRUST_NOT_NEEDED);
        // A limit of 0 removes the trustline; a negative one is malformed. Swift refuses both alike (limit > 0). Any
        // other limit but the maximum caps the account's balance (TxVerifier.checkTrustline is the same).
        if (stroops(op.limit) <= 0n) fail("the transaction removes a trustline");
        if (stroops(op.limit) !== MAX_TRUST_LIMIT) fail(TRUST_LIMIT);
        break;
      }
      case "beginSponsoringFutureReserves":
        if (op.sponsoredId !== ctx.user || opSource !== ctx.sponsor) fail("unexpected sponsorship");
        break;
      case "endSponsoringFutureReserves":
        if (opSource !== ctx.user) fail("unexpected sponsorship end");
        break;
      case "createAccount":
        if (opSource === ctx.sponsor) {
          // Sponsored activation: only the user's own account, with 0 XLM.
          if (op.destination !== ctx.user || stroops(op.startingBalance) !== 0n) fail("unexpected account creation");
        } else {
          // The user funds a new account (a send of XLM to an address that doesn't exist yet).
          if (op.destination !== intent.to) fail(DESTINATION);
          add(Asset.native().contractId(ctx.passphrase), stroops(op.startingBalance));
        }
        break;
      case "invokeHostFunction": {
        const fn = op.func as xdr.HostFunction;
        if (fn.switch() !== xdr.HostFunctionType.hostFunctionTypeInvokeContract()) fail("only contract calls are allowed");
        const ic = fn.invokeContract();
        if (ic.contractAddress().switch() !== xdr.ScAddressType.scAddressTypeContract()) fail("only contract calls are allowed");
        const contract = Address.fromScAddress(ic.contractAddress()).toString();
        const name = ic.functionName().toString();
        if (!allowed(contract)) fail(`contract ${contract} is not on the allowlist`);
        if (!allowedCalls.some((c) => c.contract === contract && c.fn === name)) fail(`call ${name} is not part of this action`);
        // The rule of the contract's role that takes this function, or none: each rule applies only to the role it
        // was written for, and the executors are never called directly.
        const role = rolesOf(contract).find((r) => Object.hasOwn(CALL_CLASSES, r) && Object.hasOwn(CALL_CLASSES[r], name));
        if (!role) fail(`function ${name} is not on the allowlist`);
        const rules = Object.hasOwn(RULES_BY_ROLE, role!) ? RULES_BY_ROLE[role!] : CALL_RULES;
        const auth = (op.auth ?? []) as xdr.SorobanAuthorizationEntry[];
        const rc: RuleContext = { ...base, listed: allowed, contract, call: ic, auth };
        rules[name](ic.args(), rc);
        const call = ic.toXDR("base64");
        for (const entry of auth) {
          if (entry.credentials().switch() !== xdr.SorobanCredentialsType.sorobanCredentialsSourceAccount()) {
            fail("the transaction needs a signature from another address");
          }
          // Only the call itself, bound by its rule, with the user's own token spends beneath it.
          walkAuth(entry, call, ctx.user, add);
        }
        break;
      }
      case "manageSellOffer":
      case "manageBuyOffer":
        checkOrder(tx, op, intent, ctx.listedClassic ?? listedClassicSpecs(env.network));
        break;
      case "restoreFootprint": {
        // Archived entries come back only as their own step, and only the app's own data (§4.9).
        if (intent.kind !== "restore") fail("restoring archived data is only allowed as its own action");
        const footprint = soroban?.resources().footprint();
        // Only data to bring back, all of it written: none at all would restore nothing, and data read only can't be
        // restored (stellar-core's own rule), so neither serves a step.
        if (!footprint || footprint.readWrite().length === 0 || footprint.readOnly().length > 0) fail(RESTORE_SHAPE);
        const keys = [...footprint.readOnly(), ...footprint.readWrite()];
        const wasm = ctx.launchTokenWasmHash ?? env.network.deployment?.launchTokenWasmHash ?? "";
        const code = new Set([...(wasm ? [wasm] : []), ...runtimeHashes]);
        for (const key of keys) {
          if (!restorable(key, allowed, code)) fail("the restore touches data outside the allowlist");
        }
        break;
      }
      default:
        fail(`operation ${op.type} is not allowed`);
    }
  }

  for (const [asset, amount] of outflow) {
    if (!Object.hasOwn(intent.spend, asset)) fail(`the transaction spends an asset this action doesn't declare (${asset})`);
    const cap = units(intent.spend[asset]);
    if (cap === null || amount > cap) fail(`the transaction spends more than this action declares (${asset})`);
  }
  return { outflow: Object.fromEntries([...outflow].map(([k, v]) => [k, v.toString()])) };
}

/** A classic asset as its spec: "native" or CODE:ISSUER. */
function specOf(a: Asset): string {
  return a.isNative() ? "native" : `${a.getCode()}:${a.getIssuer()}`;
}

/** A limit order: the transaction's one operation is the offer the intent carries, field for field. The parsed op
 *  gives the price only as a rounded decimal, so the exact fraction is read from the envelope's own XDR. A new or
 *  changed order names listed assets only; a cancel (amount 0) may close any of the user's own offers. The offer
 *  moves nothing out of the account (the network holds what it sells as selling liabilities), so it adds no outflow.
 *  TxVerifier.checkOrder is the same rule (shared vectors: Vectors/orders.json). */
function checkOrder(tx: Transaction, op: any, intent: Intent, listed: Set<string>): void {
  const order = intent.order;
  if (intent.kind !== "limit_order" || !order) fail(`operation ${op.type} is not part of this action`);
  if (tx.operations.length !== 1) fail(ORDER_ALONE);
  if (op.type !== order.op) fail(ORDER);
  const selling = specOf(op.selling as Asset);
  const buying = specOf(op.buying as Asset);
  if (selling !== order.selling || buying !== order.buying || selling === buying) fail(ORDER);
  const amount = stroops(op.type === "manageBuyOffer" ? op.buyAmount : op.amount);
  if (units(order.amount) === null || amount !== units(order.amount)) fail(ORDER);
  if (amount !== 0n && (!listed.has(selling) || !listed.has(buying))) fail(ORDER_ASSET);
  if (String(op.offerId) !== order.offerId || !/^(0|[1-9][0-9]{0,18})$/.test(order.offerId)) fail(ORDER);
  // A new order (offer id 0) that sells nothing would be malformed on the network; refuse it here too.
  if (order.offerId === "0" && amount === 0n) fail(ORDER);
  const envelope = tx.toEnvelope();
  const raw = envelope.switch() === xdr.EnvelopeType.envelopeTypeTxV0() ? envelope.v0().tx().operations() : envelope.v1().tx().operations();
  const body = raw[0].body();
  const price = op.type === "manageBuyOffer" ? body.manageBuyOfferOp().price() : body.manageSellOfferOp().price();
  if (price.n() !== order.price.n || price.d() !== order.price.d || price.n() <= 0 || price.d() <= 0) fail(ORDER);
}

/** The WASM hash (lowercase hex) a contract created at runtime counts by for `runtimeContracts`, from its instance
 *  ledger entry (LedgerEntryData, as getLedgerEntries returns it). A pinned runtime WASM alone proves nothing: anyone
 *  can deploy an instance of an uploaded WASM with constructor arguments of their choosing. So an instance of the
 *  pinned launch-token-v2 WASM counts only when the pinned launchpad created it (its stored Launchpad is launchpad-v2),
 *  and the entry must be the contract asked for. Null for a Stellar Asset Contract or any other entry, for another
 *  contract's entry and for such an instance; any other WASM's hash as read. StellarCore's RuntimeProvenance is the
 *  same check (shared vectors: Vectors/runtime.json). */
export function runtimeWasmHashOf(entry: xdr.LedgerEntryData, contract: string, v2: Pick<V2Pins, "launchpad" | "runtimeWasmHashes"> | null): string | null {
  if (entry.switch() !== xdr.LedgerEntryType.contractData()) return null;
  const data = entry.contractData();
  const owner = data.contract();
  if (owner.switch() !== xdr.ScAddressType.scAddressTypeContract() || Address.fromScAddress(owner).toString() !== contract) return null;
  if (data.key().switch() !== xdr.ScValType.scvLedgerKeyContractInstance()) return null;
  const val = data.val();
  if (val.switch() !== xdr.ScValType.scvContractInstance()) return null;
  const executable = val.instance().executable();
  if (executable.switch() !== xdr.ContractExecutableType.contractExecutableWasm()) return null;
  const hash = Buffer.from(executable.wasmHash()).toString("hex");
  const pinned = v2?.runtimeWasmHashes;
  if (!pinned || hash !== pinned.launchTokenV2.toLowerCase()) return hash;
  // A unit variant of a #[contracttype] enum is stored as a one-symbol vector.
  const stored = (val.instance().storage() ?? []).find((slot) => {
    const name = vecOf(slot.key());
    return name !== null && name.length === 1 && name[0].switch() === xdr.ScValType.scvSymbol() &&
      Buffer.from(name[0].sym() as string | Buffer).toString() === "Launchpad";
  });
  const by = stored ? addrOf(stored.val()) : null;
  return by !== null && v2!.launchpad !== "" && by === v2!.launchpad ? hash : null;
}

/** A setup trustline exactly (DESIGN-stellar-native §2.3): the pinned sponsor's beginSponsoringFutureReserves for the
 *  transaction's own account, that account's changeTrust of the one asset the intent names, and its
 *  endSponsoringFutureReserves, in that order and nothing else. Any other shape could hold the user's reserve while the
 *  review says DyorHQ pays. TxVerifier.isSetupTrustline is the same rule. */
function isSetupTrustline(tx: Transaction, intent: Intent, sponsor: string): boolean {
  const ops = tx.operations as any[];
  const trust = intent.trust ?? [];
  if (ops.length !== 3 || trust.length !== 1) return false;
  const own = tx.source;
  const [begin, change, end] = ops;
  if (begin.type !== "beginSponsoringFutureReserves" || begin.source !== sponsor || begin.sponsoredId !== own) return false;
  if (change.type !== "changeTrust" || (change.source ?? own) !== own) return false;
  const line = change.line as Asset;
  const spec = line.isNative() ? "native" : `${line.getCode()}:${line.getIssuer()}`;
  if (spec !== trust[0]) return false;
  return end.type === "endSponsoringFutureReserves" && (end.source ?? own) === own;
}

/** Who pays a step's network fee, read from the transaction itself, never from the server's word
 *  (DESIGN-stellar-native §2.4). DyorHQ pays an activation whose source is the sponsor ("setup"), and a transaction
 *  whose own fee is 0, which the network takes only inside a fee-bump that pays for it: only a setup trustline (the
 *  sponsor's sandwich around the user's changeTrust: "setup") or a starter swap ("starter_swap"). The user pays every
 *  other step, at the fee it declares (checkFees caps it). A fee of 0 on any other step is refused (DyorHQ pays for
 *  nothing else), and so is a step the server marks as sponsored that declares a fee of the user's own. */
export function verifyFeePayer(
  tx: Transaction,
  intent: Intent | undefined,
  step: { feePayer?: string | null; sponsorReason?: string | null },
  ctx: Pick<VerifyContext, "sponsor">,
): "user" | "setup" | "starter_swap" {
  if (tx.source === ctx.sponsor && intent?.kind === "activate") return "setup";
  if (BigInt(tx.fee) === 0n) {
    if (intent?.kind === "trust") {
      if (!isSetupTrustline(tx, intent, ctx.sponsor)) fail(SETUP_SHAPE);
      return "setup";
    }
    if (intent?.kind === "swap") return "starter_swap";
    fail("DyorHQ pays the network fee only of an account's setup and a starter swap");
  }
  if (step.feePayer === "sponsor") fail("the sponsored step's own network fee is not zero");
  return "user";
}
