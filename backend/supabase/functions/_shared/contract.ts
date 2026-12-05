// The Lite API's wire contract, as types: every request and response body of docs/API-lite.md. The phone decodes the
// same shapes (ios/Packages/StellarKit/Sources/LiteClient/Models*.swift), and backend/tests/fixtures/api/ holds an
// example of each. Types only: a route module annotates what it answers with these, so the compiler holds the server
// to the contract. A field marked "added" is new in the parity API: the phone also decodes payloads without it.
// `Routes` gives every route its auth class (public, viewer or session: docs/API-lite.md §0), checked at the end.
import type { LaunchPreviewV2, LaunchStateV2, LaunchV2BuildInput } from "./launchpad_v2.ts";

// ------------------------------------------------------------------------------------------------ conventions

/** Base units as a decimal-integer string: "12500000" is 1.25 of a 7-decimal asset. */
export type Units = string;
/** Stroops (1 XLM = 10,000,000), as a decimal-integer string. */
export type Stroops = string;
/** USD as a JSON number; null when unknown, never 0 for unknown. */
export type Usd = number | null;
/** A price in a quote asset, a decimal string in human units: "0.0000021". */
export type QuotePrice = string;
/** A change or a rate as a fraction: 0.0123 is +1.23%. */
export type Fraction = number;
/** ISO 8601, UTC, with milliseconds: "2026-10-14T09:41:00.000Z". */
export type IsoTime = string;
/** G… */
export type AccountAddress = string;
/** C… */
export type ContractAddress = string;
/** A registry asset id ("XLM", "USDC", "BUSDC") or a token's contract id. */
export type AssetId = string;
/** The app's VolumePeriod raw values. */
export type Period = "day" | "week" | "month" | "all";

export type NetworkName = "testnet" | "mainnet";
/** `cash`: only transfers from before decision 7 removed cash until mainnet (DESIGN-stellar-parity §1.1). */
export type Section = "spot" | "earn" | "launch" | "bridge" | "cash" | "account";
export type FeePayer = "user" | "sponsor" | "external";
/** Why DyorHQ pays a step: an account's setup (its reserves, and the fee of the setup's own transactions), or a mainnet
 *  account's one starter swap into XLM, so it has XLM for its own fees. Every other step's fee is the user's. */
export type SponsorReason = "setup" | "starter_swap";
/** `rescued`: a v2 launch in refund mode (DESIGN-stellar-contracts-v2 §5.1, O2). */
export type LaunchPhase = "curve" | "completed" | "graduated" | "rescued";
export type PartStatus = "ok" | "failed";
export type SwapVenue = "sdex" | "soroswap" | "aquarius";
export type BridgeDirection = "monad_to_stellar" | "stellar_to_monad";
/** A row's badges: a DyorHQ launch, a trustline outside the registry, a ticker that imitates another (never listed),
 *  a test-only asset (Blend's test USDC). */
export type Badge = "launch" | "unverified" | "lookAlike" | "testAsset";
/** Why a quote isn't the sponsored starter swap: the network doesn't sponsor one (testnet), the swap doesn't buy XLM
 *  or doesn't sell a registry asset, the account already has XLM to spend, the output is too small, or the account's
 *  one starter swap is used. */
export type StarterSwapReason = "activation" | "buy_not_xlm" | "sell_not_registry" | "has_xlm" | "too_small" | "used";

/** Step kinds, as fees are estimated and transactions logged. */
export type StepKind =
  | "payment"
  | "payment_token"
  | "trust"
  | "activate"
  | "restore"
  | "swap_sdex"
  | "swap_soroswap"
  | "swap_aquarius"
  | "limit_order"
  | "blend_submit_deposit"
  | "blend_submit_withdraw"
  | "launch_create"
  | "launch_buy"
  | "launch_sell"
  | "launch_graduate"
  | "launch_claim"
  // added: Disperse (DESIGN-stellar-native §3.4), one batch of payouts
  | "disperse"
  // added: contracts v2 (DESIGN-stellar-contracts-v2 §20.3), each v2 step by its own kind (launchpad_v2.ts
  // LAUNCH_V2_STEPS), so its fees are learned apart from v1's
  | "launch_v2_create"
  | "launch_v2_buy"
  | "launch_v2_sell"
  | "launch_v2_refund"
  | "launch_v2_graduate"
  | "launch_v2_graduate_fallback"
  | "launch_v2_mark_stuck"
  | "launch_v2_rescue"
  | "launch_v2_claim"
  | "launch_v2_claim_owed"
  | "launch_v2_claim_rewards"
  | "launch_v2_harvest"
  | "launch_v2_recipient_transfer"
  | "launch_v2_recipient_cancel"
  | "launch_v2_recipient_execute";

// ------------------------------------------------------------------------------------------------ errors

/** Codes the API answers with (HTTP status in docs/API-lite.md "Errors"). */
export type ErrorCode =
  // request and session
  | "bad_json"
  | "too_large"
  | "bad_arg"
  | "bad_amount"
  | "bad_address"
  | "rate_limited"
  | "unauthorized"
  | "not_invited"
  | "bad_invite"
  | "access_revoked"
  | "not_found"
  | "no_route"
  | "internal"
  // account, send, faucet
  | "bad_asset"
  | "bad_memo"
  | "too_small"
  | "testnet_only"
  | "no_friendbot"
  | "friendbot_failed"
  | "friendbot_slow"
  | "faucet_used"
  | "account_inactive"
  | "recipient_inactive"
  | "recipient_cannot_receive"
  // plans and transactions
  | "empty_plan"
  | "plan_expired"
  | "not_ready"
  | "not_built"
  | "already_sent"
  | "stale_step"
  | "unsigned"
  | "self_check_failed"
  | "bad_xdr"
  | "needs_restore"
  | "simulation_failed"
  | "tx_rejected"
  | "network_busy"
  | "rpc_unavailable"
  | "budget_exhausted"
  // swap, earn, launches, media
  | "same_asset"
  | "bad_slippage"
  | "quote_expired"
  | "bad_pool"
  | "bad_action"
  | "bad_request_type"
  | "bad_side"
  | "bad_quote"
  | "bad_name"
  | "bad_symbol"
  | "bad_fee"
  | "bad_uri"
  | "bad_media"
  | "bad_type"
  | "not_deployed"
  | "storage_unavailable"
  | "storage_error"
  // added: hybrid fees, sponsorship, recipients, launches, budgets (DESIGN-stellar-parity §6.13)
  | "not_enough_xlm_for_fee"
  | "not_enough_xlm_for_reserve"
  | "not_enough_xlm"
  | "fee_too_high"
  | "sponsor_limit"
  | "already_set_up"
  | "unsupported_asset"
  | "look_alike_symbol"
  | "muxed_unsupported"
  | "recipient_missing"
  | "recipient_no_trust"
  // added: Disperse (DESIGN-stellar-native §3.3): an empty, too short or over-long list, a balance short of the total
  | "bad_payouts"
  | "too_few_payouts"
  | "too_many_payouts"
  // added: Swap (DESIGN-stellar-native §3.7): a buy whose price impact is above the block, without the user's override
  | "price_impact_too_high"
  | "not_enough_balance"
  | "upload_budget"
  // added: the local media stand-in's second upload to one path
  | "already_uploaded"
  // added: sessions without gating (DESIGN-stellar-parity §6.13, §6.18)
  | "refresh_invalid"
  | "refresh_reused"
  | "address_required"
  // added: contracts v2 (launchpad_v2.ts): an action not open yet (with when it opens), a launch's XLM short of the
  // fee and the minimum balance (F18), a venue the quote doesn't allow, live terms the app doesn't pin
  | "not_available"
  | "insufficient_xlm"
  | "bad_venue"
  | "terms_unpinned";

