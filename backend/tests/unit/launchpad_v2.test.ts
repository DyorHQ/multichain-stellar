// Launchpad v2's backend module (docs/DESIGN-stellar-contracts-v2.md §20.2–20.3), against a fake RPC and Horizon that
// answer as launchpad-v2, its launch token, the lp-locker and a Soroswap pair do, with the authorization trees their
// simulations record:
// - the economics block: the 10 XLM fee booked, venues (no Aquarius while it is off, O7), per-quote venue rules,
//   durations with fallbackDelay and harvestInterval, the harvest split and the exclusion floor, terms from
//   preview_launch_terms;
// - live reads: status with every time, the refund rate and a failure named from v2_errors.ts (recorded, or simulated
//   now), rewards in both assets, the recipient, a pending takeover and owed fees; the launch-wide reads kept 15 s per
//   launch and shared by every caller, owner's views and public views alike (answers only, a stuck launch whose
//   graduation RPC couldn't simulate not kept, one read in flight shared by the requests that arrive within 10 s, at
//   most 500 launches, the oldest read dropped first and a launch read again moved to the back, the recorded failure
//   asked only for a stuck launch read anew, all of a launch's dropped when GET /v1/tx/:hash answers one of its v2
//   steps settled, whether that answer settles it or finds it settled, and whatever another settled listener throws),
//   an owner's view reading them anew when the user's own step on the launch settled after they were read (or less
//   than 5 s before), or when that can't be looked up, while another user's step, a pending one and the public view of
//   the user's ?address= keep them (the lookup's statement, its window derived from a user's transaction's validity,
//   run on Postgres by backend/tests/sql/launch_state_test.sql), the viewer's own reads every time, starting beside the
//   launch-wide ones, and what depends on the time worked out on each request; through GET /v1/launches/:token/state,
//   a ceiling counted once, before anything is read, only for a request that simulates (state with a session,
//   state_public without one), each closing its own side of the route at 0 or unreadable, a kept view included, and
//   refused when the counter can't answer, and the public view cached only for what is left of its reads' 15 s;
// - the XLM a launch needs (F18, V12): insufficient_xlm with the shortfall, and Max leaving exactly the minimum
//   balance, the offers' XLM, the fee, the network fee and the buffer behind, with and without subentries and offers;
// - every builder's intent: its calls, a spend that covers exactly what its simulated authorization takes, and the
//   display the review shows, which names generation 2 and, on a launch's own step, the launch; the launch's terms
//   passed by value; refunds burning tokens at the fixed rate; labels
//   naming the launch's own venue; the fallback refused before fallback_at;
// - recipient changes: without holder sharing, the harvest first when the locker's interval allows (F3), and the
//   recipient's part of the backlog one round can't take (V7); with sharing on, neither (harvests pay the holders);
//   the plan made again once when the keeper harvests first;
// - the server verifier (verify.ts, with v2's call rules) passes every builder's step against its own intent, and
//   plans.ts runs it on every step it builds: each step built through createPlan, as the API builds it, with its own
//   v2 step kind; a step the verifier refuses is never handed out.
import { Account, Address, Keypair, nativeToScVal, Operation, scValToNative, SorobanDataBuilder, StrKey, Transaction, TransactionBuilder, xdr } from "@stellar/stellar-sdk";
import { assert, assertEquals, assertMatch, assertRejects, assertThrows } from "jsr:@std/assert@1";
import { fakeSql, OTHER, RateCounts, setTestEnv, USER, userToken } from "../fixtures/routes/harness.ts";

setTestEnv();

const C = (n: number) => StrKey.encodeContract(new Uint8Array(32).fill(n) as any);
const G = (n: number) => StrKey.encodeEd25519PublicKey(new Uint8Array(32).fill(n) as any);
const H = (n: number) => n.toString(16).padStart(2, "0").repeat(32);

const EXEC = C(1);
const LOCKER = C(2);
const PAD = C(4);
const EXEC_AQUA = C(10);
const TOKEN = C(20);
const POOL = C(21);
const PREDICTED = C(22);
const TREASURY = G(5);
const ME = USER.publicKey();
const NEXT = OTHER.publicKey();

// testnet's v2 deployment, bundled as the owner's file will be (deployments/index.ts BUNDLED_V2), before anything reads
// env.network.
const { BUNDLED_V2, DURATION_SETS_V2 } = await import("../../supabase/functions/_shared/deployments/index.ts");
const DURATIONS = DURATION_SETS_V2.production.launch;
(BUNDLED_V2 as Record<string, Record<string, unknown>>)["testnet-v2"] = {
  network: "testnet",
  deployment: "testnet",
  name: "testnet-v2",
  generation: 1,
  deployer: G(1),
  contracts: { execSoroswap: EXEC, lpLocker: LOCKER, launchpadV2: PAD },
  wasmHashes: { launchpadV2: H(1), launchTokenV2: H(2), execSoroswap: H(3), lpLocker: H(4) },
  venues: [{ id: 0, kind: "Soroswap", executor: EXEC, feeFraction: 0, enabled: true }],
  quotes: {},
  aquarius: { enabled: false, reason: "--aquarius off" },
  durations: { set: "production", launch: DURATIONS },
  ttl: { threshold: 120_960, extend_to: 518_400 },
  deployLedger: 5_300_000,
  deployedAt: "2026-10-15T18:00:00.000Z",
};

const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { TESTNET } = await import("../../supabase/functions/_shared/networks.ts");
const { ApiError } = await import("../../supabase/functions/_shared/http.ts");
const { createPlan, onStepSettled, registerBuilder, verifyContext } = await import("../../supabase/functions/_shared/plans.ts");
type StepSpec = import("../../supabase/functions/_shared/plans.ts").StepSpec;
const { feeEstimates } = await import("../../supabase/functions/_shared/fees.ts");
const { verifyTransaction, VerifyError } = await import("../../supabase/functions/_shared/verify.ts");
const { forgetLocalCounts } = await import("../../supabase/functions/_shared/ratelimit.ts");
const v2 = await import("../../supabase/functions/_shared/launchpad_v2.ts");

// As the API registers them with its routes (CT-18).
for (const [kind, builder] of Object.entries(v2.LAUNCH_V2_BUILDERS)) registerBuilder(kind, builder);

const XLM = TESTNET.assets.find((a) => a.id === "XLM")!.contract;
const USDC_ASSET = TESTNET.assets.find((a) => a.id === "USDC")!;
const USDC = USDC_ASSET.contract;
const HOUR = 3_600;
const nowS = () => Math.floor(Date.now() / 1000);

// ------------------------------------------------------------------------------------------------ values

const i128 = (n: bigint | number) => nativeToScVal(BigInt(n), { type: "i128" });
const u32 = (n: number) => nativeToScVal(n, { type: "u32" });
const u64 = (n: bigint | number) => nativeToScVal(BigInt(n), { type: "u64" });
const addr = (a: string) => new Address(a).toScVal();
const bool = (b: boolean) => xdr.ScVal.scvBool(b);
const str = (s: string) => nativeToScVal(s, { type: "string" });
const vec = (items: xdr.ScVal[]) => xdr.ScVal.scvVec(items);
const none = () => xdr.ScVal.scvVoid();
const struct = (fields: Record<string, xdr.ScVal>) =>
  xdr.ScVal.scvMap(Object.keys(fields).sort().map((k) => new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol(k), val: fields[k] })));
const contractError = (code: number) => ({ error: `HostError: Error(Contract, #${code})\n\nEvent log (newest first):\n   0: [Diagnostic Event] topics:[error, Error(Contract, #${code})]` });

// ------------------------------------------------------------------------------------------------ the fake chain

type Kind = 0 | 1 | 2 | 3;
interface VenueRow {
  id: number;
  kind: Kind;
  executor: string;
  feeFraction: number;
}

const SOROSWAP: VenueRow = { id: 0, kind: 0, executor: EXEC, feeFraction: 0 };
const AQUARIUS: VenueRow = { id: 1, kind: 1, executor: EXEC_AQUA, feeFraction: 30 };
const QA_VENUE: VenueRow = { id: 2, kind: 3, executor: C(6), feeFraction: 0 };

/** Everything the fake chain answers from; each test starts from `fresh()` and changes what it needs. */
interface World {
  launchFee: bigint;
  venues: VenueRow[];
  quotes: Record<string, { allowed: number[]; fallback: number; enabled: boolean; phantom: bigint; threshold: bigint }>;
  /** Changes to the terms preview_launch_terms answers (a deployment the app doesn't pin). */
  terms: { locker?: string; harvestInterval?: number; executor?: string; feeAsset?: string };
  launch: { venue: VenueRow; fallback: VenueRow; venueLocked: boolean; sharing: boolean; quote: string; symbol: string };
  curve: {
    phase: 0 | 1 | 2 | 3;
    completedAt: number;
    stuckSince: number;
    fallbackAllowed: boolean;
    creatorFees: bigint;
    pool: string | null;
    refundQuote: bigint;
    refundSupply: bigint;
    refunded: bigint;
  };
  recipient: string;
  takeover: { new: string; effective: number; expires: number } | null;
  owed: bigint;
  /** The viewer's coins (the token's balance), or, for an address listed in `holdings`, that address's. */
  held: bigint;
  holdings?: Record<string, bigint>;
  pending: [bigint, bigint];
  queued: [bigint, bigint, number];
  /** Each reward pool's reward per share (quote, token): 0 until the coin's first release. */
  acc: [bigint, bigint];
  /** RPC's latest ledger, and how far it moves on after each read of it (a ledger closing while a build waits). */
  latest: number;
  ledgersPerRead: number;
  position: { lp: bigint; principal: bigint; lastHarvest: number; kind: Kind } | null;
  pair: { token: bigint; quote: bigint; total: bigint };
  graduate: xdr.ScVal | { error: string };
  /** What the locker's harvest answers when simulated (it may change the world first: the keeper harvesting). */
  harvest: () => Answer;
  /** A simulation's minResourceFee for a launch with this initial buy. */
  launchFee_: (initialBuy: bigint) => number;
  account: { xlm: string; selling?: string; subentries?: number; sponsoring?: number; sponsored?: number; usdc?: string };
  /** RPC answers nothing. */
  down: boolean;
  /** How RPC answers getHealth: at once, with an error, or only after `HEALTH_HOLD_MS` (`healthHeld` settles then). */
  health: "answers" | "fails" | "holds";
  healthHeld: Promise<void>;
}

/** How long RPC holds a getHealth call when `World.health` says it holds. */
const HEALTH_HOLD_MS = 3_000;

// What a v2 step's simulation asks for: within the smallest v2 fee class's ceiling (a claim's, 250,000) once prepare()
// adds its margin.
const SIM_FEE = 150_000;
/** What prepare() makes of SIM_FEE: the margin (stellar.ts withResourceMargin) plus the 100-stroop inclusion bid. */
const TX_FEE = (fee: number) => (BigInt(fee) * 115n + 99n) / 100n + 50_000n + 100n;

function fresh(): World {
  return {
    launchFee: 100_000_000n,
    venues: [SOROSWAP],
    quotes: {
      [XLM]: { allowed: [], fallback: 0, enabled: true, phantom: 20_000_000_000n, threshold: 43_245_553_200n },
      [USDC]: { allowed: [], fallback: 0, enabled: true, phantom: 200_000_000n, threshold: 432_455_532n },
    },
    terms: {},
    launch: { venue: SOROSWAP, fallback: SOROSWAP, venueLocked: false, sharing: true, quote: XLM, symbol: "ECAT" },
    curve: { phase: 0, completedAt: 0, stuckSince: 0, fallbackAllowed: false, creatorFees: 0n, pool: null, refundQuote: 0n, refundSupply: 0n, refunded: 0n },
    recipient: ME,
    takeover: null,
    owed: 0n,
    held: 0n,
    pending: [0n, 0n],
    queued: [0n, 0n, 0],
    acc: [0n, 0n],
    latest: 5_300_000,
    ledgersPerRead: 0,
    position: null,
    pair: { token: 4_000_000n, quote: 1_000_000n, total: 2_000_000n },
    graduate: vec([xdr.ScVal.scvSymbol("Graduated"), addr(POOL)]),
    harvest: () => ok(vec([i128(1n), i128(1n)])),
    launchFee_: () => SIM_FEE,
    account: { xlm: "100.0000000" },
    down: false,
    health: "answers",
    healthHeld: Promise.resolve(),
  };
}

let world = fresh();
/** The contract functions the fake RPC was asked to run, in order. */
let calls: string[] = [];
/** Launches launchpad-v2 knows besides TOKEN, each answering as TOKEN does (reset() forgets them). */
const otherLaunches = new Set<string>();
const isLaunch = (token: unknown) => token === TOKEN || otherLaunches.has(String(token));
/** While set, every RPC request waits for it to settle (a read held in flight). */
let rpcHeld: Promise<void> | null = null;
/** While set, each simulation waits for it before it is answered, given the contract function it runs and the
 *  transaction's XDR (each read's own, since every simulation has a fresh source account; a hedged simulation sent
 *  again has the same): it may hold one call, or throw to fail that call as an unreachable RPC does. */
let simGate: ((fn: string, tx: string) => Promise<void>) | null = null;
/** The latest ledger when each function was last simulated. */
const simulatedAt = new Map<string, number>();

const venueSv = (v: VenueRow) =>
  struct({ id: u32(v.id), kind: u32(v.kind), executor: addr(v.executor), params: struct({ fee_fraction: u32(v.feeFraction) }), enabled: bool(true) });
const durationsSv = (d: object) => struct(Object.fromEntries(Object.entries(d).map(([k, v]) => [k, u64(v)])));
const SCHEDULE = vec([9_800, 2_500, 300, 30].map(u32));

function termsSv(quote: string, venueId: number): xdr.ScVal | { error: string } {
  const q = world.quotes[quote];
  if (!q || !q.enabled) return contractError(10_103);
  const venue = world.venues.find((v) => v.id === venueId);
  if (!venue || (q.allowed.length > 0 && !q.allowed.includes(venueId))) return contractError(10_109);
  const fallback = world.venues.find((v) => v.id === q.fallback)!;
  const executor = world.terms.executor;
  return struct({
    supply: i128(10_000_000_000_000_000n),
    fee_bps: u32(100),
    protocol_share_bps: u32(5_000),
    max_creator_fee_bps: u32(1_000),
    snipe_schedule: SCHEDULE,
    snipe_step_secs: u32(5),
    launch_fee: i128(world.launchFee),
    fee_asset: addr(world.terms.feeAsset ?? XLM),
    quote: addr(quote),
    phantom: i128(q.phantom),
    threshold: i128(q.threshold),
    venue: venueSv(executor ? { ...venue, executor } : venue),
    fallback: venueSv(fallback),
    venue_locked: bool(q.allowed.length > 0 && !q.allowed.includes(q.fallback)),
    locker: addr(world.terms.locker ?? LOCKER),
    token_wasm_hash: xdr.ScVal.scvBytes(Buffer.from(H(2), "hex")),
    durations: durationsSv({ ...DURATIONS, ...(world.terms.harvestInterval ? { harvest_interval: world.terms.harvestInterval } : {}) }),
  });
}

function launchSv(): xdr.ScVal {
  const l = world.launch;
  return struct({
    token: addr(TOKEN),
    creator: addr(ME),
    quote: addr(l.quote),
    name: str("E2E Cat"),
    symbol: str(l.symbol),
    uri: str(""),
    nonce: u64(7),
    created_ledger: u32(5_300_100),
    created_at: u64(nowS() - 10 * HOUR),
    fee_bps: u32(100),
    protocol_share_bps: u32(5_000),
    creator_fee_bps: u32(100),
    snipe_schedule: SCHEDULE,
    snipe_step_secs: u32(5),
    venue: venueSv(l.venue),
    fallback: venueSv(l.fallback),
    venue_locked: bool(l.venueLocked),
    holder_sharing: bool(l.sharing),
    launch_fee_paid: i128(100_000_000n),
  });
}

function curveSv(): xdr.ScVal {
  const c = world.curve;
  return struct({
    phantom: i128(20_000_000_000n),
    threshold: i128(43_245_553_200n),
    quote_reserve: i128(30_000_000_000n),
    token_reserve: i128(6_000_000_000_000_000n),
    real_quote: i128(c.phase === 1 ? 43_245_553_200n : 10_000_000_000n),
    creator_fees: i128(c.creatorFees),
    protocol_fees: i128(0n),
    launch_fee_due: i128(100_000_000n),
    holder_fees_total: i128(0n),
    phase: u32(c.phase),
    completed_at: u64(c.completedAt),
    stuck_since: u64(c.stuckSince),
    fallback_allowed: bool(c.fallbackAllowed),
    pool: c.pool ? addr(c.pool) : none(),
    graduated_venue: c.phase === 2 ? u32(world.launch.venue.id) : none(),
    burned: i128(0n),
    refund_quote: i128(c.refundQuote),
    refund_supply: i128(c.refundSupply),
    refunded: i128(c.refunded),
  });
}

/** launchpad-v2's status(): graduation.rs `status`. */
function statusSv(): xdr.ScVal {
  const c = world.curve;
  const completed = c.phase === 1;
  const stuck = completed && c.stuckSince > 0;
  const after = (secs: number) => (stuck ? c.stuckSince + secs : 0);
  let fallbackAt = after(DURATIONS.fallback_delay);
  if (stuck && world.launch.venueLocked && !c.fallbackAllowed) fallbackAt = Math.max(fallbackAt, c.stuckSince + DURATIONS.locked_fallback);
  return struct({
    phase: u32(c.phase),
    completed_at: u64(c.completedAt),
    stuck_since: u64(c.stuckSince),
    mark_stuck_at: u64(completed ? c.completedAt + DURATIONS.grace : 0),
    fallback_at: u64(fallbackAt),
    rescue_admin_at: u64(after(DURATIONS.rescue_admin)),
    rescue_public_at: u64(after(DURATIONS.rescue_public)),
    refund_quote: i128(c.refundQuote),
    refund_supply: i128(c.refundSupply),
  });
}

const RESERVES = () => vec([i128(world.pair.token), i128(world.pair.quote)]);

/** An authorization tree node: `contract.fn(args)`, with what it calls that needs the same signature. */
function invocation(contract: string, fn: string, args: xdr.ScVal[], subs: xdr.SorobanAuthorizedInvocation[] = []): xdr.SorobanAuthorizedInvocation {
  return new xdr.SorobanAuthorizedInvocation({
    function: xdr.SorobanAuthorizedFunction.sorobanAuthorizedFunctionTypeContractFn(
      new xdr.InvokeContractArgs({ contractAddress: new Address(contract).toScAddress(), functionName: fn, args }),
    ),
    subInvocations: subs,
  });
}

/** The source account's authorization of the called function (as recording simulation answers it). */
const signed = (contract: string, fn: string, args: xdr.ScVal[], subs: xdr.SorobanAuthorizedInvocation[] = []) =>
  [new xdr.SorobanAuthorizationEntry({ credentials: xdr.SorobanCredentials.sorobanCredentialsSourceAccount(), rootInvocation: invocation(contract, fn, args, subs) })];

type Answer = { value: xdr.ScVal; auth?: xdr.SorobanAuthorizationEntry[]; fee?: number } | { error: string };
const ok = (value: xdr.ScVal, auth: xdr.SorobanAuthorizationEntry[] = []): Answer => ({ value, auth });

