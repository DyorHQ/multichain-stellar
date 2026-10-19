// The Lite API's wire contract, as types: every request and response body of docs/API-lite.md. The phone decodes the
// same shapes (ios/Packages/StellarKit/Sources/LiteClient/Models*.swift), and backend/tests/fixtures/api/ holds an
// example of each. Types only: a route module annotates what it answers with these, so the compiler holds the server
// to the contract. A field marked "added" is new in the parity API: the phone also decodes payloads without it.
// `Routes` gives every route its auth class (public, viewer or session: docs/API-lite.md §0), checked at the end.
import type { LaunchPreviewV2, LaunchStateV2, LaunchV2BuildInput } from "./launchpad_v2.ts";
import type { MomentsV2Durations, MomentV2State, MomentV2Status, MomentV2Vesting } from "./moments_v2.ts";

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
export type Section = "spot" | "earn" | "launch" | "moments" | "bridge" | "cash" | "account";
export type FeePayer = "user" | "sponsor" | "external";
export type SponsorReason = "setup" | "starter_swap";
/** `rescued`: a v2 launch in refund mode (DESIGN-stellar-contracts-v2 §5.1, O2). */
export type LaunchPhase = "curve" | "completed" | "graduated" | "rescued";
export type MomentState = "collecting" | "sold_out" | "closed";
export type PartStatus = "ok" | "failed";
export type SwapVenue = "sdex" | "soroswap" | "aquarius";
export type BridgeDirection = "monad_to_stellar" | "stellar_to_monad";
/** A row's badges: a DyorHQ launch, a trustline outside the registry, a ticker that imitates another (never listed),
 *  a test-only asset (Blend's test USDC). */
/** "moment": a v2 Moment's coin (added). */
export type Badge = "launch" | "moment" | "unverified" | "lookAlike" | "testAsset";
/** Why a quote isn't the sponsored starter swap: the network doesn't sponsor (testnet), the swap doesn't buy XLM or
 *  doesn't sell a registry asset, the account already has XLM to spend, the output is too small, or the one starter
 *  swap is used. */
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
  | "blend_submit_deposit"
  | "blend_submit_withdraw"
  | "launch_create"
  | "launch_buy"
  | "launch_sell"
  | "launch_graduate"
  | "launch_claim"
  | "moment_publish"
  | "moment_collect"
  | "token_approve"
  | "cctp_burn"
  // added: contracts v2 (DESIGN-stellar-contracts-v2 §20.3), each v2 step by its own kind (launchpad_v2.ts
  // LAUNCH_V2_STEPS, moments_v2.ts SPEC_KINDS), so its fees are learned apart from v1's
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
  | "launch_v2_recipient_execute"
  | "moment_v2_publish"
  | "moment_v2_collect"
  | "moment_v2_claim"
  | "moment_v2_claim_all"
  | "moment_v2_withdraw"
  | "moment_v2_graduate"
  | "moment_v2_expire";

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
  // swap, earn, launches, moments, media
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
  | "bad_title"
  | "bad_media"
  | "bad_moment"
  | "bad_quantity"
  | "bad_editions"
  | "bad_window"
  | "bad_type"
  | "not_deployed"
  | "storage_unavailable"
  | "storage_error"
  // bridge
  | "bad_direction"
  | "bad_hash"
  | "bad_spender"
  | "needs_usdc"
  | "mainnet_route"
  | "bridge_quote_failed"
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
  | "upload_budget"
  | "bridge_relay_limit"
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
  | "moment.closed"
  | "moment.sold_out"
  | "moment.price_too_low"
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
  /** `moment.price_too_low`: the lowest price, in base units of the quote, and the quote's code. */
  minPrice?: Units;
  quoteCode?: string;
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
 *  or revoked) or `refresh_reused` (already used: its whole family is revoked). */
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
  payer: "user";
  maxFee: Stroops;
  maxInclusionPerOp: Stroops;
  starterInnerFeeMax: Stroops;
  starterSwap: boolean;
  fundingFloor: Stroops;
}

export interface Limits {
  momentMaxEditions: number;
  /** [shortest, longest] collect window, seconds. */
  momentWindowSecs: [number, number];
  collectMax: number;
  /** [least, most] UTF-8 bytes. */
  launchName: [number, number];
  /** [least, most] characters. */
  launchSymbol: [number, number];
  uriMax: number;
  uploadBytes: number;
}