/** A contract's own refusal, named in `simulation_failed`'s detail. Stable across contract versions, and always
 *  `<area>.<reason>`: an ErrorCode never holds a dot, so the two can't be confused. */
export type ContractErrorCode =
  | "launch.slippage"
  | "launch.closed"
  | "launch.disabled"
  | "launch.nothing_to_claim"
  | "trust.missing";

/** Facts an error carries. `contractCode` names a contract's refusal; every value a code's app copy shows (its %@)
 *  is here too, so a refusal can be worded from the error alone (docs/API-lite.md "Errors"). */
export interface ErrorDetail {
  /** `simulation_failed` only, when a contract refused for a known reason. */
  contractCode?: ContractErrorCode;
  /** `simulation_failed` / `rpc_unavailable`: the start of the raw error, for logs. */
  raw?: string;
  /** `fee_too_high`: the declared fee (the copy's %@) and the cap, in stroops. */
  fee?: Stroops;
  max?: Stroops;
  /** `tx_rejected`: Stellar's result code. */
  code?: string;
  /** `not_enough_xlm*`: what the action needs, what the account can spend, and what stays in it (its minimum balance,
   *  `not_enough_xlm`'s %@), in stroops. */
  need?: Stroops;
  spendable?: Stroops;
  minBalance?: Stroops;
  /** `recipient_*`, `unsupported_asset`, `trust.missing`: the asset concerned, and its code (the copy's %@). */
  asset?: AssetId;
  assetCode?: string;
  [extra: string]: unknown;
}

export interface ErrorBody {
  /** `detail` is absent from errors raised outside a route (the last-resort `internal`). */
  error: { code: ErrorCode; message: string; detail?: ErrorDetail | null };
}

// ------------------------------------------------------------------------------------------------ auth (public)

export interface ChallengeRequest {
  address: AccountAddress;
}

export interface AuthChallenge {
  /** Single use, 5 minutes; 16 to 64 of A–Z, a–z, 0–9, `_` and `-`. */
  nonce: string;
  /** The exact text the phone signs (SEP-53), at most 512 bytes, five lines and nothing else:
   *  `DyorHQ Lite sign-in` / `Network: <network>` / `Address: <address>` / `Nonce: <nonce>` / `Issued: <IsoTime>`.
   *  The phone refuses to sign any other text. */
  message: string;
  expiresAt: IsoTime;
}

export interface VerifyRequest {
  address: AccountAddress;
  nonce: string;
  /** Base64 ed25519 signature of the SEP-53 digest of `message`. */
  signature: string;
  /** A first sign-in only, where `LiteConfig.inviteRequired`. An existing tester's code is ignored, not consumed. */
  inviteCode?: string;
}

export interface AuthResult {
  /** The Lite access token (a JWT, 1 hour), sent as `authorization: Bearer …`. */
  token: string;
  expiresAt: IsoTime;
  tester: { address: AccountAddress; label: string | null };
  /** Added: `lrt_` + 32 random bytes in base64url. Single use: `auth/refresh` rotates it. A sign-in starts a family. */
  refreshToken?: string;
  /** Added: 30 days from issue, renewed by every refresh. */
  refreshExpiresAt?: IsoTime;
}

/** POST /v1/auth/refresh: answers an `AuthResult` with the token's successor. 401 `refresh_invalid` (unknown, expired
 *  or revoked, or its session was ended: its family has a revoked token) or `refresh_reused` (already used: its whole
 *  family is revoked). */
export interface RefreshRequest {
  address: AccountAddress;
  refreshToken: string;
}

/** POST /v1/auth/signout: revokes the token's family. 204 for any token, known or not. */
export interface SignoutRequest {
  refreshToken: string;
}

/** Which answer a viewer route gave: the token's own account, or the public view of `?address=` (no token). */
export type View = "owner" | "public";

// ------------------------------------------------------------------------------------------------ config (public)

export interface AssetInfo {
  id: AssetId;
  code: string;
  name: string;
  decimals: number;
  contract: ContractAddress;
  /** "native" or "CODE:ISSUER"; null for a Soroban-only token. */
  classic: string | null;
  note?: string;
  /** Added: the reference price this asset is valued at. */
  priceRef?: "XLM" | "USDC" | null;
  /** Added: a bundled logo key, or null. */
  logo?: "XLM" | "USDC" | null;
  /** Added: false for an asset that never shows in Top Tokens (BUSDC). */
  listed?: boolean;
}

export interface Pricing {
  kind: "reference" | "market";
  source: string;
  network: NetworkName;
  note: string | null;
}

export interface FeePolicy {
  /** The user pays every network fee from their own XLM, at the network's going rate and never above `maxFee`; DyorHQ
   *  pays only an account's setup and, where `starterSwap`, its one starter swap. */
  payer: "user";
  maxFee: Stroops;
  maxInclusionPerOp: Stroops;
  starterInnerFeeMax: Stroops;
  starterSwap: boolean;
  fundingFloor: Stroops;
}

export interface Limits {
  /** [least, most] UTF-8 bytes. */
  launchName: [number, number];
  /** [least, most] characters. */
  launchSymbol: [number, number];
  uriMax: number;
  uploadBytes: number;
  /** Added: the fewest and the most payouts one dispersal takes, and how many go in one transaction. */
  disperseMin?: number;
  disperseMax?: number;
  disperseBatch?: number;
}

export interface LiteConfig {
  network: NetworkName;
  passphrase: string;
  /** The network's keyless public RPC, the one the app pins; never the API's own (STELLAR_RPC_URL). Empty where the
   *  network has none yet. */
  rpcUrl: string;
  horizonUrl: string;
  activation: "friendbot" | "sponsored";
  sponsor: AccountAddress;
  assets: AssetInfo[];
  contracts: {
    launchpad: ContractAddress | null;
    soroswapRouter: ContractAddress;
    soroswapFactory: ContractAddress;
    aquariusRouter: ContractAddress | null;
    blendPools: { id: ContractAddress; name: string }[];
    /** Added: Disperse, or null where the deployment has none. */
    disperse?: ContractAddress | null;
  };
  /** Contract ids by role; the phone's pins win. */
  allowlist: Record<string, ContractAddress[]>;
  /** Kept, empty, for builds from before the Stellar USDC bridge was removed: they decode it. Always no routes. */
  bridge: { routes: ("cctp" | "oneclick")[]; monad: { chainId: number; usdc: string } | null };
  flags: { enabled: boolean; maintenance?: boolean };
  minBuild: number;
  /** Added. */
  deployment?: { id: string; launchpad: ContractAddress | null };
  /** Added: StellarExpert's base for this network (informational; the phone builds links from its pins). */
  explorer?: string;
  /** Added: informational; the caps the phone enforces are pinned in the app. */
  fees?: FeePolicy;
  /** Added: null off testnet. */
  faucet?: { amount: string } | null;
  /** Added. */
  limits?: Limits;
  /** Added. */
  pricing?: Pricing;
  /** Added: whether a first sign-in needs an invite code: false on testnet, true on mainnet. */
  inviteRequired?: boolean;
  /** Added: whether accounts that sign in with Privy (Apple, Google, an email code, a Privy passkey) may use Stellar,
   *  with a Privy wallet their phone makes and signs with itself. Older servers send none: no. */
  privyWallets?: boolean;
}

