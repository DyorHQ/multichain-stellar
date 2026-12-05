// Network registry: the single source of truth for chains, assets, contracts and the network's fee policy. The app
// reads it through GET /v1/config and pins the contract allowlist, the fee caps and its RPC at build time
// (ios/Packages/StellarKit/.../PinnedContracts+*.swift is generated from this file and deployments/*.json by
// backend/scripts/gen-pinned.ts). docs/DESIGN-stellar-parity.md §4.2 and §6.2.
import type { StepKind } from "./contract.ts";
import { Deployment, DEPLOYMENTS, DeploymentV2, deploymentsByName } from "./deployments/index.ts";

export type NetworkName = "testnet" | "mainnet";

/** The reference market an asset is valued by. */
export type PriceRef = "XLM" | "USDC";

export interface AssetInfo {
  /** Stable id used by the app and the API: "XLM", "USDC", "BUSDC", or a launch token's contract id. */
  id: string;
  code: string;
  name: string;
  decimals: number;
  /** Soroban contract (SAC for classic assets). */
  contract: string;
  /** Classic asset ("native" or CODE:ISSUER); null for Soroban-only tokens. */
  classic: string | null;
  /** Shown to users. Test assets carry a label so nobody confuses them with mainnet money. */
  note?: string;
  /** The reference market that values it; BUSDC is valued as USDC. */
  priceRef?: PriceRef | null;
  /** A logo bundled in the app ("XLM", "USDC"), or null. */
  logo?: string | null;
  /** Listed in Top Tokens and the markets. Blend's test USDC isn't: it has no market of its own. */
  listed?: boolean;
}

/** What a user-paid transaction calls, which decides its fee ceiling (docs/DESIGN-stellar-native.md §2.4): read from
 *  the transaction itself, never from the server's step kind, per call (the contract's role and the function), so a
 *  launch's buy isn't held to its creation's ceiling, nor a Blend withdrawal to a deposit's. TxVerifier's FeeClass is the
 *  same list. */
export type FeeClass =
  | "classic"
  | "token"
  | "swap"
  | "aquarius"
  | "earnDeposit"
  | "earnWithdraw"
  | "launchCreate"
  | "launchTrade"
  | "launchGraduate"
  | "launchHarvest"
  | "launchClaim"
  | "disperse"
  | "restore";
export const FEE_CLASSES: readonly FeeClass[] = [
  "classic", "token", "swap", "aquarius", "earnDeposit", "earnWithdraw", "launchCreate", "launchTrade", "launchGraduate",
  "launchHarvest", "launchClaim", "disperse", "restore",
];

/** The functions each role's contracts may be called with, and each call's fee class (TxVerifier.callClasses is the
 *  same table): a rule applies only to the role it was written for, so a launchpad's `graduate` can't be called on a
 *  router, nor a token's `transfer` on the launchpad. The roles are contractAllowlist's, and three the app recognises
 *  rather than pins: `launchToken` (a v1 launch token, verified by its WASM), and v2's runtime contracts by the key of
 *  their pinned WASM hash (`launchTokenV2`). The executors (execSoroswap, execAquarius) are never called directly: they
 *  have no functions here. A Blend `submit` that only withdraws is `earnWithdraw` (feeClassOf reads its requests). */
export const CALL_CLASSES: Record<string, Record<string, FeeClass>> = {
  token: { transfer: "token" },
  launchToken: { transfer: "token" },
  launchTokenV2: { transfer: "token", claim: "launchClaim" },
  soroswapRouter: { swap_exact_tokens_for_tokens: "swap" },
  aquariusRouter: { swap_chained: "aquarius" },
  blendPool: { submit: "earnDeposit" },
  launchpad: { launch: "launchCreate", buy: "launchTrade", sell: "launchTrade", graduate: "launchGraduate", claim_creator_fees: "launchClaim" },
  launchpadV2: {
    launch: "launchCreate",
    buy: "launchTrade",
    sell: "launchTrade",
    refund: "launchTrade",
    graduate: "launchGraduate",
    graduate_fallback: "launchGraduate",
    mark_stuck: "launchClaim",
    rescue: "launchClaim",
    claim_creator_fees: "launchClaim",
    claim_owed: "launchClaim",
    execute_recipient_change: "launchClaim",
    transfer_creator_fee_recipient: "launchClaim",
    cancel_recipient_change: "launchClaim",
  },
  lpLocker: { harvest: "launchHarvest" },
  disperse: { disperse: "disperse" },
};