function answer(contract: string, fn: string, args: xdr.ScVal[]): Answer {
  const arg = (i: number) => scValToNative(args[i]);
  if (contract === PAD) {
    if (["get_launch", "get_curve", "status", "creator_fee_recipient", "pending_recipient_change", "quote_buy", "quote_sell", "quote_refund"].includes(fn) && !isLaunch(arg(0))) {
      return contractError(10_111);
    }
    switch (fn) {
      case "config":
        return ok(struct({
          admin: addr(G(2)),
          guardian: addr(G(3)),
          treasury: addr(TREASURY),
          xlm: addr(XLM),
          token_wasm_hash: xdr.ScVal.scvBytes(Buffer.from(H(2), "hex")),
          locker: addr(LOCKER),
          soroswap_factory: addr(TESTNET.contracts.soroswapFactory),
          aquarius_router: addr(TESTNET.contracts.aquariusRouter!),
          supply: i128(10_000_000_000_000_000n),
          fee_bps: u32(100),
          protocol_share_bps: u32(5_000),
          max_creator_fee_bps: u32(1_000),
          snipe_schedule: SCHEDULE,
          snipe_step_secs: u32(5),
          launch_fee: i128(world.launchFee),
          launches_enabled: bool(true),
          whitelist_enabled: bool(false),
          durations: durationsSv(DURATIONS),
          ttl: struct({ threshold: u32(120_960), extend_to: u32(518_400) }),
        }));
      case "venues":
        return ok(vec(world.venues.map(venueSv)));
      case "quote_economics": {
        const q = world.quotes[arg(0)];
        return ok(q ? struct({ phantom: i128(q.phantom), threshold: i128(q.threshold), enabled: bool(q.enabled), venues_allowed: vec(q.allowed.map(u32)), fallback_venue: u32(q.fallback) }) : none());
      }
      case "preview_launch_terms": {
        const t = termsSv(arg(0), arg(1));
        return t instanceof xdr.ScVal ? ok(t) : t;
      }
      case "token_address":
        return ok(addr(PREDICTED));
      case "launch": {
        const p = scValToNative(args[1]);
        const fee = scValToNative(args[2]).launch_fee as bigint;
        const subs = [
          ...(fee > 0n ? [invocation(XLM, "transfer", [addr(ME), addr(PAD), i128(fee)])] : []),
          ...(p.initial_buy > 0n ? [invocation(String(p.quote), "transfer", [addr(ME), addr(PAD), i128(p.initial_buy)])] : []),
        ];
        return { value: addr(PREDICTED), auth: signed(PAD, fn, args, subs), fee: world.launchFee_(p.initial_buy) };
      }
      case "get_launch":
        return ok(launchSv());
      case "get_curve":
        return ok(curveSv());
      case "status":
        return ok(statusSv());
      case "creator_fee_recipient":
        return ok(addr(world.recipient));
      case "pending_recipient_change": {
        const t = world.takeover;
        return ok(t ? struct({ new: addr(t.new), effective_at: u64(t.effective), expires_at: u64(t.expires) }) : none());
      }
      case "creator_owed":
        return ok(i128(world.owed));
      case "quote_buy":
        return ok(struct({ used: i128(arg(2)), net: i128(arg(2)), base_fee: i128(1_000_000n), creator_fee: i128(1_000_000n), snipe_fee: i128(0n), tokens_out: i128(11_952_000_000_000n) }));
      case "quote_sell":
        return ok(struct({ gross: i128(100_000_000n), base_fee: i128(1_000_000n), creator_fee: i128(1_000_000n), quote_out: i128(98_000_000n) }));
      case "quote_refund":
        if (world.curve.phase !== 3) return contractError(10_118);
        return ok(i128((BigInt(arg(1)) * world.curve.refundQuote) / world.curve.refundSupply));
      case "buy":
        return ok(i128(1n), signed(PAD, fn, args, [invocation(world.launch.quote, "transfer", [addr(ME), addr(PAD), args[2]])]));
      case "sell":
        return ok(i128(1n), signed(PAD, fn, args, [invocation(TOKEN, "transfer", [addr(ME), addr(PAD), args[2]])]));
      case "refund":
        return ok(i128(1n), signed(PAD, fn, args, [invocation(TOKEN, "burn", [addr(ME), args[2]])]));
      case "graduate":
      case "graduate_fallback":
        return world.graduate instanceof xdr.ScVal ? ok(world.graduate) : world.graduate;
      case "mark_stuck":
      case "rescue":
      case "execute_recipient_change":
        return ok(none());
      case "claim_creator_fees":
        return ok(i128(world.curve.creatorFees));
      case "claim_owed":
        return ok(i128(world.owed));
      case "transfer_creator_fee_recipient":
      case "cancel_recipient_change":
        return ok(none(), signed(PAD, fn, args));
    }
  }
  if (isLaunch(contract)) {
    switch (fn) {
      case "sharing":
        return ok(world.launch.sharing
          ? struct({
            quote: addr(world.launch.quote),
            eligible: i128(5_000_000_000_000_000n),
            queued_ledger: u32(Math.max(0, world.queued[2] - 1)),
            q: struct({ acc: i128(world.acc[0]), queued: i128(world.queued[0]), funded: i128(world.queued[0]), paid: i128(0n), protocol_owed: i128(0n) }),
            t: struct({ acc: i128(world.acc[1]), queued: i128(world.queued[1]), funded: i128(world.queued[1]), paid: i128(0n), protocol_owed: i128(0n) }),
          })
          : none());
      case "queued_rewards":
        return ok(vec([i128(world.queued[0]), i128(world.queued[1]), u32(world.queued[2])]));
      case "pending_rewards":
        return ok(vec([i128(world.pending[0]), i128(world.pending[1])]));
      case "balance":
        return ok(i128(world.holdings?.[arg(0)] ?? world.held));
      case "claim":
        return ok(vec([i128(world.pending[0]), i128(world.pending[1])]), signed(TOKEN, fn, args));
    }
  }
  if (contract === LOCKER) {
    switch (fn) {
      case "position": {
        const p = world.position;
        return ok(p
          ? struct({
            owner: addr(PAD),
            kind: u32(p.kind),
            lp_token: addr(POOL),
            base: addr(TOKEN),
            quote: addr(world.launch.quote),
            reference: vec([xdr.ScVal.scvSymbol("Launch"), addr(TOKEN)]),
            lp: i128(p.lp),
            principal: i128(p.principal),
            harvest_bps: u32(10_000),
            last_harvest: u64(p.lastHarvest),
          })
          : none());
      }
      case "harvest":
        return world.harvest();
    }
  }
  if (contract === POOL) {
    switch (fn) {
      case "get_reserves":
        return ok(RESERVES());
      case "token_0":
        return ok(addr(TOKEN));
      case "total_supply":
        return ok(i128(world.pair.total));
    }
  }
  return { error: `HostError: no fake for ${fn} on ${contract}` };
}

/** The contract call a simulated transaction makes. */
function invoked(transaction: string): { contract: string; fn: string; args: xdr.ScVal[] } {
  const tx = TransactionBuilder.fromXDR(transaction, TESTNET.passphrase) as Transaction;
  const call = (tx.operations[0] as any).func.invokeContract();
  return { contract: Address.fromScAddress(call.contractAddress()).toString(), fn: call.functionName().toString(), args: call.args() };
}

function simulate(transaction: string) {
  const { contract, fn, args } = invoked(transaction);
  calls.push(fn);
  simulatedAt.set(fn, world.latest);
  const a = answer(contract, fn, args);
  if ("error" in a) return { latestLedger: 1, error: a.error };
  return {
    latestLedger: 1,
    minResourceFee: String(a.fee ?? SIM_FEE),
    transactionData: new SorobanDataBuilder().setResources(1_000_000, 1_000, 1_000).setResourceFee(1_000).build().toXDR("base64"),
    results: [{ auth: (a.auth ?? []).map((e) => e.toXDR("base64")), xdr: a.value.toXDR("base64") }],
    events: [],
  };
}

function accountEntry(address: string) {
  const id = Keypair.fromPublicKey(address).xdrAccountId();
  const key = xdr.LedgerKey.account(new xdr.LedgerKeyAccount({ accountId: id }));
  const val = xdr.LedgerEntryData.account(new xdr.AccountEntry({
    accountId: id,
    balance: xdr.Int64.fromString("1000000000"),
    seqNum: xdr.Int64.fromString("22096910953218050"),
    numSubEntries: 0,
    inflationDest: null,
    flags: 0,
    homeDomain: "",
    thresholds: Buffer.from([1, 0, 0, 0]),
    signers: [],
    ext: new xdr.AccountEntryExt(0),
  }));
  return { entries: [{ key: key.toXDR("base64"), xdr: val.toXDR("base64"), lastModifiedLedgerSeq: 1 }], latestLedger: 1 };
}

/** Horizon's record of the user's account, from world.account. */
function horizonAccount() {
  const a = world.account;
  return {
    id: ME,
    account_id: ME,
    sequence: "22096910953218050",
    subentry_count: a.subentries ?? 0,
    num_sponsoring: a.sponsoring ?? 0,
    num_sponsored: a.sponsored ?? 0,
    thresholds: { low_threshold: 0, med_threshold: 0, high_threshold: 0 },
    flags: { auth_required: false, auth_revocable: false, auth_immutable: false, auth_clawback_enabled: false },
    signers: [{ weight: 1, key: ME, type: "ed25519_public_key" }],
    data: {},
    balances: [
      ...(a.usdc !== undefined
        ? [{ balance: a.usdc, limit: "922337203685.4775807", buying_liabilities: "0.0000000", selling_liabilities: "0.0000000", asset_type: "credit_alphanum4", asset_code: "USDC", asset_issuer: USDC_ASSET.classic!.split(":")[1] }]
        : []),
      { balance: a.xlm, buying_liabilities: "0.0000000", selling_liabilities: a.selling ?? "0.0000000", asset_type: "native" },
    ],
  };
}

/** How the fake RPC's getTransaction answers every hash: not found (null, the default), or landed, succeeded or
 *  failed. */
let txLanded: "SUCCESS" | "FAILED" | null = null;

/** getTransaction's answer for a transaction that landed with `status`: a plain envelope (its operations decide
 *  nothing here), the fee charged and no return value. */
function landed(status: "SUCCESS" | "FAILED") {
  const envelope = new TransactionBuilder(new Account(ME, "1"), { fee: "100", networkPassphrase: TESTNET.passphrase })
    .addOperation(Operation.bumpSequence({ bumpTo: "2" }))
    .setTimeout(600)
    .build();
  const result = new xdr.TransactionResult({
    feeCharged: xdr.Int64.fromString("100"),
    result: status === "SUCCESS" ? xdr.TransactionResultResult.txSuccess([]) : xdr.TransactionResultResult.txFailed([]),
    ext: new xdr.TransactionResultExt(0),
  });
  const meta = new xdr.TransactionMeta(3, new xdr.TransactionMetaV3({ ext: new xdr.ExtensionPoint(0), txChangesBefore: [], operations: [], txChangesAfter: [], sorobanMeta: null }));
  return {
    status,
    latestLedger: world.latest,
    latestLedgerCloseTime: "0",
    oldestLedger: 5_000_000,
    oldestLedgerCloseTime: "0",
    ledger: world.latest,
    createdAt: "0",
    applicationOrder: 1,
    feeBump: false,
    envelopeXdr: envelope.toEnvelope().toXDR("base64"),
    resultXdr: result.toXDR("base64"),
    resultMetaXdr: meta.toXDR("base64"),
  };
}

globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
  const req = input instanceof Request ? input : new Request(String(input), init);
  const url = new URL(req.url);
  if (url.host === "soroban-testnet.stellar.org") {
    if (rpcHeld) await rpcHeld;
    if (world.down) return new Response("unavailable", { status: 503 });
    const body = await req.json();
    if (body.method === "simulateTransaction" && simGate) await simGate(invoked(body.params.transaction).fn, body.params.transaction);
    if (body.method === "getHealth" && world.health === "fails") return new Response("unavailable", { status: 503 });
    if (body.method === "getHealth" && world.health === "holds") await (world.healthHeld = new Promise((r) => setTimeout(r, HEALTH_HOLD_MS)));
    const result = body.method === "simulateTransaction"
      ? simulate(body.params.transaction)
      : body.method === "getLedgerEntries"
      ? accountEntry(ME)
      : body.method === "getHealth"
      ? { status: "healthy", latestLedger: (world.latest += world.ledgersPerRead) - world.ledgersPerRead, oldestLedger: 5_000_000, ledgerRetentionWindow: 120_960 }
      : body.method === "getFeeStats"
      ? { sorobanInclusionFee: { p90: "100" }, inclusionFee: { p90: "100" }, latestLedger: world.latest }
      : body.method === "getTransaction"
      ? (txLanded ? landed(txLanded) : { status: "NOT_FOUND", latestLedger: world.latest, latestLedgerCloseTime: "0", oldestLedger: 5_000_000, oldestLedgerCloseTime: "0" })
      : null;
    return Response.json({ jsonrpc: "2.0", id: body.id, result });
  }
  if (url.host === "horizon-testnet.stellar.org" && url.pathname === `/accounts/${ME}`) return Response.json(horizonAccount());
  if (url.host === "horizon-testnet.stellar.org" && url.pathname === "/ledgers") {
    return Response.json({ _embedded: { records: [{ sequence: 5_300_000, base_reserve_in_stroops: 5_000_000, base_fee_in_stroops: 100 }] }, _links: {} });
  }
  return new Response("offline: unit tests make no network calls", { status: 503 });
}) as typeof fetch;

// No fee history (every estimate is its default, fees.ts); plans are stored; TOKEN is a launch the indexer saw; the
// user is a tester (the API's session check); the graduation failure the indexer recorded is recordedRow's (none unless
// a test sets it), and each read of it is counted.
const PLAN_ID = "5b0d7f8e-1c2a-4e3b-9f6d-000000000013";
let failureReads = 0;
let recordedRow: { fail_origin: number; fail_code: number } | null = null;
/** The transaction GET /v1/tx/:hash finds logged (none unless a test sets it). */
let loggedTx: Record<string, unknown> | null = null;
/** The owner's settled-step lookup exactly as the API sends it (lite/index.ts ownSettledAt): any other read of
 *  lite.tx_log's updated_at but trackTx's fails as an unexpected query. backend/tests/sql/launch_state_test.sql runs it
 *  on Postgres, and a test below checks that it runs this very statement. */
const OWN_SETTLED_SQL = "select max(updated_at) as settled_at from lite.tx_log where address = ? and created_at > now() - make_interval(secs => ?) " +
  "and status <> 'pending' and (intent -> 'display' -> 'generation') = '2'::jsonb and (intent -> 'display' ->> 'token') = ?";
/** A lite.tx_log row as the owner's settled-step lookup reads it. */
interface LoggedStep {
  address: string;
  status: string;
  intent: { display?: Record<string, unknown> } | null;
  created_at: Date;
  updated_at: Date;
}
/** The steps lite.tx_log holds for the owner's settled-step lookup (none unless a test logs some), answered as the
 *  statement does: the latest updated_at among the address's steps logged within the window it is given (in seconds:
 *  lite/index.ts OWN_SETTLED_WINDOW_S, 11 minutes) that are no longer pending and whose intent names the launch
 *  (display.generation 2, display.token), or null. */
let steps: LoggedStep[] = [];
/** Every settled-step lookup's parameters: the address, the window in seconds, then the launch. */
let lookups: unknown[][] = [];
/** The lookup fails as a database that can't answer does, with lookupMessage's message. */
let lookupDown = false;
/** A failed lookup's message, given the address it looked up: by default one naming a connection URL and the address.
 *  reset() puts the default back. */
const DOWN_MESSAGE = (address: unknown) => `connect ECONNREFUSED (postgres://lite_api:not-a-password@db.example.test:5432/postgres) as ${address}`;
let lookupMessage = DOWN_MESSAGE;
const database = (q: string, params: unknown[] = []) => {
  if (q.startsWith("select hash, status, plan_id, step_id, step_kind, fee_payer, ledger, error, fee_charged, result, intent")) return loggedTx ? [loggedTx] : [];
  // trackTx's read is answered above; the fee history (fees.ts) reads no updated_at and finds none.
  if (q.includes("from lite.tx_log") && q.includes("updated_at")) {
    if (q !== OWN_SETTLED_SQL) throw new Error(`unexpected query: ${q}`);
    lookups.push([...params]);
    if (lookupDown) throw Object.assign(new Error(lookupMessage(params[0])), { code: "ECONNREFUSED" });
    const [address, windowS, token] = params;
    const since = Date.now() - Number(windowS) * 1000;
    const settled = steps.filter((s) =>
      s.address === address && s.status !== "pending" && s.intent?.display?.generation === 2 && s.intent?.display?.token === token &&
      s.created_at.getTime() > since
    );
    return [{ settled_at: settled.length ? new Date(Math.max(...settled.map((s) => s.updated_at.getTime()))) : null }];
  }
  if (q.startsWith("insert into lite.plans")) return [{ id: PLAN_ID, expires_at: new Date(Date.now() + 15 * 60_000) }];
  if (q.startsWith("select token from lite.launches where token = any(")) return [{ token: TOKEN }];
  if (q.startsWith("select 1 from lite.testers where address = ")) return [{ ok: 1 }];
  if (q.startsWith("select fail_origin, fail_code from lite.launches where token = ")) {
    failureReads++;
    return recordedRow ? [recordedRow] : [];
  }
  return [];
};
replaceSql(fakeSql(database));

/** Runs `fn` with a rate counter of its own behind the database (the API's lite.take_rates: RateCounts) and a fresh
 *  isolate's local counts, then puts back the database whose counter refuses nothing. */
async function counted(fn: (counts: RateCounts) => Promise<void>): Promise<void> {
  const counts = new RateCounts();
  replaceSql(fakeSql(database, { rates: counts }));
  forgetLocalCounts();
  try {
    await fn(counts);
  } finally {
    replaceSql(fakeSql(database));
    forgetLocalCounts();
  }
}

function reset(change: (w: World) => void = () => {}): void {
  world = fresh();
  change(world);
  calls = [];
  simulatedAt.clear();
  otherLaunches.clear();
  rpcHeld = null;
  simGate = null;
  loggedTx = null;
  txLanded = null;
  steps = [];
  lookups = [];
  lookupDown = false;
  lookupMessage = DOWN_MESSAGE;
  v2.forgetLaunchV2Reads();
}

// ------------------------------------------------------------------------------------------------ checks

const ctx = () => verifyContext(ME, [TOKEN]);

/** What a step takes from the user, as its simulated authorization says: every transfer and burn the user signs for. */
function outflowOf(tx: Transaction): Record<string, string> {
  const out: Record<string, bigint> = {};
  const walk = (inv: xdr.SorobanAuthorizedInvocation) => {
    const c = inv.function().contractFn();
    const contract = Address.fromScAddress(c.contractAddress()).toString();
    const fn = c.functionName().toString();
    const args = c.args().map((a) => scValToNative(a));
    if ((fn === "transfer" || fn === "burn") && args[0] === ME) out[contract] = (out[contract] ?? 0n) + BigInt(fn === "transfer" ? args[2] : args[1]);
    inv.subInvocations().forEach(walk);
  };
  for (const op of tx.operations as any[]) for (const e of (op.auth ?? []) as xdr.SorobanAuthorizationEntry[]) walk(e.rootInvocation());
  return Object.fromEntries(Object.entries(out).map(([k, v]) => [k, v.toString()]));
}

/** The call a step makes: contract, function and its arguments as native values. */
function callOf(tx: Transaction): { contract: string; fn: string; args: unknown[] } {
  const c = (tx.operations[0] as any).func.invokeContract();
  return { contract: Address.fromScAddress(c.contractAddress()).toString(), fn: c.functionName().toString(), args: c.args().map((a: xdr.ScVal) => scValToNative(a)) };
}

/** Every step's own checks: it calls what its intent names, and declares exactly what its authorization takes. */
function assertStep(built: { tx: Transaction; intent: any }, contract: string, fn: string) {
  assertEquals(built.intent.calls, [{ contract, fn }]);
  assertEquals(callOf(built.tx).contract, contract);
  assertEquals(callOf(built.tx).fn, fn);
  assertEquals(outflowOf(built.tx), built.intent.spend, `${fn}: the spend is what the authorization takes`);
  assertEquals(built.intent.display.generation, 2);
}

async function rejects(run: () => Promise<unknown>): Promise<InstanceType<typeof ApiError>> {
  const err = await run().then(() => null, (e) => e);
  assert(err instanceof ApiError, `expected an ApiError, got ${err}`);
  return err;
}

// ------------------------------------------------------------------------------------------------ symbols and refusals