// ------------------------------------------------------------------------------------------------ fees (public)

export interface Fees {
  network: NetworkName;
  baseReserve: Stroops;
  baseFee: Stroops;
  inclusionFee: { classic: Stroops; soroban: Stroops };
  /** p90 of the last 7 days' declared fee per step kind, × 5/4; never above the policy's maxFee. */
  estimates: Partial<Record<StepKind, Stroops>>;
  estimateBasis: Partial<Record<StepKind, "history" | "default">>;
  /** The most an unbuilt step of each kind may cost now (fees.ts feeCeiling): what a plan advertises for a later step,
   *  and what assertPlanAffordable counts for it. Max keeps it back for every step. A Disperse batch's is a full
   *  batch's, its fee class's ceiling. */
  ceilings: Partial<Record<StepKind, Stroops>>;
  updatedAt: IsoTime | null;
}

// ------------------------------------------------------------------------------------------------ account

export interface BalanceRow {
  asset: AssetId;
  code: string;
  name: string;
  contract: ContractAddress;
  classic: string | null;
  decimals: number;
  balance: Units;
  /** Trustline present (classic), or always true (Soroban). */
  enabled: boolean;
  note?: string;
  /** Added. */
  kind?: "native" | "classic" | "sac" | "launch";
  /** Added. False for an asset DyorHQ doesn't list, and for a launch's coin whose ticker reads as a reserved one (a
   *  look-alike). */
  verified?: boolean;
  /** Added. */
  logo?: string | null;
  /** Added. On a look-alike launch's coin, the reserved ticker it reads as, as MarketRow.imitates says it. */
  imitates?: string;
}

export interface XlmPosition {
  balance: Stroops;
  minBalance: Stroops;
  sellingLiabilities: Stroops;
  spendable: Stroops;
  baseReserve: Stroops;
  reserves: { base: number; subentries: number; sponsoring: number; sponsored: number };
}

export interface FirstFunding {
  needsXlm: boolean;
  suggestXlm: Stroops;
  /** Null in the public view (DyorHQ's records, not the ledger's). */
  starterSwap: "available" | "used" | "unavailable" | null;
  /** Testnet only: Friendbot's grant, one claim per address, ever (decision 7). `claimed` (the address's Friendbot
   *  activation or a faucet row) is null in the public view. */
  faucet: { amount: string; claimed: boolean | null } | null;
}

export interface AccountView {
  address: AccountAddress;
  exists: boolean;
  network: NetworkName;
  activation: "friendbot" | "sponsored";
  balances: BalanceRow[];
  reserves: { subentries: number; sponsoredByDyorHQ: number } | null;
  sponsor: AccountAddress;
  /** Added: null when the account doesn't exist. */
  xlm?: XlmPosition | null;
  /** Added. */
  firstFunding?: FirstFunding;
  /** Added. Public view: launch balances are the indexed ones. */
  view?: View;
}

/** POST /v1/account/activate: a plan to run, or the account when there is nothing to do. */
export type ActivationResult = PlanView | { status: "active"; account: AccountView };

export interface TrustRequest {
  asset: AssetId;
}

export interface FaucetResult {
  hash: string;
}

export interface SendRequest {
  asset: AssetId;
  to: AccountAddress | ContractAddress;
  amount: Units;
  memo?: string;
  memoType?: "text" | "id" | "hash";
}

export interface Recipient {
  kind: "account" | "contract";
  exists: boolean;
  /** Null where it doesn't apply (XLM, a contract). */
  trusts: boolean | null;
}

// ------------------------------------------------------------------------------------------------ disperse

/** One recipient of a dispersal and what it receives, in the asset's base units. */
export interface Payout {
  to: AccountAddress | ContractAddress;
  amount: Units;
}

/** POST /v1/disperse/check: up to 100 addresses (`disperseMax`), each a G… or C… (an M… address is 400
 *  muxed_unsupported). */
export interface DisperseCheckRequest {
  asset: AssetId;
  recipients: (AccountAddress | ContractAddress)[];
}

/** Each address as GET /v1/recipient answers it, in the request's order. */
export interface DisperseCheck {
  asset: AssetId;
  recipients: ({ address: AccountAddress | ContractAddress } & Recipient)[];
}

/** POST /v1/disperse: 2 to 100 payouts of one asset (`disperseMin`, `disperseMax`; one is 422 too_few_payouts), paid in
 *  the order given, 50 to a transaction. */
export interface DisperseRequest {
  asset: AssetId;
  payouts: Payout[];
}

// ------------------------------------------------------------------------------------------------ plans and transactions

export type DisplayValue = string | number | boolean | null;

export interface Intent {
  kind: string;
  /** A plain-language hint; the phone words the review from the fields below. */
  summary: string;
  /** The most the user's account may send, per asset contract, base units. */
  spend: Record<ContractAddress, Units>;
  receive?: Record<ContractAddress, Units>;
  calls?: { contract: ContractAddress; fn: string }[];
  ops?: string[];
  trust?: string[];
  display?: Record<string, DisplayValue>;
  /** Added: the destination the user confirmed (G… or C…; a removed bridge's old rows: a Monad address as 0x-hex). */
  to?: string;
  /** Added: the memo the user confirmed. */
  memo?: { type: "text" | "id" | "hash"; value: string };
  /** Added: a dispersal's recipients as the user confirmed them, in order (`disperse`), amounts in base units. */
  payouts?: Payout[];
}

export type StepStatus = "pending" | "built" | "submitted" | "done" | "failed";

export interface PlanStep {
  id: string;
  label: string;
  status: StepStatus;
  intent?: Intent;
  xdr?: string;
  hash?: string;
  txHash?: string;
  builtAt?: IsoTime;
  error?: string;
  /** Added. */
  stepKind?: StepKind;
  /** Added: the most the step can cost its signer: a built step's tx.fee, an unbuilt step's ceiling for its kind. "0"
   *  for a step DyorHQ's fee-bump pays (sponsorReason): its own fee is 0. */
  maxFee?: Stroops;
  /** Added: "user", except an account's setup and a starter swap ("sponsor", with sponsorReason). */
  feePayer?: "user" | "sponsor";
  /** Added: only when feePayer is "sponsor". */
  sponsorReason?: SponsorReason | null;
  /** Added: new base reserves the step holds back on the user's own balance; 0 where DyorHQ sponsors them (a setup). */
  reserveDelta?: number;
}