/** The roles that exist only once v2 is pinned: without v2's pins, a contract of one of them is no call target. */
export const V2_ONLY_ROLES: ReadonlySet<string> = new Set(["launchpadV2", "lpLocker", "execSoroswap", "execAquarius", "launchTokenV2"]);

/** Every step kind the server builds, with the class its transaction calls (TxVerifier's FeeClass.stepKinds is the
 *  same table): an unbuilt step's class, for its advertised ceiling, before its transaction exists. Once built, the
 *  transaction itself decides (feeClassOf). Exact: a kind not listed has no class. */
export const STEP_KIND_CLASSES: Readonly<Record<StepKind, FeeClass>> = {
  payment: "classic",
  trust: "classic",
  activate: "classic",
  swap_sdex: "classic",
  limit_order: "classic",
  payment_token: "token",
  swap_soroswap: "swap",
  swap_aquarius: "aquarius",
  blend_submit_deposit: "earnDeposit",
  blend_submit_withdraw: "earnWithdraw",
  launch_create: "launchCreate",
  launch_v2_create: "launchCreate",
  launch_buy: "launchTrade",
  launch_sell: "launchTrade",
  launch_v2_buy: "launchTrade",
  launch_v2_sell: "launchTrade",
  launch_v2_refund: "launchTrade",
  launch_graduate: "launchGraduate",
  launch_v2_graduate: "launchGraduate",
  launch_v2_graduate_fallback: "launchGraduate",
  launch_v2_harvest: "launchHarvest",
  launch_claim: "launchClaim",
  launch_v2_mark_stuck: "launchClaim",
  launch_v2_rescue: "launchClaim",
  launch_v2_claim: "launchClaim",
  launch_v2_claim_owed: "launchClaim",
  launch_v2_claim_rewards: "launchClaim",
  launch_v2_recipient_transfer: "launchClaim",
  launch_v2_recipient_cancel: "launchClaim",
  launch_v2_recipient_execute: "launchClaim",
  disperse: "disperse",
  restore: "restore",
};

/** The class a step kind's transaction calls (STEP_KIND_CLASSES); null for a kind the table doesn't list, which no
 *  ceiling is advertised for and the phone refuses. */
export function feeClassOfKind(kind: string): FeeClass | null {
  return Object.hasOwn(STEP_KIND_CLASSES, kind) ? STEP_KIND_CLASSES[kind as StepKind] : null;
}

/** A fee class's ceiling for a user-paid transaction, in stroops: its whole fee, and the resource fee it declares. */
export interface FeeCap {
  maxFee: bigint;
  maxResourceFee: bigint;
}

/** The ceilings for a user-paid transaction, by what it calls (DESIGN-stellar-native §2.4, "Fee ceilings"): mainnet's,
 *  copied from testnet's measurement until mainnet is measured before release. Testnet has no user fee ceilings
 *  (TESTNET.feePolicy.userCaps null). The rule:
 *  the resource fee at max(2 × the p90 of the declared resource fee of successful transactions since protocol 30,
 *  2 × the worst legitimate case), rounded up to the next 10,000, where the worst legitimate case is the largest
 *  simulated or recorded case or the largest counted transaction of the class that restored archived data inline; the
 *  fee at that plus one operation's inclusion cap (maxInclusionPerOp, 50 × the sampled p99). Measured 2026-11-18 on
 *  testnet by backend/scripts/measure-fees.ts (protocol 30 since ledger 5,540,313); re-measured on mainnet before release. */