Deno.test("tickers: 2–10 ASCII letters or digits as typed, upper-cased, not a reserved one; refused before any read", async () => {
  assertEquals(v2.launchSymbolV2(" ecat "), "ECAT");
  assertEquals(v2.launchSymbolV2("Cat42"), "CAT42");
  for (const bad of ["ÉCAT", "ﬀCAT", "E CAT", "E-CAT", "C", "ABCDEFGHIJK", "", 42]) {
    assertThrows(() => v2.launchSymbolV2(bad), ApiError, "Ticker: 2–10 letters (A–Z) or digits");
  }
  assertThrows(() => v2.launchSymbolV2("usdc"), ApiError, "looks like another token's");
  reset();
  const err = await rejects(() => v2.buildLaunchV2(ME, { action: "create", name: "Café", symbol: "CAFÉ" }));
  assertEquals([err.status, err.code, calls], [400, "bad_symbol", []]);
});

Deno.test("refusals: a v2 code names its contract and error (V10), with the stable code where there is one", () => {
  assertEquals(v2.v2ErrorOf("HostError: Error(Contract, #10)\n... Error(Contract, #10114)"), { origin: 1, code: 10_114 });
  assertEquals(v2.v2ErrorOf("HostError: Error(Contract, #10)"), null);
  assertEquals(v2.failureOf("Error(Contract, #11003)"), { origin: 10, code: 11_003 });
  assertEquals(v2.failureOf("Error(Contract, #409)"), { origin: 0, code: 409 });
  assertEquals(v2.failureOf("HostError: Error(Budget, ExceededLimit)"), { origin: 99, code: 5 });
  const raw = contractError(10_114).error;
  const slip = v2.v2Refusal(new ApiError(422, "simulation_failed", "x", { raw })) as InstanceType<typeof ApiError>;
  assertEquals([slip.status, slip.code, slip.message], [422, "simulation_failed", "The price moved past your limit. Nothing was sent."]);
  assertEquals(slip.detail, { contractCode: "launch.slippage", contractError: { origin: 1, code: 10_114, name: "SlippageExceeded", contract: "launchpad-v2" }, raw });
  const locked = v2.v2Refusal(new ApiError(422, "simulation_failed", "x", { raw: contractError(10_201).error })) as InstanceType<typeof ApiError>;
  assertEquals([locked.message, (locked.detail as any).contractError.name, "contractCode" in (locked.detail as any)], ["The contract refused this (TransferLocked).", "TransferLocked", false]);
  const unknown = v2.v2Refusal(new ApiError(422, "simulation_failed", "x", { raw: contractError(10_111).error })) as InstanceType<typeof ApiError>;
  assertEquals([unknown.status, unknown.code], [404, "not_found"]);
});

// ------------------------------------------------------------------------------------------------ economics

Deno.test("economics: the 10 XLM fee booked, venues, per-quote rules, durations, the harvest split, the floor and the terms", async () => {
  reset((w) => {
    w.venues = [SOROSWAP, AQUARIUS, QA_VENUE];
    // A venue-locked quote: its allowlist leaves the Soroswap fallback out (testnet-qa's QA asset is set up so).
    w.quotes[USDC] = { ...w.quotes[USDC], allowed: [2], fallback: 0 };
  });
  const e = (await v2.launchpadV2Economics())!;
  assertEquals(e.launchFee, { asset: "XLM", contract: XLM, amount: "100000000", booked: true });
  assertEquals([e.contract, e.generation, e.treasury, e.locker, e.launchesEnabled], [PAD, 2, TREASURY, LOCKER, true]);
  // Aquarius is off on this deployment (O7): no venue for it, and no float.
  assertEquals(e.venues.map((v) => [v.id, v.kind, v.name]), [[0, "Soroswap", "Soroswap"], [2, "QaFail", "the QA test venue"]]);
  assertEquals(e.aquariusFloat, null);
  const [xlm, usdc] = e.quotes;
  assertEquals([xlm.asset, xlm.venuesAllowed, xlm.fallbackVenue, xlm.venueLocked, xlm.defaultVenue], ["XLM", [], 0, false, 0]);
  assertEquals([usdc.asset, usdc.venuesAllowed, usdc.fallbackVenue, usdc.venueLocked, usdc.defaultVenue], ["USDC", [2], 0, true, 2]);
  assertEquals(e.durations, {
    grace: 3_600,
    fallbackDelay: 3_600,
    rescueAdmin: 604_800,
    rescuePublic: 2_592_000,
    lockedFallback: 86_400,
    takeoverDelay: 259_200,
    takeoverWindow: 259_200,
    timelock: 172_800,
    timelockWindow: 604_800,
    harvestInterval: 3_600,
  });
  assertEquals(e.harvest, {
    intervalSecs: 3_600,
    roundCapBps: 50,
    harvestBps: 10_000,
    split: { protocolBps: 5_000, creatorOrHoldersBps: 5_000 },
    splitPinnedPerLaunch: true,
    sides: ["quote", "token"],
    holdersPaidIn: ["quote", "token"],
    treasuryLaunchTokens: "held",
  });
  assertEquals(e.exclusionFloor, { minPoolTokens: "10000000000", minPendingQuote: "1000000", minPendingTokens: "10000000000" });
  // The terms are preview_launch_terms' own: by value, with the durations.
  assertEquals(xlm.terms, v2.termsOf(scValToNative(termsSv(XLM, 0) as xdr.ScVal)));
  assertEquals([xlm.terms!.launchFee, xlm.terms!.venue.name, xlm.terms!.durations.fallbackDelay, xlm.terms!.durations.harvestInterval], ["100000000", "Soroswap", 3_600, 3_600]);
  assertEquals([usdc.terms!.venue.kind, usdc.terms!.fallback.kind, usdc.terms!.venueLocked], ["QaFail", "Soroswap", true]);
  assert(!("admin" in e) && !JSON.stringify(e).includes(G(2)), "the admin is never served");
});

Deno.test("economics: kept 5 minutes; the last read served when RPC fails; a quote that is off has no terms", async () => {
  reset((w) => (w.quotes[USDC].enabled = false));
  const first = (await v2.launchpadV2Economics(undefined, 1_000_000))!;
  assertEquals([first.quotes[1].enabled, first.quotes[1].terms, first.quotes[1].defaultVenue], [false, null, null]);
  const reads = calls.length;
  await v2.launchpadV2Economics(undefined, 1_000_000 + v2.ECONOMICS_V2_TTL_MS - 1);
  assertEquals(calls.length, reads);
  world.down = true;
  assertEquals(await v2.launchpadV2Economics(undefined, 1_000_000 + v2.ECONOMICS_V2_TTL_MS), first);
  v2.forgetLaunchV2Reads();
  const err = await rejects(() => v2.launchpadV2Economics(undefined, 1_000_000));
  assertEquals([err.status, err.code], [502, "rpc_unavailable"]);
});

// ------------------------------------------------------------------------------------------------ XLM for a launch

/** balance − Max: what a launch at Max leaves behind. */
const leftBehind = (balance: string, max: string) => BigInt(balance.replace(".", "")) - BigInt(max);

Deno.test("Max for an XLM quote leaves exactly the minimum balance, the 10 XLM fee, the network fee and the buffer (no subentries)", async () => {
  reset();
  const p = await v2.launchPreviewV2(ME, { quote: "XLM" });
  const fees = TX_FEE(SIM_FEE);
  assertEquals(p.xlm, { balance: "1000000000", minBalance: "10000000", sellingLiabilities: "0", launchFee: "100000000", fees: fees.toString(), buffer: "5000000", spendable: (1_000_000_000n - 10_000_000n - 100_000_000n - fees - 5_000_000n).toString() });
  assertEquals(leftBehind("100.0000000", p.maxInitialBuy), 10_000_000n + 100_000_000n + fees + v2.LAUNCH_XLM_BUFFER);
  assertEquals([p.launchFee, p.venue.name, p.shortfall, p.terms.durations.fallbackDelay], [{ asset: "XLM", amount: "100000000", booked: true, to: PAD }, "Soroswap", null, 3_600]);
});

Deno.test("Max with subentries and an open offer selling XLM keeps both back (V12), and create at Max passes while one more stroop doesn't", async () => {
  reset((w) => (w.account = { xlm: "100.0000000", selling: "25.0000000", subentries: 3, sponsoring: 1 }));
  const p = await v2.launchPreviewV2(ME, { quote: "XLM", name: "E2E Cat", symbol: "ECAT" });
  const fees = TX_FEE(SIM_FEE);
  // (2 + 3 + 1) × 0.5 XLM.
  assertEquals([p.xlm.minBalance, p.xlm.sellingLiabilities], ["30000000", "250000000"]);
  assertEquals(leftBehind("100.0000000", p.maxInitialBuy), 30_000_000n + 250_000_000n + 100_000_000n + fees + v2.LAUNCH_XLM_BUFFER);
  const spec = (initialBuy: bigint) => ({ kind: v2.LAUNCH_V2_STEPS.create, quote: XLM, venue: 0, name: "E2E Cat", symbol: "ECAT", uri: "", creatorFeeBps: 100, holderSharing: true, recipient: null, exempt: [], initialBuy: initialBuy.toString(), minOut: "1", nonce: "7" });
  const atMax = await v2.launchCreateStepV2(ME, spec(BigInt(p.maxInitialBuy)));
  assertEquals(atMax.intent.spend, { [XLM]: (100_000_000n + BigInt(p.maxInitialBuy)).toString() });
  const err = await rejects(() => v2.launchCreateStepV2(ME, spec(BigInt(p.maxInitialBuy) + 1n)));
  assertEquals([err.status, err.code, (err.detail as any).shortfall], [409, "insufficient_xlm", "1"]);
  assertMatch(err.message, /^Not enough XLM: 0\.0000001 XLM more covers the 10 XLM launch fee, your first buy, the network fee and the XLM your account keeps\.$/);
});

Deno.test("Max is priced at Max: a buy that completes the curve costs more to run, and create at that Max still passes", async () => {
  // A buy past the threshold runs the clamp and emits `complete`: a bigger resource fee than a one-unit buy.
  reset((w) => (w.launchFee_ = (buy) => (buy > 1_000_000_000n ? SIM_FEE + 200_000 : SIM_FEE)));
  world.account = { xlm: "1000.0000000" };
  const p = await v2.launchPreviewV2(ME, { quote: "XLM" });
  assertEquals(p.xlm.fees, TX_FEE(SIM_FEE + 200_000).toString());
  const built = await v2.launchCreateStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.create, quote: XLM, venue: 0, name: "N".repeat(32), symbol: "S".repeat(10), uri: "", creatorFeeBps: 0, holderSharing: true, recipient: null, exempt: [], initialBuy: p.maxInitialBuy, minOut: "1", nonce: "9" });
  assertEquals(BigInt(built.tx.fee), TX_FEE(SIM_FEE + 200_000));
});

Deno.test("insufficient_xlm: short before any fee (the fee's estimate added), or only by the network fee (exact)", async () => {
  // 11 XLM: 1 XLM minimum balance, then the 10 XLM fee leaves nothing for the buffer.
  reset((w) => (w.account = { xlm: "11.0000000" }));
  const spec = { kind: v2.LAUNCH_V2_STEPS.create, quote: USDC, venue: 0, name: "E2E Cat", symbol: "ECAT", uri: "", creatorFeeBps: 0, holderSharing: true, recipient: null, exempt: [], initialBuy: "0", minOut: "0", nonce: "7" };
  const early = await rejects(() => v2.launchCreateStepV2(ME, spec));
  // 0.5 XLM short of the buffer, plus launch_create's ceiling: testnet has no user fee ceilings, so twice its default
  // estimate (fees.ts DEFAULT_ESTIMATES, 0.25 XLM), what the phone's Max keeps back: 0.5 XLM.
  assertEquals([early.code, (early.detail as any).shortfall], ["insufficient_xlm", "10000000"]);
  assert(!calls.includes("launch"), "refused before simulating");
  // 11.51 XLM: the launch fits before the network fee, which it then can't pay with the buffer kept (0.01 XLM left).
  reset((w) => (w.account = { xlm: "11.5100000" }));
  const late = await rejects(() => v2.launchCreateStepV2(ME, spec));
  assertEquals([late.code, (late.detail as any).shortfall], ["insufficient_xlm", (TX_FEE(SIM_FEE) - 100_000n).toString()]);
  assertEquals([(late.detail as any).minBalance, (late.detail as any).launchFee, (late.detail as any).buffer], ["10000000", "100000000", "5000000"]);
  // The preview says so too: nothing to buy with, and what is missing.
  const p = await v2.launchPreviewV2(ME, { quote: "XLM" });
  assertEquals([p.maxInitialBuy, p.shortfall], ["0", (TX_FEE(SIM_FEE) - 100_000n).toString()]);
});

Deno.test("Max for another quote is its balance; the XLM check still holds back the fee", async () => {
  reset((w) => (w.account = { xlm: "50.0000000", usdc: "12.5000000" }));
  const p = await v2.launchPreviewV2(ME, { quote: "USDC" });
  assertEquals([p.quote.code, p.quoteBalance, p.maxInitialBuy], ["USDC", "125000000", "125000000"]);
  assertEquals(BigInt(p.xlm.spendable), 500_000_000n - 10_000_000n - 100_000_000n - TX_FEE(SIM_FEE) - 5_000_000n);
});

// ------------------------------------------------------------------------------------------------ create

const CREATE = {
  kind: v2.LAUNCH_V2_STEPS.create,
  quote: XLM,
  venue: 0,
  name: "E2E Cat",
  symbol: "ECAT",
  uri: "",
  creatorFeeBps: 100,
  holderSharing: true,
  recipient: null,
  exempt: [G(9)],
  initialBuy: "500000000",
  minOut: "11880000000000",
  nonce: "18446744073709551615",
};

Deno.test("create: the 10 XLM fee to the launchpad plus the XLM buy in spend, the terms by value, the venue, terms and durations shown", async () => {
  reset();
  const built = await v2.launchCreateStepV2(ME, CREATE);
  assertStep(built, PAD, "launch");
  assertEquals(built.intent.spend, { [XLM]: "600000000" });
  assertEquals(built.intent.receive, { [PREDICTED]: "11880000000000" });
  const [creator, params, expected] = callOf(built.tx).args as [string, any, any];
  assertEquals(creator, ME);
  assertEquals(params, {
    quote: XLM,
    name: "E2E Cat",
    symbol: "ECAT",
    uri: "",
    creator_fee_bps: 100,
    venue: 0,
    holder_sharing: true,
    creator_fee_recipient: null,
    snipe_exempt: [G(9)],
    initial_buy: 500_000_000n,
    min_tokens_out: 11_880_000_000_000n,
    nonce: 18_446_744_073_709_551_615n,
  });
  // `expected` is exactly what preview_launch_terms answered.
  const arg2 = (built.tx.operations[0] as any).func.invokeContract().args()[2] as xdr.ScVal;
  assertEquals(arg2.toXDR("base64"), (termsSv(XLM, 0) as xdr.ScVal).toXDR("base64"));
  assertEquals(expected.launch_fee, 100_000_000n);
  const d = built.intent.display!;
  assertEquals([d.token, d.launchFee, d.launchFeeAsset, d.launchFeeTo, d.launchFeeBooked], [PREDICTED, "100000000", "XLM", PAD, true]);
  assertEquals([d.venue, d.venueId, d.fallbackVenue, d.venueLocked, d.holderSharing, d.exemptCount, d.recipient], ["Soroswap", 0, "Soroswap", false, true, 1, ME]);
  assertEquals([d.feeBps, d.protocolShareBps, d.creatorFeeBps, d.snipeSchedule, d.snipeStepSecs, d.phantom, d.threshold], [100, 5_000, 100, "9800,2500,300,30", 5, "20000000000", "43245553200"]);
  assertEquals([d.grace, d.fallbackDelay, d.rescueAdmin, d.rescuePublic, d.lockedFallback, d.takeoverDelay, d.takeoverWindow, d.harvestInterval], [3_600, 3_600, 604_800, 2_592_000, 86_400, 259_200, 259_200, 3_600]);
  assertEquals((built.intent as any).terms.durations.fallbackDelay, 3_600);
  assertEquals(built.intent.summary, "Launch ECAT on Soroswap for a 10 XLM fee and buy with 50 XLM");
  assertEquals((built as any).stepKind, "launch_create");
});

Deno.test("create in USDC: the XLM fee and the USDC buy are each declared; a recipient and no buy", async () => {
  reset((w) => (w.account = { xlm: "100.0000000", usdc: "100.0000000" }));
  const usdc = await v2.launchCreateStepV2(ME, { ...CREATE, quote: USDC });
  assertStep(usdc, PAD, "launch");
  assertEquals(usdc.intent.spend, { [XLM]: "100000000", [USDC]: "500000000" });
  const noBuy = await v2.launchCreateStepV2(ME, { ...CREATE, initialBuy: "0", minOut: "0", recipient: NEXT });
  assertStep(noBuy, PAD, "launch");
  assertEquals([noBuy.intent.spend, noBuy.intent.receive, noBuy.intent.display!.recipient], [{ [XLM]: "100000000" }, undefined, NEXT]);
  assertEquals((callOf(noBuy.tx).args[1] as any).creator_fee_recipient, NEXT);
});

/** The verifier's reason for refusing `intent` with `tx`; null when it passes. */
function refusal(tx: Transaction, intent: any): string | null {
  try {
    verifyTransaction(tx, intent, ctx());
    return null;
  } catch (err) {
    if (!(err instanceof VerifyError)) throw err;
    return err.message;
  }
}

Deno.test("create binds what the user typed: the recipient in intent.to, the exemptions, fee and sharing shown; a server that changes one is refused", async () => {
  reset();
  const named = await v2.launchCreateStepV2(ME, { ...CREATE, recipient: NEXT, exempt: [G(9), G(10)] });
  assertEquals([named.intent.to, named.intent.display!.recipient, named.intent.display!.snipeExempt], [NEXT, NEXT, `${G(9)},${G(10)}`]);
  assertEquals(refusal(named.tx, named.intent), null);
  const own = await v2.launchCreateStepV2(ME, CREATE);
  assertEquals([own.intent.to, own.intent.display!.recipient, own.intent.display!.snipeExempt], [undefined, ME, G(9)]);
  assertEquals(refusal(own.tx, own.intent), null);
  // The fees to a recipient the user didn't confirm; another recipient shown; an exemption, fee or sharing not shown.
  const fees = "the creator fees go to another address than the one you confirmed";
  const settings = "the launch settings are not the ones shown";
  assertEquals(refusal(named.tx, { ...named.intent, to: undefined }), fees);
  assertEquals(refusal(named.tx, { ...named.intent, to: G(11), display: { ...named.intent.display, recipient: G(11) } }), fees);
  assertEquals(refusal(own.tx, { ...own.intent, to: NEXT, display: { ...own.intent.display, recipient: NEXT } }), fees);
  assertEquals(refusal(own.tx, { ...own.intent, display: { ...own.intent.display, recipient: NEXT } }), fees);
  assertEquals(refusal(own.tx, { ...own.intent, display: { ...own.intent.display, snipeExempt: "" } }), settings);
  assertEquals(refusal(own.tx, { ...own.intent, display: { ...own.intent.display, creatorFeeBps: 0 } }), settings);
  assertEquals(refusal(own.tx, { ...own.intent, display: { ...own.intent.display, holderSharing: false } }), settings);
});