export interface PlanView {
  planId: string;
  kind: string;
  expiresAt: IsoTime;
  steps: PlanStep[];
  /** Added. */
  fees?: { userMax: Stroops; sponsored: boolean; newReserves: number };
}

export interface SubmitRequest {
  planId: string;
  stepId: string;
  signedXdr: string;
}

export interface Submitted {
  hash: string;
  status: "pending";
}

export interface TxStatus {
  hash: string;
  status: "pending" | "success" | "failed";
  ledger?: number;
  error?: string;
  returnValue?: unknown;
  /** Added: once settled. */
  feeCharged?: Stroops;
  /** Added. */
  feePayer?: FeePayer;
  /** Added. */
  result?: { amountOut: Units | null };
}

// ------------------------------------------------------------------------------------------------ swap

export interface SwapQuoteRequest {
  sell: AssetId;
  buy: AssetId;
  amount: Units;
  slippageBps?: number;
}

export interface SwapRoute {
  venue: SwapVenue;
  amountOut: Units;
  path: string[];
  chainXdr?: string;
}

export interface QuoteRoute {
  venue: SwapVenue;
  amountOut: Units;
  minOut: Units;
  /** The route's rate for the amount against the spot rate of its own way, never another pool's, chain's or venue's:
   *  a Stellar DEX direct pair's best offer (its order book's or its liquidity pool's); else its own small trades (a thousandth, a hundredth or
   *  a tenth of the amount, each bringing 100 base units or more), the two smallest extrapolated to size zero along a
   *  constant-product curve, a pool's trade for the amount a second point when only one is usable. Null when unknown
   *  (too few of its own, no book, a trade of under 100 base units, or a route that beats its book): never refused,
   *  and the phone holds a swap whose impact is unknown to a 1.5 s confirm. */
  priceImpactBps: number | null;
  path: string[];
  best: boolean;
  /** Added: what the amount sold and the amount bought are worth in US dollars at the prices the app shows (mainnet
   *  reference prices, a launch coin through its quote asset); null where a price is unknown. */
  valueInUsd?: number | null;
  valueOutUsd?: number | null;
  /** Added: 1 − valueOut/valueIn, in basis points (negative for a gain); null where either value is unknown. On
   *  testnet it also holds the gap between testnet pools and mainnet prices, so it never drives a warning. */
  totalLossBps?: number | null;
  /** Added: about the most this route sells (base units) at a price impact under 5%, never more; null when the
   *  amount is already within it, or when it can't be read. */
  maxAmountAtImpact?: Units | null;
}

export interface SwapQuote {
  quoteId: string;
  sell: AssetId;
  buy: AssetId;
  amountIn: Units;
  slippageBps: number;
  /** Kept for older clients: `routes` carries every venue. */
  best: SwapRoute & { minOut: Units };
  alternatives: SwapRoute[];
  expiresAt: IsoTime;
  /** Added. */
  routes?: QuoteRoute[];
  /** Added: asset ids the user must enable first. */
  needsEnable?: AssetId[];
  /** Added. */
  starterSwap?: { eligible: boolean; reason: StarterSwapReason | null };
}

export interface SwapBuildRequest {
  quoteId: string;
  /** Added: one of the quote's routes; the best when absent. */
  venue?: SwapVenue;
  /** Added: the user's override (Settings, off by default) for a buy above the price-impact block; recorded on the
   *  plan's step. Without it such a buy is 422 `price_impact_too_high`. A sell is never refused. */
  acceptHighImpact?: boolean;
}

// ------------------------------------------------------------------------------------------------ limit orders (added)
// Native offers on the Stellar DEX (DyorHQ on Stellar, plan step 3). They cost no DyorHQ fee: the user pays the network
// fee and keeps one base reserve locked while an order is open. Classic assets only, by spec ("native" or CODE:ISSUER).

/** One open order, as Horizon keeps it: `amount` of `selling` left, at `price` of `buying` per `selling`. */
export interface LimitOrderView {
  offerId: string;
  selling: string;
  buying: string;
  amount: Units;
  /** The exact price fraction the network stores. */
  price: { n: number; d: number };
  /** The price as a decimal, up to 14 places, for display. */
  priceShown: string;
  /** What the rest of the order brings in at its price, rounded down (base units of `buying`). */
  receiveAtLeast: Units;
  /** Both assets are listed; an order made elsewhere may not be, and then the app offers only a cancel. */
  listed: boolean;
  updatedAt: IsoTime | null;
}

/** One trade of the account on the book. */
export interface OrderFillView {
  id: string;
  /** The user's own offer that traded; null for a trade the account took (crossing an offer). */
  offerId: string | null;
  sold: string;
  soldAmount: Units;
  bought: string;
  boughtAmount: Units;
  at: IsoTime;
}

/** GET /v1/orders. */
export interface OrdersView {
  orders: LimitOrderView[];
  fills: OrderFillView[];
  /** The most open orders the app places for one account. */
  maxOpenOrders: number;
  /** What each open order keeps locked, in stroops (one base reserve). */
  reserveStroops: Stroops;
}

/** POST /v1/orders/limit. `price` is a decimal: for side "sell", `buy` received per `sell`; for "buy", `sell` paid per
 *  `buy`. The answer is a plan (a trust step first when `buy` isn't enabled yet). */
export interface LimitOrderRequest {
  side: "sell" | "buy";
  sell: string;
  buy: string;
  amount: Units;
  price: string;
}

/** POST /v1/orders/cancel; POST /v1/orders/edit also carries a new `amount` (of the asset sold) and `price`. */
export interface LimitOrderChangeRequest {
  offerId: string;
  amount?: Units;
  price?: string;
}

// ------------------------------------------------------------------------------------------------ markets and assets (public)

export interface MarketRow {
  id: AssetId;
  kind: "registry" | "launch";
  contract: ContractAddress;
  classic: string | null;
  code: string;
  name: string;
  decimals: number;
  logo: string | null;
  /** A launch's image on DyorHQ's media storage. */
  image: string | null;
  verified: boolean;
  badges: Badge[];
  /** Added. On a look-alike (`badges` has "lookAlike"), the reserved ticker its code reads as, in upper case ("U5DC"
   *  reads as USDC): what its warning names. Absent on every other row, and when the reserved list no longer has it. */
  imitates?: string;
  note: string | null;
  priceUsd: Usd;
  /** Null while `isNew`. */
  change24h: Fraction | null;
  isNew: boolean;
  volume24hUsd: Usd;
  marketCapUsd: Usd;
  priceSource:
    | { kind: "reference"; market: string; at: IsoTime | null }
    | { kind: "curve" | "pool"; quote: string; quotePrice: QuotePrice; at: IsoTime | null };
  stale: boolean;
  launch: { phase: LaunchPhase; progress: Fraction; pair: ContractAddress | null } | null;
}

export interface Markets {
  asOf: IsoTime;
  pricing: Pricing;
  rows: MarketRow[];
}

export interface MarketDetail {
  row: MarketRow;
  about: { contract: ContractAddress; classic: string | null; issuer: AccountAddress | null; decimals: number; homeDomain: string | null };
}

