// Plans: what the API builds for a user action, step by step (docs/DESIGN-stellar-parity.md §4.8, §6.8;
// docs/DESIGN-stellar-native.md §2.4). A step is built when it can be (the first at once, later ones after the previous
// step confirms, so sequence numbers and simulations are always fresh), must fit the fee cap and pass the verifier, and
// is stored; a plan the account can't pay for (its fees, its reserves, the XLM it sends) is refused before anyone signs
// it. The user pays their own network fees, at the network's going rate and never above the fee cap: their
// transactions are sent as they signed them. DyorHQ pays an account's setup (the sponsor's own transaction, or a setup
// trustline) and a mainnet starter swap: the transaction the user signs then declares a fee of 0, and the sponsor wraps
// it in a fee-bump once the sponsorship is reserved (sponsor.ts). A simulation that finds archived data puts a restore
// step before the step that needs it (§4.9).
import type { PlanStep as StepView, PlanView, Section, SponsorReason, StepKind, TxStatus } from "./contract.ts";
import { sql } from "./db.ts";
import { env } from "./env.ts";
import { assertAffordable, baseReserve, feeCeiling, inclusionFee, Need, positionOf, starterSwapEligibility, starterSwapOffered } from "./fees.ts";
import { ApiError, bad, errorText, notFound, redactUrls } from "./http.ts";
import { assetById, contractAllowlist, feeClassOfKind, NetworkConfig } from "./networks.ts";
import { launchTokensAmong } from "./assets.ts";
import { assertSponsorAvailable, releaseSponsorship, reserveSponsorship, settleSponsorship, sponsorshipSent, starterUsed } from "./sponsor.ts";
import { sponsorSign } from "./sponsor_signer.ts";
import {
  Address,
  classicBalances,
  isContractId,
  NeedsRestore,
  parseSigned,
  requireAccount,
  RestorePreamble,
  restoreTx,
  sendSigned,
  SendUnconfirmed,
  Settled,
  signedBy,
  sorobanDataOf,
  sponsorAddress,
  sponsoredFee,
  sponsoredInner,
  Transaction,
  txStatus,
  withInclusionBid,
  xdr,
} from "./stellar.ts";
import { feeClassOf, Intent, verifyFeePayer, verifyTransaction, VerifyError } from "./verify.ts";

/** What createPlan() and buildStep() answer: the plan as the phone sees it (contract.ts). */
export type { PlanView };

export interface StepSpec {
  kind: string;
  /** An account's setup trustline (USDC, for an account that existed without it): DyorHQ sponsors its reserve and
   *  its fee-bump pays its fee, once per account (DESIGN-stellar-native §2.3). */
  setup?: boolean;
  /** On mainnet: DyorHQ pays this swap's fee as the account's one starter swap into XLM (§2.4). */
  starter?: boolean;
  /** The SDEX route a starter swap takes instead when its own would cost DyorHQ more than starterInnerFeeMax, and the
   *  step's label then. */
  fallback?: { label: string; spec: StepSpec } | null;
  [k: string]: unknown;
}

export type StepStatus = "pending" | "built" | "submitted" | "done" | "failed";

/** A step as lite.plans keeps it: what the phone sees (contract.ts PlanStep) and the spec it is built from. */
export interface PlanStep {
  id: string;
  label: string;
  spec: StepSpec;
  status: StepStatus;
  intent?: Intent;
  xdr?: string;
  hash?: string;
  txHash?: string;
  builtAt?: string;
  error?: string;
  stepKind?: StepKind;
  /** The built transaction's own fee, stroops: the user's, or 0 for a step DyorHQ's fee-bump pays. */
  maxFee?: string;
  feePayer?: "user" | "sponsor";
  sponsorReason?: SponsorReason | null;
  reserveDelta?: number;
  /** Base reserves the sponsor holds for the step once it lands (a trustline: 1; a setup: the account's 2 and USDC's). */
  sponsoredReserves?: number;
  /** An unbuilt user step's advertised ceiling, stroops, as the plan first showed it (fees.ts feeCeiling): the build
   *  holds the step to it, so a step is never built above the figure the user confirmed. */
  ceiling?: string;
}

export interface BuiltTx {
  tx: Transaction;
  intent: Intent;
  /** The sponsor signs too (an account's setup, the sponsoring half of a trustline): only when the step is submitted,
   *  once its sponsorship is reserved (submitStep), never when it is built. An envelope the sponsor signed would let
   *  anyone who holds it send it themselves, past every sponsorship cap. */
  cosignSponsor?: boolean;
  /** Base reserves the sponsor holds for it once it lands. */
  sponsoredReserves?: number;
  /** The step's kind, where the builder knows it better than the spec does (a send: classic, or a token transfer). */
  stepKind?: StepKind;
}

export type Builder = (user: string, spec: StepSpec) => Promise<BuiltTx>;

const builders = new Map<string, Builder>();

export function registerBuilder(kind: string, builder: Builder): void {
  builders.set(kind, builder);
}

export function verifyContext(user: string, extra: string[] = []) {
  const allow = contractAllowlist(env.network);
  return {
    user,
    sponsor: sponsorAddress(),
    passphrase: env.network.passphrase,
    allowedContracts: new Set([...Object.values(allow).flat(), ...extra]),
  };
}

// ------------------------------------------------------------------------------------------------ step kinds and payers

const STEP_KINDS: ReadonlySet<string> = new Set<StepKind>([
  "payment", "payment_token", "trust", "activate", "restore", "swap_sdex", "swap_soroswap", "swap_aquarius",
  "limit_order", "blend_submit_deposit", "blend_submit_withdraw", "launch_create", "launch_buy", "launch_sell", "launch_graduate",
  "launch_claim", "disperse",
]);

/** Contracts v2's step kinds (DESIGN-stellar-contracts-v2 §20.3): each builder's own kind (launchpad_v2.ts
 *  LAUNCH_V2_STEPS) is the step's kind. */
const V2_STEP_KINDS: ReadonlySet<string> = new Set<StepKind>([
  "launch_v2_create", "launch_v2_buy", "launch_v2_sell", "launch_v2_refund", "launch_v2_graduate",
  "launch_v2_graduate_fallback", "launch_v2_mark_stuck", "launch_v2_rescue", "launch_v2_claim", "launch_v2_claim_owed",
  "launch_v2_claim_rewards", "launch_v2_harvest", "launch_v2_recipient_transfer", "launch_v2_recipient_cancel",
  "launch_v2_recipient_execute",
]);