const MAINNET_USER_CAPS: Record<FeeClass, FeeCap> = {
  // Two operations at the inclusion cap.
  classic: { maxFee: 20_000n, maxResourceFee: 0n },
  // 2 × a token transfer that restored an archived balance inline: 904,620 (recorded simulation, 2026-10-15).
  token: { maxFee: 1_820_000n, maxResourceFee: 1_810_000n },
  // 2 × a swap that restored four archived entries inline: 612,410 (third party, 2026-11). The p90 is 222,893.
  swap: { maxFee: 1_240_000n, maxResourceFee: 1_230_000n },
  // 2 × p90 54,038 (n 2, 2026-11-17): only swaps along a route both verifiers take (routeListed) count; a third
  // party's chain through unlisted tokens decides nothing. Too few to be sure (Aquarius isn't routed on testnet, and no
  // swap that restored archived pool data inline is measured): an Aquarius swap that has to restore data is refused
  // until one is.
  aquarius: { maxFee: 120_000n, maxResourceFee: 110_000n },
  // 2 × p90 729,815 (n 17; a first deposit simulated 719,342).
  earnDeposit: { maxFee: 1_470_000n, maxResourceFee: 1_460_000n },
  // 2 × a withdrawal from a position archived two weeks, 936,867 (simulated 2026-11-18): restored inline and bumped to
  // 120 days by Blend. A fresh withdrawal is 70,157; Blend's smallest bump (about 23 days, at 97 days left) 224,067.
  earnWithdraw: { maxFee: 1_890_000n, maxResourceFee: 1_880_000n },
  // 2 × a launch, 2,491,277 (simulated).
  launchCreate: { maxFee: 5_000_000n, maxResourceFee: 4_990_000n },
  // 2 × a sale on a launch whose data is all archived, 2,387,829 (simulated 2026-11-18): seven entries restored inline,
  // one created; a buy there is the same. On fresh state a buy is 451,607.
  launchTrade: { maxFee: 4_790_000n, maxResourceFee: 4_780_000n },
  // 2 × a graduation, 2,730,292 (simulated).
  launchGraduate: { maxFee: 5_480_000n, maxResourceFee: 5_470_000n },
  // 2 × p90 542,903 (n 5, lp-locker harvests): a pool fee collection, apart from the graduations it was classed with.
  launchHarvest: { maxFee: 1_100_000n, maxResourceFee: 1_090_000n },
  // 2 × a fee recipient change on a launch with 0.37 days left on its entries, 1,640,277 (simulated 2026-11-18):
  // bumped to 30 days, CreatorOwed created. Claiming its fees there is 1,520,953; on fresh state the p90 is 121,918.
  launchClaim: { maxFee: 3_300_000n, maxResourceFee: 3_290_000n },
  // 2 × p90 288,236 (n 25): batches of 50 to accounts (G…), whose balances can't be archived. A payout to a contract
  // (C…) that restores or creates its balance costs about 146,000 more (simulated): two such payouts sit within about
  // 2.4% of the ceiling, and a batch with three or more is refused before signing (fee_above_ceiling) where the ceiling
  // applies (mainnet): smaller batches for contract recipients, or a higher ceiling, would lift it.
  disperse: { maxFee: 590_000n, maxResourceFee: 580_000n },
  // Not measured: no restore since protocol 30, none simulated. The earlier ceiling is kept.
  restore: { maxFee: 1_010_000n, maxResourceFee: 1_000_000n },
};
/** One plan's user-paid steps together: a 500-payout dispersal's ten batches at their measured fee, with headroom, but
 *  never ten steps at the largest class ceiling. */
const MAINNET_PLAN_MAX_FEE = 12_000_000n;

/** Network fees, in stroops (§4.2; DESIGN-stellar-native §2.4). The app pins maxFee, maxInclusionPerOp, the class
 *  ceilings (userCaps) and planMaxFee too (gen-pinned.ts): a cap the server served couldn't bound the server. The user
 *  pays every step's fee, within them where the network has them; DyorHQ pays only a setup and a mainnet starter swap.
 *  A network without user ceilings (userCaps null: testnet) checks a user-paid step for what it calls, never for its
 *  fee: no class ceiling, no plan total, no inclusion cap on the user's bid, no advertised ceiling. The sponsor's own
 *  limits (maxFee on a sponsored step, activationMaxFee, starterInnerFeeMax) hold everywhere. */