Deno.test("a minimum is never defaulted to 0: create with a buy, buy and sell refuse a request without one (400)", async () => {
  reset();
  for (const minOut of [undefined, "0"]) {
    const create = await rejects(() => v2.launchCreateStepV2(ME, { ...CREATE, minOut }));
    assertEquals([create.status, create.code], [400, "bad_amount"], `create ${minOut}`);
    for (const kind of [v2.LAUNCH_V2_STEPS.buy, v2.LAUNCH_V2_STEPS.sell]) {
      const err = await rejects(() => v2.LAUNCH_V2_BUILDERS[kind](ME, { kind, token: TOKEN, amount: "500000000", minOut }));
      assertEquals([err.status, err.code], [400, "bad_amount"], `${kind} ${minOut}`);
    }
    const plan = await rejects(() => v2.buildLaunchV2(ME, { action: "create", name: "E2E Cat", symbol: "ECAT", quote: "XLM", amount: "500000000", minOut }));
    assertEquals([plan.status, plan.code], [400, "bad_amount"], `plan ${minOut}`);
  }
  assert(!calls.includes("launch") && !calls.includes("buy") && !calls.includes("sell"), "nothing simulated");
  // Without a buy there is no minimum to give.
  const noBuy = await v2.launchCreateStepV2(ME, { ...CREATE, initialBuy: "0", minOut: undefined });
  assertEquals((callOf(noBuy.tx).args[1] as any).min_tokens_out, 0n);
});

Deno.test("create refuses terms the app doesn't pin: a fee above 10 XLM or not in XLM, another locker, other durations, an unpinned executor", async () => {
  for (const [change, field] of [
    [(w: World) => (w.launchFee = 100_000_001n), "launchFee"],
    [(w: World) => (w.terms.feeAsset = USDC), "feeAsset"],
    [(w: World) => (w.terms.locker = C(30)), "locker"],
    [(w: World) => (w.terms.harvestInterval = 60), "durations.harvestInterval"],
    [(w: World) => (w.terms.executor = C(31)), "venue"],
  ] as const) {
    reset(change);
    const err = await rejects(() => v2.launchCreateStepV2(ME, CREATE));
    assertEquals([err.status, err.code, (err.detail as any).field], [409, "terms_unpinned", field]);
    assert(!calls.includes("launch"));
  }
});

Deno.test("create's plan: the venue asked for must be open to the quote; the creator fee within the terms' cap", async () => {
  reset();
  const venue = await rejects(() => v2.buildLaunchV2(ME, { action: "create", name: "E2E Cat", symbol: "ECAT", quote: "XLM", venue: 1 }));
  assertEquals([venue.code, venue.message], ["bad_venue", "That venue isn't open to launches in XLM."]);
  const fee = await rejects(() => v2.buildLaunchV2(ME, { action: "create", name: "E2E Cat", symbol: "ECAT", quote: "XLM", creatorFeeBps: 1_001 }));
  assertEquals([fee.code, fee.message], ["bad_fee", "Creator fee: 0–10%."]);
  const quote = await rejects(() => v2.buildLaunchV2(ME, { action: "create", name: "E2E Cat", symbol: "ECAT", quote: "BUSDC" }));
  assertEquals(quote.code, "bad_quote");
  const exempt = await rejects(() => v2.buildLaunchV2(ME, { action: "create", name: "E2E Cat", symbol: "ECAT", exempt: ["MAAAA"] }));
  assertEquals(exempt.code, "bad_address");
});

Deno.test("the preview refuses a malformed recipient, exemption or creator fee as create does (400), simulating nothing", async () => {
  for (const [input, code] of [
    [{ recipient: "abc" }, "bad_address"],
    [{ recipient: ME.slice(0, -1) }, "bad_address"],
    [{ exempt: ["abc"] }, "bad_address"],
    [{ exempt: G(9) }, "bad_arg"],
    [{ exempt: Array.from({ length: 33 }, (_, i) => G(40 + i)) }, "bad_arg"],
    [{ creatorFeeBps: -1 }, "bad_fee"],
    [{ creatorFeeBps: 1.5 }, "bad_fee"],
    [{ creatorFeeBps: 1_001 }, "bad_fee"],
  ] as const) {
    reset();
    const err = await rejects(() => v2.launchPreviewV2(ME, { quote: "XLM", ...input } as any));
    assertEquals([err.status, err.code], [400, code], JSON.stringify(input).slice(0, 80));
    assert(!calls.includes("launch"), "nothing simulated");
  }
  // Well-formed ones are priced as given.
  reset();
  const p = await v2.launchPreviewV2(ME, { quote: "XLM", recipient: NEXT, exempt: [G(9), G(9)], creatorFeeBps: 1_000 });
  assertEquals(p.maxInitialBuy, p.xlm.spendable);
});

// ------------------------------------------------------------------------------------------------ trades and refunds

Deno.test("buy and sell (Curve phase) act for the user and bind the client's minimum", async () => {
  reset();
  const buy = await v2.launchBuyStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.buy, token: TOKEN, amount: "500000000", minOut: "11880000000000" });
  assertStep(buy, PAD, "buy");
  assertEquals([buy.intent.spend, buy.intent.receive, callOf(buy.tx).args], [{ [XLM]: "500000000" }, { [TOKEN]: "11880000000000" }, [ME, TOKEN, 500_000_000n, 11_880_000_000_000n]]);
  const sell = await v2.launchSellStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.sell, token: TOKEN, amount: "1000000000000", minOut: "49000000" });
  assertStep(sell, PAD, "sell");
  assertEquals([sell.intent.spend, sell.intent.receive], [{ [TOKEN]: "1000000000000" }, { [XLM]: "49000000" }]);
});

/** A new coin that shares fees, whose first buy queued holder rewards in the latest ledger (5,300,000): they are
 *  releasable from the next. */
const FIRST_BUY_QUEUED = (w: World) => {
  w.queued = [750_000n, 0n, 5_300_001];
  w.latest = 5_300_000;
};

Deno.test("a trade right after a sharing coin's first buy is simulated once the queued rewards are releasable", async () => {
  // A sale built in the ledger of the coin's first buy waits for the next ledger, then is simulated: it releases the
  // rewards there too, so its footprint has the seller's holder entry the release writes on chain.
  reset((w) => {
    FIRST_BUY_QUEUED(w);
    w.ledgersPerRead = 1;
  });
  const started = Date.now();
  const sell = await v2.launchSellStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.sell, token: TOKEN, amount: "1000000000000", minOut: "49000000" });
  assertStep(sell, PAD, "sell");
  assert((simulatedAt.get("sell") ?? 0) >= 5_300_001, `simulated at ledger ${simulatedAt.get("sell")}`);
  assert(Date.now() - started < 5_000);

  // The wait itself: a ledger closes per poll, and the wait ends at the releasable one.
  let polls = 0;
  const poll = async () => polls++;
  reset((w) => {
    FIRST_BUY_QUEUED(w);
    w.ledgersPerRead = 1;
  });
  await v2.awaitQueuedRelease(TOKEN, poll);
  assertEquals([polls, world.latest], [1, 5_300_002]);
  // Nothing waits once the coin has released rewards (every simulation writes its traders' entries), with nothing
  // queued, or without sharing.
  for (
    const change of [
      (w: World) => (w.acc = [1_000n, 0n]),
      (w: World) => (w.queued = [0n, 0n, 5_300_001]),
      (w: World) => (w.launch.sharing = false),
    ]
  ) {
    reset((w) => {
      FIRST_BUY_QUEUED(w);
      change(w);
    });
    polls = 0;
    await v2.awaitQueuedRelease(TOKEN, poll);
    assertEquals([polls, world.latest], [0, 5_300_000]);
  }
  // Already releasable at the latest ledger: no poll.
  reset((w) => {
    FIRST_BUY_QUEUED(w);
    w.latest = 5_300_001;
  });
  await v2.awaitQueuedRelease(TOKEN, poll);
  assertEquals(polls, 0);
});

Deno.test("the wait for queued rewards leaves it to the simulation when RPC can't name the latest ledger: a failed getHealth, or one held past the wait", async () => {
  // getHealth refused: no wait, and the sale is built (its simulation decides), never an error the API answers with 500.
  let polls = 0;
  const poll = async () => polls++;
  reset((w) => {
    FIRST_BUY_QUEUED(w);
    w.health = "fails";
  });
  await v2.awaitQueuedRelease(TOKEN, poll);
  assertEquals(polls, 0);
  const sell = await v2.launchSellStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.sell, token: TOKEN, amount: "1000000000000", minOut: "49000000" });
  assertStep(sell, PAD, "sell");

  // getHealth held by RPC: the wait ends at its limit, not when the call answers (a ledger later, releasable then).
  reset((w) => {
    FIRST_BUY_QUEUED(w);
    w.health = "holds";
    w.ledgersPerRead = 1;
  });
  const started = Date.now();
  await v2.awaitQueuedRelease(TOKEN, poll, 300);
  const waited = Date.now() - started;
  await world.healthHeld;
  assert(waited < HEALTH_HOLD_MS - 1_000, `waited ${waited} ms for a call held ${HEALTH_HOLD_MS} ms`);
  assertEquals(polls, 0);
});

Deno.test("refund (Rescued): the burned launch tokens are the outflow, at the fixed rate, with no fees", async () => {
  // 40 XLM raised over 400,000,000 tokens: 0.0000001 XLM per token, the same for every holder.
  reset((w) => (w.curve = { ...w.curve, phase: 3, stuckSince: nowS() - 31 * 86_400, completedAt: nowS() - 32 * 86_400, refundQuote: 400_000_000n, refundSupply: 4_000_000_000_000_000n }));
  const built = await v2.launchRefundStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.refund, token: TOKEN, amount: "1000000000000" });
  assertStep(built, PAD, "refund");
  assertEquals(built.intent.spend, { [TOKEN]: "1000000000000" });
  assertEquals(built.intent.display, { generation: 2, token: TOKEN, symbol: "ECAT", quote: "XLM", amount: "1000000000000", quoteOut: "100000", rate: "0.0000001", burned: true, fees: "0" });
  assertEquals(built.intent.summary, "Refund: 0.01 XLM for 100000 ECAT, no fees");
  assertEquals(await v2.quoteTradeV2(ME, TOKEN, "refund", 1_000_000_000_000n), { side: "refund", quoteOut: "100000", fees: "0", rate: "0.0000001" });
  // Before rescue the contract refuses, named.
  reset();
  const early = await rejects(() => v2.launchRefundStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.refund, token: TOKEN, amount: "1" }));
  assertEquals([early.code, (early.detail as any).contractError.name], ["simulation_failed", "WrongPhase"]);
});

// ------------------------------------------------------------------------------------------------ status

const STUCK = (since: number) => (w: World) => (w.curve = { ...w.curve, phase: 1, completedAt: since - 3_600, stuckSince: since });

Deno.test("status: the times, a recorded failure named, the actions open now", async () => {
  const since = nowS() - 2 * HOUR;
  reset(STUCK(since));
  const s = await v2.launchStatusV2(TOKEN, { failure: { origin: 3, code: 10_304 } });
  const at = (secs: number) => new Date(secs * 1000).toISOString();
  assertEquals([s.phase, s.stuck, s.stuckSince, s.markStuckAt, s.fallbackAt, s.rescueAdminAt, s.rescuePublicAt], [
    "completed",
    true,
    at(since),
    at(since),
    at(since + 3_600),
    at(since + 604_800),
    at(since + 2_592_000),
  ]);
  assertEquals(s.failure, { origin: 3, code: 10_304, name: "LiquidityTooLow", contract: "exec-soroswap", source: "recorded" });
  assertEquals(s.actions, { buy: false, sell: false, graduate: true, graduateFallback: true, markStuck: false, rescue: false, refund: false });
  assertEquals([s.venue.name, s.fallback.name, s.refund], ["Soroswap", "Soroswap", null]);
  assert(!calls.includes("graduate"), "a recorded failure needs no simulation");
});

Deno.test("status: without a recorded failure, what graduate fails with now: a recoverable one, an abort, the host's budget", async () => {
  for (const [graduate, failure] of [
    [vec([xdr.ScVal.scvSymbol("Failed"), struct({ origin: u32(4), code: u32(10_404) })]), { origin: 4, code: 10_404, name: "PaymentUnavailable", contract: "exec-aquarius", source: "simulated" }],
    [contractError(10_134), { origin: 1, code: 10_134, name: "GraduationInvalid", contract: "launchpad-v2", source: "simulated" }],
    [{ error: "HostError: Error(Budget, ExceededLimit)" }, { origin: 99, code: 5, name: "ExceededLimit", contract: "host", source: "simulated" }],
    [vec([xdr.ScVal.scvSymbol("Graduated"), addr(POOL)]), null],
  ] as const) {
    reset(STUCK(nowS() - 2 * HOUR));
    world.graduate = graduate as World["graduate"];
    assertEquals((await v2.launchStatusV2(TOKEN)).failure, failure);
  }
});

Deno.test("status: a rescued launch's fixed refund rate; a venue-locked launch's later fallback", async () => {
  reset((w) => (w.curve = { ...w.curve, phase: 3, refundQuote: 432_455_532n, refundSupply: 9_000_000_000_000_000n, refunded: 1_000n }));
  const rescued = await v2.launchStatusV2(TOKEN);
  assertEquals(rescued.refund, { quote: "432455532", supply: "9000000000000000", refunded: "1000", rate: "0.000000048050614666" });
  assertEquals([rescued.actions.refund, rescued.actions.buy, rescued.failure], [true, false, null]);
  const since = nowS() - 2 * HOUR;
  reset((w) => {
    STUCK(since)(w);
    w.launch = { ...w.launch, venue: QA_VENUE, venueLocked: true };
  });
  const locked = await v2.launchStatusV2(TOKEN, { probe: false });
  assertEquals([locked.fallbackAt, locked.actions.graduateFallback, locked.venue.name], [new Date((since + 86_400) * 1000).toISOString(), false, "the QA test venue"]);
});

Deno.test("live reads: rewards in both assets, the recipient, a pending takeover and owed fees", async () => {
  const now = nowS();
  reset((w) => {
    w.curve = { ...w.curve, phase: 2, pool: POOL, creatorFees: 3_900_000n };
    w.recipient = NEXT;
    w.takeover = { new: G(11), effective: now - 60, expires: now + 3_600 };
    w.owed = 1_200_000n;
    w.held = 41_000_000_000_000n;
    w.pending = [250_000n, 7_000_000_000n];
    w.queued = [10_000n, 0n, 5_300_200];
  });
  const s = await v2.launchStateV2(TOKEN, ME);
  assertEquals([s.name, s.symbol], ["E2E Cat", "ECAT"], "named by the launchpad: a page with no row yet names its trade");
  assertEquals(s.status.graduatedVenue?.name, "Soroswap");
  assertEquals([s.quote, s.recipient, s.creatorFees], [{ id: "XLM", code: "XLM", contract: XLM }, NEXT, "3900000"]);
  assertEquals(s.pendingTakeover, { new: G(11), effectiveAt: new Date((now - 60) * 1000).toISOString(), expiresAt: new Date((now + 3_600) * 1000).toISOString(), state: "open" });
  assertEquals(s.rewards, { sharing: true, eligible: "5000000000000000", queuedQuote: "10000", queuedToken: "0", releasableFromLedger: 5_300_200, pendingQuote: "250000", pendingToken: "7000000000" });
  assertEquals(s.you, { isRecipient: false, creatorOwed: "1200000", balance: "41000000000000" }, "the coins held now: what a sale may take");
  world.launch.sharing = false;
  world.queued = [0n, 0n, 0];
  // 15 s on, the launch-wide reads are read again.
  const off = await v2.launchStateV2(TOKEN, null, { now: Date.now() + v2.LAUNCH_READS_TTL_MS });
  assertEquals([off.rewards.sharing, off.rewards.eligible, off.rewards.releasableFromLedger, off.rewards.pendingQuote, off.you], [false, null, null, null, null]);
  assertEquals(off.symbol, "ECAT", "without a viewer too");
});

/** The launch-wide reads of a launch's page (7 simulations; 8 for a stuck launch with no failure recorded) and the
 *  viewer's own (3), each in name order. */
const LAUNCH_WIDE = ["creator_fee_recipient", "get_curve", "get_launch", "pending_recipient_change", "queued_rewards", "sharing", "status"];
const VIEWERS_OWN = ["balance", "creator_owed", "pending_rewards"];
/** What the fake RPC was asked since `calls` was last emptied, in name order. */
const asked = () => [...calls].sort();
/** A count (LaunchStateOptions.count) that only tallies. */
function tally() {
  const counted = { n: 0, count: () => (counted.n++, Promise.resolve()) };
  return counted;
}
/** Lets the event loop run once: a read started meanwhile is in flight by then. */
const turn = () => new Promise((r) => setTimeout(r, 0));

Deno.test("a launch's launch-wide reads are read once per 15 s per launch and shared by every request, with a viewer or without; the viewer's own reads run on every request, each viewer's its own; a request counts only when it simulates", async () => {
  reset((w) => {
    w.curve = { ...w.curve, creatorFees: 3_900_000n };
    w.holdings = { [ME]: 41_000n, [NEXT]: 7n };
  });
  let asks = 0;
  const failure = () => (asks++, Promise.resolve(null));
  const counts = tally();
  const t0 = Date.now();
  const read = (viewer: string | null, ms: number) => v2.launchStateV2(TOKEN, viewer, { failure, count: counts.count, now: t0 + ms });

  // 15 s, as PUBLIC_VIEW_CACHE's max-age says, for at most 500 launches.
  assertEquals([v2.LAUNCH_READS_TTL_MS, v2.LAUNCH_READS_MAX], [15_000, 500]);
  const first = await read(null, 0);
  assertEquals([asked(), first.creatorFees, first.you, counts.n], [LAUNCH_WIDE, "3900000", null, 1]);
  assertEquals(asks, 0, "the recorded failure is asked only for a stuck launch");

  // Within 15 s: what was read then. Without a viewer nothing is read and nothing is counted.
  world.curve.creatorFees = 4_000_000n;
  calls = [];
  assertEquals(await read(null, 14_999), first);
  assertEquals([calls, counts.n], [[], 1]);

  // With a viewer, its own reads alone, on every request, counted every time; each viewer gets its own.
  const mine = await read(ME, 1);
  assertEquals([asked(), mine.creatorFees, mine.you, counts.n], [VIEWERS_OWN, "3900000", { isRecipient: true, creatorOwed: "0", balance: "41000" }, 2]);
  calls = [];
  world.holdings![ME] = 42_000n;
  world.owed = 5n;
  const again = await read(ME, 2);
  assertEquals([asked(), again.you, counts.n], [VIEWERS_OWN, { isRecipient: true, creatorOwed: "5", balance: "42000" }, 3]);
  calls = [];
  const theirs = await read(NEXT, 3);
  assertEquals([asked(), theirs.you, counts.n], [VIEWERS_OWN, { isRecipient: false, creatorOwed: "5", balance: "7" }, 4]);

  // From 15 s on, read again, once for a request with a viewer too.
  calls = [];
  const later = await read(ME, v2.LAUNCH_READS_TTL_MS);
  assertEquals([asked(), later.creatorFees, later.you?.balance, counts.n], [[...LAUNCH_WIDE, ...VIEWERS_OWN].sort(), "4000000", "42000", 5]);
  calls = [];
  assertEquals((await read(null, v2.LAUNCH_READS_TTL_MS + 1)).creatorFees, "4000000");
  assertEquals([calls, counts.n], [[], 5]);

  // A clock behind the kept read (another request's, read at a later time) doesn't take it: read anew, and counted.
  world.curve.creatorFees = 4_200_000n;
  assertEquals((await read(null, v2.LAUNCH_READS_TTL_MS - 1)).creatorFees, "4200000");
  assertEquals([asked(), counts.n], [LAUNCH_WIDE, 6]);
});