/** The step kind a spec builds (§6.3), as fees are estimated and transactions logged; null for a builder's kind that
 *  has none. A send moves a classic asset to an account (payment) or calls a token's transfer (payment_token); a Blend
 *  submit supplies (request type 0) or withdraws (1); a v2 step is its builder's kind. */
export function stepKindOf(spec: StepSpec): StepKind | null {
  if (spec.kind === "payment") {
    const asset = assetById(env.network, String(spec.asset));
    const classic = asset ? asset.classic !== null : !isContractId(String(spec.asset));
    return classic && !isContractId(String(spec.to)) ? "payment" : "payment_token";
  }
  if (spec.kind === "blend_submit") return Number(spec.requestType) === 1 ? "blend_submit_withdraw" : "blend_submit_deposit";
  return STEP_KINDS.has(spec.kind) || V2_STEP_KINDS.has(spec.kind) ? spec.kind as StepKind : null;
}

/** A built step's kind: a v2 step's is its spec's, the same before and after it is built, so its fees are learned
 *  apart from v1's (some v2 builders name v1's kind); any other builder's where it knows better (a send's), else the
 *  spec's. */
function builtKindOf(made: BuiltTx, spec: StepSpec): StepKind | null {
  if (V2_STEP_KINDS.has(spec.kind)) return spec.kind as StepKind;
  return made.stepKind ?? stepKindOf(spec);
}

/** Who pays a step (DESIGN-stellar-native §2.4): DyorHQ for an account's setup (the sponsor's own transaction, or a
 *  setup trustline inside its fee-bump) and a mainnet starter swap; the user, from their own XLM, for everything else. */
function payerOf(kind: StepKind | null, spec: StepSpec): { feePayer: "user" | "sponsor"; sponsorReason: SponsorReason | null } {
  if (kind === "activate" || spec.setup === true) return { feePayer: "sponsor", sponsorReason: "setup" };
  if (spec.starter === true) return { feePayer: "sponsor", sponsorReason: "starter_swap" };
  return { feePayer: "user", sponsorReason: null };
}

/** Whether DyorHQ's fee-bump pays a transaction of the user's (a setup trustline, a starter swap): its own fee is then
 *  0, so a copy sent without the fee-bump can never charge the user. */
function bumped(spec: StepSpec): boolean {
  return spec.setup === true || spec.starter === true;
}

/** New base reserves a step of the user's holds back on their own balance: a trustline's. */
function reserveDeltaOf(kind: StepKind | null, spec: StepSpec): number {
  // A new open order (offer id 0, an amount) holds one base reserve until it fills or is cancelled.
  if (kind === "limit_order") return spec.offerId === "0" && spec.amount !== "0" ? 1 : 0;
  return kind === "trust" && !spec.setup ? 1 : 0;
}

function feeTooHigh(fee: bigint, max: bigint): ApiError {
  return new ApiError(422, "fee_too_high", "The network fee is unusually high right now. Nothing was sent. Try again in a minute.", {
    fee: fee.toString(),
    max: max.toString(),
  });
}

/** A later step whose own resource fee is above the ceiling the plan advertised for it, though within its class's: the
 *  call costs more now than when the plan was made (its data, the network's prices), which can pass later, so trying
 *  again shortly may help (unlike fee_above_ceiling). */
function feeAboveAdvertised(fee: bigint, max: bigint): ApiError {
  return new ApiError(422, "fee_above_advertised", "This step needs a larger network fee than the one you confirmed. Nothing was sent. Try again shortly.", {
    fee: fee.toString(),
    max: max.toString(),
  });
}

/** A step whose own resource fee is above what the app allows for its kind of call: the network's going rate isn't
 *  the cause, so trying again in a minute won't help. */
function feeAboveCeiling(fee: bigint, max: bigint): ApiError {
  return new ApiError(422, "fee_above_ceiling", "This transaction needs a larger network fee than the app allows for it. Nothing was sent.", {
    fee: fee.toString(),
    max: max.toString(),
  });
}

/** A starter swap refused at the send, in its own words: the sponsor short of XLM for the fee-bump is the starter's
 *  unavailability (starter_unavailable, not the setup's sponsor_limit), and a used or unavailable starter says whether
 *  the account could pay the swap's fee itself (`canPay`), so the copy never tells an account with no XLM to. */
async function starterRefusal(user: string, step: PlanStep, err: unknown): Promise<unknown> {
  if (!(err instanceof ApiError)) return err;
  const own = err.code === "sponsor_limit"
    ? new ApiError(429, "starter_unavailable", "DyorHQ's free first swap isn't available right now. Nothing was sent.", { ...(err.detail as object), kind: "starter" })
    : err;
  if (own.code !== "starter_unavailable" && own.code !== "starter_used") return own;
  const position = positionOf(await classicBalances(user), await baseReserve());
  const kind = stepKindOf(step.spec);
  const fee = kind ? await feeCeiling(kind) : env.network.feePolicy.maxFee;
  return new ApiError(own.status, own.code, own.message, { ...(own.detail as object), canPay: BigInt(position?.spendable ?? "0") >= fee });
}

/** How many payouts a Disperse batch's spec carries; undefined for any other step. */
function payoutsOf(spec: StepSpec): number | undefined {
  return Array.isArray(spec.payouts) ? spec.payouts.length : undefined;
}

// ------------------------------------------------------------------------------------------------ building

/** Launch tokens are deployed at runtime, so they can't be pinned by id: a contract counts as one when the indexer
 *  saw our launchpad create it. (The phone checks its WASM hash against the pinned launch-token hash.) A restore's
 *  candidates are the contracts whose data it brings back. */
async function launchTokensIn(intent: Intent, tx?: Transaction): Promise<string[]> {
  const ids = (intent.calls ?? []).map((c) => c.contract);
  if (intent.kind === "restore" && tx) ids.push(...footprintContracts(tx));
  return await launchTokensAmong(ids);
}

function footprintContracts(tx: Transaction): string[] {
  const footprint = sorobanDataOf(tx)?.resources().footprint();
  if (!footprint) return [];
  return [...footprint.readOnly(), ...footprint.readWrite()]
    .filter((k) => k.switch() === xdr.LedgerEntryType.contractData())
    .map((k) => k.contractData().contract())
    .filter((c) => c.switch() === xdr.ScAddressType.scAddressTypeContract())
    .map((c) => Address.fromScAddress(c).toString());
}