export interface FeePolicy {
  /** The most one transaction may declare (tx.fee). */
  maxFee: bigint;
  /** The most a transaction may bid for inclusion, per operation. */
  maxInclusionPerOp: bigint;
  /** The most a sponsored starter swap's inner transaction may declare. */
  starterInnerFeeMax: bigint;
  /** The most the sponsor's account-activation transaction may declare. */
  activationMaxFee: bigint;
  /** Spendable XLM below which the starter swap is offered, where activation is sponsored. */
  starterThreshold: bigint;
  /** The network's base reserve (stroops), pinned in the app: what the phone counts an account's reserves at when it
   *  reads the account's own entry through its pinned RPC to tell a starter swap (LiteStore.isStarterSwap). The server
   *  reads the ledger's own. */
  baseReserve: bigint;
  /** The least XLM a starter swap must deliver. */
  starterMinXlmOut: bigint;
  /** Spendable XLM below which the app shows the add-funds card. */
  fundingFloor: bigint;
  /** A user-paid transaction's ceilings by what it calls (DESIGN-stellar-native §2.4): its whole fee and its resource
   *  fee, near the legitimate worst case of that kind of call. Pinned in the app. Null: the network has no user fee
   *  ceilings (testnet), and maxInclusionPerOp doesn't bound a user's bid either. */
  userCaps: Record<FeeClass, FeeCap> | null;
  /** The most one plan's user-paid steps may declare together: one approval signs them all. Pinned in the app. Null
   *  with userCaps. */
  planMaxFee: bigint | null;
}

/** Rent upkeep by the keeper (§4.8b). */
export interface TtlPolicy {
  /** An entry with fewer days of TTL left than this is extended... */
  thresholdDays: number;
  /** ...to this many days. */
  extendToDays: number;
  /** At most this many entries checked per run, oldest check first. */
  perRun: number;
  /** A launch with no trade in this many days and no holders is left to archive. */
  idleDays: number;
}

/** Input limits the app checks before asking (§6.2); [min, max] pairs are inclusive. */
export interface Limits {
  /** In UTF-8 bytes. */
  launchName: [number, number];
  launchSymbol: [number, number];
  uriMax: number;
  uploadBytes: number;
  /** The fewest and the most payouts one dispersal takes. */
  disperseMin: number;
  disperseMax: number;
  /** How many payouts go in one transaction: a transaction's events may total 16,384 bytes, and each transfer emits
   *  the token's own (docs/DESIGN-stellar-native.md §3.2). */
  disperseBatch: number;
}

export interface NetworkConfig {
  name: NetworkName;
  passphrase: string;
  /** The API's own RPC: this one, or STELLAR_RPC_URL when that is set (env.network), which can be a provider's URL
   *  carrying its key. Never published. */
  rpcUrl: string;
  /** The keyless public RPC the app is pinned to (gen-pinned.ts), and what /v1/config answers as rpcUrl (empty while
   *  it is null); config's rpcUrl never replaces it on the phone (§5.5). */
  phoneRpcUrl: string | null;
  horizonUrl: string;
  friendbotUrl: string | null;
  explorer: string;
  /** Account activation: `sponsored` creates an account with 0 XLM, its reserves and USDC's paid by DyorHQ once, on
   *  every network (DESIGN-stellar-native §2.3). `friendbot` (testnet only, LITE_ACTIVATION) funds it with Friendbot's
   *  grant instead. */
  activation: "friendbot" | "sponsored";
  /** Friendbot's grant, in XLM: one claim per address, ever (decision 7); null where there is no faucet. */
  faucet: { amount: string } | null;
  feePolicy: FeePolicy;
  ttlPolicy: TtlPolicy;
  limits: Limits;
  /** Where USD prices come from (§6.12): the provider's market for each reference asset. */
  reference: { provider: "Kraken"; markets: Record<PriceRef, string> };
  /** How the app labels USD values: testnet assets have no market, so testnet shows mainnet reference prices. */
  pricing: { kind: "reference" | "market"; network: "mainnet"; note: string | null };
  /** Tickers a launch may not imitate (§6.9), besides the registry's own codes. */
  reservedSymbols: string[];
  assets: AssetInfo[];
  /** The contracts' v1 deployment (deployments/index.ts), the retired generation; null where nothing is deployed. */
  deployment: Deployment | null;
  /** The v2 deployment, the live generation (DESIGN-stellar-contracts-v2 §20.1): its venues, the launch token's WASM
   *  hash and the launch durations. Null until its file exists, and then the v2 routes answer not_deployed. The
   *  registry constants carry none: withDeployment (env.network, gen-pinned.ts) adds the selected deployment's. */
  deploymentV2: DeploymentV2 | null;
  /** The most a v2 launch's fee may be, in stroops: 10 XLM on testnet and mainnet (decision O6). The verifiers refuse
   *  a launch whose terms state more, so a server can't make the phone sign a larger fee than the owner set (finding
   *  F18); the app pins the same bound (PinnedContracts.maxLaunchFeeStroops). */
  maxLaunchFeeStroops: bigint;
  contracts: {
    /** v1 (retired). */
    launchpad: string | null;
    /** v2's singletons (§20.1), null until the v2 deployment exists. The launch tokens the launchpad creates have no
     *  fixed address: deploymentV2.runtimeWasmHashes recognises them. */
    launchpadV2: string | null;
    lpLocker: string | null;
    execSoroswap: string | null;
    /** Only where the deployment has the Aquarius venue (decision O7: not on testnet today). */
    execAquarius: string | null;
    /** Disperse (docs/DESIGN-stellar-native.md §3.2): pays many recipients in one transaction. Null until the
     *  deployment has one, and then the Disperse routes answer not_deployed. */
    disperse: string | null;
    soroswapRouter: string;
    soroswapFactory: string;
    aquariusRouter: string | null;
    blendPools: { id: string; name: string }[];
  };
  apis: {
    aquarius: string | null;
    soroswap: string;
  };
}