Deno.test("requests for a launch whose reads aren't kept share one read in flight, for 10 s at most, the viewer's own reads starting beside it: only the request that reads and those with a viewer count; one counted while another's read settled uses that read; a failure goes to every request waiting on it and is kept by none, a launch that isn't one (404) included", async () => {
  // Arriving together: one set of launch-wide reads, and each viewer's own.
  reset((w) => (w.holdings = { [ME]: 41_000n, [NEXT]: 7n }));
  const t0 = Date.now();
  const together = await Promise.all([null, ME, null, NEXT].map((viewer) => v2.launchStateV2(TOKEN, viewer, { now: t0 })));
  assertEquals(asked(), [...LAUNCH_WIDE, ...VIEWERS_OWN, ...VIEWERS_OWN].sort());
  assertEquals(together.map((s) => s.you?.balance ?? null), [null, "41000", null, "7"]);
  assertEquals(together[0], together[2]);

  // The viewer's own reads start as soon as the launch's record is read, beside the rest of the launch-wide reads:
  // status is held until the viewer's balance or rewards are asked, and fails the read if they aren't within 1 s.
  reset();
  let viewerAsked!: () => void;
  const asking = new Promise<void>((r) => (viewerAsked = r));
  let timer: ReturnType<typeof setTimeout> | undefined;
  const late = new Promise<never>((_, reject) => (timer = setTimeout(() => reject(new Error("the viewer's reads waited for the launch-wide reads")), 1_000)));
  late.catch(() => {});
  simGate = async (fn) => {
    if (fn === "balance" || fn === "pending_rewards") viewerAsked();
    if (fn === "status") await Promise.race([asking, late]);
  };
  try {
    assertEquals((await v2.launchStateV2(TOKEN, ME, { now: t0 })).you?.balance, "0");
  } finally {
    clearTimeout(timer);
    simGate = null;
  }

  // One arriving while another's read is in flight joins it, and counts only with a viewer.
  reset();
  let release!: () => void;
  rpcHeld = new Promise((r) => (release = r));
  const counts = tally();
  const reading = v2.launchStateV2(TOKEN, null, { count: counts.count, now: t0 });
  await turn();
  assertEquals(counts.n, 1);
  const joined = [v2.launchStateV2(TOKEN, null, { count: counts.count, now: t0 + 1 }), v2.launchStateV2(TOKEN, ME, { count: counts.count, now: t0 + 1 })];
  assertEquals(counts.n, 2, "the one with a viewer");
  rpcHeld = null;
  release();
  const [a, b, c] = await Promise.all([reading, ...joined]);
  assertEquals([asked(), a, b, c.you?.balance], [[...LAUNCH_WIDE, ...VIEWERS_OWN].sort(), a, a, "0"]);

  // A read in flight is shared for 10 s at most: one RPC still holds by then is read anew by the next request, which is
  // counted for it, and what the old read answers when it settles goes to the requests that joined it, kept by none.
  reset();
  assertEquals(v2.LAUNCH_READS_IN_FLIGHT_MS, 10_000);
  let releaseStalled!: () => void;
  const stall = new Promise<void>((r) => (releaseStalled = r));
  let reached!: () => void;
  const stalling = new Promise<void>((r) => (reached = r));
  let stalled = false;
  simGate = (fn) => {
    if (fn !== "get_launch" || stalled) return Promise.resolve();
    stalled = true;
    reached();
    return stall;
  };
  const slow = tally();
  const held = v2.launchStateV2(TOKEN, null, { count: slow.count, now: t0 });
  await stalling;
  const joinedLate = v2.launchStateV2(TOKEN, null, { count: slow.count, now: t0 + 9_999 });
  assertEquals(slow.n, 1, "within 10 s, the read in flight is joined");
  const anew = await v2.launchStateV2(TOKEN, null, { count: slow.count, now: t0 + 10_000 });
  assertEquals([slow.n, anew.creatorFees], [2, "0"]);
  world.curve.creatorFees = 7_000n;
  releaseStalled();
  assertEquals((await Promise.all([held, joinedLate])).map((s) => s.creatorFees), ["7000", "7000"]);
  calls = [];
  assertEquals((await v2.launchStateV2(TOKEN, null, { count: slow.count, now: t0 + 10_001 })).creatorFees, "0");
  assertEquals([calls, slow.n], [[], 2], "the read that replaced the stalled one is what is kept");
  simGate = null;

  // A request counted while another request's read settled uses what that read kept: only its viewer's own are read.
  reset();
  let countTaken!: () => void;
  const counting = new Promise<void>((r) => (countTaken = r));
  const viewing = v2.launchStateV2(TOKEN, ME, { count: () => counting, now: t0 });
  await turn();
  await v2.launchStateV2(TOKEN, null, { now: t0 });
  countTaken();
  await viewing;
  assertEquals(asked(), [...LAUNCH_WIDE, ...VIEWERS_OWN].sort());

  // A read that fails: every request waiting on it gets the failure, and the next request reads again.
  reset();
  rpcHeld = new Promise((r) => (release = r));
  world.down = true;
  const failing = v2.launchStateV2(TOKEN, null, { count: counts.count, now: t0 });
  await turn();
  counts.n = 0;
  const waiting = v2.launchStateV2(TOKEN, null, { count: counts.count, now: t0 + 1 });
  rpcHeld = null;
  release();
  const [first, second] = await Promise.allSettled([failing, waiting]);
  assertEquals([first.status, second.status, counts.n], ["rejected", "rejected", 0]);
  assert((first as PromiseRejectedResult).reason === (second as PromiseRejectedResult).reason, "the one read's own failure, shared");
  world.down = false;
  world.curve.creatorFees = 4_100_000n;
  const read = await v2.launchStateV2(TOKEN, null, { count: counts.count, now: t0 + 2 });
  assertEquals([asked(), read.creatorFees, counts.n], [LAUNCH_WIDE, "4100000", 1]);

  // A token that isn't a launch is refused (404) every time it is asked, after one simulation each: a launch created
  // a moment later reads at once. One that isn't a contract id is refused before anything is counted or read.
  for (let i = 0; i < 2; i++) {
    calls = [];
    assertEquals((await rejects(() => v2.launchStateV2(C(99), null, { count: counts.count, now: t0 }))).status, 404);
    assertEquals([calls, counts.n], [["get_launch"], 2 + i]);
  }
  otherLaunches.add(C(99));
  calls = [];
  assertEquals((await v2.launchStateV2(C(99), null, { now: t0 + 3 })).symbol, "ECAT");
  calls = [];
  assertEquals((await rejects(() => v2.launchStateV2("CNOTALAUNCH", ME, { count: counts.count, now: t0 }))).status, 404);
  assertEquals([calls, counts.n], [[], 3]);
});

Deno.test("what depends on the time moves with each request while the reads are kept: a takeover's state and the actions open now", async () => {
  const t0 = Math.floor(Date.now() / 1000) * 1000;
  const s0 = t0 / 1000;
  reset((w) => {
    // Completed, not stuck: mark_stuck opens 5 s from now (completion + grace); a takeover waits 5 s, then is open 5 s.
    w.curve = { ...w.curve, phase: 1, completedAt: s0 - DURATIONS.grace + 5 };
    w.takeover = { new: G(11), effective: s0 + 5, expires: s0 + 10 };
  });
  const at = (ms: number) => v2.launchStateV2(TOKEN, null, { now: t0 + ms });
  const first = await at(0);
  assertEquals([first.pendingTakeover?.state, first.status.actions.markStuck, first.status.markStuckAt], ["waiting", false, new Date((s0 + 5) * 1000).toISOString()]);
  calls = [];
  const open = await at(6_000);
  assertEquals([open.pendingTakeover?.state, open.status.actions.markStuck], ["open", true]);
  const lapsed = await at(11_000);
  assertEquals([lapsed.pendingTakeover?.state, lapsed.status.actions.markStuck], ["lapsed", true]);
  assertEquals(calls, [], "nothing read again");
});

Deno.test("a stuck launch's reads keep the graduation failure the indexer recorded: named as recorded with no graduate simulated, asked once when they are read anew and shared by the next requests, through GET /v1/launches/:token/state too, for the owner's view as for the public view", async () => {
  const since = nowS() - 2 * HOUR;
  const recorded = { origin: 3, code: 10_304, name: "LiquidityTooLow", contract: "exec-soroswap", source: "recorded" };
  reset(STUCK(since));
  let asks = 0;
  const failure = () => (asks++, Promise.resolve({ origin: 3, code: 10_304 }));
  const t0 = Date.now();
  const first = await v2.launchStateV2(TOKEN, null, { failure, now: t0 });
  assertEquals([first.status.stuck, first.status.failure, asks], [true, recorded, 1]);
  assertEquals(asked(), LAUNCH_WIDE, "a recorded failure needs no simulation");
  calls = [];
  const kept = await v2.launchStateV2(TOKEN, ME, { failure, now: t0 + 1 });
  assertEquals([kept.status.failure, asks, asked()], [recorded, 1, VIEWERS_OWN]);
  // With none recorded, graduate is simulated: the eighth.
  reset(STUCK(since));
  world.graduate = vec([xdr.ScVal.scvSymbol("Failed"), struct({ origin: u32(4), code: u32(10_404) })]);
  assertEquals((await v2.launchStateV2(TOKEN, null, { failure: () => Promise.resolve(null) })).status.failure?.source, "simulated");
  assertEquals(asked(), [...LAUNCH_WIDE, "graduate"].sort());

  // Through the route: the indexer's row, read once with the public view's reads and shared with the owner's view.
  reset(STUCK(since));
  failureReads = 0;
  recordedRow = { fail_origin: 3, fail_code: 10_304 };
  try {
    const { handle } = await import("../../supabase/functions/lite/index.ts");
    const token = await userToken();
    const sessions: Record<string, string>[] = [{}, { authorization: `Bearer ${token}` }, {}];
    for (const [i, headers] of sessions.entries()) {
      const res = await handle(new Request(`http://127.0.0.1/functions/v1/lite/v1/launches/${TOKEN}/state`, { headers }));
      assertEquals([res.status, (await res.json()).status.failure, failureReads], [200, recorded, 1], `read ${i + 1}`);
      assert(!calls.includes("graduate"), `read ${i + 1}: ${calls.join(", ")}`);
    }
  } finally {
    recordedRow = null;
  }
});

Deno.test("a stuck launch whose graduation RPC couldn't simulate shows no failure, and its reads aren't kept: the next request reads them anew and keeps the failure simulated then", async () => {
  reset(STUCK(nowS() - 2 * HOUR));
  world.graduate = vec([xdr.ScVal.scvSymbol("Failed"), struct({ origin: u32(4), code: u32(10_404) })]);
  simGate = (fn) => (fn === "graduate" ? Promise.reject(new Error("RPC unreachable")) : Promise.resolve());
  const none = () => Promise.resolve(null);
  const t0 = Date.now();
  const unsure = await v2.launchStateV2(TOKEN, null, { failure: none, now: t0 });
  assertEquals([unsure.status.stuck, unsure.status.failure, asked()], [true, null, LAUNCH_WIDE], "graduate's simulation never came back");
  simGate = null;
  calls = [];
  const named = await v2.launchStateV2(TOKEN, null, { failure: none, now: t0 + 1 });
  assertEquals([named.status.failure?.source, asked()], ["simulated", [...LAUNCH_WIDE, "graduate"].sort()]);
  calls = [];
  assertEquals((await v2.launchStateV2(TOKEN, null, { failure: none, now: t0 + 2 })).status.failure?.source, "simulated");
  assertEquals(calls, [], "a failure simulated is kept");
});

/** The transaction hash the settle tests log and ask GET /v1/tx/:hash for. */
const TX_HASH = "ab".repeat(32);

/** A launch_v2_buy as lite.tx_log holds it for GET /v1/tx/:hash: `status`, its intent's display (no intent when null),
 *  its row last updated at `updatedAt`. */
const loggedBuy = (status: string, display: Record<string, unknown> | null, updatedAt: Date) => ({
  hash: TX_HASH,
  status,
  plan_id: null,
  step_id: null,
  step_kind: "launch_v2_buy",
  fee_payer: "user",
  ledger: status === "pending" ? null : 7,
  error: status === "failed" ? "tx_failed" : null,
  fee_charged: status === "pending" ? null : "100",
  result: null,
  intent: display ? { kind: "launch_v2_buy", summary: "", spend: {}, display } : null,
  updated_at: updatedAt,
});

/** GET /v1/tx/:hash for TX_HASH, with the user's session. */
async function getTx(): Promise<Response> {
  const { handle } = await import("../../supabase/functions/lite/index.ts");
  return handle(new Request(`http://127.0.0.1/functions/v1/lite/v1/tx/${TX_HASH}`, { headers: { authorization: `Bearer ${await userToken()}` } }));
}

/** Whether `launch`'s launch-wide reads are kept for a view at `at` (ms): answered with nothing read. Reading them
 *  keeps them again, from `at`. */
async function keptAt(launch: string, at: number): Promise<boolean> {
  calls = [];
  await v2.launchStateV2(launch, null, { now: at });
  return calls.length === 0;
}

Deno.test("a v2 launch's step settling, as GET /v1/tx/:hash answers it, drops what the isolate kept of that launch's reads from before it settled, a read in flight included, and nothing read since; another launch's step, a v1 step and a pending one drop nothing", async () => {
  reset();
  otherLaunches.add(C(98));
  const t0 = Date.now();
  // Settled (by the indexer, or an earlier answer) 1 ms after the reads below.
  const logged = (status: string, display: Record<string, unknown> | null) => loggedBuy(status, display, new Date(t0 + 1));
  const track = async () => (await (await getTx()).json()).status;
  const read = (launch: string, ms = 0) => v2.launchStateV2(launch, null, { now: t0 + ms });
  /** Whether `launch`'s reads were kept: answered with nothing read (reading them keeps them again, from `ms`). */
  const kept = (launch: string, ms = 0) => keptAt(launch, t0 + ms);
  await read(TOKEN);
  await read(C(98));

  // Another launch's step: that launch's reads are dropped, TOKEN's kept.
  loggedTx = logged("success", { generation: 2, token: C(98) });
  assertEquals(await track(), "success");
  assertEquals([await kept(C(98)), await kept(TOKEN)], [false, true]);
  // A v1 step on the token, a step whose log has no intent, and one still pending (RPC can't say yet): nothing dropped.
  for (const [status, display] of [["failed", { token: TOKEN }], ["failed", null], ["pending", { generation: 2, token: TOKEN }]] as const) {
    loggedTx = logged(status, display);
    await track();
    assert(await kept(TOKEN), `${status} ${JSON.stringify(display)}`);
  }
  // TOKEN's own step, failed too: dropped. Read again after it settled, the same step answered again drops nothing.
  loggedTx = logged("failed", { generation: 2, token: TOKEN });
  assertEquals(await track(), "failed");
  assert(!(await kept(TOKEN, 2)));
  assertEquals(await track(), "failed");
  assert(await kept(TOKEN, 3), "read after the step settled");

  // A read in flight when the step settles keeps nothing when it answers: the next request reads anew.
  reset();
  let release!: () => void;
  const holding = new Promise<void>((r) => (release = r));
  let reached!: () => void;
  const stalling = new Promise<void>((r) => (reached = r));
  simGate = (fn) => (fn === "get_launch" ? (reached(), holding) : Promise.resolve());
  const before = read(TOKEN);
  await stalling;
  simGate = null;
  loggedTx = logged("success", { generation: 2, token: TOKEN });
  assertEquals(await track(), "success");
  release();
  await before;
  assert(!(await kept(TOKEN)), "the read from before the step settled isn't kept");
  assert(await kept(TOKEN), "the one after it is");

  // One in flight that started after the step settled is left alone when the step is answered again: it is kept.
  v2.forgetLaunchV2Reads();
  let releaseAfter!: () => void;
  const holdingAfter = new Promise<void>((r) => (releaseAfter = r));
  let reachedAfter!: () => void;
  const stallingAfter = new Promise<void>((r) => (reachedAfter = r));
  simGate = (fn) => (fn === "get_launch" ? (reachedAfter(), holdingAfter) : Promise.resolve());
  const after = read(TOKEN, 5);
  await stallingAfter;
  simGate = null;
  assertEquals(await track(), "success");
  releaseAfter();
  await after;
  assert(await kept(TOKEN, 6), "the read started after the step settled");
});

Deno.test("GET /v1/tx/:hash settling a pending v2 step itself, succeeded or failed, drops that launch's reads kept since the step was logged, as settled when it answers, and a read started after the answer is kept", async () => {
  for (const status of ["SUCCESS", "FAILED"] as const) {
    reset();
    // Logged (pending) a minute ago, when it was sent; its launch's reads kept since, until this answer settles it.
    const sent = Date.now() - 60_000;
    loggedTx = loggedBuy("pending", { generation: 2, token: TOKEN }, new Date(sent));
    const keptFrom = Date.now();
    await v2.launchStateV2(TOKEN, null, { now: keptFrom });
    assert(await keptAt(TOKEN, keptFrom + 1), `${status}: kept before the answer`);
    txLanded = status;
    const res = await getTx();
    assertEquals([res.status, (await res.json()).status], [200, status === "SUCCESS" ? "success" : "failed"], status);
    const answered = Date.now();
    assert(!(await keptAt(TOKEN, answered)), `${status}: the reads kept before the step settled are dropped`);
    assert(await keptAt(TOKEN, answered + 1), `${status}: the read started after the answer is kept`);
  }
});

Deno.test("a settled-step listener that throws changes no answer: GET /v1/tx/:hash still answers the step's status, the failure is logged once, and the listeners after it still run, the API's own drop of the launch's kept reads included", async () => {
  reset();
  // The API's listener (lite/index.ts) is registered when its module loads, before the two below. They act only while
  // this test runs: plans.ts keeps every listener for the rest of the file.
  await import("../../supabase/functions/lite/index.ts");
  let active = true;
  let ranAfter = 0;
  onStepSettled(() => {
    if (active) throw new Error("listener down");
  });
  onStepSettled(() => {
    if (active) ranAfter++;
  });
  try {
    const t0 = Date.now();
    await v2.launchStateV2(TOKEN, null, { now: t0 });
    loggedTx = loggedBuy("success", { generation: 2, token: TOKEN }, new Date(t0 + 1));
    let answer: [number, string] | null = null;
    const lines = await quietly(async () => {
      const res = await getTx();
      answer = [res.status, (await res.json()).status];
    });
    assertEquals(answer, [200, "success"]);
    assertEquals(lines.filter((l) => l.startsWith("settled listener failed:")).length, 1, lines.join("\n"));
    assert(lines.find((l) => l.startsWith("settled listener failed:"))!.includes("listener down"), lines.join("\n"));
    assertEquals(ranAfter, 1, "the listener after the one that threw");
    assert(!(await keptAt(TOKEN, t0 + 2)), "the API's listener dropped the launch's reads kept before the step settled");
  } finally {
    active = false;
  }
});