/** Runs `spec`'s builder, then sets the transaction's fee: the network's going bid for inclusion (with a contract
 *  call's resource fee) for the user's own transaction and the sponsor's; 0 for one of the user's that DyorHQ's
 *  fee-bump pays (stellar.ts sponsoredInner). */
async function make(user: string, spec: StepSpec): Promise<BuiltTx> {
  const builder = builders.get(spec.kind);
  if (!builder) throw new Error(`no builder for ${spec.kind}`);
  const built = await builder(user, spec);
  if (built.tx.source !== sponsorAddress() && bumped(spec)) return { ...built, tx: sponsoredInner(built.tx) };
  return { ...built, tx: withInclusionBid(built.tx, await bidFor(built.tx)) };
}

/** Whether DyorHQ may pay `tx` as a starter swap: its fee-bump costs at most starterInnerFeeMax (§2.4). */
async function starterFits(tx: Transaction): Promise<boolean> {
  return sponsoredFee(tx, await bidFor(tx)) <= env.network.feePolicy.starterInnerFeeMax;
}

/** Whether a starter-swap spec still qualifies for this user right now (§2.4): mainnet, a registry asset sold for
 *  enough XLM by an account with next to none, and the account's one starter swap not used. */
async function starterVerdict(user: string, spec: StepSpec) {
  const sell = assetById(env.network, String(spec.sell));
  const buy = assetById(env.network, String(spec.buy));
  const position = positionOf(await classicBalances(user), await baseReserve());
  const input = {
    offered: starterSwapOffered(),
    buysXlm: buy?.id === XLM_ID,
    sellsRegistryAsset: Boolean(sell) && sell!.id !== XLM_ID,
    spendable: BigInt(position?.spendable ?? "0"),
    minOut: BigInt(String(spec.minOut ?? "0")),
    used: false,
  };
  const first = starterSwapEligibility(input, env.network.feePolicy);
  if (!first.eligible) return first;
  return starterSwapEligibility({ ...input, used: await starterUsed(user) }, env.network.feePolicy);
}

/** The network's going bid for `tx`'s kind of transaction, per operation. */
function bidFor(tx: Transaction): Promise<bigint> {
  return inclusionFee(sorobanDataOf(tx) ? "soroban" : "classic");
}

/** The bid of DyorHQ's fee-bump for a step it pays, per operation: a starter swap's at the going rate (its cap,
 *  starterInnerFeeMax, bounds it); a setup trustline's at most the inclusion cap, as a keeper's (fees.ts keeperBid), so a
 *  surge makes the setup wait rather than DyorHQ pay any rate. */
async function sponsorBid(tx: Transaction, starter: boolean): Promise<bigint> {
  const bid = await bidFor(tx);
  const cap = env.network.feePolicy.maxInclusionPerOp;
  return starter || bid < cap ? bid : cap;
}

/** Builds a step: the transaction, its fee checks and the verifier's. With user fee ceilings (mainnet), the user's own
 *  fee must fit its fee class's ceiling and, for a later step, the ceiling the plan advertised for it (422 fee_too_high
 *  or fee_above_ceiling otherwise, before anyone signs); without them (testnet), a user-paid step is checked for what it
 *  calls only. A starter swap stays DyorHQ's only while it qualifies
 *  and its fee-bump fits starterInnerFeeMax; when its route's doesn't fit it takes its SDEX route, the quote's own,
 *  which must qualify too, and failing that the user pays it. What DyorHQ would pay must fit its cap and its limits,
 *  the IP's included when the request's `ip` is known (otherwise the starter is the user's own swap). */