export interface PriceHistory {
  id: AssetId;
  range: Period;
  intervalS: number;
  /** The provider ("Kraken"), or "curve+pool" for a launch. */
  source: string;
  complete: boolean;
  points: { t: IsoTime; usd: number }[];
}

export interface AssetResult {
  id: AssetId;
  kind: "registry" | "launch" | "classic" | "contract";
  code: string;
  name: string | null;
  contract: ContractAddress;
  classic: string | null;
  /** Added. The picture a launch wears for a logo: its image on DyorHQ's media storage, as its board and market rows
   *  carry it. null when it has none, and absent for every other kind. */
  image?: string | null;
  verified: boolean;
  /** Added. On a look-alike launch (`verified` false), the reserved ticker its code reads as, as MarketRow.imitates
   *  says it. */
  imitates?: string;
  held: boolean;
  /** Added. A launch's phase: until it graduates, it trades on its Launch page, never in Swap. */
  phase?: LaunchPhase;
  /** Added. A token found by its contract (kind "contract"): its own decimals(), read live. */
  decimals?: number;
  /** Added. A launch's creator. */
  creator?: AccountAddress;
  /** Added. A launch's launchpad: 1 (the retired v1 launchpad) or 2 (launchpad-v2). */
  generation?: 1 | 2;
  /** Added. A registry asset DyorHQ doesn't list (Blend's test USDC): ["testAsset"], as its market and holdings rows
   *  say it. */
  badges?: Badge[];
}

export interface AssetSearch {
  results: AssetResult[];
  /** Added. Public view: `held` is about `?address=`, or false without it. */
  view?: View;
}

/** GET /v1/prices: kept for older clients. */
export interface Prices {
  usd: Record<string, number>;
  reference: string;
  at: IsoTime;
}

// ------------------------------------------------------------------------------------------------ holdings and portfolio

export interface SpotHolding {
  id: AssetId;
  kind: "registry" | "classic";
  contract: ContractAddress;
  classic: string | null;
  code: string;
  name: string | null;
  decimals: number;
  balance: Units;
  enabled: boolean;
  verified: boolean;
  badges: Badge[];
  note: string | null;
  logo: string | null;
  priceUsd: Usd;
  valueUsd: Usd;
  change24h: Fraction | null;
}

export interface EarnPosition {
  pool: ContractAddress;
  asset: ContractAddress;
  code: string;
  supplied: Units;
  /** Older servers only. */
  bTokens?: Units;
  /** Added. */
  poolName?: string;
  /** Added: null in the public view (DyorHQ's history), as are `withdrawn` and `earned`. */
  deposited?: Units | null;
  /** Added. */
  withdrawn?: Units | null;
  /** Added. */
  earned?: Units | null;
  /** Added: false when deposits from before the server recorded them are missing, and in the public view. */
  earnedComplete?: boolean;
  /** Added. */
  supplyApy?: Fraction;
  /** Added. */
  valueUsd?: Usd;
}

export interface LaunchHolding {
  token: ContractAddress;
  symbol: string;
  name: string;
  image: string | null;
  balance: Units;
  priceUsd: Usd;
  valueUsd: Usd;
  change24h: Fraction | null;
  phase: LaunchPhase;
  progress: Fraction;
  /** Added. Its ticker reads as a reserved one, as its launch's row says (LaunchRow.lookAlike): anyone can send a launch
   *  token to any account, so a held coin can be a look-alike. */
  lookAlike?: boolean;
  /** Added. On a look-alike, the reserved ticker it reads as, as MarketRow.imitates says it. */
  imitates?: string;
  /** Null in the public view (DyorHQ's history), as is `pnlUsd`. */
  costBasisUsd: Usd;
  pnlUsd: Usd;
  /** The live balance couldn't be read; this is the indexed one. False in the public view, which reads only the
   *  indexed balances. */
  stale: boolean;
}

export interface Holdings {
  address: AccountAddress;
  exists: boolean;
  asOf: IsoTime;
  pricing: Pricing;
  xlm: XlmPosition | null;
  spot: SpotHolding[];
  earn: EarnPosition[];
  launch: LaunchHolding[];
  /** A part is null, and complete false, when it couldn't be read. */
  totals: { spot: Usd; earn: Usd; launch: Usd; total: Usd; complete: boolean };
  change24h: { usd: Usd; pct: Fraction | null; complete: boolean };
  parts: { spot: PartStatus; earn: PartStatus; launch: PartStatus };
  /** Added. */
  view?: View;
}

export interface Stats {
  volume: number;
  fees: number;
  pnl: number;
  claimedFees: number;
  trades: number;
  pnlComplete: boolean;
  /** Network fees the user paid in the section; never part of `fees`. */
  networkFeesXlm: Stroops;
  networkFeesUsd: Usd;
}

export interface PortfolioItem {
  /** A transaction hash or a transfer's id. */
  id: string;
  section: Section;
  kind: string;
  title: string;
  subtitle: string | null;
  at: IsoTime;
  usd: Usd;
  hash: string | null;
}

export interface Portfolio {
  period: Period;
  /** Null for all time. */
  since: IsoTime | null;
  asOf: IsoTime;
  pricing: Pricing;
  totals: Stats;
  sections: { spot: Stats; earn: Stats; launch: Stats; bridge: Stats };
  activity: PortfolioItem[];
  coverage: { from: IsoTime | null; note: string | null };
}

// ------------------------------------------------------------------------------------------------ launches

export interface LaunchRow {
  token: ContractAddress;
  creator: AccountAddress;
  quote: ContractAddress;
  name: string;
  symbol: string;
  uri: string;
  supply: Units;
  quoteReserve: Units;
  tokenReserve: Units;
  realQuote: Units;
  threshold: Units;
  progress: Fraction;
  completed: boolean;
  graduated: boolean;
  pair: ContractAddress | null;
  lastPrice: QuotePrice | null;
  /** All-time curve volume in the quote asset, base units. */
  volume: Units;
  trades: number;
  createdAt: IsoTime;
  // Added (DESIGN-stellar-parity §6.9):
  quoteCode?: string;
  image?: string | null;
  description?: string | null;
  links?: { website: string | null; x: string | null; telegram: string | null };
  burned?: Units;
  circulating?: Units;
  phase?: LaunchPhase;
  priceQuote?: QuotePrice;
  priceUsd?: Usd;
  change24h?: Fraction | null;
  isNew?: boolean;
  marketCapQuote?: QuotePrice;
  marketCapUsd?: Usd;
  volume24hQuote?: QuotePrice;
  volume24hUsd?: Usd;
  holders?: number;
  holdersComplete?: boolean;
  feeBps?: number;
  protocolShareBps?: number;
  creatorFeeBps?: number;
  poolFeeBps?: number | null;
  lookAlike?: boolean;
  graduatedAt?: IsoTime | null;
  lastTradeAt?: IsoTime | null;
  /** Added (contracts v2): the launchpad generation it was launched on, 1 (retired) or 2 (live). The app shows v1's
   *  launches as Retired. */
  generation?: 1 | 2;
}