Deno.test("an owner's view whose own step on the launch settled after the launch-wide reads were read reads them anew at once, though its isolate never saw the step settle, and they are kept for every caller from then; with no recent settled step, or one settled at least 5 s before the read started, it uses what was kept; a read in flight from before the step isn't shared with it; the lookup is asked once by each request with a viewer, never by one without", async () => {
  reset((w) => (w.curve = { ...w.curve, creatorFees: 3_900_000n }));
  assertEquals(v2.OWN_SETTLED_MARGIN_MS, 5_000);
  const t0 = Date.now();
  let settledAt: number | null = null;
  let asks = 0;
  const ownSettledAt = () => (asks++, Promise.resolve(settledAt));
  const counts = tally();
  const read = (viewer: string | null, ms: number) => v2.launchStateV2(TOKEN, viewer, { count: counts.count, ownSettledAt, now: t0 + ms });
  const owner = async (ms: number) => {
    calls = [];
    const s = await read(ME, ms);
    return [s.creatorFees, asked()];
  };
  const BOTH = [...LAUNCH_WIDE, ...VIEWERS_OWN].sort();

  // A view without a viewer reads the launch-wide reads at t0 and keeps them; it asks nothing.
  assertEquals((await read(null, 0)).creatorFees, "3900000");
  assertEquals(asks, 0);
  // The user claims the creator fees, settled where this isolate doesn't see it: the chain has none booked now.
  world.curve.creatorFees = 0n;

  // No recent settled step, one settled more than 5 s before the read started, or exactly 5 s: what was kept, the
  // viewer's own reads alone.
  assertEquals(await owner(1), ["3900000", VIEWERS_OWN], "no settled step");
  settledAt = t0 - 5_001;
  assertEquals(await owner(2), ["3900000", VIEWERS_OWN], "settled 5,001 ms before the read");
  settledAt = t0 - 5_000;
  assertEquals(await owner(3), ["3900000", VIEWERS_OWN], "settled 5 s before the read");
  assertEquals([asks, counts.n], [3, 4], "one lookup per request with a viewer, once it is counted");

  // Settled less than 5 s before the read started (the database times the settle, the isolate the read): read anew.
  settledAt = t0 - 4_999;
  assertEquals(await owner(4), ["0", BOTH], "settled 4,999 ms before the read");
  // Kept from then for every caller: a view without a viewer reads nothing and asks nothing, and the owner's view
  // uses them, read 5,003 ms after its step settled.
  calls = [];
  assertEquals([(await read(null, 5)).creatorFees, calls, asks], ["0", [], 4]);
  assertEquals(await owner(6), ["0", VIEWERS_OWN]);

  // A step settled after the kept read: read anew at once. What is read within 5 s of the settle is read anew by the
  // owner's next request; what is read 5 s after it is used.
  world.curve.creatorFees = 1_000n;
  settledAt = t0 + 10;
  assertEquals(await owner(11), ["1000", BOTH], "settled after the read");
  assertEquals(await owner(5_009), ["1000", BOTH], "what was kept was read 1 ms after the settle");
  assertEquals(await owner(5_010), ["1000", BOTH], "what was kept was read 4,999 ms after the settle");
  assertEquals(await owner(5_011), ["1000", VIEWERS_OWN], "what was kept was read 5 s after the settle");

  // A read in flight that started before the step settled isn't shared with the owner's view: it reads anew, without
  // waiting for it (it simulates get_launch itself while that read is still held), and only its own read is kept.
  // The read in flight's get_launch is held until it is let go, sent again by the hedge or not (the same transaction);
  // any other get_launch is another read's, answered at once.
  reset((w) => (w.curve = { ...w.curve, creatorFees: 3_900_000n }));
  settledAt = null;
  let release!: () => void;
  const holding = new Promise<void>((r) => (release = r));
  let reached!: () => void;
  const stalling = new Promise<void>((r) => (reached = r));
  let stalledTx: string | null = null;
  let released = false;
  let readWhileHeld = 0;
  simGate = (fn, tx) => {
    if (fn !== "get_launch") return Promise.resolve();
    if (stalledTx === null) return (stalledTx = tx, reached(), holding);
    if (tx === stalledTx) return holding;
    if (!released) readWhileHeld++;
    return Promise.resolve();
  };
  const letGo = () => (released = true, release());
  const before = v2.launchStateV2(TOKEN, null, { now: t0 });
  await stalling;
  world.curve.creatorFees = 0n;
  settledAt = t0 + 1;
  // A view that joined the read in flight would wait for it and never simulate get_launch itself. The timer only lets
  // that read go after 10 s, so such a view fails the test rather than hang it; how long a fresh read takes decides
  // nothing.
  const timer = setTimeout(letGo, 10_000);
  try {
    assertEquals(await owner(2), ["0", BOTH], "the read in flight from before the step");
  } finally {
    clearTimeout(timer);
  }
  assertEquals(readWhileHeld, 1, "the owner's view read get_launch itself while the read in flight from before its step was held");
  world.curve.creatorFees = 7n;
  letGo();
  assertEquals((await before).creatorFees, "7", "the read in flight answers the request that started it");
  simGate = null;
  calls = [];
  assertEquals([(await read(null, 3)).creatorFees, calls], ["0", []], "the owner's read is what is kept, not the one it replaced");
});

Deno.test("launches kept: at most 500, the one read longest ago dropped first; a launch read again once its 15 s are up moves to the back, so it isn't the one dropped", async () => {
  reset();
  const launch = (i: number) => StrKey.encodeContract(Uint8Array.from({ length: 32 }, (_, j) => (j === 0 ? i & 255 : j === 1 ? i >> 8 : 9)) as any);
  for (let i = 0; i <= v2.LAUNCH_READS_MAX; i++) otherLaunches.add(launch(i));
  const t0 = Date.now();
  for (let i = 0; i < v2.LAUNCH_READS_MAX; i++) await v2.launchStateV2(launch(i), null, { now: t0 });
  const kept = async (i: number, at = t0 + 1) => {
    const before = calls.length;
    await v2.launchStateV2(launch(i), null, { now: at });
    return calls.length === before;
  };
  assert(await kept(0), "500 are kept");
  // A 501st drops the first read, though it was asked for since; that one, read again, drops the second, and the
  // others stay.
  assert(!(await kept(v2.LAUNCH_READS_MAX)));
  assert(!(await kept(0)), "the first read was dropped");
  for (const i of [2, v2.LAUNCH_READS_MAX - 1, v2.LAUNCH_READS_MAX, 0]) assert(await kept(i), `${i} is kept`);
  assert(!(await kept(1)), "the second was dropped to make room");

  // Read again once its 15 s are up, the first launch is kept as the most recent read: a 501st then drops the second
  // read, not the first. (Each launch is looked at by a view at a time it is still kept for.)
  reset();
  for (let i = 0; i <= v2.LAUNCH_READS_MAX; i++) otherLaunches.add(launch(i));
  for (let i = 0; i < v2.LAUNCH_READS_MAX; i++) await v2.launchStateV2(launch(i), null, { now: t0 });
  const later = t0 + v2.LAUNCH_READS_TTL_MS;
  assert(!(await kept(0, later)), "the first launch's 15 s are up: read again");
  assert(!(await kept(v2.LAUNCH_READS_MAX, later)), "a 501st");
  assert(await kept(0, later), "the launch read again is kept");
  for (const i of [2, v2.LAUNCH_READS_MAX - 1]) assert(await kept(i), `${i} is kept`);
  assert(await kept(v2.LAUNCH_READS_MAX, later), "the 501st is kept");
  assert(!(await kept(1)), "the second read, now the one read longest ago, was dropped");
});

/** GET /v1/launches/:token/state through the API, with a session's token or ?address= when given. */
async function getState(query = "", token?: string): Promise<Response> {
  const { handle } = await import("../../supabase/functions/lite/index.ts");
  return handle(new Request(`http://127.0.0.1/functions/v1/lite/v1/launches/${TOKEN}/state${query}`, { headers: token ? { authorization: `Bearer ${token}` } : {} }));
}

/** console.warn's lines while `fn` runs, kept out of the test's output. */
async function quietly(fn: () => Promise<void>): Promise<string[]> {
  const warn = console.warn;
  const lines: string[] = [];
  console.warn = (...args: unknown[]) => void lines.push(args.map(String).join(" "));
  try {
    await fn();
  } finally {
    console.warn = warn;
  }
  return lines;
}

Deno.test("GET /v1/launches/:token/state counts a ceiling only for a request that simulates, once: with a session against state, without one against state_public; a view answered from what was kept counts in its base class alone, and the owner's view shares the launch-wide reads", async () => {
  reset();
  const token = await userToken();
  await counted(async (counts) => {
    const classes = () => counts.calls.splice(0).map((c) => c.classes);
    // A public view read anew: its base class, then state_public, before anything is read.
    const first = await getState();
    assertEquals([first.status, classes(), asked()], [200, [["view"], ["state_public"]], LAUNCH_WIDE]);
    // Cached for what is left of the 15 s from when its reads were read: the time the read took is spent already.
    assertMatch(first.headers.get("cache-control") ?? "", /^public, max-age=1[45]$/);
    const body = await first.json();

    // The same view within 15 s: what was kept, nothing read, nothing counted beyond its base class.
    world.curve.creatorFees = 5_000_000n;
    calls = [];
    const second = await getState();
    assertEquals([second.status, await second.json(), calls, classes()], [200, body, [], [["view"]]]);

    // ?address=: the viewer's own reads on every request, so state_public every time.
    for (let i = 0; i < 2; i++) {
      calls = [];
      const viewer = await getState(`?address=${ME}`);
      assertEquals([viewer.status, (await viewer.json()).creatorFees, asked(), classes()], [200, "0", VIEWERS_OWN, [["view"], ["state_public"]]], `?address= ${i + 1}`);
    }

    // The owner's view: the launch-wide reads the public view kept, its own reads every time, against state.
    for (let i = 0; i < 2; i++) {
      calls = [];
      world.held = BigInt(100 + i);
      const owner = await getState("", token);
      assertEquals([owner.status, owner.headers.get("cache-control")], [200, "no-store"]);
      const state = await owner.json();
      assertEquals([state.creatorFees, state.you.balance, asked(), classes()], ["0", String(100 + i), VIEWERS_OWN, [["session"], ["state"]]], `owner ${i + 1}`);
    }

    // 15 s on, an owner's request reads both and counts once.
    v2.forgetLaunchV2Reads();
    calls = [];
    const fresh = await (await getState("", token)).json();
    assertEquals([fresh.creatorFees, asked(), classes()], ["5000000", [...LAUNCH_WIDE, ...VIEWERS_OWN].sort(), [["session"], ["state"]]]);
    assertEquals([counts.count("state", "*"), counts.count("state_public", "*")], [3, 3]);
  });
});

Deno.test("the state answers how much of its launch-wide reads' 15 s is left, in whole seconds rounded down: 15 when read for the request, less as what was kept ages or as a read in flight is joined later, 0 at its end, 15 again once read anew, and never more than 15 for a clock behind the read; with a viewer the same", async () => {
  reset();
  const t0 = Date.now();
  const left = async (viewer: string | null, ms: number) => (await v2.launchStateV2Answer(TOKEN, viewer, { now: t0 + ms })).keptForS;
  assertEquals(await left(null, 0), 15, "read for the request, answered at the time it was read");
  assertEquals(await left(null, 1), 14);
  assertEquals(await left(ME, 999), 14);
  assertEquals(await left(null, 1_000), 14);
  assertEquals(await left(null, 1_001), 13);
  assertEquals(await left(ME, 9_500), 5);
  assertEquals(await left(null, 14_999), 0);
  calls = [];
  assertEquals(await left(null, v2.LAUNCH_READS_TTL_MS), 15, "read anew 15 s on, kept from then");
  assertEquals(asked(), LAUNCH_WIDE);

  // A read in flight joined later: what is left of the 15 s from when it started (it is kept from then); joined by a
  // clock behind its start, 15 at most.
  reset();
  let release!: () => void;
  rpcHeld = new Promise((r) => (release = r));
  const first = v2.launchStateV2Answer(TOKEN, null, { now: t0 });
  await turn();
  const joined = v2.launchStateV2Answer(TOKEN, null, { now: t0 + 4_000 });
  const behind = v2.launchStateV2Answer(TOKEN, ME, { now: t0 - 2_000 });
  rpcHeld = null;
  release();
  assertEquals([(await first).keptForS, (await joined).keptForS, (await behind).keptForS], [15, 11, 15]);
  assertEquals(asked(), [...LAUNCH_WIDE, ...VIEWERS_OWN].sort(), "one read, joined");
});

Deno.test("GET /v1/launches/:token/state: the public view, with ?address= or without, may be cached for what is left of its launch-wide reads' 15 s, never 15 s more on top of what the API kept; the owner's view is no-store", async () => {
  reset();
  const token = await userToken();
  // Launch-wide reads kept 9.001 s before the requests: 5 s left of their 15 (rounded down), and still 5 for every
  // request answered within about a second of that, the widest margin a whole-second max-age allows.
  await v2.launchStateV2(TOKEN, null, { now: Date.now() - 9_001 });
  calls = [];
  const kept = await getState();
  const viewer = await getState(`?address=${ME}`);
  const owner = await getState("", token);
  assertEquals(
    [kept.status, kept.headers.get("cache-control"), viewer.status, viewer.headers.get("cache-control"), owner.status, owner.headers.get("cache-control")],
    [200, "public, max-age=5", 200, "public, max-age=5", 200, "no-store"],
  );
  assertEquals(asked(), [...VIEWERS_OWN, ...VIEWERS_OWN].sort(), "every view answered from the kept reads");
});

Deno.test("an answer whose launch-wide reads the API doesn't keep, or keeps no longer, may be cached for 0 s, never less: a read in flight that a settled step dropped, a stuck launch whose graduation RPC couldn't simulate, and kept reads answered after their 15 s because the viewer's own reads outlast them", async () => {
  // A read in flight that a settled step dropped (forgetLaunchReads) is kept by none: neither the request that started
  // it nor one that joined it may be cached, while the read after it is kept for its 15 s.
  reset();
  const t0 = Date.now();
  let release!: () => void;
  rpcHeld = new Promise((r) => (release = r));
  const first = v2.launchStateV2Answer(TOKEN, null, { now: t0 });
  await turn();
  const joined = v2.launchStateV2Answer(TOKEN, ME, { now: t0 + 1_000 });
  await turn();
  v2.forgetLaunchReads(TOKEN, t0 + 1_000);
  rpcHeld = null;
  release();
  assertEquals([(await first).keptForS, (await joined).keptForS], [0, 0], "the dropped read");
  calls = [];
  assertEquals((await v2.launchStateV2Answer(TOKEN, null, { now: t0 + 2_000 })).keptForS, 15, "read anew, kept");
  assertEquals(asked(), LAUNCH_WIDE);

  // A stuck launch whose graduation RPC couldn't simulate isn't kept: the next request reads it anew, so a cache may
  // not keep it either, the public view through the API included.
  reset(STUCK(nowS() - 2 * HOUR));
  simGate = (fn) => (fn === "graduate" ? Promise.reject(new Error("RPC unreachable")) : Promise.resolve());
  try {
    const unsure = await v2.launchStateV2Answer(TOKEN, null, { failure: () => Promise.resolve(null), now: Date.now() });
    assertEquals([unsure.state.status.stuck, unsure.state.status.failure, unsure.keptForS], [true, null, 0]);
    const res = await getState();
    assertEquals([res.status, res.headers.get("cache-control")], [200, "public, max-age=0"]);
  } finally {
    simGate = null;
  }

  // Kept reads answered after their 15 s: a request finds them kept with 1 s left, then the viewer's own reads take 2 s
  // by the clock (the route passes no clock of its own: the answer is timed when the reads come back). 0, never a
  // negative max-age.
  reset();
  const realNow = Date.now;
  let ahead = 0;
  Date.now = () => realNow() + ahead;
  try {
    for (const via of ["launchStateV2Answer", "GET ?address="]) {
      v2.forgetLaunchV2Reads();
      ahead = 0;
      await v2.launchStateV2(TOKEN, null, { now: Date.now() - 14_000 });
      simGate = () => (ahead = 2_000, Promise.resolve());
      calls = [];
      if (via === "launchStateV2Answer") {
        assertEquals((await v2.launchStateV2Answer(TOKEN, ME)).keptForS, 0, via);
      } else {
        const res = await getState(`?address=${ME}`);
        assertEquals([res.status, res.headers.get("cache-control")], [200, "public, max-age=0"], via);
      }
      assertEquals(asked(), VIEWERS_OWN, `${via}: answered from the kept reads`);
      simGate = null;
    }
  } finally {
    Date.now = realNow;
    simGate = null;
  }
});

Deno.test("GET /v1/launches/:token/state: at 0, or unreadable, each ceiling closes its own side of the route only, a view answered from what was kept included; over its ceiling, or with the counter down, a request that would simulate gets 429 rate_limited with nothing read, the owner's settled-step lookup included, while a view answered from what was kept still answers", async () => {
  reset();
  const token = await userToken();
  const refused = async (res: Response, what: string) => assertEquals([res.status, (await res.json()).error.code, calls], [429, "rate_limited", []], what);
  try {
    await counted(async (counts) => {
      // LITE_RATE_STATE_PUBLIC_GLOBAL=0 closes the public view: every request without a session is refused before
      // anything is read or counted against state_public; signed-in ones answer.
      Deno.env.set("LITE_RATE_STATE_PUBLIC_GLOBAL", "0");
      calls = [];
      await refused(await getState(), "a public view read anew");
      await refused(await getState(`?address=${ME}`), "a public view with ?address=");
      assertEquals((await getState("", token)).status, 200, "signed in");
      // Its launch-wide reads are kept now, and the public view is still refused, with ?address= or without.
      calls = [];
      await refused(await getState(), "a public view of a launch whose reads are kept");
      await refused(await getState(`?address=${NEXT}`), "with ?address=");
      assertEquals(counts.calls.filter((c) => c.classes.includes("state_public")), [], "refused before it is counted");

      // LITE_RATE_STATE_GLOBAL=0: every signed-in request is refused (each has a viewer); public ones answer.
      Deno.env.delete("LITE_RATE_STATE_PUBLIC_GLOBAL");
      Deno.env.set("LITE_RATE_STATE_GLOBAL", "0");
      v2.forgetLaunchV2Reads();
      calls = [];
      await refused(await getState("", token), "signed in, read anew");
      assertEquals((await getState()).status, 200, "a public view");
      assertEquals((await getState(`?address=${ME}`)).status, 200, "a public view with ?address=");
      calls = [];
      await refused(await getState("", token), "signed in, the launch-wide reads kept");

      // Over a ceiling of 1: the second public read anew is refused, and the signed-in side is untouched.
      Deno.env.delete("LITE_RATE_STATE_GLOBAL");
      Deno.env.set("LITE_RATE_STATE_PUBLIC_GLOBAL", "1");
      counts.hits.clear();
      v2.forgetLaunchV2Reads();
      assertEquals((await getState()).status, 200);
      v2.forgetLaunchV2Reads();
      calls = [];
      await refused(await getState(), "the second public read anew this minute");
      assertEquals((await getState("", token)).status, 200, "signed in");

      // A public ceiling that can't be read (one changed after start) closes the public view the same way, logged, a
      // view of a launch whose reads are kept included; signed-in requests answer.
      Deno.env.set("LITE_RATE_STATE_PUBLIC_GLOBAL", "lots");
      const lines = await quietly(async () => {
        calls = [];
        await refused(await getState(), "a kept public view, its ceiling unreadable");
        assertEquals((await getState("", token)).status, 200, "signed in");
      });
      assert(lines.some((l) => l.includes("rate ceiling unreadable for state_public")), lines.join("\n"));
    });
  } finally {
    Deno.env.delete("LITE_RATE_STATE_GLOBAL");
    Deno.env.delete("LITE_RATE_STATE_PUBLIC_GLOBAL");
  }

  // The counter down: a request that would simulate is refused, signed in or not, while the guard's base class goes
  // through; a view without ?address= of a launch whose reads are kept answers. The owner's settled-step lookup is
  // asked only once a request is counted, so a refused owner's request doesn't ask it: with the database down for it
  // too, the only warning is the counter's.
  reset();
  await counted(async (counts) => {
    lookupDown = true;
    const lines = await quietly(async () => {
      counts.down = true;
      calls = [];
      await refused(await getState(), "a public view read anew");
      await refused(await getState("", token), "signed in");
      await refused(await getState("", token), "signed in, again");
      counts.down = false;
      assertEquals((await getState()).status, 200);
      counts.down = true;
      calls = [];
      assertEquals([(await getState()).status, calls], [200, []]);
      await refused(await getState(`?address=${ME}`), "with ?address=");
      calls = [];
      await refused(await getState("", token), "signed in, the launch-wide reads kept");
      await turn();
    });
    assert(lines.length >= 1 && lines.every((l) => l.startsWith("rate counter unavailable")), lines.join("\n"));
    assertEquals(lookups, [], "a refused owner's request looked up its settled steps");
  });
});

/** A step of lite.tx_log as the owner's settled-step lookup reads it: the user's own, settled just now, on TOKEN. */
const loggedStep = (over: Partial<LoggedStep> = {}): LoggedStep => ({
  address: ME,
  status: "success",
  intent: { display: { generation: 2, token: TOKEN, symbol: "ECAT" } },
  created_at: new Date(),
  updated_at: new Date(),
  ...over,
});

/** GET /v1/launches/:token/state's creatorFees and what the fake RPC was asked for it (200 only). */
async function stateRead(query: string, token?: string): Promise<[string, string[]]> {
  calls = [];
  const res = await getState(query, token);
  const body = await res.json();
  assertEquals(res.status, 200, JSON.stringify(body));
  return [body.creatorFees, asked()];
}