async function build(user: string, step: PlanStep, ip: string | null = null): Promise<PlanStep> {
  let { label, spec } = step;
  if (spec.starter && !(await starterVerdict(user, spec)).eligible) spec = { ...spec, starter: false, fallback: null };
  let made = await make(user, spec);
  if (spec.starter && !(await starterFits(made.tx))) {
    // Its SDEX route, as the quote listed it: the phone holds a starter step its review held built to the lesser of
    // the two routes' minimums (the figure the review shows for the asset), and one built after the review to the
    // picked route's (LiteStore.swapPlan, PlanBindings.starterMinimums).
    const fallback = spec.fallback ? { label: spec.fallback.label, spec: { ...spec.fallback.spec, starter: true } } : null;
    const alt = fallback && (await starterVerdict(user, fallback.spec)).eligible ? await make(user, fallback.spec) : null;
    if (fallback && alt && (await starterFits(alt.tx))) {
      ({ label, spec } = fallback);
      made = alt;
    } else {
      // The user's own swap after all, at the user's own fee.
      spec = { ...spec, starter: false, fallback: null };
      made = await make(user, spec);
    }
  }
  const { tx, intent } = made;
  const kind = builtKindOf(made, spec);
  const policy = env.network.feePolicy;
  const payer = payerOf(kind, spec);
  const fee = BigInt(tx.fee);
  if (kind === "activate") {
    // The sponsor's own transaction; its sponsorship was checked when the setup plan was offered.
    if (fee > policy.activationMaxFee) throw feeTooHigh(fee, policy.activationMaxFee);
  } else if (payer.feePayer === "sponsor") {
    const starter = payer.sponsorReason === "starter_swap";
    const paid = sponsoredFee(tx, await sponsorBid(tx, starter));
    const cap = starter ? policy.starterInnerFeeMax : policy.maxFee;
    if (paid > cap) throw feeTooHigh(paid, cap);
    const reserves = BigInt(made.sponsoredReserves ?? 0) * (made.sponsoredReserves ? await baseReserve() : 0n);
    try {
      // Every limit, the IP's too when the request's is known: a starter the IP's count refuses at the send would be
      // built the same way again on every retry.
      await assertSponsorAvailable(user, starter ? "starter" : "activate", ip, paid, reserves);
    } catch (err) {
      // DyorHQ won't pay this starter swap now (used, or a limit reached): the user's own swap at the user's own fee,
      // which assertPlanAffordable then weighs against the account's XLM.
      if (!starter || !(err instanceof ApiError)) throw err;
      return await build(user, { ...step, label, spec: { ...spec, starter: false, fallback: null } });
    }
  } else {
    // The user's own: within its fee class's ceiling (what it calls), the resource fee's and the inclusion bid's, and
    // the ceiling the plan advertised for it. Above any, nothing is built (the phone would refuse it anyway).
    // A resource fee above its class's is the transaction's own size (fee_above_ceiling); a bid above the cap is the
    // network's rate (fee_too_high, try again).
    // A network without user ceilings (testnet) checks a user-paid step for what it calls only, below.
    const cap = policy.userCaps?.[feeClassOf(tx, contractAllowlist(env.network))];
    if (cap) {
      const resourceFee = BigInt(sorobanDataOf(tx)?.resourceFee().toString() ?? "0");
      const bidPerOp = (fee - resourceFee) / BigInt(tx.operations.length);
      if (resourceFee > cap.maxResourceFee) throw feeAboveCeiling(fee, cap.maxFee);
      if (bidPerOp > policy.maxInclusionPerOp) throw feeTooHigh(fee, cap.maxFee);
      if (fee > cap.maxFee) throw feeTooHigh(fee, cap.maxFee);
      // Above the ceiling the plan advertised, within the class's: the bid (fee_too_high), or the call's own cost now
      // (fee_above_advertised); both may pass later.
      if (step.ceiling && fee > BigInt(step.ceiling)) {
        throw resourceFee > BigInt(step.ceiling) ? feeAboveAdvertised(fee, BigInt(step.ceiling)) : feeTooHigh(fee, BigInt(step.ceiling));
      }
    }
  }
  // Nobody signs here: the step goes out unsigned, and the sponsor signs only in submitStep, after its sponsorship is
  // reserved.
  const ctx = verifyContext(user, await launchTokensIn(intent, tx));
  try {
    verifyTransaction(tx, intent, ctx);
    // The phone believes DyorHQ pays only where it can check it (the sponsor's own setup, or a fee of 0 in a setup
    // trustline or a starter swap): so must the step we hand out.
    const checked = verifyFeePayer(tx, intent, payer, ctx);
    if ((payer.sponsorReason ?? "user") !== checked) throw new VerifyError(`the step's payer is ${checked}, not ${payer.sponsorReason ?? "user"}`);
  } catch (err) {
    // A builder produced something the phone would refuse: never hand it out. Logged as one line (errorText, URLs
    // stripped); the reason answered is the verifier's own text, or the message of anything else that was thrown.
    console.error("self-check failed", spec.kind, errorText(err, 500, true));
    throw new ApiError(500, "self_check_failed", "We built a transaction that didn't pass our own checks. Nothing was sent.", {
      reason: err instanceof VerifyError ? err.message : errorText(err, 200),
    });
  }
  return {
    ...step,
    label,
    spec,
    status: "built",
    intent,
    xdr: tx.toEnvelope().toXDR("base64"),
    hash: tx.hash().toString("hex"),
    builtAt: new Date().toISOString(),
    error: undefined,
    stepKind: kind ?? undefined,
    maxFee: tx.fee,
    feePayer: payer.feePayer,
    sponsorReason: payer.sponsorReason,
    reserveDelta: reserveDeltaOf(kind, spec),
    sponsoredReserves: made.sponsoredReserves ?? 0,
  };
}

/** A restore step brings back what a simulation found archived, before the step that needs it. */
registerBuilder("restore", async (user, spec) => {
  const acct = await requireAccount(user);
  const tx = restoreTx(acct, spec.preamble as RestorePreamble);
  const intent: Intent = {
    kind: "restore",
    summary: `Restore archived data for ${String(spec.for)}`,
    spend: {},
    ops: ["restoreFootprint"],
    display: { for: String(spec.for) },
  };
  return { tx, intent };
});

/** Builds `steps[idx]`. When it needs archived data restored first, a restore step goes in before it (built) and it
 *  stays to be built after; when even that can't be offered (the data isn't the app's own), the step's 409
 *  needs_restore stands. */
async function buildAt(user: string, steps: PlanStep[], idx: number, ip: string | null = null): Promise<PlanStep[]> {
  const step = steps[idx];
  try {
    const built = await build(user, step, ip);
    return steps.map((s, i) => (i === idx ? built : s));
  } catch (err) {
    if (!(err instanceof NeedsRestore)) throw err;
    const ids = new Set(steps.map((s) => s.id));
    let id = `${step.id}r`;
    for (let n = 2; ids.has(id); n++) id = `${step.id}r${n}`;
    const pending: PlanStep = { id, label: `Restore archived data for ${step.label}`, spec: { kind: "restore", for: step.label, preamble: err.preamble }, status: "pending" };
    let restore: PlanStep;
    try {
      restore = await build(user, pending);
    } catch (refused) {
      console.warn("restore step refused", step.spec.kind, errorText(refused, 200));
      throw err;
    }
    // The step waits, unbuilt: whatever an earlier build left (an envelope, its fee) no longer stands, but the ceiling
    // the plan advertised for it does. A first step, now after the restore, was priced as built, at its own fee: it is
    // held to its class's ceiling, as before, since a call that needed data restored may cost up to its worst case.
    const kind = stepKindOf(step.spec);
    const cls = kind ? feeClassOfKind(kind) : null;
    const ceiling = step.ceiling ??
      (cls && kind !== "activate" && !bumped(step.spec) && env.network.feePolicy.userCaps ? env.network.feePolicy.userCaps[cls].maxFee.toString() : undefined);
    const waiting: PlanStep = { id: step.id, label: step.label, spec: step.spec, status: "pending", ...(ceiling ? { ceiling } : {}) };
    return [...steps.slice(0, idx), restore, waiting, ...steps.slice(idx + 1)];
  }
}

// ------------------------------------------------------------------------------------------------ what a plan costs

const XLM_ID = "XLM";

/** XLM an unbuilt step will send or spend, from its spec (a send, a swap or a dispersal of XLM); built steps say it in
 *  their intent. */
function specXlmSpend(spec: StepSpec): bigint {
  const xlm = (id: unknown) => assetById(env.network, String(id))?.id === XLM_ID;
  if (spec.kind === "payment" && xlm(spec.asset)) return BigInt(String(spec.amount ?? "0"));
  if (spec.kind.startsWith("swap_") && xlm(spec.sell)) return BigInt(String(spec.amountIn ?? "0"));
  if (spec.kind === "disperse" && xlm(spec.asset)) {
    return ((spec.payouts ?? []) as { amount: string }[]).reduce((sum, p) => sum + BigInt(String(p.amount)), 0n);
  }
  return 0n;
}

/** What `steps` take from the user's spendable XLM: the network fees of the steps the user pays (a built step's own
 *  fee, an unbuilt one's ceiling for its kind), the base reserves their new entries hold back, and the XLM they send. */