const LIMITS: Limits = {
  launchName: [1, 32],
  launchSymbol: [2, 10],
  uriMax: 256,
  uploadBytes: 25 * 1024 * 1024,
  disperseMin: 2,
  disperseMax: 100,
  disperseBatch: 50,
};

const REFERENCE: NetworkConfig["reference"] = { provider: "Kraken", markets: { XLM: "XLMUSD", USDC: "USDCUSD" } };

/** 10 XLM (decision O6). */
const MAX_LAUNCH_FEE_STROOPS = 100_000_000n;

/** v2's contracts before its deployment exists. */
const NO_V2 = { launchpadV2: null, lpLocker: null, execSoroswap: null, execAquarius: null, disperse: null } as const;

const RESERVED_SYMBOLS = ["XLM", "USDC", "EURC", "USDT", "PYUSD", "AQUA", "BLND", "YXLM", "BTC", "WBTC", "ETH", "WETH", "SOL", "MON", "DYOR", "DYORHQ"];

const TESTNET_XLM = "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC";
const TESTNET_USDC = "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA";
const TESTNET_BLEND_USDC = "CAQCFVLOBK5GIULPNZRGATJJMIZL5BSP7X5YJVMGCPTUEPFM4AVSRCJU";
const TESTNET_DEPLOYMENT = DEPLOYMENTS.testnet;