export interface LiteConfig {
  network: NetworkName;
  passphrase: string;
  rpcUrl: string;
  horizonUrl: string;
  activation: "friendbot" | "sponsored";
  sponsor: AccountAddress;
  assets: AssetInfo[];
  contracts: {
    launchpad: ContractAddress | null;
    moments: ContractAddress | null;
    soroswapRouter: ContractAddress;
    soroswapFactory: ContractAddress;
    aquariusRouter: ContractAddress | null;
    blendPools: { id: ContractAddress; name: string }[];
    cctp: { tokenMessengerMinter: ContractAddress; messageTransmitter: ContractAddress; forwarder: ContractAddress; domain: number } | null;
  };
  /** Contract ids by role; the phone's pins win. */
  allowlist: Record<string, ContractAddress[]>;
  bridge: { routes: ("cctp" | "oneclick")[]; monad: { chainId: number; usdc: string } | null };
  flags: { enabled: boolean; maintenance?: boolean };
  minBuild: number;
  /** Added. */
  deployment?: { id: string; launchpad: ContractAddress | null; moments: ContractAddress | null };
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
  /** Added; "moment" (added): a v2 Moment's coin. */
  kind?: "native" | "classic" | "sac" | "launch" | "moment";
  /** Added. False for an asset DyorHQ doesn't list, and for a launch's or a Moment's coin whose ticker reads as a
   *  reserved one (a look-alike). */
  verified?: boolean;
  /** Added. */
  logo?: string | null;
  /** Added. On a look-alike launch's or Moment's coin, the reserved ticker it reads as, as MarketRow.imitates says it. */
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
  /** Added: the destination the user confirmed (G…, C…, or for bridge_out the Monad address as 0x-hex). */
  to?: string;
  /** Added: the memo the user confirmed. */
  memo?: { type: "text" | "id" | "hash"; value: string };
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
  /** Added: a built step's tx.fee; an unbuilt step's ceiling for its kind. */
  maxFee?: Stroops;
  /** Added. */
  feePayer?: "user" | "sponsor";
  /** Added: only when feePayer is "sponsor". */
  sponsorReason?: SponsorReason | null;
  /** Added: new base reserves the step holds back. */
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
  priceImpactBps: number | null;
  path: string[];
  best: boolean;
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
}

// ------------------------------------------------------------------------------------------------ markets and assets (public)

export interface MarketRow {
  id: AssetId;
  /** "moment" (added): a v2 Moment's coin, priced from its Soroswap pool once the Moment graduated. */
  kind: "registry" | "launch" | "moment";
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
    | { kind: "curve" | "pool"; quote: string; quotePrice: QuotePrice; at: IsoTime | null }
    /** Added: no market yet (a Moment's coin before its graduation, or its pool unread). */
    | { kind: "none"; at: null };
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
  /** Added: a Moment coin's Moment (`row.kind` "moment"); absent for every other asset. */
  moment?: MomentRowV2;
}

export interface PriceHistory {
  id: AssetId;
  range: Period;
  intervalS: number;
  /** The provider ("Kraken"), "curve+pool" for a launch, or "pool" for a Moment's coin. */
  source: string;
  complete: boolean;
  points: { t: IsoTime; usd: number }[];
}