async function needOf(steps: PlanStep[], reserve: () => Promise<bigint>): Promise<Need> {
  const xlm = assetById(env.network, XLM_ID)!.contract;
  let fee = 0n, reserves = 0n, amount = 0n;
  for (const s of steps) {
    if (s.status === "done" || s.status === "submitted") continue;
    const kind = s.stepKind ?? stepKindOf(s.spec);
    // A built step at its own fee; an unbuilt one at the ceiling the plan advertised for it (the build holds it there).
    if (payerOf(kind, s.spec).feePayer === "user") fee += s.maxFee ? BigInt(s.maxFee) : s.ceiling ? BigInt(s.ceiling) : await ceilingOf(kind);
    reserves += BigInt(s.reserveDelta ?? reserveDeltaOf(kind, s.spec));
    amount += s.intent ? BigInt(s.intent.spend[xlm] ?? "0") : specXlmSpend(s.spec);
  }
  return { fee, reserve: reserves > 0n ? reserves * (await reserve()) : 0n, amount };
}

/** Refuses, before anyone signs, a plan the user's account can't pay for from steps[from] on (§4.6): its fees, its
 *  reserves and the XLM it sends. */
async function assertPlanAffordable(user: string, steps: PlanStep[], from: number): Promise<void> {
  let reserve: bigint | null = null;
  const reserveOnce = async () => (reserve ??= await baseReserve());
  const need = await needOf(steps.slice(from), reserveOnce);
  if (need.fee === 0n && need.reserve === 0n && need.amount === 0n) return;
  const position = positionOf(await classicBalances(user), await reserveOnce());
  // A missing account can't run a step of its own anyway: its builders answer account_inactive.
  if (!position) return;
  assertAffordable({ spendable: BigInt(position.spendable), minBalance: BigInt(position.minBalance) }, need);
}

/** The most a step of `kind` may cost the user before it is built: its kind's ceiling (fees.ts). */
async function ceilingOf(kind: StepKind | null): Promise<bigint> {
  return kind ? await feeCeiling(kind) : env.network.feePolicy.maxFee;
}

// ------------------------------------------------------------------------------------------------ plans

/** A step as the phone sees it (§6.8). `maxFee` is the most it can cost its signer: a built step's own fee, an unbuilt
 *  one's ceiling for its kind; 0 for a step DyorHQ's fee-bump pays; an account's setup states the sponsor's own fee. */
async function stepView(s: PlanStep): Promise<StepView> {
  const kind = s.stepKind ?? stepKindOf(s.spec);
  const payer = payerOf(kind, s.spec);
  const unbuilt = kind === "activate" ? await feeCeiling("activate") : bumped(s.spec) ? 0n : s.ceiling ? BigInt(s.ceiling) : await ceilingOf(kind);
  return {
    id: s.id,
    label: s.label,
    status: s.status,
    ...(s.intent ? { intent: s.intent } : {}),
    ...(s.xdr ? { xdr: s.xdr } : {}),
    ...(s.hash ? { hash: s.hash } : {}),
    ...(s.txHash ? { txHash: s.txHash } : {}),
    ...(s.builtAt ? { builtAt: s.builtAt } : {}),
    ...(s.error ? { error: s.error } : {}),
    ...(kind ? { stepKind: kind } : {}),
    maxFee: s.maxFee ?? unbuilt.toString(),
    feePayer: payer.feePayer,
    sponsorReason: payer.sponsorReason,
    reserveDelta: s.reserveDelta ?? reserveDeltaOf(kind, s.spec),
  };
}

/** Whether every step of a plan has an id of its own: the phone finds a step by its id (its fee, its build), so a plan
 *  that names one twice would be priced by one step and run by another. The phone refuses such a plan too. */
export function uniqueStepIds(steps: { id: string }[]): boolean {
  return new Set(steps.map((s) => s.id)).size === steps.length;
}

async function view(id: string, kind: string, expiresAt: Date | string, steps: PlanStep[]): Promise<PlanView> {
  if (!uniqueStepIds(steps)) throw new ApiError(500, "plan_invalid", "This plan can't be shown. Try again.");
  const views = await Promise.all(steps.map(stepView));
  return {
    planId: id,
    kind,
    expiresAt: new Date(expiresAt).toISOString(),
    steps: views,
    fees: {
      userMax: views.filter((v) => v.feePayer === "user").reduce((sum, v) => sum + BigInt(v.maxFee ?? "0"), 0n).toString(),
      sponsored: views.some((v) => v.feePayer === "sponsor"),
      newReserves: views.reduce((n, v) => n + (v.reserveDelta ?? 0), 0),
    },
  };
}

/** A plan of `steps` for `user`, its first step built. `ip`: the request's, where a step may be DyorHQ's (a starter
 *  swap), so the build checks every limit its send will. */
export async function createPlan(user: string, kind: string, steps: { label: string; spec: StepSpec }[], ip: string | null = null): Promise<PlanView> {
  if (steps.length === 0) throw bad("empty_plan", "Nothing to do.");
  let all: PlanStep[] = steps.map((s, i) => ({ id: `s${i + 1}`, label: s.label, spec: s.spec, status: "pending" }));
  // Each later step's ceiling, fixed now: the plan shows it, the user confirms it, the build holds to it.
  for (const s of all.slice(1)) {
    const kind = stepKindOf(s.spec);
    if (kind && kind !== "activate" && !bumped(s.spec)) s.ceiling = (await feeCeiling(kind, payoutsOf(s.spec))).toString();
  }
  all = await buildAt(user, all, 0, ip);
  if (!uniqueStepIds(all)) throw new ApiError(500, "plan_invalid", "This plan can't be made. Try again.");
  try {
    await assertPlanAffordable(user, all, 0);
  } catch (err) {
    // A swap short of XLM for its own fee: the copy can't send the user to a swap for it.
    if (err instanceof ApiError && err.code === "not_enough_xlm_for_fee") throw new ApiError(err.status, err.code, err.message, { ...(err.detail as object), action: kind });
    throw err;
  }
  const rows = await sql()`
    insert into lite.plans (address, kind, steps) values (${user}, ${kind}, ${sql().json(all as any)})
    returning id, expires_at`;
  return await view(rows[0].id as string, kind, rows[0].expires_at as Date, all);
}