export interface LaunchBoard {
  launches: LaunchRow[];
  /** Added. */
  nextCursor?: string | null;
  /** Added. */
  counts?: { explore: number; graduated: number };
  /** Added. */
  view?: View;
}

export interface LaunchTrade {
  trader: AccountAddress;
  side: "buy" | "sell";
  quoteAmount: Units;
  tokenAmount: Units;
  price: QuotePrice;
  txHash: string | null;
  ts: IsoTime;
  /** Added. */
  venue?: "curve" | "soroswap";
}

export interface Candle {
  t: IsoTime;
  o: QuotePrice;
  h: QuotePrice;
  l: QuotePrice;
  c: QuotePrice;
  v: Units;
}

export interface CreatorFees {
  unclaimed: Units;
  claimed: Units;
  quote: AssetId;
  unclaimedUsd: Usd;
  claimedUsd: Usd;
}

export interface LaunchDetail {
  launch: LaunchRow;
  /** Read live; null when the RPC didn't answer. */
  curve: {
    quoteReserve: Units;
    tokenReserve: Units;
    realQuote: Units;
    threshold: Units;
    creatorFees: Units;
    completed: boolean;
    graduated: boolean;
    pair: ContractAddress | null;
  } | null;
  /** Newest 50, curve and pool merged. */
  trades: LaunchTrade[];
  candles: Candle[];
  /** Added. */
  stats?: {
    volume24hQuote: QuotePrice;
    volume24hUsd: Usd;
    holders: number;
    holdersComplete: boolean;
    marketCapQuote: QuotePrice;
    marketCapUsd: Usd;
    priceQuote: QuotePrice;
    priceUsd: Usd;
    change24h: Fraction | null;
  };
  /** Added. */
  creatorFees?: CreatorFees;
  /** Added. Public view: `?address=`'s indexed balance with no cost basis or P&L, or null without `?address=`. */
  you?: { balance: Units; costBasisQuote: Units | null; pnlQuote: Units | null; isCreator: boolean } | null;
  /** Added. */
  economics?: { feeBps: number; protocolShareBps: number; creatorFeeBps: number; supply: Units; phantom: Units; threshold: Units };
  /** Added: at most 300. */
  pricePoints?: { t: IsoTime; price: QuotePrice }[];
  /** Added. */
  view?: View;
}

export interface TradeQuoteRequest {
  side: "buy" | "sell";
  amount: Units;
}

export interface TradeQuote {
  side: "buy" | "sell";
  /** Buy: what the curve takes from the amount (a full curve refunds the rest). */
  used?: Units;
  tokensOut?: Units;
  quoteOut?: Units;
  /** Every fee together. */
  fees: Units;
  snipeFee?: Units;
  /** Added. */
  baseFee?: Units;
  /** Added. */
  creatorFee?: Units;
  /** Added. */
  refund?: Units;
}

export interface LaunchMetadataRequest {
  name: string;
  symbol: string;
  description?: string;
  /** Must start with `<media base>uploads/<user>/`. */
  imageUrl?: string;
  website?: string;
  x?: string;
  telegram?: string;
}

export interface MetadataUri {
  uri: string;
}

export interface LaunchBuildRequest {
  action: "create" | "buy" | "sell" | "graduate" | "claim";
  token?: ContractAddress;
  quote?: AssetId;
  name?: string;
  symbol?: string;
  uri?: string;
  creatorFeeBps?: number;
  amount?: Units;
  minOut?: Units;
}

export interface Economics {
  launchpad: {
    contract: ContractAddress;
    launchesEnabled: boolean;
    supply: Units;
    feeBps: number;
    protocolShareBps: number;
    maxCreatorFeeBps: number;
    /** Early-buy tax in bps by ledger offset from the launch ledger. */
    snipeSchedule: number[];
    quotes: { asset: AssetId; contract: ContractAddress; phantom: Units; threshold: Units; enabled: boolean }[];
  } | null;
}

export interface MyLaunchpad {
  held: {
    token: ContractAddress;
    balance: Units;
    valueUsd: Usd;
    costBasisQuote: Units | null;
    pnlQuote: Units | null;
    pnlUsd: Usd;
    onCurve: boolean;
    launch: LaunchRow;
  }[];
  created: { launch: LaunchRow; creatorFees: CreatorFees }[];
  fees: { byQuote: { quote: AssetId; received: Units; claimable: Units; receivedUsd: Usd; claimableUsd: Usd }[] };
  activity: ActivityItem[];
}

// ------------------------------------------------------------------------------------------------ media

export interface UploadRequest {
  contentType: "image/jpeg" | "image/png" | "image/webp" | "image/gif" | "video/mp4" | "video/quicktime";
  bytes: number;
}

export interface UploadTicket {
  /** A one-time signed URL: PUT the file there. */
  uploadUrl: string;
  publicUrl: string;
  path: string;
}

// ------------------------------------------------------------------------------------------------ contracts v2

// Launchpad v2's own routes (DESIGN-stellar-contracts-v2 §20). The live reads' shapes are their module's
// (launchpad_v2.ts). Each body carries generation 2.
export type { LaunchPreviewV2, LaunchStateV2, LaunchV2BuildInput };

/** A file's bytes, not JSON: what an upload to the local media stand-in sends, with the ticket's content type, and what
 *  a read of it answers, with the content type it was stored with. Local stack only (testnet, LITE_LOCAL_STORAGE_DIR);
 *  it stands in for Supabase Storage, and its URLs are the ones `UploadTicket` hands out there. */
export type MediaBytes = Uint8Array;

// ------------------------------------------------------------------------------------------------ earn

export interface EarnMarket {
  pool: ContractAddress;
  poolName: string;
  asset: ContractAddress;
  code: string;
  decimals: number;
  supplyApy: Fraction;
  borrowApy: Fraction;
  utilization: Fraction;
  totalSupplied: number;
  note?: string;
  /** Added. */
  totalSuppliedUsd?: Usd;
  /** Added: supplied less borrowed. */
  freeLiquidityUsd?: Usd;
  /** Added. */
  priceUsd?: Usd;
  /** Added: Blend's pool status 0–1 active, 2–3 on ice, 4–5 and setup frozen. */
  poolStatus?: "active" | "on_ice" | "frozen";
}

export interface EarnMarkets {
  markets: EarnMarket[];
  note: string | null;
}

export interface EarnPositions {
  positions: EarnPosition[];
  /** Added. */
  view?: View;
}

export interface EarnHistory {
  points: { t: IsoTime; supplyApy: Fraction; utilization: Fraction }[];
}

export interface EarnBuildRequest {
  action: "deposit" | "withdraw";
  pool: ContractAddress;
  asset: ContractAddress;
  /** With `all`, the least the user accepts: what their screen showed. */
  amount: Units;
  /** A withdrawal of the whole position, with whatever it earns until the transaction lands: nothing stays behind. */
  all?: boolean;
}

// ------------------------------------------------------------------------------------------------ activity

