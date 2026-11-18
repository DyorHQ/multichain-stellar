// Plans: what the API builds for a user action, step by step (docs/DESIGN-stellar-parity.md §4.8, §6.8;
// docs/DESIGN-stellar-native.md §2.4). A step is built when it can be (the first at once, later ones after the previous
// step confirms, so sequence numbers and simulations are always fresh), must fit the fee cap and pass the verifier, and
// is stored; a plan that sends more XLM than the account has is refused before anyone signs it. DyorHQ pays every
// step's network fee: the transaction the user signs declares a fee of 0, and when it is sent the sponsor wraps it in a
// fee-bump that bids the network's going rate, once the sponsorship is reserved against the account's daily allowance
// (sponsor.ts). An account's setup is the sponsor's own transaction. A simulation that finds archived data puts a
// restore step before the step that needs it (§4.9).
import type { PlanStep as StepView, PlanView, Section, SponsorReason, StepKind, TxStatus } from "./contract.ts";
import { sql } from "./db.ts";
import { env } from "./env.ts";
import { assertAffordable, baseReserve, feeCeiling, inclusionFee, Need, positionOf } from "./fees.ts";
import { ApiError, bad, notFound, redactUrls } from "./http.ts";
import { assetById, contractAllowlist, NetworkConfig } from "./networks.ts";
import { launchTokensAmong } from "./assets.ts";
import { assertSponsorAvailable, releaseSponsorship, reserveSponsorship, settleSponsorship, sponsorshipSent } from "./sponsor.ts";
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
  sponsor,
  sponsoredFee,
  sponsoredInner,
  sponsorFeeBump,
  Transaction,
  txStatus,
  withInclusionBid,
  xdr,
} from "./stellar.ts";
import { Intent, verifyFeePayer, verifyTransaction, VerifyError } from "./verify.ts";

/** What createPlan() and buildStep() answer: the plan as the phone sees it (contract.ts). */
export type { PlanView };

export interface StepSpec {
  kind: string;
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
  /** The built transaction's own fee, stroops: 0 for a step the sponsor's fee-bump pays. */
  maxFee?: string;
  feePayer?: "user" | "sponsor";
  sponsorReason?: SponsorReason | null;
  reserveDelta?: number;
  /** Base reserves the sponsor holds for the step once it lands (a trustline: 1; a setup: the account's 2 and USDC's). */
  sponsoredReserves?: number;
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
    sponsor: sponsor().publicKey(),
    passphrase: env.network.passphrase,
    allowedContracts: new Set([...Object.values(allow).flat(), ...extra]),
  };
}

// ------------------------------------------------------------------------------------------------ step kinds and payers