async function loadPlan(user: string, planId: string): Promise<{ kind: string; steps: PlanStep[]; expiresAt: Date }> {
  if (!/^[0-9a-f-]{36}$/.test(planId)) throw notFound("Plan");
  const rows = await sql()`select kind, steps, expires_at from lite.plans where id = ${planId} and address = ${user}`;
  if (rows.length === 0) throw notFound("Plan");
  if ((rows[0].expires_at as Date).getTime() < Date.now()) throw new ApiError(410, "plan_expired", "This took too long. Start again.");
  return { kind: rows[0].kind as string, steps: rows[0].steps as PlanStep[], expiresAt: rows[0].expires_at as Date };
}

async function savePlan(planId: string, steps: PlanStep[]): Promise<void> {
  await sql()`update lite.plans set steps = ${sql().json(steps as any)} where id = ${planId}`;
}

/** Builds (or rebuilds) a step once every step before it has confirmed. */
export async function buildStep(user: string, planId: string, stepId: string, ip: string | null = null): Promise<PlanView> {
  const plan = await loadPlan(user, planId);
  const idx = plan.steps.findIndex((s) => s.id === stepId);
  if (idx < 0) throw notFound("Step");
  const step = plan.steps[idx];
  if (step.status === "submitted" || step.status === "done") throw new ApiError(409, "already_sent", "This step was already sent.");
  if (plan.steps.slice(0, idx).some((s) => s.status !== "done")) throw new ApiError(409, "not_ready", "Finish the previous step first.");
  plan.steps = await buildAt(user, plan.steps, idx, ip);
  try {
    await assertPlanAffordable(user, plan.steps, idx);
  } catch (err) {
    // As at createPlan: a swap short of XLM for its own fee, whose copy can't send the user to a swap for it.
    if (err instanceof ApiError && err.code === "not_enough_xlm_for_fee") throw new ApiError(err.status, err.code, err.message, { ...(err.detail as object), action: plan.kind });
    throw err;
  }
  await savePlan(planId, plan.steps);
  return await view(planId, plan.kind, plan.expiresAt, plan.steps);
}

/** Sends a signed step (§4.8; DESIGN-stellar-native §2.4): the hash must be the step's and the signature the user's,
 *  its fee within its class's ceiling, and the verifier must pass it again. A user-paid step goes out as the user
 *  signed it. A step DyorHQ pays (the setup, a setup trustline, a starter swap; any other is stale) reserves its
 *  sponsorship first (the fee it would pay, and the reserves it would hold, against the caps), and only then does the
 *  sponsor sign: the setup itself, or its half of a trustline's sponsorship, and the fee-bump that carries the user's
 *  transaction at the network's going rate. Refused, nothing was sent: the step fails, and the sponsorship is released. Unconfirmed (RPC gave no answer), it may land: it counts as
 *  sent, keeping its sponsorship, and settling it tells. Logged in lite.tx_log by the hash that reached the network
 *  (the fee-bump's), with the step's own hash, who pays, the step kind, the section and the declared fee. */
export async function submitStep(user: string, planId: string, stepId: string, signedXdr: string, ip: string): Promise<{ hash: string; status: "pending" }> {
  const plan = await loadPlan(user, planId);
  const idx = plan.steps.findIndex((s) => s.id === stepId);
  if (idx < 0) throw notFound("Step");
  const step = plan.steps[idx];
  if (step.status !== "built" || !step.hash || !step.intent) throw new ApiError(409, "not_built", "Build this step first.");
  const tx = parseSigned(signedXdr);
  if (tx.hash().toString("hex") !== step.hash) {
    throw new ApiError(409, "stale_step", "This isn't the transaction we prepared. Nothing was sent.");
  }
  if (!signedBy(tx, user)) throw bad("unsigned", "Your signature is missing.");
  const policy = env.network.feePolicy;
  const sp = sponsorAddress();
  // Who pays is what the step was built as: the sponsor's own setup, the user's setup trustline or starter swap inside
  // DyorHQ's fee-bump (its own fee 0), or the user's own transaction at the user's own fee. DyorHQ pays nothing else: a
  // step built under the earlier rule (reason "network_fee") or flagged as sponsored for any other reason is built
  // again, and so is one whose fee doesn't match its payer.
  const sponsored = step.feePayer === "sponsor";
  const own = sponsored && tx.source === sp;
  const dyorHQs = own || (step.sponsorReason === "setup" && step.spec.setup === true) ||
    (step.sponsorReason === "starter_swap" && step.spec.starter === true);
  if (sponsored && !dyorHQs) throw new ApiError(409, "stale_step", "This was prepared under an earlier fee rule. Nothing was sent. Try again.");
  if (sponsored && !own && tx.fee !== "0") throw new ApiError(409, "stale_step", "This isn't the transaction we prepared. Nothing was sent.");
  if (!sponsored && tx.fee === "0") throw new ApiError(409, "stale_step", "This was prepared under an earlier fee rule. Nothing was sent. Try again.");
  // The most it may declare: the user's own within its fee class's ceiling (what it calls), anything within maxFee.
  // Without user ceilings (testnet) a user-paid step has no fee cap here.
  const feeCap = sponsored ? policy.maxFee : policy.userCaps?.[feeClassOf(tx, contractAllowlist(env.network))].maxFee ?? null;
  if (feeCap !== null && BigInt(tx.fee) > feeCap) throw feeTooHigh(BigInt(tx.fee), feeCap);
  try {
    verifyTransaction(tx, step.intent, verifyContext(user, await launchTokensIn(step.intent, tx)));
  } catch (err) {
    if (!(err instanceof VerifyError)) throw err;
    throw new ApiError(500, "self_check_failed", "We built a transaction that didn't pass our own checks. Nothing was sent.", { reason: err.message });
  }

  const reserves = step.sponsoredReserves ? BigInt(step.sponsoredReserves) * (await baseReserve()) : 0n;
  let sponsorship: string | null = null;
  let hash: string;
  // What the transaction that reaches the network declares: the setup's own fee, the fee-bump's, or the user's.
  let paid = 0n;
  try {
    if (own) {
      // The sponsor signs only now, once the sponsorship is reserved (the caps counted it), and only the transaction
      // the step's hash names: the envelope the user was handed carries no signature of DyorHQ's.
      paid = BigInt(tx.fee);
      sponsorship = await reserveSponsorship(user, "activate", ip, paid, reserves);
      const signed = await sponsorSign({ kind: "activate", tx, bid: 0n, maxFee: policy.activationMaxFee, user, planId, stepId, sponsorship });
      hash = await sendSigned(signed, "sponsor");
    } else if (sponsored) {
      // A setup trustline or a starter swap: DyorHQ's fee-bump pays it, under its cap and the account's limits.
      const starter = step.sponsorReason === "starter_swap";
      const cap = starter ? policy.starterInnerFeeMax : policy.maxFee;
      const bid = await sponsorBid(tx, starter);
      paid = sponsoredFee(tx, bid);
      if (paid > cap) throw feeTooHigh(paid, cap);
      sponsorship = await reserveSponsorship(user, starter ? "starter" : "activate", ip, paid, reserves);
      // A setup trustline's sponsoring half is the sponsor's operation, so the sponsor signs the transaction too, and
      // then its fee-bump (sponsor_signer.ts: here on testnet, through the signing service on mainnet).
      const signed = await sponsorSign({ kind: starter ? "starter" : "setup_trustline", tx, bid, maxFee: cap, user, planId, stepId, sponsorship });
      hash = await sendSigned(signed, "sponsor");
    } else {
      // The user's own transaction, at the fee they signed: sent as it is.
      paid = BigInt(tx.fee);
      hash = await sendSigned(tx, "user");
    }
  } catch (err) {
    if (!(err instanceof SendUnconfirmed)) {
      if (sponsorship) await releaseSponsorship(sponsorship);
      plan.steps[idx] = { ...step, status: "failed", error: errorText(err, 300) };
      await savePlan(planId, plan.steps);
      throw step.sponsorReason === "starter_swap" ? await starterRefusal(user, step, err) : err;
    }
    // It may land: a failed step could be built and sent again, a released sponsorship paid for twice. Settling it
    // (trackTx, jobs/settle.ts) settles both: success, or failed once it can no longer land.
    console.warn("submit: unconfirmed, settled later", redactUrls(JSON.stringify(err.detail)).slice(0, 300));
    hash = err.hash;
  }
  // From here the transaction is on the network, or may be: whatever the bookkeeping does, the phone gets its hash and
  // reads the step as sent, never as failed (a dispersal's batch read as unpaid would be paid again).
  try {
    if (sponsorship) await sponsorshipSent(sponsorship, hash);
    const intent = step.intent;
    const launches = new Set(await launchTokensAmong([...Object.keys(intent.spend ?? {}), ...Object.keys(intent.receive ?? {})]));
    await sql()`
      insert into lite.tx_log (hash, inner_hash, address, plan_id, step_id, kind, intent, max_fee, fee_payer, step_kind, section)
      values (${hash}, ${step.hash}, ${user}, ${planId}, ${stepId}, ${intent.kind}, ${sql().json(intent as any)}, ${paid.toString()},
              ${sponsored ? "sponsor" : "user"}, ${step.stepKind ?? null}, ${sectionOf(intent, launches)})`;
    plan.steps[idx] = { ...step, status: "submitted", txHash: hash };
    await savePlan(planId, plan.steps);
  } catch (err) {
    console.error("submit: sent, bookkeeping failed", hash, errorText(err, 300));
  }
  return { hash, status: "pending" };
}