export const TESTNET: NetworkConfig = {
  name: "testnet",
  passphrase: "Test SDF Network ; September 2015",
  rpcUrl: "https://soroban-testnet.stellar.org",
  phoneRpcUrl: "https://soroban-testnet.stellar.org",
  horizonUrl: "https://horizon-testnet.stellar.org",
  friendbotUrl: "https://friendbot.stellar.org",
  explorer: "https://stellar.expert/explorer/testnet",
  activation: "sponsored",
  faucet: { amount: "10000" },
  // The starter values apply only where a starter swap is sponsored (mainnet).
  feePolicy: {
    // The most any transaction may declare where the network has user ceilings, and here the most a sponsored step's
    // resource fee may be.
    maxFee: 6_000_000n,
    // getFeeStats sampled 2026-11-17 (Soroban and classic inclusion p90 100, p99 200): 50 × p99.
    maxInclusionPerOp: 10_000n,
    starterInnerFeeMax: 1_000_000n,
    activationMaxFee: 100_000n,
    starterThreshold: 500_000n,
    baseReserve: 5_000_000n,
    starterMinXlmOut: 10_000_000n,
    fundingFloor: 1_000_000n,
    // No user fee ceilings on testnet: a user-paid step is checked for what it calls, never for its fee.
    userCaps: null,
    planMaxFee: null,
  },
  ttlPolicy: { thresholdDays: 10, extendToDays: 30, perRun: 400, idleDays: 90 },
  limits: LIMITS,
  reference: REFERENCE,
  pricing: { kind: "reference", network: "mainnet", note: "Testnet assets have no market. XLM and USDC are valued at mainnet market prices." },
  reservedSymbols: RESERVED_SYMBOLS,
  assets: [
    { id: "XLM", code: "XLM", name: "Stellar Lumens", decimals: 7, contract: TESTNET_XLM, classic: "native", note: "Test XLM", priceRef: "XLM", logo: "XLM", listed: true },
    {
      id: "USDC",
      code: "USDC",
      name: "USD Coin",
      decimals: 7,
      contract: TESTNET_USDC,
      classic: "USDC:GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5",
      note: "Circle test USDC (testanchor, CCTP)",
      priceRef: "USDC",
      logo: "USDC",
      listed: true,
    },
    {
      id: "BUSDC",
      code: "USDC",
      name: "Blend test USDC",
      decimals: 7,
      contract: TESTNET_BLEND_USDC,
      classic: "USDC:GATALTGTWIOT6BUDBCZM3Q4OQ4BO2COLOAZ7IYSKPLC2PMSOPPGF5V56",
      note: "Only Blend's testnet pool uses it; mainnet has one USDC",
      // Not Circle's USDC, so not its logo; valued as USDC.
      priceRef: "USDC",
      logo: null,
      listed: false,
    },
  ],
  deployment: TESTNET_DEPLOYMENT,
  deploymentV2: null,
  maxLaunchFeeStroops: MAX_LAUNCH_FEE_STROOPS,
  contracts: {
    launchpad: TESTNET_DEPLOYMENT?.launchpad ?? null,
    ...NO_V2,
    soroswapRouter: "CCJUD55AG6W5HAI5LRVNKAE5WDP5XGZBUDS5WNTIVDU7O264UZZE7BRD",
    soroswapFactory: "CDP3HMUH6SMS3S7NPGNDJLULCOXXEPSHY4JKUKMBNQMATHDHWXRRJTBY",
    aquariusRouter: "CBCFTQSPDBAIZ6R6PJQKSQWKNKWH2QIV3I4J72SHWBIK3ADRRAM5A6GD",
    blendPools: [{ id: "CCEBVDYM32YNYCVNRXQKDFFPISJJCV557CDZEIRBEE4NCV4KHPQ44HGF", name: "Blend TestnetV2" }],
  },
  apis: {
    aquarius: "https://amm-api-testnet.aqua.network/api/external/v2",
    soroswap: "https://api.soroswap.finance",
  },
};

const MAINNET_USDC = "CCW67TSZV3SSS2HXMBQ5JFGCKJNXKZM7UQUWUZPUTHXSTZLEO7SJMI75";

/** Mainnet is described so the code paths are typed and reviewed; it is not enabled (see docs/ARCHITECTURE.md §7). */
export const MAINNET: NetworkConfig = {
  name: "mainnet",
  passphrase: "Public Global Stellar Network ; September 2015",
  rpcUrl: "", // a provider URL, set with STELLAR_RPC_URL: https, with no user name or password
  phoneRpcUrl: null, // a keyless public endpoint, chosen with the mainnet program; until then /v1/config answers ""
  horizonUrl: "https://horizon.stellar.org",
  friendbotUrl: null,
  explorer: "https://stellar.expert/explorer/public",
  activation: "sponsored",
  faucet: null,
  feePolicy: {
    // MEASURE ON MAINNET BEFORE RELEASE: testnet's ceilings, copied. Mainnet is on protocol 29 until its protocol-30
    // vote (2026-11-23), and its surge pricing differs.
    maxFee: 6_000_000n,
    maxInclusionPerOp: 10_000n,
    starterInnerFeeMax: 1_000_000n,
    activationMaxFee: 100_000n,
    starterThreshold: 500_000n,
    baseReserve: 5_000_000n,
    starterMinXlmOut: 10_000_000n,
    fundingFloor: 1_000_000n,
    userCaps: MAINNET_USER_CAPS,
    planMaxFee: MAINNET_PLAN_MAX_FEE,
  },
  // Re-measure: mainnet rent is about 44 XLM a month for today's contracts.
  ttlPolicy: { thresholdDays: 30, extendToDays: 150, perRun: 400, idleDays: 90 },
  limits: LIMITS,
  reference: REFERENCE,
  pricing: { kind: "market", network: "mainnet", note: null },
  reservedSymbols: RESERVED_SYMBOLS,
  assets: [
    { id: "XLM", code: "XLM", name: "Stellar Lumens", decimals: 7, contract: "CAS3J7GYLGXMF6TDJBBYYSE3HQ6BBSMLNUQ34T6TZMYMW2EVH34XOWMA", classic: "native", priceRef: "XLM", logo: "XLM", listed: true },
    {
      id: "USDC",
      code: "USDC",
      name: "USD Coin",
      decimals: 7,
      contract: MAINNET_USDC,
      classic: "USDC:GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN",
      priceRef: "USDC",
      logo: "USDC",
      listed: true,
    },
  ],
  deployment: null,
  deploymentV2: null,
  maxLaunchFeeStroops: MAX_LAUNCH_FEE_STROOPS,
  contracts: {
    launchpad: null,
    ...NO_V2,
    soroswapRouter: "CAG5LRYQ5JVEUI5TEID72EYOVX44TTUJT5BQR2J6J77FH65PCCFAJDDH",
    soroswapFactory: "CA4HEQTL2WPEUYKYKCDOHCDNIV4QHNJ7EL4J4NQ6VADP7SYHVRYZ7AW2",
    aquariusRouter: "CBQDHNBFBZYE4MKPWBSJOPIYLW4SFSXAXUTSXJN76GNKYVYPCKWC6QUK",
    blendPools: [],
  },
  apis: { aquarius: "https://amm-api.aqua.network/api/external/v2", soroswap: "https://api.soroswap.finance" },
};