const STEP_KINDS: ReadonlySet<string> = new Set<StepKind>([
  "payment", "payment_token", "trust", "activate", "restore", "swap_sdex", "swap_soroswap", "swap_aquarius",
  "blend_submit_deposit", "blend_submit_withdraw", "launch_create", "launch_buy", "launch_sell", "launch_graduate",
  "launch_claim", "token_approve", "cctp_burn", "disperse",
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

/** Who pays a step: DyorHQ, always. An account's setup is the sponsor's own transaction (`setup`); every other step
 *  is the user's, with a fee of 0, inside the sponsor's fee-bump (`network_fee`). */
function payerOf(kind: StepKind | null): { feePayer: "sponsor"; sponsorReason: SponsorReason } {
  return { feePayer: "sponsor", sponsorReason: kind === "activate" ? "setup" : "network_fee" };
}

function feeTooHigh(fee: bigint, max: bigint): ApiError {
  return new ApiError(422, "fee_too_high", "The network fee is unusually high right now. Nothing was sent. Try again in a minute.", {
    fee: fee.toString(),
    max: max.toString(),
  });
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

/** Runs `spec`'s builder. A transaction of the user's then declares a fee of 0, for the sponsor's fee-bump to pay
 *  (stellar.ts sponsoredInner); the sponsor's own (an account's setup) bids the network's going rate for inclusion. */
async function make(user: string, spec: StepSpec): Promise<BuiltTx> {
  const builder = builders.get(spec.kind);
  if (!builder) throw new Error(`no builder for ${spec.kind}`);
  const built = await builder(user, spec);
  if (built.tx.source !== sponsor().publicKey()) return { ...built, tx: sponsoredInner(built.tx) };
  const bid = await inclusionFee(sorobanDataOf(built.tx) ? "soroban" : "classic");
  return { ...built, tx: withInclusionBid(built.tx, bid) };
}

/** The network's going bid for `tx`'s kind of transaction, per operation. */
function bidFor(tx: Transaction): Promise<bigint> {
  return inclusionFee(sorobanDataOf(tx) ? "soroban" : "classic");
}

/** Builds a step: the transaction, its fee checks and the verifier's. What DyorHQ would pay for it must fit the fee
 *  cap and, for a step its fee-bump pays, the account's allowance today (429 sponsor_limit otherwise, before anyone
 *  signs). */
async function build(user: string, step: PlanStep): Promise<PlanStep> {
  const { spec } = step;
  const made = await make(user, spec);
  const { tx, intent } = made;
  const kind = builtKindOf(made, spec);
  const policy = env.network.feePolicy;
  const payer = payerOf(kind);
  const reserves = BigInt(made.sponsoredReserves ?? 0) * (made.sponsoredReserves ? await baseReserve() : 0n);
  if (payer.sponsorReason === "setup") {
    const fee = BigInt(tx.fee);
    if (fee > policy.activationMaxFee) throw feeTooHigh(fee, policy.activationMaxFee);
  } else {
    const fee = sponsoredFee(tx, await bidFor(tx));
    if (fee > policy.maxFee) throw feeTooHigh(fee, policy.maxFee);
    await assertSponsorAvailable(user, "fee", null, fee, reserves);
  }
  // Nobody signs here: the step goes out unsigned, and the sponsor signs only in submitStep, after its sponsorship is
  // reserved.
  const ctx = verifyContext(user, await launchTokensIn(intent, tx));
  try {
    verifyTransaction(tx, intent, ctx);
    // The phone believes DyorHQ pays only where it can check it (a fee of 0, or the sponsor's own setup): so must the
    // step we hand out.
    const checked = verifyFeePayer(tx, intent, payer, ctx);
    if (payer.sponsorReason !== checked) throw new VerifyError(`the step's payer is ${checked}, not ${payer.sponsorReason}`);
  } catch (err) {
    // A builder produced something the phone would refuse: never hand it out.
    console.error("self-check failed", spec.kind, err);
    throw new ApiError(500, "self_check_failed", "We built a transaction that didn't pass our own checks. Nothing was sent.", {
      reason: err instanceof VerifyError ? err.message : String(err),
    });
  }
  return {
    ...step,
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
    reserveDelta: 0,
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
async function buildAt(user: string, steps: PlanStep[], idx: number): Promise<PlanStep[]> {
  const step = steps[idx];
  try {
    const built = await build(user, step);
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
      console.warn("restore step refused", step.spec.kind, String((refused as Error).message ?? refused).slice(0, 200));
      throw err;
    }
    // The step waits, unbuilt: whatever an earlier build left (an envelope, its fee) no longer stands.
    const waiting: PlanStep = { id: step.id, label: step.label, spec: step.spec, status: "pending" };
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

/** What `steps` take from the user's spendable XLM: the XLM they send. Their fees and their new entries' reserves
 *  are DyorHQ's. */
function needOf(steps: PlanStep[]): Need {
  const xlm = assetById(env.network, XLM_ID)!.contract;
  let amount = 0n;
  for (const s of steps) {
    if (s.status === "done" || s.status === "submitted") continue;
    amount += s.intent ? BigInt(s.intent.spend[xlm] ?? "0") : specXlmSpend(s.spec);
  }
  return { fee: 0n, reserve: 0n, amount };
}

/** Refuses, before anyone signs, a plan that sends more XLM than the user's account can spend, from steps[from] on
 *  (§4.6). An account with 0 XLM runs any plan that sends none. */
async function assertPlanAffordable(user: string, steps: PlanStep[], from: number): Promise<void> {
  const need = needOf(steps.slice(from));
  if (need.amount === 0n) return;
  const position = positionOf(await classicBalances(user), await baseReserve());
  // A missing account can't run a step of its own anyway: its builders answer account_inactive.
  if (!position) return;
  assertAffordable({ spendable: BigInt(position.spendable), minBalance: BigInt(position.minBalance) }, need);
}

// ------------------------------------------------------------------------------------------------ plans

/** A step as the phone sees it (§6.8). `maxFee` is the most it can cost its signer: 0 for a step the sponsor's
 *  fee-bump pays, built or not; an account's setup states the sponsor's own fee (its ceiling until it is built). */
async function stepView(s: PlanStep): Promise<StepView> {
  const kind = s.stepKind ?? stepKindOf(s.spec);
  const payer = payerOf(kind);
  const unbuilt = payer.sponsorReason === "setup" ? (await feeCeiling("activate")).toString() : "0";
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
    maxFee: s.maxFee ?? unbuilt,
    feePayer: payer.feePayer,
    sponsorReason: payer.sponsorReason,
    reserveDelta: 0,
  };
}

async function view(id: string, kind: string, expiresAt: Date | string, steps: PlanStep[]): Promise<PlanView> {
  const views = await Promise.all(steps.map(stepView));
  return {
    planId: id,
    kind,
    expiresAt: new Date(expiresAt).toISOString(),
    steps: views,
    // Nothing is the user's to pay: no fee, and no reserve on their own balance.
    fees: { userMax: "0", sponsored: true, newReserves: 0 },
  };
}

export async function createPlan(user: string, kind: string, steps: { label: string; spec: StepSpec }[]): Promise<PlanView> {
  if (steps.length === 0) throw bad("empty_plan", "Nothing to do.");
  let all: PlanStep[] = steps.map((s, i) => ({ id: `s${i + 1}`, label: s.label, spec: s.spec, status: "pending" }));
  all = await buildAt(user, all, 0);
  await assertPlanAffordable(user, all, 0);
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
export async function buildStep(user: string, planId: string, stepId: string): Promise<PlanView> {
  const plan = await loadPlan(user, planId);
  const idx = plan.steps.findIndex((s) => s.id === stepId);
  if (idx < 0) throw notFound("Step");
  const step = plan.steps[idx];
  if (step.status === "submitted" || step.status === "done") throw new ApiError(409, "already_sent", "This step was already sent.");
  if (plan.steps.slice(0, idx).some((s) => s.status !== "done")) throw new ApiError(409, "not_ready", "Finish the previous step first.");
  plan.steps = await buildAt(user, plan.steps, idx);
  await assertPlanAffordable(user, plan.steps, idx);
  await savePlan(planId, plan.steps);
  return await view(planId, plan.kind, plan.expiresAt, plan.steps);
}

/** Sends a signed step (§4.8; DESIGN-stellar-native §2.4): the hash must be the step's and the signature the user's,
 *  and the verifier must pass it again. Then DyorHQ's sponsorship is reserved (the fee it would pay, and the reserves
 *  it would hold, against the caps), and only then does the sponsor sign: the setup itself, or its half of a trustline's
 *  sponsorship, and the fee-bump that carries the user's transaction at the network's going rate. Refused, nothing was
 *  sent: the step fails, and the sponsorship is released. Unconfirmed (RPC gave no answer), it may land: it counts as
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
  const setup = step.feePayer === "sponsor" && step.sponsorReason === "setup";
  // A step built before DyorHQ paid every fee declares one of the user's own: it is built again, with none.
  if (!setup && tx.fee !== "0") throw new ApiError(409, "stale_step", "This was prepared before network fees were free. Nothing was sent. Review it again.");
  if (BigInt(tx.fee) > policy.maxFee) throw feeTooHigh(BigInt(tx.fee), policy.maxFee);
  try {
    verifyTransaction(tx, step.intent, verifyContext(user, await launchTokensIn(step.intent, tx)));
  } catch (err) {
    if (!(err instanceof VerifyError)) throw err;
    throw new ApiError(500, "self_check_failed", "We built a transaction that didn't pass our own checks. Nothing was sent.", { reason: err.message });
  }

  const sp = sponsor();
  const reserves = step.sponsoredReserves ? BigInt(step.sponsoredReserves) * (await baseReserve()) : 0n;
  let sponsorship: string | null = null;
  let hash: string;
  // What the sponsor's transaction declares: the setup's own fee, or the fee-bump's.
  let paid = 0n;
  try {
    if (setup) {
      // The sponsor signs only now, once the sponsorship is reserved (the caps counted it), and only the transaction
      // the step's hash names: the envelope the user was handed carries no signature of DyorHQ's.
      paid = BigInt(tx.fee);
      sponsorship = await reserveSponsorship(user, "activate", ip, paid, reserves);
      tx.sign(sp);
      hash = await sendSigned(tx, "sponsor");
    } else {
      const bid = await bidFor(tx);
      paid = sponsoredFee(tx, bid);
      if (paid > policy.maxFee) throw feeTooHigh(paid, policy.maxFee);
      sponsorship = await reserveSponsorship(user, "fee", ip, paid, reserves);
      // A trustline's sponsoring half is the sponsor's operation, so the transaction needs its signature too.
      if (tx.operations.some((op) => op.source === sp.publicKey())) tx.sign(sp);
      hash = await sendSigned(sponsorFeeBump(tx, bid, policy.maxFee), "sponsor");
    }
  } catch (err) {
    if (!(err instanceof SendUnconfirmed)) {
      if (sponsorship) await releaseSponsorship(sponsorship);
      plan.steps[idx] = { ...step, status: "failed", error: (err as Error).message };
      await savePlan(planId, plan.steps);
      throw err;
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
              ${"sponsor"}, ${step.stepKind ?? null}, ${sectionOf(intent, launches)})`;
    plan.steps[idx] = { ...step, status: "submitted", txHash: hash };
    await savePlan(planId, plan.steps);
  } catch (err) {
    console.error("submit: sent, bookkeeping failed", hash, redactUrls((err as Error).message ?? String(err)).slice(0, 300));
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

/** Status of a logged transaction; settles its log row, plan step and sponsorship when it lands. */
export async function trackTx(user: string, hash: string): Promise<TxStatus> {
  if (!/^[0-9a-f]{64}$/.test(hash)) throw notFound("Transaction");
  const rows = await sql()`
    select hash, status, plan_id, step_id, step_kind, fee_payer, ledger, error, fee_charged, result
      from lite.tx_log where hash = ${hash} and address = ${user}`;
  if (rows.length === 0) throw notFound("Transaction");
  const row = rows[0] as unknown as LoggedTx;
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
 *  allowances and bridging `bridge`. */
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