// ------------------------------------------------------------------------------------------------ outcomes

/** A logged transaction: what settling it needs. */
export interface LoggedTx {
  hash: string;
  status: string;
  plan_id: string | null;
  step_id: string | null;
  step_kind: string | null;
  fee_payer: string;
  ledger?: number | null;
  error?: string | null;
  fee_charged?: string | number | bigint | null;
  result?: { amountOut?: string | null } | null;
}

/** Told, in this isolate, of each settled step trackTx answers (success or failed, whoever settled it), with the intent
 *  it was built with (null when the log has none) and when it was settled, in ms: now when this answer settled it, else
 *  when its log row was last updated (the settle, by the indexer or an earlier answer). */
export type SettledListener = (intent: Intent | null, settledAt: number) => void;
const settledListeners: SettledListener[] = [];

/** Adds a listener for the settled steps trackTx answers: the API drops what this isolate kept of a v2 launch's reads
 *  from before one of that launch's steps settled (lite/index.ts). A listener that throws is logged and changes no
 *  answer. */
export function onStepSettled(listener: SettledListener): void {
  settledListeners.push(listener);
}

/** Status of a logged transaction; settles its log row, plan step and sponsorship when it lands. A settled answer
 *  (success or failed) tells the settled listeners (onStepSettled), each time it is given. */
export async function trackTx(user: string, hash: string): Promise<TxStatus> {
  if (!/^[0-9a-f]{64}$/.test(hash)) throw notFound("Transaction");
  const rows = await sql()`
    select hash, status, plan_id, step_id, step_kind, fee_payer, ledger, error, fee_charged, result, intent, updated_at
      from lite.tx_log where hash = ${hash} and address = ${user}`;
  if (rows.length === 0) throw notFound("Transaction");
  const row = rows[0] as unknown as LoggedTx & { intent?: Intent | null; updated_at?: Date | string | null };
  const answer = await trackedStatus(row, hash);
  if (answer.status !== "pending") {
    const settledAt = row.status === "pending" ? Date.now() : new Date(row.updated_at ?? 0).getTime();
    for (const listener of settledListeners) {
      try {
        listener(row.intent ?? null, settledAt);
      } catch (err) {
        console.warn("settled listener failed:", errorText(err, 200));
      }
    }
  }
  return answer;
}

/** trackTx's answer for its logged row: from the log once it is settled, else as RPC has it now. */
async function trackedStatus(row: LoggedTx, hash: string): Promise<TxStatus> {
  if (row.status !== "pending") {
    // The indexer may have settled it first (jobs/settle.ts). A success still answers with its return value (a new
    // launch token), which only RPC keeps; if RPC no longer has it, the settled row stands.
    if (row.status === "success") {
      try {
        const s = await txStatus(hash);
        if (s.status === "SUCCESS") return statusOf(row, s.returnValue);
      } catch { /* RPC unreachable: answer from the log */ }
    }
    return statusOf(row);
  }
  const s = await txStatus(hash);
  if (s.status === "PENDING") return { hash, status: "pending" };
  return statusOf(await settle(row, s), s.returnValue);
}

function statusOf(row: LoggedTx, returnValue?: unknown): TxStatus {
  const status = row.status as TxStatus["status"];
  if (status === "pending") return { hash: row.hash, status };
  return {
    hash: row.hash,
    status,
    ...(row.ledger !== null && row.ledger !== undefined ? { ledger: Number(row.ledger) } : {}),
    ...(row.error ? { error: row.error } : {}),
    ...(returnValue !== undefined ? { returnValue } : {}),
    ...(row.fee_charged !== null && row.fee_charged !== undefined ? { feeCharged: String(row.fee_charged) } : {}),
    feePayer: row.fee_payer as TxStatus["feePayer"],
    result: { amountOut: row.result?.amountOut ?? null },
  };
}