/** LITE_NETWORK's network. Anything but "testnet" or "mainnet" throws: a typo must not quietly mean testnet. */
export function networkByName(name: string): NetworkConfig {
  if (name === "testnet") return TESTNET;
  if (name === "mainnet") return MAINNET;
  throw new Error(`Unknown network "${name}" (LITE_NETWORK): testnet or mainnet.`);
}

/** `net` with the contracts of the deployment called `name` (LITE_DEPLOYMENT), both generations, which must be on that
 *  network. */
export function withDeployment(net: NetworkConfig, name: string): NetworkConfig {
  const { v1: deployment, v2 } = deploymentsByName(name);
  for (const d of [deployment, v2]) {
    if (d && d.network !== net.name) throw new Error(`Deployment "${name}" is on ${d.network}, not ${net.name} (LITE_DEPLOYMENT).`);
  }
  const v1 = { ...net, deployment, contracts: { ...net.contracts, launchpad: deployment?.launchpad ?? null } };
  return withDeploymentV2(v1, v2);
}

/** `net` with `v2` as its v2 deployment (null: none), its singletons in `contracts`. withDeployment uses it; tests
 *  attach a parsed deployment file with it. */
export function withDeploymentV2(net: NetworkConfig, v2: DeploymentV2 | null): NetworkConfig {
  return { ...net, deploymentV2: v2, contracts: { ...net.contracts, ...(v2 ? v2.contracts : NO_V2) } };
}

export function assetById(net: NetworkConfig, id: string): AssetInfo | undefined {
  return net.assets.find((a) => a.id === id || a.contract === id);
}

/** v2's roles, in the order the allowlist and the pins list them. */
export const V2_ROLES = ["launchpadV2", "lpLocker", "execSoroswap", "execAquarius"] as const;

/** Every contract the app may be asked to call on this network, by role. The phone refuses anything else. v2's roles
 *  are there once its deployment exists (§20.1): its singletons, execAquarius only where the deployment has it, and
 *  Disperse once the deployment has one. The
 *  launch tokens v2 creates at runtime are proven by WASM hash instead. testnet-qa's qa-exec-fail is never here, and
 *  neither is the treasury: no user transaction pays it. */
export function contractAllowlist(net: NetworkConfig): Record<string, string[]> {
  const c = net.contracts;
  const tokens = net.assets.map((a) => a.contract);
  const v2 = V2_ROLES.filter((role) => c[role]).map((role) => [role, [c[role]!]]);
  return {
    launchpad: c.launchpad ? [c.launchpad] : [],
    ...Object.fromEntries(v2),
    disperse: c.disperse ? [c.disperse] : [],
    soroswapRouter: [c.soroswapRouter],
    aquariusRouter: c.aquariusRouter ? [c.aquariusRouter] : [],
    blendPool: c.blendPools.map((p) => p.id),
    token: tokens,
  };
}