Deno.test("GET /v1/launches/:token/state: an owner whose own step on the launch settled after what was kept reads the launch anew at once, as an instance that never saw the step settle, and the views after it share that read; another user's settled step, the user's own pending one, one on another launch or v1's, one logged over 11 minutes ago, and one settled before what was kept leave the owner's view on what was kept, and the public view of the user's ?address= stays on it", async () => {
  reset((w) => (w.curve = { ...w.curve, creatorFees: 3_900_000n }));
  const token = await userToken();
  const keptFrom = Date.now();
  // A public view reads the launch-wide reads and keeps them.
  assertEquals(await stateRead(""), ["3900000", LAUNCH_WIDE]);
  // The user claims the creator fees, settled where this instance never sees it: the chain has none booked now.
  world.curve.creatorFees = 0n;
  const KEPT = ["3900000", VIEWERS_OWN];

  const notOwn: [string, LoggedStep][] = [
    ["another user's settled step", loggedStep({ address: NEXT })],
    ["the user's own pending step", loggedStep({ status: "pending" })],
    ["a step on another launch", loggedStep({ intent: { display: { generation: 2, token: C(98) } } })],
    ["a v1 step on the token", loggedStep({ intent: { display: { token: TOKEN } } })],
    ["a step logged 12 minutes ago, its row settled just now", loggedStep({ created_at: new Date(Date.now() - 12 * 60_000) })],
    ["a step settled 5 s before what was kept was read", loggedStep({ updated_at: new Date(keptFrom - v2.OWN_SETTLED_MARGIN_MS - 1) })],
  ];
  for (const [what, step] of notOwn) {
    steps = [step];
    assertEquals(await stateRead("", token), KEPT, what);
  }
  steps = notOwn.map(([, step]) => step);
  assertEquals(await stateRead("", token), KEPT, "all of them at once");

  // The user's own step on the launch, settled after what was kept: the public view of the user's ?address= stays on
  // what was kept, while the owner's view reads anew at once, and the views after it share what it read.
  steps.push(loggedStep());
  assertEquals(await stateRead(`?address=${ME}`), KEPT, "the public view of the user's ?address=");
  assertEquals(await stateRead("", token), ["0", [...LAUNCH_WIDE, ...VIEWERS_OWN].sort()], "the owner's view");
  assertEquals(await stateRead(""), ["0", []], "a public view after it");
  // One lookup per owner's request, for the session's account, the window and the launch; none for a public view.
  const { OWN_SETTLED_WINDOW_S } = await import("../../supabase/functions/lite/index.ts");
  assertEquals(lookups, Array.from({ length: notOwn.length + 2 }, () => [ME, OWN_SETTLED_WINDOW_S, TOKEN]));
});

Deno.test("GET /v1/launches/:token/state: when the user's own settled steps can't be looked up, the owner's view reads the launch anew rather than show what was kept, logged at most once a minute, never with the connection or the address, nor the start of the address where the message is cut through it; the public view goes on with what was kept", async () => {
  reset((w) => (w.curve = { ...w.curve, creatorFees: 3_900_000n }));
  const token = await userToken();
  assertEquals(await stateRead(""), ["3900000", LAUNCH_WIDE]);
  world.curve.creatorFees = 0n;
  lookupDown = true;
  const lines = await quietly(async () => {
    for (let i = 0; i < 2; i++) assertEquals(await stateRead("", token), ["0", [...LAUNCH_WIDE, ...VIEWERS_OWN].sort()], `owner ${i + 1}`);
    world.curve.creatorFees = 5n;
    assertEquals(await stateRead(`?address=${ME}`), ["0", VIEWERS_OWN], "the public view");
  });
  assertEquals(lookups.length, 2);
  assertEquals(lines.length, 1, lines.join("\n"));
  assert(lines[0].startsWith("own settled steps unavailable (ECONNREFUSED: connect ECONNREFUSED ("), lines[0]);
  for (const leak of [ME, "not-a-password", "db.example.test"]) assert(!lines[0].includes(leak), `${leak} in ${lines[0]}`);

  // The line keeps 200 characters of the message: an address the cut runs through is replaced first, so none of it is
  // left, and so is one the 4,000 characters errorText reads end inside (71 other accounts before it, each replaced by
  // two characters, bring what is left of it within the 200).
  const cuts: [string, (address: unknown) => string][] = [
    ["across the 200th character", (address) => `${"x".repeat(170)} ${address} and the rest`],
    ["across the 4,000th character", (address) => `${NEXT.repeat(71)}${address} and the rest`],
  ];
  for (const [where, message] of cuts) {
    v2.forgetLaunchV2Reads(); // the next failure is logged
    lookupMessage = message;
    const cut = await quietly(async () => void await stateRead("", token));
    assertEquals(cut.length, 1, `${where}: ${cut.join("\n")}`);
    assert(cut[0].startsWith("own settled steps unavailable (ECONNREFUSED: "), cut[0]);
    assert(!cut[0].includes(ME.slice(0, 8)), `${where}: the start of the address in ${cut[0]}`);
  }
});

Deno.test("backend/tests/sql/launch_state_test.sql runs the owner's settled-step lookup as the API sends it, with the window the API derives from a user's transaction's validity, which outlasts every launch-wide read an isolate could still use", async () => {
  reset();
  const { OWN_SETTLED_WINDOW_S } = await import("../../supabase/functions/lite/index.ts");
  const { USER_TX_TIMEOUT_S } = await import("../../supabase/functions/_shared/stellar.ts");
  // The window is the time every builder's transaction is valid for and a minute more: a step logged before it landed
  // before any read still kept (15 s) or in flight (10 s), with the margin an owner's view adds (5 s), to spare.
  assertEquals(OWN_SETTLED_WINDOW_S, USER_TX_TIMEOUT_S + 60);
  assert(
    (OWN_SETTLED_WINDOW_S - USER_TX_TIMEOUT_S) * 1000 > v2.LAUNCH_READS_TTL_MS + v2.LAUNCH_READS_IN_FLIGHT_MS + v2.OWN_SETTLED_MARGIN_MS,
    `a window of ${OWN_SETTLED_WINDOW_S} s leaves too little after a transaction's ${USER_TX_TIMEOUT_S} s`,
  );
  const sent: string[] = [];
  replaceSql(fakeSql((q, params) => {
    if (q.includes("from lite.tx_log") && q.includes("updated_at")) sent.push(q);
    return database(q, params);
  }));
  try {
    const res = await getState("", await userToken());
    assertEquals([res.status, (await res.json()).symbol], [200, "ECAT"]);
  } finally {
    replaceSql(fakeSql(database));
  }
  assertEquals(sent, [OWN_SETTLED_SQL]);
  const file = await Deno.readTextFile(new URL("../sql/launch_state_test.sql", import.meta.url));
  const text = file.replace(/--[^\n]*/g, "").replace(/\s+/g, " ");
  // Each parameter is %L there, written as its value: every statement the file runs is the API's, and every run of it
  // looks back the window the API sends (the address and the launch may be any expression, a call's parentheses
  // included, so none is skipped).
  const statements = [...text.matchAll(/settled_sql constant text := \$q\$ (.*?)\$q\$;/g)].map((m) => m[1]);
  assert(statements.length >= 2, `launch_state_test.sql holds ${statements.length} statements`);
  for (const s of statements) assertEquals(s, OWN_SETTLED_SQL.replaceAll("?", "%L"), "launch_state_test.sql runs another statement than the API's");
  const runs = text.split("format(settled_sql,").length - 1;
  const windows = [...text.matchAll(/format\(settled_sql, (?:[^,()]|\([^()]*\))+, (\d+), /g)].map((m) => Number(m[1]));
  assert(runs >= 5, `launch_state_test.sql runs the lookup ${runs} times`);
  assertEquals(windows, Array.from({ length: runs }, () => OWN_SETTLED_WINDOW_S), `launch_state_test.sql looks back another window than ${OWN_SETTLED_WINDOW_S} s`);
});

// ------------------------------------------------------------------------------------------------ graduation paths

Deno.test("graduate_fallback is not offered before fallback_at, and is from it; mark_stuck and the public rescue wait for theirs", async () => {
  const since = nowS() - 10 * 60;
  reset(STUCK(since));
  const early = await rejects(() => v2.launchGraduateFallbackStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.graduate_fallback, token: TOKEN }));
  assertEquals([early.status, early.code, (early.detail as any).availableAt], [409, "not_available", new Date((since + 3_600) * 1000).toISOString()]);
  assertEquals((await v2.launchStatusV2(TOKEN, { probe: false })).actions.graduateFallback, false);
  assert(!calls.includes("graduate_fallback"), "nothing simulated");
  const rescue = await rejects(() => v2.launchRescueStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.rescue, token: TOKEN }));
  assertEquals((rescue.detail as any).availableAt, new Date((since + 2_592_000) * 1000).toISOString());

  reset(STUCK(nowS() - 3_601));
  const open = await v2.launchGraduateFallbackStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.graduate_fallback, token: TOKEN });
  assertStep(open, PAD, "graduate_fallback");
  assertEquals([open.intent.spend, callOf(open.tx).args], [{}, [TOKEN]]);

  // Completed an hour and a bit ago, never stuck: mark_stuck is open, the fallback isn't.
  reset((w) => (w.curve = { ...w.curve, phase: 1, completedAt: nowS() - 3_700 }));
  assertStep(await v2.launchMarkStuckStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.mark_stuck, token: TOKEN }), PAD, "mark_stuck");
  assertEquals((await rejects(() => v2.launchGraduateFallbackStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.graduate_fallback, token: TOKEN }))).code, "not_available");
  reset(STUCK(nowS() - 2_592_001));
  assertStep(await v2.launchRescueStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.rescue, token: TOKEN }), PAD, "rescue");
});

Deno.test("labels name the launch's own venue: never Soroswap for an Aquarius launch", async () => {
  reset((w) => {
    w.launch = { ...w.launch, venue: AQUARIUS, fallback: SOROSWAP };
    w.curve = { ...w.curve, phase: 1, completedAt: nowS() - 60 };
  });
  const grad = await v2.launchGraduateStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.graduate, token: TOKEN });
  assertStep(grad, PAD, "graduate");
  assertEquals([grad.intent.summary, grad.intent.display!.venue, grad.intent.display!.venueKind], ["Graduate ECAT to Aquarius 0.3%", "Aquarius 0.3%", "Aquarius"]);
  assert(!JSON.stringify([grad.intent.summary, grad.intent.display]).includes("Soroswap"));
  // The plan's own label, as the review lists its steps.
  const plan = await v2.buildLaunchV2(ME, { action: "graduate", token: TOKEN });
  assertEquals([plan.planId, plan.kind, plan.steps.map((s) => s.label)], [PLAN_ID, "launch_graduate", ["Graduate ECAT to Aquarius 0.3%"]]);
  assertEquals(v2.venueName("Aquarius", 100), "Aquarius 1%");
  // The fallback is Soroswap, and says so.
  reset((w) => {
    w.launch = { ...w.launch, venue: AQUARIUS, fallback: SOROSWAP };
    STUCK(nowS() - 2 * HOUR)(w);
  });
  const fallback = await v2.launchGraduateFallbackStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.graduate_fallback, token: TOKEN });
  assertEquals(fallback.intent.summary, "Graduate ECAT to Soroswap, its fallback venue");
});

// ------------------------------------------------------------------------------------------------ claims

Deno.test("claims: creator fees to the current recipient (anyone's to send), owed fees and holder rewards to the user", async () => {
  reset((w) => {
    w.curve.creatorFees = 3_900_000n;
    w.recipient = NEXT;
    w.owed = 1_200_000n;
    w.held = 41_000_000_000_000n;
    w.pending = [250_000n, 7_000_000_000n];
  });
  const claim = await v2.launchClaimStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.claim, token: TOKEN });
  assertStep(claim, PAD, "claim_creator_fees");
  assertEquals([claim.intent.spend, claim.intent.display!.to, claim.intent.display!.amount], [{}, NEXT, "3900000"]);
  const owed = await v2.launchClaimOwedStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.claim_owed, asset: XLM });
  assertStep(owed, PAD, "claim_owed");
  assertEquals([callOf(owed.tx).args, owed.intent.display!.amount, owed.intent.summary], [[ME, XLM], "1200000", "Claim 0.12 XLM of creator fees owed to you"]);
  const rewards = await v2.launchClaimRewardsStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.claim_rewards, token: TOKEN });
  assertStep(rewards, TOKEN, "claim");
  assertEquals([callOf(rewards.tx).args, rewards.intent.summary], [[ME], "Claim 0.025 XLM and 700 ECAT of ECAT holder rewards"]);

  reset();
  for (const [build, contract] of [[v2.launchClaimStepV2, "launchpad-v2"], [v2.launchClaimOwedStepV2, "launchpad-v2"], [v2.launchClaimRewardsStepV2, "launch-token-v2"]] as const) {
    const err = await rejects(() => build(ME, { kind: "x", token: TOKEN, asset: XLM }));
    assertEquals([err.code, (err.detail as any).contractCode, (err.detail as any).contractError.contract], ["simulation_failed", "launch.nothing_to_claim", contract]);
  }
});

// ------------------------------------------------------------------------------------------------ harvests and recipient changes

/** A pool of 4,000,000 token units and 1,000,000 quote units (√k 2,000,000) whose LP the locker holds all but the
 *  minimum-liquidity lock of, and a principal that leaves `growth` above it. */
const POSITION = (growth: bigint): import("../../supabase/functions/_shared/launchpad_v2.ts").PoolPosition => ({
  reserveToken: 4_000_000n,
  reserveQuote: 1_000_000n,
  totalLp: 2_000_000n,
  lp: 1_999_000n,
  principal: 1_999_000n - growth,
});

Deno.test("a harvest round as the locker runs it: all the growth up to 0.5% of the position, LP burned rounding down", () => {
  assertEquals(v2.harvestRound(POSITION(9_000n)), { current: 1_999_000n, growth: 9_000n, cap: 9_995n, take: 9_000n, lpToBurn: 8_999n, tokenOut: 17_998n, quoteOut: 4_499n });
  const capped = v2.harvestRound(POSITION(99_000n));
  assertEquals([capped.take, capped.lpToBurn], [9_995n, 9_994n]);
  assertEquals(v2.harvestRound(POSITION(0n)), { current: 1_999_000n, growth: 0n, cap: 9_995n, take: 0n, lpToBurn: 0n, tokenOut: 0n, quoteOut: 0n });
  // The principal never moves for a launch, and what one round leaves is the growth less what it took.
  const after = v2.afterRound(POSITION(99_000n), capped);
  assertEquals([after.principal, after.lp, after.totalLp], [1_900_000n, 1_989_006n, 1_990_006n]);
  assert(v2.harvestRound(after).growth <= 99_000n - 9_995n + 1n);
});

Deno.test("the backlog (V7): none when one round takes the growth; above one round's cap, the recipient's residual and the rounds to drain it", () => {
  const at = 1_800_000_000;
  assertEquals(v2.harvestBacklog(POSITION(9_000n), at, 3_600, 5_000), null);
  const b = v2.harvestBacklog(POSITION(99_000n), at, 3_600, 5_000)!;
  // 99,000 of √k value is 98,999 LP units: 197,998 tokens and 49,499 of the quote at today's reserves.
  assertEquals([b.growthToken, b.growthQuote], ["197998", "49499"]);
  // The new recipient gets what the treasury's 50% leaves of each side, the remainder as the locker pays its last
  // payee: 98,999 tokens and 24,750 of the quote.
  assertEquals([b.residualToken, b.residualQuote], ["98999", "24750"]);
  // The launch's own pinned split, not the launchpad's current one (V1).
  const pinned = v2.harvestBacklog(POSITION(99_000n), at, 3_600, 2_000)!;
  assertEquals([pinned.residualToken, pinned.residualQuote, pinned.roundsToDrain], ["158399", "39600", b.roundsToDrain]);
  assertEquals(b.nextHarvestAt, new Date(at * 1000).toISOString());
  assertEquals(b.drainedBy, new Date((at + (b.roundsToDrain - 1) * 3_600) * 1000).toISOString());
  // Exactly that many rounds drain it with no further volume.
  let p = POSITION(99_000n);
  for (let i = 0; i < b.roundsToDrain; i++) p = v2.afterRound(p, v2.harvestRound(p));
  assertEquals(v2.harvestRound(p).lpToBurn, 0n);
  assert(b.roundsToDrain > 1 && b.roundsToDrain <= 11, `${b.roundsToDrain} rounds of at most 0.5% each for 5% of the position`);
});

/** A graduated launch whose harvests pay its recipient (holder sharing off), harvested last at `lastHarvest`. */
const GRADUATED = (lastHarvest: number, growth: bigint) => (w: World) => {
  w.launch.sharing = false;
  w.curve = { ...w.curve, phase: 2, pool: POOL };
  w.position = { lp: 1_999_000n, principal: 1_999_000n - growth, lastHarvest, kind: 0 };
};

Deno.test("recipient transfer and execute on a graduated launch without sharing: the harvest first when the interval allows, and its backlog", async () => {
  const now = nowS();
  reset(GRADUATED(now - 3_601, 99_000n));
  const plan = await v2.recipientSteps(ME, "recipient_transfer", TOKEN, NEXT);
  assertEquals(plan.steps.map((s) => s.spec), [{ kind: v2.LAUNCH_V2_STEPS.harvest, token: TOKEN, pool: POOL }, { kind: v2.LAUNCH_V2_STEPS.recipient_transfer, token: TOKEN, to: NEXT }]);
  assertEquals(plan.steps.map((s) => s.label), ["Collect ECAT's pool fees first", `Hand ECAT's creator fees to ${NEXT.slice(0, 4)}…${NEXT.slice(-4)}`]);
  // What the harvest step leaves above one round's cap still crosses the change.
  const p = POSITION(99_000n);
  assertEquals(plan.harvestBacklog, v2.harvestBacklog(v2.afterRound(p, v2.harvestRound(p)), now + 3_600, 3_600, 5_000));
  assert(plan.harvestBacklog!.roundsToDrain > 1);

  // Under one round's cap: the harvest step still goes first, and nothing is left to report.
  reset(GRADUATED(now - 3_601, 9_000n));
  const small = await v2.recipientSteps(ME, "recipient_transfer", TOKEN, NEXT);
  assertEquals([small.steps.length, small.harvestBacklog], [2, null]);

  // Harvested 10 minutes ago: no harvest step can run; the whole backlog crosses, harvestable from the next interval.
  reset(GRADUATED(now - 600, 99_000n));
  const soon = await v2.recipientSteps(ME, "recipient_transfer", TOKEN, NEXT);
  assertEquals(soon.steps.map((s) => s.spec.kind), [v2.LAUNCH_V2_STEPS.recipient_transfer]);
  assertEquals(soon.harvestBacklog, v2.harvestBacklog(POSITION(99_000n), now - 600 + 3_600, 3_600, 5_000));

  // A takeover executes inside its window, the harvest first too.
  reset((w) => {
    GRADUATED(now - 3_601, 99_000n)(w);
    w.recipient = G(12);
    w.takeover = { new: NEXT, effective: now - 60, expires: now + 600 };
  });
  const takeover = await v2.recipientSteps(ME, "recipient_execute", TOKEN, null);
  assertEquals(takeover.steps.map((s) => s.spec), [{ kind: v2.LAUNCH_V2_STEPS.harvest, token: TOKEN, pool: POOL }, { kind: v2.LAUNCH_V2_STEPS.recipient_execute, token: TOKEN }]);

  // On the curve there is nothing to harvest.
  reset();
  const curve = await v2.recipientSteps(ME, "recipient_transfer", TOKEN, NEXT);
  assertEquals([curve.steps.length, curve.harvestBacklog], [1, null]);
});