/** Records a logged transaction's outcome (§4.8): its status, ledger, the fee charged and what it delivered; then its
 *  plan step, and the sponsorship that paid for it. Settling twice changes nothing. */
export async function settle(row: LoggedTx, s: Settled): Promise<LoggedTx> {
  const status = s.status === "SUCCESS" ? "success" : "failed";
  const result = status === "success" ? outcomeOf(row.step_kind, s) : { amountOut: null };
  const updated = await sql()`
    update lite.tx_log set status = ${status}, ledger = ${s.ledger ?? null}, fee_charged = ${s.feeCharged ?? null},
           error = ${s.error ?? null}, result = ${sql().json(result)}, updated_at = now()
     where hash = ${row.hash} and status = 'pending' returning hash`;
  if (updated.length) {
    if (row.plan_id && row.step_id) {
      const p = await sql()`select steps from lite.plans where id = ${row.plan_id}`;
      if (p.length) {
        const steps = p[0].steps as PlanStep[];
        const i = steps.findIndex((x) => x.id === row.step_id);
        if (i >= 0 && steps[i].status === "submitted") {
          steps[i] = { ...steps[i], status: status === "success" ? "done" : "failed", error: s.error };
          await savePlan(row.plan_id, steps);
        }
      }
    }
    if (row.fee_payer === "sponsor") await settleSponsorship(row.hash, status, s.feeCharged);
  }
  return { ...row, status, ledger: s.ledger ?? null, error: s.error ?? null, fee_charged: s.feeCharged ?? null, result };
}

/** An integer as base units, or null. */
function units(v: unknown): string | null {
  if (typeof v === "bigint") return v.toString();
  if (typeof v === "number" && Number.isSafeInteger(v)) return String(v);
  if (typeof v === "string" && /^-?[0-9]+$/.test(v)) return v;
  return null;
}

/** What a settled step delivered (§6.11): an SDEX path payment's last amount, the last element of Soroswap's amounts,
 *  Aquarius's u128, a curve buy's tokens out or a sell's quote out (v2's buy and sell return that amount itself), what a
 *  Blend withdrawal paid (blendPaid); any other step's return value when it is an amount. Null when it delivered none. */
export function outcomeOf(
  stepKind: string | null | undefined,
  settled: Pick<Settled, "resultXdr" | "returnValue" | "events">,
  net: NetworkConfig = env.network,
): { amountOut: string | null } {
  const rv = settled.returnValue;
  const field = (name: string) => (rv && typeof rv === "object" && !Array.isArray(rv) ? units((rv as Record<string, unknown>)[name]) : null);
  switch (stepKind) {
    case "swap_sdex":
      return { amountOut: pathPaymentOut(settled.resultXdr) };
    case "blend_submit_withdraw":
      return { amountOut: blendPaid(settled.events, net) };
    case "swap_soroswap":
      return { amountOut: Array.isArray(rv) && rv.length > 0 ? units(rv[rv.length - 1]) : null };
    case "launch_buy":
    case "launch_v2_buy":
      return { amountOut: field("tokens_out") ?? units(rv) };
    case "launch_sell":
    case "launch_v2_sell":
      return { amountOut: field("quote_out") ?? units(rv) };
    default:
      return { amountOut: units(rv) };
  }
}

/** What a Blend withdrawal paid, from the transaction's events: the tokens out of each `withdraw` a Blend pool of the
 *  network emitted ([withdraw, asset, from] [tokens_out, b_tokens_burned]). Blend pays a withdrawal of everything the
 *  supply when it lands, its interest until then included, which is more than the plan declared when it was built
 *  (earn.ts submitAmounts); Blend's submit returns the positions left, not the amount. Null when there is none. */
function blendPaid(events: Settled["events"], net: NetworkConfig): string | null {
  const pools = new Set(net.contracts.blendPools.map((p) => p.id));
  let paid: bigint | null = null;
  for (const e of events ?? []) {
    if (!pools.has(e.contract) || e.topics[0] !== "withdraw" || !Array.isArray(e.data)) continue;
    const out = units(e.data[0]);
    if (out === null) continue;
    paid = (paid ?? 0n) + BigInt(out);
  }
  return paid === null ? null : paid.toString();
}

/** The amount a pathPaymentStrictSend delivered, from the transaction's result (a fee-bump's inner one included). */
function pathPaymentOut(resultXdr: string | undefined): string | null {
  if (!resultXdr) return null;
  try {
    let r: any = xdr.TransactionResult.fromXDR(resultXdr, "base64").result();
    if (r.switch().name === "txFeeBumpInnerSuccess") r = r.innerResultPair().result().result();
    if (r.switch().name !== "txSuccess") return null;
    for (const op of r.results() as xdr.OperationResult[]) {
      const tr = op.tr();
      if (tr.switch().name !== "pathPaymentStrictSend") continue;
      const res = tr.pathPaymentStrictSendResult();
      if (res.switch().name !== "pathPaymentStrictSendSuccess") continue;
      return res.success().last().amount().toString();
    }
  } catch { /* not a result we can read */ }
  return null;
}

/** The section a step counts in (§6.11): a swap is `launch` when either side is a launch token, otherwise `spot`; a
 *  send and a dispersal are spot; setup, trustlines, the faucet and restores are `account`; Earn and launches their own;
 *  the Stellar USDC bridge's old steps `bridge` (it is removed; their rows stay). */
export function sectionOf(intent: Pick<Intent, "kind" | "spend" | "receive">, launchTokens: Set<string>): Section | null {
  const k = intent.kind;
  if (k === "swap") {
    const sides = [...Object.keys(intent.spend ?? {}), ...Object.keys(intent.receive ?? {})];
    return sides.some((c) => launchTokens.has(c)) ? "launch" : "spot";
  }
  if (k === "payment" || k === "disperse") return "spot";
  if (k === "trust" || k === "activate" || k === "faucet" || k === "restore") return "account";
  if (k.startsWith("earn_")) return "earn";
  if (k.startsWith("launch_")) return "launch";
  if (k === "approve" || k === "bridge_out") return "bridge";
  return null;
}