export interface ActivityItem {
  /** `cash`: a cash transfer from before decision 7, listed under a neutral title. `chain`: a payment on the ledger
   *  that DyorHQ didn't make (a deposit from another wallet), from Horizon (activity_chain.ts). */
  type: "tx" | "bridge" | "cash" | "chain";
  id: string;
  kind: string;
  /** The server's English words; the phone words known kinds itself. */
  summary: string;
  status: string;
  at: IsoTime;
  /** Bridge: base units of the sending side's USDC; cash: the amount as its provider wrote it. */
  amount?: string | null;
  display?: Record<string, DisplayValue> | null;
  /** Added. */
  section?: Section;
  /** Added. */
  hash?: string | null;
  /** Added. */
  feeCharged?: Stroops | null;
  /** Added. */
  feePayer?: FeePayer | null;
  /** Added. */
  result?: { amountOut: Units | null } | null;
  /** Added: a dispersal's recipients and what each received (`disperse`), as its plan step's intent lists them. */
  payouts?: Payout[] | null;
  /** Added. */
  ref?: { token?: ContractAddress; market?: string } | null;
  /** Added. */
  symbol?: string | null;
  /** Added. */
  name?: string | null;
  /** Added. */
  title?: string | null;
  /** Added. */
  subtitle?: string | null;
  /** Added. */
  usd?: Usd;
}

export interface Activity {
  items: ActivityItem[];
  /** Added: the next page's `?cursor=`, or null after the last page. */
  next?: string | null;
  /** Added, with `?onchain=1`: whether the account's payments on the ledger were read ("failed": the items are
   *  DyorHQ's alone, and the list may miss some). */
  onchain?: "read" | "failed";
}

// ------------------------------------------------------------------------------------------------ profiles

/** A public @handle: 3 to 20 of a-z, 0-9 and _ (at least one letter or digit), stored lower case. Unique by how it
 *  reads (0 as O, 1 and L as I, 5 as S, 8 as B, underscores ignored; docs/API-lite.md §18). */
export type Handle = string;

/** GET and POST /v1/profile: the session's own profile. Nulls where nothing is set; a profile never saved answers the
 *  same, with `hidden` false. */
export interface OwnProfile {
  address: AccountAddress;
  handle: Handle | null;
  /** The photo's public URL (lite-media), only ever an upload that passed its check. */
  avatarUrl: string | null;
  /** Hidden by DyorHQ: the profile is left out of every public read but the owner's own. */
  hidden: boolean;
  /** When the handle may next be set, changed or cleared (a day after it was last set, changed, cleared or deleted with
   *  the profile), or null when it may be now (always so for an account that never had a handle). */
  handleChangeableAt: IsoTime | null;
}

/** POST /v1/profile's body. A field left out stays as it is; null clears it. `avatarUrl` is the `publicUrl` of one of
 *  the user's own uploads (POST /v1/media/upload-url): a JPEG, PNG or WebP. */
export interface ProfileUpdate {
  handle?: Handle | null;
  avatarUrl?: string | null;
}

/** One account's public profile. */
export interface PublicProfile {
  address: AccountAddress;
  handle: Handle | null;
  avatarUrl: string | null;
}

/** GET /v1/profiles: the profiles of the accounts named that have one to show; an account left out shows its short
 *  address. */
export interface PublicProfiles {
  profiles: PublicProfile[];
}

/** Why a handle can't be had: its own (format, reserved, blocked: 400 bad_handle) or another account's (taken, held:
 *  409 handle_taken). */
export type HandleUnavailable = "format" | "reserved" | "blocked" | "taken" | "held";

/** GET /v1/handle/:handle/available. */
export interface HandleAvailability {
  available: boolean;
  /** Set when `available` is false. */
  reason?: HandleUnavailable;
}

export type ReportReason = "spam" | "impersonation" | "offensive" | "other";

/** POST /v1/reports' body: the account reported, why, and an optional note of at most 200 characters. */
export interface ReportRequest {
  address: AccountAddress;
  reason: ReportReason;
  note?: string | null;
}

/** POST /v1/blocks' body. */
export interface BlockRequest {
  address: AccountAddress;
}

/** GET /v1/blocks: the accounts the session's account has blocked, the latest first (at most 1,000). */
export interface Blocks {
  blocked: AccountAddress[];
}

// ------------------------------------------------------------------------------------------------ routes

/** Who may call a route (docs/API-lite.md §0; DESIGN-stellar-parity §6.0 and §6.18).
 *  - "public": no token, nothing about any account; cacheable (`Cache-Control: public, max-age=30`). An
 *    `Authorization` header is ignored, never refused: the phone still sends its token to `prices`, `economics`,
 *    `earn/markets` and `earn/history` while the server before WP-13, WP-14 and WP-15 asks for one there.
 *  - "viewer": a session is optional. With a valid Bearer token, the owner view of its account (`view: "owner"`). With
 *    no `Authorization` header, the public view of `?address=G…` (`view: "public"`): on-chain facts only, every
 *    DyorHQ-history field null, cacheable for 15 s. A route about an account answers 400 `address_required` without
 *    either. A token that is present but invalid or expired gets 401, so the phone renews instead of getting less.
 *  - "session": a valid Bearer token: DyorHQ's history and every write or plan.
 *  - "upload": the local media stand-in's upload, public but for the signed token in its own path. */
export type AuthClass = "public" | "viewer" | "session" | "upload";

/** A viewer route's public view: the account it shows. */
type ViewerQuery = { address?: AccountAddress };