Deno.test("recipient changes on a graduated launch with holder sharing (the app's default): no harvest step and no backlog", async () => {
  // Its harvests pay the treasury and the holders whoever the recipient is (harvest_payees), so the change moves no
  // pool fees: the same position that needs a harvest and leaves a backlog without sharing.
  const now = nowS();
  const sharing = (w: World) => {
    GRADUATED(now - 3_601, 99_000n)(w);
    w.launch.sharing = true;
  };
  reset(sharing);
  const transfer = await v2.recipientSteps(ME, "recipient_transfer", TOKEN, NEXT);
  assertEquals([transfer.steps.map((s) => s.spec.kind), transfer.harvestBacklog], [[v2.LAUNCH_V2_STEPS.recipient_transfer], null]);
  assert(!calls.includes("position"), "the locker isn't read");
  reset((w) => {
    sharing(w);
    w.recipient = G(12);
    w.takeover = { new: NEXT, effective: now - 60, expires: now + 600 };
  });
  const execute = await v2.recipientSteps(ME, "recipient_execute", TOKEN, null);
  assertEquals([execute.steps.map((s) => s.spec.kind), execute.harvestBacklog], [[v2.LAUNCH_V2_STEPS.recipient_execute], null]);

  reset(sharing);
  const step = await v2.launchRecipientTransferStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.recipient_transfer, token: TOKEN, to: NEXT });
  assertStep(step, PAD, "transfer_creator_fee_recipient");
  const d = step.intent.display!;
  assertEquals([(step.intent as any).harvestBacklog, d.holderSharing, d.poolFeesTo, d.backlogQuote, d.backlogToken, d.backlogRounds], [null, true, "holders", null, null, null]);
});

Deno.test("recipient changes: only the current recipient transfers or vetoes; a takeover only inside its window", async () => {
  const now = nowS();
  reset((w) => (w.recipient = NEXT));
  assertEquals((await rejects(() => v2.recipientSteps(ME, "recipient_transfer", TOKEN, G(13)))).message, "Only the coin's current fee recipient can hand the fees on.");
  assertEquals((await rejects(() => v2.launchRecipientCancelStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.recipient_cancel, token: TOKEN }))).code, "bad_arg");
  reset((w) => (w.takeover = { new: NEXT, effective: now + 600, expires: now + 4_200 }));
  const early = await rejects(() => v2.recipientSteps(ME, "recipient_execute", TOKEN, null));
  assertEquals([early.code, (early.detail as any).availableAt], ["not_available", new Date((now + 600) * 1000).toISOString()]);
  reset((w) => (w.takeover = { new: NEXT, effective: now - 4_200, expires: now - 600 }));
  assertEquals((await rejects(() => v2.recipientSteps(ME, "recipient_execute", TOKEN, null))).message, "This change's window has closed.");
  reset();
  assertEquals((await rejects(() => v2.recipientSteps(ME, "recipient_execute", TOKEN, null))).message, "There is no pending fee recipient change for this coin.");
});

Deno.test("the recipient change's own step: the intent carries the backlog above one round's cap, and none under it", async () => {
  const now = nowS();
  reset(GRADUATED(now - 600, 99_000n));
  world.curve.creatorFees = 3_900_000n;
  const big = await v2.launchRecipientTransferStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.recipient_transfer, token: TOKEN, to: NEXT });
  assertStep(big, PAD, "transfer_creator_fee_recipient");
  assertEquals([callOf(big.tx).args, big.intent.to, big.intent.spend], [[TOKEN, NEXT], NEXT, {}]);
  const backlog = v2.harvestBacklog(POSITION(99_000n), now - 600 + 3_600, 3_600, 5_000)!;
  assertEquals((big.intent as any).harvestBacklog, backlog);
  const d = big.intent.display!;
  assertEquals([d.backlogQuote, d.backlogToken, d.backlogRounds, d.backlogNextAt, d.backlogDrainedBy], [backlog.residualQuote, backlog.residualToken, backlog.roundsToDrain, backlog.nextHarvestAt, backlog.drainedBy]);
  assertEquals([d.currentRecipient, d.newRecipient, d.bookedStay, d.byTakeover], [ME, NEXT, "3900000", false]);
  // The new recipient's part only: the treasury keeps the launch's pinned protocol share of each harvest.
  assertEquals([d.holderSharing, d.poolFeesTo, d.protocolShareBps, BigInt(d.backlogQuote as string) < BigInt(backlog.growthQuote)], [false, "newRecipient", 5_000, true]);

  reset(GRADUATED(now - 600, 9_000n));
  const small = await v2.launchRecipientTransferStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.recipient_transfer, token: TOKEN, to: NEXT });
  assertEquals([(small.intent as any).harvestBacklog, small.intent.display!.backlogRounds], [null, null]);

  reset((w) => {
    GRADUATED(now - 600, 99_000n)(w);
    w.recipient = G(12);
    w.takeover = { new: NEXT, effective: now - 60, expires: now + 600 };
  });
  const execute = await v2.launchRecipientExecuteStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.recipient_execute, token: TOKEN });
  assertStep(execute, PAD, "execute_recipient_change");
  assertEquals([callOf(execute.tx).args, execute.intent.to, execute.intent.display!.byTakeover, (execute.intent as any).harvestBacklog.roundsToDrain], [[TOKEN], NEXT, true, backlog.roundsToDrain]);
});

Deno.test("the harvest step: the locker's harvest, anyone's to call, its estimate shown; the veto acts for the recipient", async () => {
  const now = nowS();
  reset(GRADUATED(now - 3_601, 9_000n));
  const harvest = await v2.launchHarvestStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.harvest, token: TOKEN, pool: POOL });
  assertStep(harvest, LOCKER, "harvest");
  assertEquals([callOf(harvest.tx).args, harvest.intent.display!.estQuote, harvest.intent.display!.estToken], [[POOL], "4499", "17998"]);
  reset((w) => (w.takeover = { new: NEXT, effective: now + 600, expires: now + 4_200 }));
  const veto = await v2.launchRecipientCancelStepV2(ME, { kind: v2.LAUNCH_V2_STEPS.recipient_cancel, token: TOKEN });
  assertStep(veto, PAD, "cancel_recipient_change");
  assertEquals(callOf(veto.tx).args, [TOKEN, ME]);
});

// ------------------------------------------------------------------------------------------------ the verifier

/** Every builder's step: its name, the fake chain's state it needs and its spec, as the plans give it. */
function everySpec(): [string, (w: World) => void, StepSpec][] {
  const now = nowS();
  const step = (kind: string, extra: Record<string, unknown> = {}) => ({ kind, token: TOKEN, ...extra });
  return [
    ["buy", () => {}, step(v2.LAUNCH_V2_STEPS.buy, { amount: "500000000", minOut: "1" })],
    ["sell", () => {}, step(v2.LAUNCH_V2_STEPS.sell, { amount: "500000000", minOut: "1" })],
    ["graduate", (w) => (w.curve = { ...w.curve, phase: 1, completedAt: now - 60 }), step(v2.LAUNCH_V2_STEPS.graduate)],
    ["claim", (w) => (w.curve.creatorFees = 1n), step(v2.LAUNCH_V2_STEPS.claim)],
    ["create", () => {}, CREATE],
    ["refund", (w) => (w.curve = { ...w.curve, phase: 3, refundQuote: 1n, refundSupply: 1n }), step(v2.LAUNCH_V2_STEPS.refund, { amount: "5" })],
    ["graduate_fallback", STUCK(now - 2 * HOUR), step(v2.LAUNCH_V2_STEPS.graduate_fallback)],
    ["mark_stuck", (w) => (w.curve = { ...w.curve, phase: 1, completedAt: now - 2 * HOUR }), step(v2.LAUNCH_V2_STEPS.mark_stuck)],
    ["rescue", STUCK(now - 31 * 86_400), step(v2.LAUNCH_V2_STEPS.rescue)],
    ["claim_owed", (w) => (w.owed = 1n), { kind: v2.LAUNCH_V2_STEPS.claim_owed, asset: XLM }],
    ["claim_rewards", (w) => (w.pending = [1n, 1n]), step(v2.LAUNCH_V2_STEPS.claim_rewards)],
    ["harvest", GRADUATED(now - 3_601, 9_000n), step(v2.LAUNCH_V2_STEPS.harvest, { pool: POOL })],
    ["recipient_transfer", GRADUATED(now - 600, 99_000n), step(v2.LAUNCH_V2_STEPS.recipient_transfer, { to: NEXT })],
    ["recipient_cancel", (w) => (w.takeover = { new: NEXT, effective: now, expires: now + 60 }), step(v2.LAUNCH_V2_STEPS.recipient_cancel)],
    ["recipient_execute", (w) => {
      w.recipient = G(12);
      w.takeover = { new: NEXT, effective: now - 60, expires: now + 600 };
    }, step(v2.LAUNCH_V2_STEPS.recipient_execute)],
  ];
}

Deno.test("the server verifier (verify.ts) passes every builder's step against its own intent, as plans.ts runs it", async () => {
  const specs = everySpec();
  assertEquals(specs.map(([, , spec]) => spec.kind).sort(), Object.keys(v2.LAUNCH_V2_BUILDERS).sort(), "one step per builder");
  for (const [name, change, spec] of specs) {
    reset(change);
    const built = await v2.LAUNCH_V2_BUILDERS[spec.kind](ME, spec);
    try {
      const { outflow } = verifyTransaction(built.tx, built.intent, ctx());
      assertEquals(outflow, outflowOf(built.tx), `${name}: the verifier counts what the authorization takes`);
    } catch (err) {
      throw new Error(`${name}: ${(err as Error).message}`);
    }
  }
});

Deno.test("every launch-specific v2 builder's intent names its generation as the number 2 and its launch as display.token, which the owner's settled-step lookup and the settled listener both read; claim_owed, owed per asset and read as the viewer's own on every request, names the generation alone", async () => {
  for (const [name, change, spec] of everySpec()) {
    reset(change);
    const { intent } = await v2.LAUNCH_V2_BUILDERS[spec.kind](ME, spec);
    const display = (intent.display ?? {}) as Record<string, unknown>;
    assert(typeof display.generation === "number" && display.generation === 2, `${name}: display.generation is ${JSON.stringify(display.generation)}`);
    // create names the token its launch will have, which is the launch from the step on.
    if (name === "claim_owed") assertEquals(display.token, undefined, name);
    else assertEquals(display.token, name === "create" ? PREDICTED : TOKEN, `${name}: display.token`);
  }
});

Deno.test("plans.ts builds every v2 step through the verifier: each one built, with its own v2 step kind and fee estimate", async () => {
  const estimates = (await feeEstimates()).estimates as Record<string, bigint>;
  for (const [name, change, spec] of everySpec()) {
    reset(change);
    // createPlan builds the step at once (plans.ts build()): the builder, the fee caps, then verifyTransaction.
    const plan = await createPlan(ME, `launch_${name}`, [{ label: name, spec }]);
    const [s] = plan.steps;
    assertEquals([s.status, s.stepKind, s.feePayer], ["built", spec.kind, "user"], name);
    assert(estimates[spec.kind] > 0n, `${name}: ${spec.kind} has a fee estimate`);
  }
  // Unbuilt, a v2 step is priced at its own kind's ceiling (fees.ts feeCeiling), under the kind it is built as.
  reset(GRADUATED(nowS() - 3_601, 99_000n));
  const plan = await v2.buildLaunchV2(ME, { action: "recipient_transfer", token: TOKEN, to: NEXT });
  assertEquals(plan.steps.map((s) => [s.status, s.stepKind]), [["built", v2.LAUNCH_V2_STEPS.harvest], ["pending", v2.LAUNCH_V2_STEPS.recipient_transfer]]);
  // Testnet has no user fee ceilings: twice its kind's estimate, what the phone's Max keeps back for it (fees.test.ts
  // covers the ceiling path).
  assertEquals(plan.steps[1].maxFee, (2n * estimates[v2.LAUNCH_V2_STEPS.recipient_transfer]).toString());
});

Deno.test("plans.ts hands out no v2 step its verifier refuses: 500 self_check_failed", async () => {
  // A token.claim whose intent says it spends: a claim spends nothing (§20.4), whatever the builder says.
  registerBuilder("launch_v2_test_spends", async (user, spec) => {
    const built = await v2.launchClaimRewardsStepV2(user, { ...spec, kind: v2.LAUNCH_V2_STEPS.claim_rewards });
    return { ...built, intent: { ...built.intent, spend: { [XLM]: "1" } } };
  });
  reset((w) => (w.pending = [1n, 1n]));
  // Logged as one line of text (errorText): the step's kind and the verifier's error, never the error object.
  const errors: unknown[][] = [];
  const error = console.error;
  console.error = (...args: unknown[]) => void errors.push(args);
  let err!: InstanceType<typeof ApiError>;
  try {
    err = await rejects(() => createPlan(ME, "launch_claim_rewards", [{ label: "claim", spec: { kind: "launch_v2_test_spends", token: TOKEN } }]));
  } finally {
    console.error = error;
  }
  assertEquals([err.status, err.code, (err.detail as { reason: string }).reason], [500, "self_check_failed", "a claim must not spend anything"]);
  assertEquals(errors.length, 1);
  assert(errors[0].every((a) => typeof a === "string"), `only text is logged: ${Deno.inspect(errors[0])}`);
  assertEquals(errors[0].slice(0, 2), ["self-check failed", "launch_v2_test_spends"]);
  assert((errors[0][2] as string).startsWith("Error: a claim must not spend anything"), String(errors[0][2]));
});

Deno.test("a step whose check throws something other than the verifier's refusal is 500 self_check_failed, its reason the message with URLs stripped", async () => {
  // An intent whose memo can't be read: only the verifier reads it, and what it throws is a plain Error that quotes a
  // keyed URL. The phone is answered its message alone (no kind, no URL); the log has one line of text.
  registerBuilder("launch_v2_test_unreadable", async (user, spec) => {
    const built = await v2.launchClaimRewardsStepV2(user, { ...spec, kind: v2.LAUNCH_V2_STEPS.claim_rewards });
    const intent = { ...built.intent };
    Object.defineProperty(intent, "memo", {
      get() {
        throw new Error("lookup https://user:FAKEKEY0123456789@rpc.example/v1 failed");
      },
    });
    return { ...built, intent };
  });
  reset((w) => (w.pending = [1n, 1n]));
  const errors: unknown[][] = [];
  const error = console.error;
  console.error = (...args: unknown[]) => void errors.push(args);
  let err!: InstanceType<typeof ApiError>;
  try {
    err = await rejects(() => createPlan(ME, "launch_claim_rewards", [{ label: "claim", spec: { kind: "launch_v2_test_unreadable", token: TOKEN } }]));
  } finally {
    console.error = error;
  }
  assertEquals([err.status, err.code, (err.detail as { reason: string }).reason], [500, "self_check_failed", "lookup <url> failed"]);
  assertEquals(errors.length, 1);
  assert(errors[0].every((a) => typeof a === "string"), `only text is logged: ${Deno.inspect(errors[0])}`);
  assertEquals(errors[0].slice(0, 2), ["self-check failed", "launch_v2_test_unreadable"]);
  assert((errors[0][2] as string).startsWith("Error: lookup <url> failed"), String(errors[0][2]));
  assert(!Deno.inspect([err.detail, errors]).includes("FAKEKEY"), "the key is neither answered nor logged");
});

Deno.test("every step kind has its builder, and plans name v2's kinds apart from v1's", () => {
  assertEquals(Object.keys(v2.LAUNCH_V2_BUILDERS).sort(), Object.values(v2.LAUNCH_V2_STEPS).sort());
  for (const kind of Object.keys(v2.LAUNCH_V2_BUILDERS)) assertMatch(kind, /^launch_v2_/);
});

Deno.test("no economics block where v2 isn't deployed; a launch that isn't one is 404", async () => {
  const { withDeploymentV2 } = await import("../../supabase/functions/_shared/networks.ts");
  assertEquals(await v2.launchpadV2Economics(withDeploymentV2(TESTNET, null)), null);
  await assertRejects(() => v2.quoteTradeV2(ME, "not-a-token", "buy", 1n), ApiError, "Launch not found.");
  reset();
  await assertRejects(() => v2.launchStatusV2(C(40)), ApiError, "Launch not found.");
});

Deno.test("plans: a buy's plan, built and checked as the phone will see it", async () => {
  reset();
  const plan = await v2.buildLaunchV2(ME, { action: "buy", token: TOKEN, amount: "500000000", minOut: "11880000000000" });
  assertEquals([plan.kind, plan.steps.length, plan.steps[0].label, plan.steps[0].status, plan.steps[0].stepKind], ["launch_buy", 1, "Buy ECAT", "built", "launch_v2_buy"]);
  assertEquals(plan.steps[0].intent!.spend, { [XLM]: "500000000" });
  const unknown = await rejects(() => v2.buildLaunchV2(ME, { action: "harvest" as any, token: TOKEN }));
  assertEquals(unknown.code, "bad_action");
});

Deno.test("plans: a recipient change on a graduated launch, harvest first, answers its backlog", async () => {
  reset(GRADUATED(nowS() - 3_601, 99_000n));
  const plan = await v2.buildLaunchV2(ME, { action: "recipient_transfer", token: TOKEN, to: NEXT });
  assertEquals(plan.steps.map((s) => [s.label, s.status]), [["Collect ECAT's pool fees first", "built"], [`Hand ECAT's creator fees to ${NEXT.slice(0, 4)}…${NEXT.slice(-4)}`, "pending"]]);
  assert(plan.harvestBacklog && plan.harvestBacklog.roundsToDrain > 1);
  reset(STUCK(nowS() - 2 * HOUR));
  const fallback = await v2.buildLaunchV2(ME, { action: "graduate_fallback", token: TOKEN });
  assertEquals(fallback.steps.map((s) => s.label), ["Graduate ECAT to Soroswap (fallback)"]);
});

Deno.test("plans: a keeper harvest between the read and the harvest step's simulation makes the plan again, once", async () => {
  const label = `Hand ECAT's creator fees to ${NEXT.slice(0, 4)}…${NEXT.slice(-4)}`;
  const transfer = () => v2.buildLaunchV2(ME, { action: "recipient_transfer", token: TOKEN, to: NEXT }).then((plan) => ({ plan, err: null }), (err) => ({ plan: null, err }));
  const LOCKER_ERRORS = { TooSoon: 10_606, NothingToHarvest: 10_607, UnknownPosition: 10_604 };

  // The keeper harvests first: the locker refuses the plan's harvest, and the position was harvested just now. The
  // plan is made again from that: the change alone, with the backlog from the next interval.
  for (const name of ["TooSoon", "NothingToHarvest"] as const) {
    reset(GRADUATED(nowS() - 3_601, 99_000n));
    let harvestedAt = 0;
    world.harvest = () => {
      harvestedAt = nowS();
      world.position!.lastHarvest = harvestedAt;
      return contractError(LOCKER_ERRORS[name]);
    };
    const { plan, err } = await transfer();
    assertEquals(err, null, name);
    assertEquals(calls.filter((c) => c === "harvest").length, 1, `${name}: the harvest is simulated once`);
    assert(calls.lastIndexOf("transfer_creator_fee_recipient") > calls.indexOf("harvest"), `${name}: then the change is built on its own`);
    assertEquals(plan!.steps.map((s) => [s.label, s.status]), [[label, "built"]]);
    assertEquals(plan!.harvestBacklog, v2.harvestBacklog(POSITION(99_000n), harvestedAt + 3_600, 3_600, 5_000));
  }

  // Refused again: the plan is made again only once, and the locker's refusal is the answer.
  reset(GRADUATED(nowS() - 3_601, 99_000n));
  world.harvest = () => contractError(LOCKER_ERRORS.TooSoon);
  const twice = await transfer();
  assertEquals(calls.filter((c) => c === "harvest").length, 2);
  assertEquals([twice.err.code, twice.err.detail.contractError.name, twice.err.detail.contractError.contract], ["simulation_failed", "TooSoon", "lp-locker"]);

  // Any other refusal isn't retried.
  reset(GRADUATED(nowS() - 3_601, 99_000n));
  world.harvest = () => contractError(LOCKER_ERRORS.UnknownPosition);
  const other = await transfer();
  assertEquals(calls.filter((c) => c === "harvest").length, 1);
  assertEquals([other.err.code, other.err.detail.contractError.name], ["simulation_failed", "UnknownPosition"]);
});