export interface AssetResult {
  id: AssetId;
  /** "moment" (added): a graduated v2 Moment's coin. */
  kind: "registry" | "launch" | "moment" | "classic" | "contract";
  code: string;
  name: string | null;
  contract: ContractAddress;
  classic: string | null;
  /** Added. The picture a launch or a Moment's coin wears for a logo: a launch's image on DyorHQ's media storage, as its
   *  board and market rows carry it; a Moment's coin's, its Moment's (the photo, or the video's poster), as its Moment's
   *  page shows it. null when it has none, and absent for every other kind. */
  image?: string | null;
  verified: boolean;
  /** Added. On a look-alike launch or Moment's coin (`verified` false), the reserved ticker its code reads as, as
   *  MarketRow.imitates says it. */
  imitates?: string;
  held: boolean;
  /** Added. A launch's phase: until it graduates, it trades on its Launch page, never in Swap. */
  phase?: LaunchPhase;
  /** Added. A Moment coin's Moment, by its NFT's address. */
  nft?: ContractAddress;
  /** Added. A token found by its contract (kind "contract"): its own decimals(), read live; a Moment's coin: 7. */
  decimals?: number;
  /** Added. A launch's creator, or a Moment coin's: its Moment's. */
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

export interface Edition {
  tokenId: number;
  momentId: number;
  title: string | null;
  mediaUrl: string | null;
  /** Added. */
  posterUrl?: string | null;
  /** Added. */
  mediaType?: "image" | "video" | null;
  /** Added. */
  contract?: ContractAddress;
}

/** A v2 Moment the account has a stake in (§6.5): editions of it, its coin in the wallet, or coins it is owed as a
 *  collector or, for its own Moment, as its creator. Its coins are counted here only, never in `spot` or `launch`. */
export interface MomentHolding {
  /** The Moment's NFT contract: its id. */
  nft: ContractAddress;
  /** DyorHQ's display number, in publish order. */
  number: number | null;
  /** From DyorHQ's metadata, else the NFT's name. */
  title: string;
  /** The coin's ticker (the NFT's symbol). */
  symbol: string;
  /** Added. Its ticker reads as a reserved one, as its coin's market row says (`badges` has "lookAlike"): the Moments
   *  contract takes any ticker, so a held coin can be a look-alike. */
  lookAlike?: boolean;
  /** Added. On a look-alike, the reserved ticker it reads as, as MarketRow.imitates says it. */
  imitates?: string;
  /** The photo, or the video's cover frame. */
  image: string | null;
  mediaType: "image" | "video" | null;
  state: MomentV2State;
  /** How far it got to its threshold, 0 to 1. */
  progress: Fraction;
  /** The editions it holds: the NFT's token ids. */
  editions: number[];
  /** Its coin and Soroswap pool, once graduated; null before. */
  coin: ContractAddress | null;
  pool: ContractAddress | null;
  /** Coins in the account (coin base units): the owner's read live, the public view's indexed. */
  balance: Units;
  /** Coins promised and not claimed yet (vesting or claimable), as a collector and as the creator; 0 once expired. Read
   *  with `balance` (the public view's less any claim the coin's index holds before the Moments' index does), so a
   *  claim's coins are counted once. */
  owed: Units;
  /** USD per coin at the pool's price; null before graduation, or when the pool couldn't be read. */
  priceUsd: Usd;
  /** The coin's 24-hour change in USD, against the price the indexer recorded from its pool a day before (as its coin
   *  page's, GET /v1/markets/:coin); null without a price, in its first day after graduation, or with none recorded. */
  change24h: Fraction | null;
  /** (balance + owed) × priceUsd: what Home counts it at, as Monad counts a Moment's coins; null without a price. */
  valueUsd: Usd;
  /** The live balance couldn't be read; this is the indexed one. False in the public view. */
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
  /** `editions`: every edition held, the retired v1 Moments' and v2's (whose `momentId` is the display number and
   *  `contract` the Moment's NFT). `holdings` (added): the v2 Moments the account has a stake in, with their coins. */
  moments: { count: number; editions: Edition[]; holdings?: MomentHolding[] };
  /** A part is null, and complete false, when it couldn't be read. Moments are their coins' value (`holdings`). */
  totals: { spot: Usd; earn: Usd; launch: Usd; moments: Usd; total: Usd; complete: boolean };
  change24h: { usd: Usd; pct: Fraction | null; complete: boolean };
  parts: { spot: PartStatus; earn: PartStatus; launch: PartStatus; moments: PartStatus };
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
  sections: { spot: Stats; earn: Stats; launch: Stats; moments: Stats; bridge: Stats };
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
  moments: {
    contract: ContractAddress;
    platformBps: number;
    royaltyBps: number;
    publishingEnabled: boolean;
    /** Shown in the publish review only. */
    treasury: AccountAddress;
    maxPerCollect: number;
    maxEditions: number;
    quotes: { asset: AssetId; minPrice: Units; enabled: boolean }[];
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

// ------------------------------------------------------------------------------------------------ moments and media

export interface MomentRow {
  id: number;
  creator: AccountAddress;
  uri: string;
  title: string | null;
  mediaUrl: string | null;
  price: Units;
  quote: ContractAddress;
  /** 0 is an open edition. */
  maxEditions: number;
  minted: number;
  deadline: IsoTime;
  open: boolean;
  createdAt: IsoTime;
  // Added (DESIGN-stellar-parity §6.9):
  description?: string | null;
  place?: string | null;
  /** "2026-10-14". */
  takenOn?: string | null;
  mediaType?: "image" | "video";
  posterUrl?: string | null;
  quoteCode?: string;
  priceUsd?: Usd;
  collects?: number;
  collectors?: number;
  state?: MomentState;
  platformBps?: number;
  royaltyBps?: number;
  publishedAt?: IsoTime;
}

export interface MomentFeed {
  moments: MomentRow[];
  /** Added. */
  view?: View;
}

export interface MomentDetail {
  moment: MomentRow;
  collectors: { collector: AccountAddress; quantity: number; firstTokenId: number; ts: IsoTime }[];
  /** Added. */
  collectorsSummary?: { count: number; largest: { address: AccountAddress; editions: number } | null };
  /** Added. Public view: `spent` is null (DyorHQ's history), and `you` is null without `?address=`. */
  you?: { editions: number[]; spent: Units | null } | null;
  /** Added: base units of the Moment's quote asset. */
  creatorEarned?: Units;
  /** Added. */
  view?: View;
}

export interface OwnedEditions {
  editions: Edition[];
  /** Added. */
  view?: View;
}

export interface MyMoments {
  created: (MomentRow & { proceeds: Units; proceedsUsd: Usd })[];
  collected: { tokenId: number; momentId: number; contract: ContractAddress; moment: MomentRow }[];
  totals: { editions: number; moments: number; spentByQuote: Record<AssetId, Units>; earnedByQuote: Record<AssetId, Units> };
}

export interface MomentMetadataRequest {
  title: string;
  description?: string;
  mediaUrl: string;
  mediaType: "image" | "video";
  /** Added: required for a video. */
  posterUrl?: string;
  /** Added. */
  place?: string;
  /** Added: "2026-10-14". */
  takenOn?: string;
}

export interface MomentMetadata {
  uri: string;
  /** Added: the photo, or the video's poster. */
  posterUrl?: string;
}

export type MomentBuildRequest =
  | { action: "publish"; uri: string; price: Units; quote: AssetId; maxEditions: number; windowSecs: number }
  | { action: "collect"; momentId: number; quantity: number };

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

// Launchpad v2's and Moments v2's own routes (DESIGN-stellar-contracts-v2 §20). The live reads' shapes are their
// modules' (launchpad_v2.ts, moments_v2.ts); the indexed v2 Moments reads' are below (moments_v2_feed.ts). Each body
// carries generation 2.
export type { LaunchPreviewV2, LaunchStateV2, LaunchV2BuildInput, MomentsV2Durations, MomentV2State, MomentV2Status, MomentV2Vesting };

/** A v2 Moment as the indexer recorded it: its NFT contract is its id. v1's MomentRow fields where they mean the same;
 *  price, threshold, reserve and gross in USDC base units. */
export interface MomentRowV2 {
  generation: 2;
  /** The Moment's NFT contract: its id. */
  nft: ContractAddress;
  /** DyorHQ's display number, in publish order. */
  number: number | null;
  creator: AccountAddress;
  uri: string;
  /** The NFT's and its coin's name and ticker, on chain. */
  name: string;
  symbol: string;
  /** From DyorHQ's metadata, as v1's feed gives them; null without it. */
  title: string | null;
  description: string | null;
  place: string | null;
  /** "2026-10-14". */
  takenOn: string | null;
  mediaUrl: string | null;
  mediaType: "image" | "video" | null;
  /** The photo, or the video's cover frame. */
  posterUrl: string | null;
  /** Per edition. */
  price: Units;
  /** USDC's contract, the only quote of v2 Moments. */
  quote: ContractAddress;
  quoteCode: string;
  priceUsd: Usd;
  /** The reserve that completes it. */
  threshold: Units;
  /** USDC collected so far, the gross of every collect. */
  totalGross: Units;
  /** What its reserve holds now: 0 once graduated or expired. */
  reserve: Units;
  /** How far it got to its threshold, 0 to 1: 1 once it completed. */
  progress: Fraction;
  /** Editions minted; v2 Moments have no edition cap. */
  minted: number;
  collects: number;
  collectors: number;
  /** The creator's coins, in bps of the coin's supply. */
  creatorAllocBps: number;
  platformBps: number | null;
  royaltyBps: number | null;
  deadline: IsoTime;
  state: MomentV2State;
  /** Collecting, before its deadline. */
  open: boolean;
  /** Its coin and Soroswap pool, once graduated; null before. */
  coin: ContractAddress | null;
  pool: ContractAddress | null;
  /** The durations its terms bound, in seconds. */
  durations: MomentsV2Durations;
  publishedAt: IsoTime;
  completedAt: IsoTime | null;
  graduatedAt: IsoTime | null;
  expiredAt: IsoTime | null;
  /** Added: a graduated Moment's coin's FDV in USD, its whole supply at its pool's latest price the indexer read (the
   *  board card's FDV, as Monad's); absent before graduation and until the indexer has read the pool, null without
   *  USDC's reference price. */
  fdvUsd?: Usd;
}

export interface MomentFeedV2 {
  moments: MomentRowV2[];
  nextCursor: string | null;
  view: View;
}

export interface MomentDetailV2 {
  moment: MomentRowV2;
  /** The newest 50 collects. */
  collectors: { collector: AccountAddress; quantity: number; firstTokenId: number; ts: IsoTime }[];
  collectorsSummary: { count: number; largest: { address: AccountAddress; editions: number } | null };
  /** The viewer's account: the editions it holds, the coins it was promised as a collector (coin base units) and has
   *  claimed, and what it paid (null in the public view). Null without an account. */
  you: { editions: number[]; entitlement: Units; claimed: Units; spent: Units | null } | null;
  /** The creator's share of every collect, and of an expired Moment's reserve. */
  creatorEarned: Units;
  view: View;
}

/** A v2 Moment an account holds editions of, or was promised coins in. */
export interface MomentHoldingV2 {
  moment: MomentRowV2;
  /** Its editions' numbers: the NFT's token ids. */
  editions: number[];
  /** The coins promised as a collector, and claimed so far (coin base units). */
  entitlement: Units;
  claimed: Units;
  /** What it paid collecting; null in the public view. */
  spent: Units | null;
}

export interface OwnedMomentsV2 {
  moments: MomentHoldingV2[];
  view: View;
}

export interface MyMomentsV2 {
  /** The proceeds: the creator's share of every collect and of an expired Moment's reserve; withdrawn: what left the
   *  contract to the creator. */
  created: (MomentRowV2 & { proceeds: Units; proceedsUsd: Usd; withdrawn: Units })[];
  collected: MomentHoldingV2[];
  totals: { editions: number; moments: number; spentByQuote: Record<AssetId, Units>; earnedByQuote: Record<AssetId, Units> };
}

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
  /** Added. */
  ref?: { token?: ContractAddress; momentId?: number; market?: string } | null;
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

// ------------------------------------------------------------------------------------------------ bridge

export interface BridgeQuoteRequest {
  direction: BridgeDirection;
  /** The sending side's base units (6 decimals on Monad, 7 on Stellar). */
  amount: Units;
}

export interface BridgeQuote {
  route: "cctp" | "oneclick";
  direction: BridgeDirection;
  amountIn: Units;
  amountOut: Units;
  /** The bridge's own fee, in the sending side's base units. */
  fee?: Units;
  /** Added. */
  feeSource?: "circle-iris";
  /** The median of the last 20 completed transfers this way; null with fewer than 3. */
  etaSeconds: number | null;
  /** Added: how many transfers the median is over. */
  etaBasis?: number;
  note?: string;
  /** 1Click (mainnet) only. */
  depositAddress?: string | null;
  depositMemo?: string | null;
}

export interface BridgeStartRequest {
  direction: BridgeDirection;
  amount: Units;
  /** 0x… */
  monadAddress: string;
}

export interface EvmStep {
  kind: "evm";
  chainId: number;
  label: string;
  to: string;
  data: string;
  value: string;
}

export interface BridgeTransfer {
  id: string;
  status: string;
  direction: BridgeDirection;
}

export interface BridgeStart {
  transfer: BridgeTransfer;
  /** Stellar → Monad: approve, then burn. */
  plan?: PlanView;
  /** Monad → Stellar: the steps the Monad wallet signs. */
  evmSteps?: EvmStep[];
}

export interface BridgeTxRequest {
  txHash: string;
}

export interface BridgeStatus {
  id: string;
  direction: BridgeDirection;
  route: "cctp" | "oneclick";
  amount: Units;
  recipient: string;
  status: string;
  sourceTx: string | null;
  destTx: string | null;
  error: string | null;
  /** Stellar → Monad, once attested: the Monad step that claims it. */
  claim?: EvmStep;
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
  "GET /v1/holdings": { auth: "viewer"; query: ViewerQuery; response: Holdings };
  "GET /v1/portfolio": { auth: "session"; query: { period: Period }; response: Portfolio };
  "POST /v1/plans/:plan/steps/:step/build": { auth: "session"; response: PlanView };
  "POST /v1/tx/submit": { auth: "session"; body: SubmitRequest; response: Submitted };
  "GET /v1/tx/:hash": { auth: "session"; response: TxStatus };
  "POST /v1/swap/quote": { auth: "session"; body: SwapQuoteRequest; response: SwapQuote };
  "POST /v1/swap/build": { auth: "session"; body: SwapBuildRequest; response: PlanView };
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
  "GET /v1/moments": { auth: "viewer"; query: { filter?: "all" | "collecting" | "closed"; limit?: number } & ViewerQuery; response: MomentFeed };
  "GET /v1/moments/owned": { auth: "viewer"; query: ViewerQuery; response: OwnedEditions };
  "GET /v1/moments/mine": { auth: "session"; response: MyMoments };
  "GET /v1/moments/v2": {
    auth: "viewer";
    query: { filter?: "all" | "collecting" | "closed"; limit?: number; cursor?: string } & ViewerQuery;
    response: MomentFeedV2;
  };
  "GET /v1/moments/v2/owned": { auth: "viewer"; query: ViewerQuery; response: OwnedMomentsV2 };
  "GET /v1/moments/v2/mine": { auth: "session"; response: MyMomentsV2 };
  "GET /v1/moments/v2/:nft": { auth: "viewer"; query: ViewerQuery; response: MomentDetailV2 };
  "GET /v1/moments/:id": { auth: "viewer"; query: ViewerQuery; response: MomentDetail };
  "POST /v1/moments/metadata": { auth: "session"; body: MomentMetadataRequest; response: MomentMetadata };
  "POST /v1/moments/build": { auth: "session"; body: MomentBuildRequest; response: PlanView };
  "POST /v1/media/upload-url": { auth: "session"; body: UploadRequest; response: UploadTicket };
  /** The local media stand-in. The token is the object's path and expiry (10 minutes), signed with HMAC-SHA256 under
   *  LITE_JWT_SECRET; a path takes one upload. 204, no body. */
  "PUT /v1/local-media/upload/:token": { auth: "upload"; body: MediaBytes; response: void };
  /** `<folder>/<owner>/<file>`: `uploads/G…/<uuid>.<ext>`, or a metadata JSON under `launches/` or `moments/`. */
  "GET /v1/local-media/lite-media/:folder/:owner/:file": { auth: "public"; response: MediaBytes };
  /** Contracts v2: the terms a launch binds now, its 10 XLM fee, the Create screen's Max and any XLM shortfall. */
  "POST /v1/launches/preview": { auth: "session"; body: Partial<LaunchV2BuildInput>; response: LaunchPreviewV2 };
  /** Contracts v2: a launch's live status, recipient, creator fees and holder rewards; `you` is the viewer's. */
  "GET /v1/launches/:token/state": { auth: "viewer"; query: ViewerQuery; response: LaunchStateV2 };
  /** Contracts v2: a Moment's live state and when it may expire. */
  "GET /v1/moments/:nft/status": { auth: "public"; response: MomentV2Status };
  /** Contracts v2: the account's coins in a Moment as they vest. */
  "GET /v1/moments/:nft/vesting": { auth: "viewer"; query: ViewerQuery; response: MomentV2Vesting };
  "GET /v1/activity": {
    auth: "session";
    query: { section?: Section; kind?: string; period?: Period; market?: string; limit?: number };
    response: Activity;
  };
  "POST /v1/bridge/quote": { auth: "session"; body: BridgeQuoteRequest; response: BridgeQuote };
  "POST /v1/bridge/start": { auth: "session"; body: BridgeStartRequest; response: BridgeStart };
  "POST /v1/bridge/:id/source": { auth: "session"; body: BridgeTxRequest; response: { id: string; status: string } };
  "POST /v1/bridge/:id/claimed": { auth: "session"; body: BridgeTxRequest; response: { id: string; status: "completed" } };
  "GET /v1/bridge/:id": { auth: "session"; response: BridgeStatus };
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
    | "GET /v1/moments/:nft/status"
  >
>;
export type ViewerClassIsExact = Holds<
  Same<
    ViewerRoute,
    | "GET /v1/account"
    | "GET /v1/holdings"
    | "GET /v1/earn/positions"
    | "GET /v1/moments/owned"
    | "GET /v1/launches"
    | "GET /v1/launches/:token"
    | "GET /v1/moments"
    | "GET /v1/moments/:id"
    | "GET /v1/assets"
    | "GET /v1/launches/:token/state"
    | "GET /v1/moments/:nft/vesting"
    | "GET /v1/moments/v2"
    | "GET /v1/moments/v2/owned"
    | "GET /v1/moments/v2/:nft"
  >
>;
export type UploadClassIsExact = Holds<Same<RoutesOf<"upload">, "PUT /v1/local-media/upload/:token">>;