/** Every route: its auth class, query, body and answer. */
export interface Routes {
  "POST /v1/auth/challenge": { auth: "public"; body: ChallengeRequest; response: AuthChallenge };
  "POST /v1/auth/verify": { auth: "public"; body: VerifyRequest; response: AuthResult };
  "POST /v1/auth/refresh": { auth: "public"; body: RefreshRequest; response: AuthResult };
  /** 204, no body. */
  "POST /v1/auth/signout": { auth: "public"; body: SignoutRequest; response: void };
  "GET /v1/config": { auth: "public"; response: LiteConfig };
  "GET /v1/fees": { auth: "public"; response: Fees };
  "GET /v1/markets": { auth: "public"; response: Markets };
  "GET /v1/markets/:id": { auth: "public"; response: MarketDetail };
  "GET /v1/markets/:id/history": { auth: "public"; query: { range: Period }; response: PriceHistory };
  "GET /v1/assets": { auth: "viewer"; query: { q: string } & ViewerQuery; response: AssetSearch };
  "GET /v1/prices": { auth: "public"; response: Prices };
  "GET /v1/account": { auth: "viewer"; query: ViewerQuery; response: AccountView };
  "POST /v1/account/activate": { auth: "session"; response: ActivationResult };
  "POST /v1/account/trust": { auth: "session"; body: TrustRequest; response: PlanView };
  "POST /v1/account/faucet": { auth: "session"; response: FaucetResult };
  "GET /v1/recipient/:address": { auth: "session"; query: { asset: AssetId }; response: Recipient };
  "POST /v1/send": { auth: "session"; body: SendRequest; response: PlanView };
  "POST /v1/disperse/check": { auth: "session"; body: DisperseCheckRequest; response: DisperseCheck };
  "POST /v1/disperse": { auth: "session"; body: DisperseRequest; response: PlanView };
  "GET /v1/holdings": { auth: "viewer"; query: ViewerQuery; response: Holdings };
  "GET /v1/portfolio": { auth: "session"; query: { period: Period }; response: Portfolio };
  "POST /v1/plans/:plan/steps/:step/build": { auth: "session"; response: PlanView };
  "POST /v1/tx/submit": { auth: "session"; body: SubmitRequest; response: Submitted };
  "GET /v1/tx/:hash": { auth: "session"; response: TxStatus };
  "POST /v1/swap/quote": { auth: "session"; body: SwapQuoteRequest; response: SwapQuote };
  "POST /v1/swap/build": { auth: "session"; body: SwapBuildRequest; response: PlanView };
  "GET /v1/orders": { auth: "session"; response: OrdersView };
  "POST /v1/orders/limit": { auth: "session"; body: LimitOrderRequest; response: PlanView };
  "POST /v1/orders/cancel": { auth: "session"; body: LimitOrderChangeRequest; response: PlanView };
  "POST /v1/orders/edit": { auth: "session"; body: LimitOrderChangeRequest; response: PlanView };
  "GET /v1/earn/markets": { auth: "public"; response: EarnMarkets };
  "GET /v1/earn/positions": { auth: "viewer"; query: ViewerQuery; response: EarnPositions };
  "GET /v1/earn/history": { auth: "public"; query: { pool: ContractAddress; asset: ContractAddress; range: "week" | "month" }; response: EarnHistory };
  "POST /v1/earn/build": { auth: "session"; body: EarnBuildRequest; response: PlanView };
  "GET /v1/launches": {
    auth: "viewer";
    query: {
      section?: "explore" | "graduated";
      sort?: "newest" | "market_cap" | "near_graduation" | "new" | "hot" | "graduated";
      q?: string;
      limit?: number;
      cursor?: string;
    } & ViewerQuery;
    response: LaunchBoard;
  };
  "GET /v1/launches/:token": { auth: "viewer"; query: { candles?: "1m" | "5m" | "1h" | "1d" } & ViewerQuery; response: LaunchDetail };
  "POST /v1/launches/:token/quote": { auth: "session"; body: TradeQuoteRequest; response: TradeQuote };
  "POST /v1/launches/metadata": { auth: "session"; body: LaunchMetadataRequest; response: MetadataUri };
  "POST /v1/launches/build": { auth: "session"; body: LaunchBuildRequest; response: PlanView };
  "GET /v1/economics": { auth: "public"; response: Economics };
  "GET /v1/launchpad/me": { auth: "session"; response: MyLaunchpad };
  "POST /v1/media/upload-url": { auth: "session"; body: UploadRequest; response: UploadTicket };
  /** The local media stand-in. The token is the object's path and expiry (10 minutes), signed with HMAC-SHA256 under
   *  LITE_JWT_SECRET; a path takes one upload. 204, no body. */
  "PUT /v1/local-media/upload/:token": { auth: "upload"; body: MediaBytes; response: void };
  /** `<folder>/<owner>/<file>`: `uploads/G…/<uuid>.<ext>`, or a metadata JSON under `launches/`. */
  "GET /v1/local-media/lite-media/:folder/:owner/:file": { auth: "public"; response: MediaBytes };
  /** Contracts v2: the terms a launch binds now, its 10 XLM fee, the Create screen's Max and any XLM shortfall. */
  "POST /v1/launches/preview": { auth: "session"; body: Partial<LaunchV2BuildInput>; response: LaunchPreviewV2 };
  /** Contracts v2: a launch's live status, recipient, creator fees and holder rewards; `you` is the viewer's. */
  "GET /v1/launches/:token/state": { auth: "viewer"; query: ViewerQuery; response: LaunchStateV2 };
  "GET /v1/activity": {
    auth: "session";
    query: { section?: Section; kind?: string; period?: Period; market?: string; limit?: number };
    response: Activity;
  };
  "GET /v1/profile": { auth: "session"; response: OwnProfile };
  "POST /v1/profile": { auth: "session"; body: ProfileUpdate; response: OwnProfile };
  /** 204, no body: the profile, its photo, the reports the account made and its blocks. Its handle stays held 14 days
   *  for the account, which sets no new one within a day; a hidden profile stays hidden. */
  "DELETE /v1/profile": { auth: "session"; response: void };
  /** At most 50 distinct G… addresses, comma-separated. A token is optional: with one, the accounts its account blocked
   *  are left out, and the answer is no-store. */
  "GET /v1/profiles": { auth: "viewer"; query: { addresses: string }; response: PublicProfiles };
  "GET /v1/handle/:handle/available": { auth: "public"; response: HandleAvailability };
  /** 204, no body. */
  "POST /v1/reports": { auth: "session"; body: ReportRequest; response: void };
  "GET /v1/blocks": { auth: "session"; response: Blocks };
  /** 204, no body. */
  "POST /v1/blocks": { auth: "session"; body: BlockRequest; response: void };
  /** 204, no body. */
  "DELETE /v1/blocks/:address": { auth: "session"; response: void };
}

export type RouteKey = keyof Routes;
export type ResponseOf<K extends RouteKey> = Routes[K]["response"];
/** The routes of one auth class. */
export type RoutesOf<A extends AuthClass> = { [K in RouteKey]: Routes[K]["auth"] extends A ? K : never }[RouteKey];
/** The routes that take no token at all. */
export type PublicRoute = RoutesOf<"public">;
/** The routes a session is optional for. */
export type ViewerRoute = RoutesOf<"viewer">;
export type SessionRoute = RoutesOf<"session">;

// The classes, route for route, as DESIGN-stellar-parity §6.0 and §6.18 draw them: a route moved into or out of the
// public or the viewer class fails `deno check` here. Every other route but the upload is a session route.
type Same<A, B> = [A] extends [B] ? ([B] extends [A] ? true : false) : false;
type Holds<T extends true> = T;
export type PublicClassIsExact = Holds<
  Same<
    PublicRoute,
    | "POST /v1/auth/challenge"
    | "POST /v1/auth/verify"
    | "POST /v1/auth/refresh"
    | "POST /v1/auth/signout"
    | "GET /v1/config"
    | "GET /v1/fees"
    | "GET /v1/markets"
    | "GET /v1/markets/:id"
    | "GET /v1/markets/:id/history"
    | "GET /v1/prices"
    | "GET /v1/economics"
    | "GET /v1/earn/markets"
    | "GET /v1/earn/history"
    | "GET /v1/local-media/lite-media/:folder/:owner/:file"
    | "GET /v1/handle/:handle/available"
  >
>;
export type ViewerClassIsExact = Holds<
  Same<
    ViewerRoute,
    | "GET /v1/account"
    | "GET /v1/holdings"
    | "GET /v1/earn/positions"
    | "GET /v1/launches"
    | "GET /v1/launches/:token"
    | "GET /v1/assets"
    | "GET /v1/launches/:token/state"
    | "GET /v1/profiles"
  >
>;
export type UploadClassIsExact = Holds<Same<RoutesOf<"upload">, "PUT /v1/local-media/upload/:token">>;
