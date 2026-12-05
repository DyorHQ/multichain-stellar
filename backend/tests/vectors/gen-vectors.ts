// Generates the cross-language test vectors the Swift verifier (StellarCore) must agree with
// (docs/DESIGN-stellar-parity.md §12.4):
// - real transactions the API built during the testnet e2e run (read from the plans table), judged as they are;
// - synthetic ones built here, one per rule, judged by the TS verifier: its verdict, reason and outflow, and for a step
//   with a fee payer, who pays (verifyFeePayer);
// - key derivation, SEP-53, StrKey and SAC id vectors.
// Every vector carries the pins it was judged with (the contracts, v2's roles, runtime WASM hashes, durations and
// launch-fee bound, the pinned Disperse, the fee caps), the runtime contracts the phone read with their WASM hashes, and what stellar-sdk
// decoded (source, fee, memo, …), so the Swift decoder is checked too. The synthetic v2 vectors are judged against a
// fixture deployment (V2_FIXTURE, the shape of deploy-contracts-v2.ts's deploymentRecord()), never the owner's file,
// so a redeploy changes none of them; the real ones against LITE_DEPLOYMENT's.
//   LITE_DB_URL=… SPONSOR_PUBLIC=G… deno run -A --config backend/supabase/functions/deno.json backend/tests/vectors/gen-vectors.ts
//   deno run -A --config backend/supabase/functions/deno.json backend/tests/vectors/gen-vectors.ts --synthetic-only
// The synthetic vectors are deterministic: running it again writes the same files.
import {
  Account,
  Address,
  Asset,
  Contract,
  Keypair,
  Memo,
  MuxedAccount,
  nativeToScVal,
  Operation,
  SorobanDataBuilder,
  StrKey,
  Transaction,
  TransactionBuilder,
  xdr,
} from "@stellar/stellar-sdk";
import postgres from "postgres";
import { DURATION_SETS_V2, parseDeploymentV2 } from "../../supabase/functions/_shared/deployments/index.ts";
import { CALL_CLASSES, contractAllowlist, FEE_CLASSES, NetworkConfig, STEP_KIND_CLASSES, TESTNET, V2_ONLY_ROLES, withDeployment, withDeploymentV2 } from "../../supabase/functions/_shared/networks.ts";
import { DEFAULT_ESTIMATES } from "../../supabase/functions/_shared/fees.ts";
import { FeeCaps, Intent, runtimeWasmHashOf, V2PinSource, v2Pins, verifyFeePayer, verifyTransaction } from "../../supabase/functions/_shared/verify.ts";
import { SEP53_PREFIX, sha256 } from "../../supabase/functions/_shared/auth.ts";
import { tlsOption } from "../../supabase/functions/_shared/db.ts";

const PASS = TESTNET.passphrase;
const out = new URL("../../../ios/Packages/StellarKit/Tests/StellarCoreTests/Vectors/", import.meta.url).pathname;
const syntheticOnly = Deno.args.includes("--synthetic-only");

/** The testnet caps, as networks.ts and the generated pins hold them. */
const FEES: FeeCaps = {
  maxFee: TESTNET.feePolicy.maxFee,
  maxInclusionPerOp: TESTNET.feePolicy.maxInclusionPerOp,
  activationMaxFee: TESTNET.feePolicy.activationMaxFee,
};
/** FEES' whole-fee cap and inclusion bid cap per operation, as numbers for the boundary vectors. */
const FEE_CAP = Number(FEES.maxFee);
const BID_CAP = Number(FEES.maxInclusionPerOp);
const WASM = TESTNET.deployment!.launchTokenWasmHash;

interface Step {
  feePayer: string | null;
  sponsorReason: string | null;
}

/** v2's pins as a vector carries them: what the app pins (PinnedContracts), so never testnet-qa's test contracts. */
interface VectorV2 extends V2PinSource {
  maxLaunchFeeStroops: string;
}

interface Vector {
  name: string;
  envelope: string;
  intent: Intent;
  user: string;
  sponsor: string;
  /** Pinned contracts, v2's singletons included. */
  allowed: string[];
  /** Launch tokens the phone verified on chain (their WASM is the pinned one). */
  launchTokens: string[];
  launchTokenWasmHash: string;
  feePolicy: { maxFee: string; maxInclusionPerOp: string; activationMaxFee?: string; userCeilings?: false; userCaps?: Record<string, { maxFee: string; maxResourceFee: string }> };
  /** The pinned contracts by role, which decide a transaction's fee class. */
  roles: Record<string, string[]>;
  /** v2's pins; null where v2 isn't deployed. */
  v2: VectorV2 | null;
  /** The pinned Disperse contract (PinnedContracts' `disperse` role); null where there is none. */
  disperse: string | null;
  /** Contracts v2 created at runtime, with the WASM hash the phone read for each from the chain. */
  runtime: Record<string, string>;
  now: number;
  /** The step's fee-payer flags, when the vector is about who pays. */
  step?: Step;
  /** The assets (contract ids) a changeTrust may enable, as the phone's form implies them; null binds nothing. */
  enables: string[] | null;
  /** The classic assets a limit order may trade, by spec ("native" or CODE:ISSUER); absent where no order is judged. */
  listedClassic?: string[];
  expect: {
    ok: boolean;
    reason?: string;
    outflow?: Record<string, string>;
    /** verifyFeePayer's verdict for `step`: who pays, or why the step is refused. */
    step?: { ok: boolean; payer?: string; reason?: string };
  };
  decoded: {
    source: string;
    fee: number;
    seq: string;
    maxTime: number;
    ops: string[];
    resourceFee: string | null;
    memo: { type: string; value: string } | null;
    /** The first operation's destination: a payment's, a new account's, a path payment's, or a token transfer's `to`. */
    to: string | null;
  };
}

function memoOf(tx: Transaction): Vector["decoded"]["memo"] {
  const m = tx.memo;
  switch (m.type) {
    case "none":
      return null;
    case "text":
      return { type: "text", value: Buffer.from(m.value as string | Buffer).toString("utf8") };
    case "id":
      return { type: "id", value: String(m.value) };
    default:
      return { type: m.type, value: (m.value as Buffer).toString("hex") };
  }
}

function destinationOf(tx: Transaction): string | null {
  const op = tx.operations[0] as any;
  switch (op?.type) {
    case "payment":
    case "createAccount":
    case "pathPaymentStrictSend":
      return op.destination;
    case "invokeHostFunction": {
      const fn = op.func as xdr.HostFunction;
      if (fn.switch() !== xdr.HostFunctionType.hostFunctionTypeInvokeContract()) return null;
      const ic = fn.invokeContract();
      const to = ic.args()[1];
      if (ic.functionName().toString() !== "transfer" || !to || to.switch() !== xdr.ScValType.scvAddress()) return null;
      const t = to.address().switch();
      return t === xdr.ScAddressType.scAddressTypeAccount() || t === xdr.ScAddressType.scAddressTypeContract() ? Address.fromScVal(to).toString() : null;
    }
    default:
      return null;
  }
}

function decodedOf(tx: Transaction): Vector["decoded"] {
  const ext = tx.toEnvelope().v1().tx().ext();
  return {
    source: tx.source,
    fee: Number(tx.fee),
    seq: tx.sequence,
    maxTime: Number(tx.timeBounds?.maxTime ?? 0),
    ops: tx.operations.map((o: any) => o.type),
    resourceFee: ext.switch() === 1 ? ext.sorobanData().resourceFee().toString() : null,
    memo: memoOf(tx),
    to: destinationOf(tx),
  };
}

/** What a vector is judged against: the contracts the app pins, v2's pins and the pinned Disperse. */
interface Pins {
  /** The pinned contracts by role (contractAllowlist), which decide a transaction's fee class. */
  roles: Record<string, string[]>;
  allowed: string[];
  v2: VectorV2 | null;
  disperse: string | null;
}

/** `net`'s pins as the app has them: contractAllowlist's roles (never testnet-qa's test contracts, finding F4) and v2's
 *  roles, runtime WASM hashes, durations and launch-fee bound. */
function pinsOf(net: NetworkConfig): Pins {
  const d = net.deploymentV2;
  return {
    roles: contractAllowlist(net),
    allowed: Object.values(contractAllowlist(net)).flat(),
    v2: d
      ? {
        contracts: d.contracts,
        runtimeWasmHashes: d.runtimeWasmHashes,
        durations: { launch: d.durations.launch },
        maxLaunchFeeStroops: net.maxLaunchFeeStroops.toString(),
      }
      : null,
    disperse: net.contracts.disperse,
  };
}

interface Judged {
  name: string;
  tx: Transaction;
  intent: Intent;
  user: string;
  sponsor: string;
  pins: Pins;
  launchTokens?: string[];
  runtime?: Record<string, string>;
  now: number;
  step?: Step;
  /** The assets the phone's form lets a changeTrust enable (PlanBindings.enables); absent binds nothing. */
  enables?: string[];
  /** Fee caps of the vector's own (a fee class's ceiling); FEES otherwise. */
  feePolicy?: FeeCaps;
  /** The listed classic assets an order may trade (VerifyContext.listedClassic). */
  listedClassic?: string[];
}

/** A vector's fee caps as JSON: stroops as strings. */
function policyJson(p: FeeCaps): Vector["feePolicy"] {
  return {
    maxFee: p.maxFee.toString(),
    maxInclusionPerOp: p.maxInclusionPerOp.toString(),
    ...(p.activationMaxFee !== undefined ? { activationMaxFee: p.activationMaxFee.toString() } : {}),
    ...(p.userCaps
      ? { userCaps: Object.fromEntries(Object.entries(p.userCaps).map(([c, cap]) => [c, { maxFee: cap.maxFee.toString(), maxResourceFee: cap.maxResourceFee.toString() }])) }
      : {}),
    // No user fee ceilings at all (testnet's policy): FeePolicy.userCeilings false on the phone.
    ...(p.userCaps === null ? { userCeilings: false } : {}),
  };
}

function judge(j: Judged): Vector {
  const launchTokens = j.launchTokens ?? [];
  const runtime = j.runtime ?? {};
  const v2 = j.pins.v2;
  const ctx = {
    user: j.user,
    sponsor: j.sponsor,
    passphrase: PASS,
    allowedContracts: new Set([...j.pins.allowed, ...launchTokens]),
    now: j.now,
    feePolicy: j.feePolicy ?? FEES,
    roles: j.pins.roles,
    launchTokenWasmHash: WASM,
    v2: v2 ? v2Pins(v2, BigInt(v2.maxLaunchFeeStroops)) : null,
    runtimeContracts: runtime,
    disperse: j.pins.disperse,
    enables: j.enables ? new Set(j.enables) : null,
    launchTokens: new Set(launchTokens),
    ...(j.listedClassic ? { listedClassic: new Set(j.listedClassic) } : {}),
  };
  let expect: Vector["expect"];
  try {
    const r = verifyTransaction(j.tx, j.intent, ctx);
    expect = { ok: true, outflow: r.outflow };
  } catch (e) {
    expect = { ok: false, reason: (e as Error).message };
  }
  if (j.step) {
    try {
      expect.step = { ok: true, payer: verifyFeePayer(j.tx, j.intent, j.step, ctx) };
    } catch (e) {
      expect.step = { ok: false, reason: (e as Error).message };
    }
  }
  return {
    name: j.name,
    envelope: j.tx.toEnvelope().toXDR("base64"),
    intent: j.intent,
    user: j.user,
    sponsor: j.sponsor,
    allowed: j.pins.allowed,
    launchTokens,
    launchTokenWasmHash: WASM,
    feePolicy: policyJson(j.feePolicy ?? FEES),
    roles: j.pins.roles,
    v2,
    disperse: j.pins.disperse,
    runtime,
    now: j.now,
    ...(j.step ? { step: j.step } : {}),
    enables: j.enables ?? null,
    ...(j.listedClassic ? { listedClassic: j.listedClassic } : {}),
    expect,
    decoded: decodedOf(j.tx),
  };
}

const vectors: Vector[] = [];

// ------------------------------------------------------------------------------------------------ real transactions
const dbUrl = Deno.env.get("LITE_DB_URL");
if (dbUrl && !syntheticOnly) {
  // Over TLS unless the database is on this machine, as the functions' own pool (db.ts tlsOption).
  const db = postgres(dbUrl, { onnotice: () => {}, ...tlsOption(dbUrl) });
  const sponsor = Deno.env.get("SPONSOR_PUBLIC")!;
  const live = pinsOf(withDeployment(TESTNET, Deno.env.get("LITE_DEPLOYMENT") ?? "testnet"));
  const launches = (await db`select token from lite.launches`).map((r) => r.token as string);
  const plans = await db`select address, kind, steps from lite.plans order by created_at`;
  const seen = new Set<string>();
  for (const p of plans) {
    for (const s of p.steps as any[]) {
      if (!s.xdr || !s.intent) continue;
      const key = `${p.kind}:${s.intent.kind}:${s.intent.calls?.[0]?.contract ?? ""}`;
      if (seen.has(key)) continue;
      seen.add(key);
      const tx = TransactionBuilder.fromXDR(s.xdr, PASS) as Transaction;
      const now = Number(tx.timeBounds!.maxTime) - 300;
      const step = s.feePayer ? { feePayer: s.feePayer as string, sponsorReason: (s.sponsorReason ?? null) as string | null } : undefined;
      vectors.push(judge({ name: `real ${key}`, tx, intent: s.intent, user: p.address as string, sponsor, pins: live, launchTokens: launches, now, step }));
    }
  }
  await db.end();
}

// ------------------------------------------------------------------------------------------------ synthetic
const userKp = Keypair.fromSecret("SBGWSG6BTNCKCOB3DIFBGCVMUPQFYPA2G4O34RMTB343OYPXU5DJDVMN");
const user = userKp.publicKey();
const sponsor = Keypair.fromRawEd25519Seed(Buffer.alloc(32, 7)).publicKey();
const friend = Keypair.fromRawEd25519Seed(Buffer.alloc(32, 8)).publicKey();
const third = Keypair.fromRawEd25519Seed(Buffer.alloc(32, 9)).publicKey();
const c = TESTNET.contracts;
const ROUTER = c.soroswapRouter;
const AQUARIUS = c.aquariusRouter!;
const LAUNCHPAD = c.launchpad!;
const POOL = c.blendPools[0].id;
const XLM = Asset.native().contractId(PASS);
const USDC_ASSET = new Asset("USDC", "GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5");
const USDC = USDC_ASSET.contractId(PASS);
const USDC_SPEC = `USDC:${USDC_ASSET.getIssuer()}`;
const EVIL = new Contract("CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526").contractId();
/** A launch token the phone verified (deployed from the pinned launch-token WASM). */
const TOKEN = StrKey.encodeContract(Buffer.alloc(32, 0x22));
/** A Soroswap pair: a contract a swap's footprint names, and nobody pins. */
const PAIR = StrKey.encodeContract(Buffer.alloc(32, 0x33));
const NOW = 1_800_000_000;

function tx(ops: xdr.Operation[], o: { source?: string | MuxedAccount; maxTime?: number; fee?: string; memo?: Memo; soroban?: xdr.SorobanTransactionData } = {}) {
  const source = o.source instanceof MuxedAccount ? o.source : new Account(o.source ?? user, "41");
  const b = new TransactionBuilder(source, {
    fee: o.fee ?? "100",
    networkPassphrase: PASS,
    timebounds: { minTime: 0, maxTime: o.maxTime ?? NOW + 300 },
    memo: o.memo,
  });
  if (o.soroban) b.setSorobanData(o.soroban);
  ops.forEach((op) => b.addOperation(op));
  return b.build();
}
/** The same transaction declaring another fee (stellar-sdk adds the resource fee to the bid it is given). */
function withFee(t: Transaction, fee: number): Transaction {
  const envelope = t.toEnvelope();
  envelope.v1().tx().fee(fee);
  return new Transaction(envelope, PASS);
}
/** The same trustline change with another limit (stellar-sdk won't build a negative one); `index` is the changeTrust's. */
function withLimit(t: Transaction, limit: bigint, index = 0): Transaction {
  const envelope = t.toEnvelope();
  envelope.v1().tx().operations()[index].body().changeTrustOp().limit(xdr.Int64.fromString(limit.toString()));
  return new Transaction(envelope, PASS);
}
const resources = (resourceFee: number, readWrite: xdr.LedgerKey[] = []) => new SorobanDataBuilder().setResourceFee(resourceFee).setReadWrite(readWrite).build();
const call = (contract: string, fn: string, args: xdr.ScVal[]) => new xdr.InvokeContractArgs({ contractAddress: new Address(contract).toScAddress(), functionName: fn, args });
const inv = (ic: xdr.InvokeContractArgs, subs: xdr.SorobanAuthorizedInvocation[] = []) =>
  new xdr.SorobanAuthorizedInvocation({ function: xdr.SorobanAuthorizedFunction.sorobanAuthorizedFunctionTypeContractFn(ic), subInvocations: subs });
const src = (root: xdr.SorobanAuthorizedInvocation) => new xdr.SorobanAuthorizationEntry({ credentials: xdr.SorobanCredentials.sorobanCredentialsSourceAccount(), rootInvocation: root });
const i128 = (n: bigint) => nativeToScVal(n, { type: "i128" });
const u128 = (n: bigint) => nativeToScVal(n, { type: "u128" });
const u32 = (n: number) => nativeToScVal(n, { type: "u32" });
const u64 = (n: bigint) => nativeToScVal(n, { type: "u64" });
const addr = (a: string) => new Address(a).toScVal();
const addrVal = addr;
const str = (s: string) => nativeToScVal(s, { type: "string" });
/** A contract call whose root authorization is the call itself, with `subs` beneath it. */
const invoke = (ic: xdr.InvokeContractArgs, subs: xdr.SorobanAuthorizedInvocation[] = [], extra: xdr.SorobanAuthorizationEntry[] = []) =>
  Operation.invokeHostFunction({ func: xdr.HostFunction.hostFunctionTypeInvokeContract(ic), auth: [src(inv(ic, subs)), ...extra] });
const pull = (token: string, to: string, amount: bigint) => inv(call(token, "transfer", [addr(user), addr(to), i128(amount)]));
/** A Blend submit's requests (Request { address, amount, request_type }): 0 a deposit, 1 a withdrawal, 4 a borrow; of
 *  USDC unless a request names another asset. */
const blendRequests = (...requests: [number, bigint, string?][]) =>
  xdr.ScVal.scvVec(requests.map(([type, amount, asset = USDC]) =>
    xdr.ScVal.scvMap([
      new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol("address"), val: addr(asset) }),
      new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol("amount"), val: i128(amount) }),
      new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol("request_type"), val: u32(type) }),
    ])
  ));

// Soroswap: swap_exact_tokens_for_tokens(amount_in, amount_out_min, path, to, deadline).
function swapCall(amount: bigint, minOut = 1n, to = user, contract = ROUTER) {
  return call(contract, "swap_exact_tokens_for_tokens", [i128(amount), i128(minOut), xdr.ScVal.scvVec([addr(XLM), addr(USDC)]), addr(to), u64(9n)]);
}
function swapOp(amount: bigint, authAmount: bigint, contract = ROUTER, creds?: xdr.SorobanCredentials) {
  const ic = swapCall(amount, 1n, user, contract);
  const t = pull(XLM, contract, authAmount);
  const entry = creds ? new xdr.SorobanAuthorizationEntry({ credentials: creds, rootInvocation: inv(ic, [t]) }) : src(inv(ic, [t]));
  return Operation.invokeHostFunction({ func: xdr.HostFunction.hostFunctionTypeInvokeContract(ic), auth: [entry] });
}
const swapIntent = (spend: bigint, contract = ROUTER, minOut = 1n): Intent => ({
  kind: "swap",
  summary: "",
  spend: { [XLM]: spend.toString() },
  receive: { [USDC]: minOut.toString() },
  calls: [{ contract, fn: "swap_exact_tokens_for_tokens" }],
});
const payIntent = (amount: string, to = friend): Intent => ({ kind: "payment", summary: "", spend: { [XLM]: amount }, ops: ["payment"], to });
const pay = (amount: string, destination = friend, source?: string) => Operation.payment({ destination, asset: Asset.native(), amount, source });
const callIntent = (kind: string, contract: string, fn: string, spend: Record<string, string> = {}, extra: Partial<Intent> = {}): Intent => ({
  kind,
  summary: "",
  spend,
  calls: [{ contract, fn }],
  ...extra,
});
const activateOps = (startingBalance = "0", asset = USDC_ASSET) => [
  Operation.createAccount({ destination: user, startingBalance }),
  Operation.beginSponsoringFutureReserves({ sponsoredId: user }),
  Operation.changeTrust({ asset, source: user }),
  Operation.endSponsoringFutureReserves({ source: user }),
];
const activateIntent: Intent = {
  kind: "activate",
  summary: "",
  spend: {},
  ops: ["createAccount", "beginSponsoringFutureReserves", "changeTrust", "endSponsoringFutureReserves"],
  trust: [USDC_SPEC],
};
const sponsoredTrust = (asset: Asset) => [
  Operation.beginSponsoringFutureReserves({ sponsoredId: user, source: sponsor }),
  Operation.changeTrust({ asset, source: user }),
  Operation.endSponsoringFutureReserves({ source: user }),
];
const trustIntent: Intent = { kind: "trust", summary: "", spend: {}, ops: ["changeTrust"], trust: [USDC_SPEC] };
// Footprint keys a restore may name.
const instanceKey = (contract: string) =>
  xdr.LedgerKey.contractData(new xdr.LedgerKeyContractData({ contract: new Address(contract).toScAddress(), key: xdr.ScVal.scvLedgerKeyContractInstance(), durability: xdr.ContractDataDurability.persistent() }));
const balanceKey = (token: string) =>
  xdr.LedgerKey.contractData(
    new xdr.LedgerKeyContractData({ contract: new Address(token).toScAddress(), key: xdr.ScVal.scvVec([xdr.ScVal.scvSymbol("Balance"), addr(user)]), durability: xdr.ContractDataDurability.persistent() }),
  );
const codeKey = (hex: string) => xdr.LedgerKey.contractCode(new xdr.LedgerKeyContractCode({ hash: Buffer.from(hex, "hex") }));
const restoreIntent = (kind = "restore"): Intent => ({ kind, summary: "", spend: {}, ops: ["restoreFootprint"] });
const sponsoredTrustIntent: Intent = { ...trustIntent, ops: ["beginSponsoringFutureReserves", "changeTrust", "endSponsoringFutureReserves"] };
/** Fee caps with a ceiling per fee class (DESIGN-stellar-native §2.4), for the vectors about them: each its own, within
 *  FEES' whole-fee cap, and 5,000 above its resource fee (within one operation's inclusion cap), so a transaction at a
 *  ceiling passes every other cap. */
const CLASS_FEES: FeeCaps = {
  ...FEES,
  userCaps: {
    classic: { maxFee: 1_000n, maxResourceFee: 0n },
    token: { maxFee: 500_000n, maxResourceFee: 495_000n },
    swap: { maxFee: 1_000_000n, maxResourceFee: 995_000n },
    aquarius: { maxFee: 3_905_000n, maxResourceFee: 3_900_000n },
    earnDeposit: { maxFee: 1_805_000n, maxResourceFee: 1_800_000n },
    earnWithdraw: { maxFee: 255_000n, maxResourceFee: 250_000n },
    launchCreate: { maxFee: 5_505_000n, maxResourceFee: 5_500_000n },
    launchTrade: { maxFee: 855_000n, maxResourceFee: 850_000n },
    launchGraduate: { maxFee: 5_405_000n, maxResourceFee: 5_400_000n },
    launchHarvest: { maxFee: 1_105_000n, maxResourceFee: 1_100_000n },
    launchClaim: { maxFee: 355_000n, maxResourceFee: 350_000n },
    disperse: { maxFee: 2_005_000n, maxResourceFee: 2_000_000n },
    restore: { maxFee: 1_705_000n, maxResourceFee: 1_700_000n },
  },
};

/** Testnet's policy: no user fee ceilings (userCaps null), the sponsor's caps as FEES'. */
const NO_CEILINGS: FeeCaps = { ...FEES, userCaps: null };

/** The same transaction declaring another resource fee (its Soroban data) and another fee. */
function withResourceFee(t: Transaction, resourceFee: bigint, fee: bigint): Transaction {
  const envelope = t.toEnvelope();
  const body = envelope.v1().tx();
  const ext = body.ext();
  const data = ext.switch() === 1 ? ext.sorobanData() : resources(0);
  data.resourceFee(xdr.Int64.fromString(resourceFee.toString()));
  body.ext(new xdr.TransactionExt(1, data));
  body.fee(Number(fee));
  return new Transaction(envelope, PASS);
}

/** A vector of `base`'s transaction at `cls`'s CLASS_FEES ceiling (accepted, as `base` is), and one stroop over it. */
function atTheCeiling(base: Synthetic, cls: keyof NonNullable<FeeCaps["userCaps"]>): Synthetic[] {
  const [name, t, intent, extra] = base;
  const cap = CLASS_FEES.userCaps![cls];
  const named = `${name.replace(/ ok$/, "")} at the ${cls} ceiling`;
  return [
    [`${named} ok`, withResourceFee(t, cap.maxResourceFee, cap.maxFee), intent, { ...extra, ...USER, feePolicy: CLASS_FEES }],
    [`${named}, one stroop over`, withResourceFee(t, cap.maxResourceFee, cap.maxFee + 1n), intent, { ...extra, ...USER, feePolicy: CLASS_FEES }],
  ];
}
/** A step DyorHQ's fee-bump pays (DESIGN-stellar-native §2.4): a setup trustline, or a mainnet starter swap. */
const SETUP = { step: { feePayer: "sponsor", sponsorReason: "setup" } };
const STARTER = { step: { feePayer: "sponsor", sponsorReason: "starter_swap" } };
/** A step the user pays, at the fee it declares. */
const USER = { step: { feePayer: "user", sponsorReason: null } };

/** A synthetic vector: judged against SYNTHETIC's pins (v2 pinned), or with `v1Only` against the same contracts without
 *  v2's pins (v1's rules alone, as before v2 was deployed). */
type Synthetic = [string, Transaction, Intent, (Omit<Partial<Judged>, "name" | "tx" | "intent"> & { v1Only?: boolean })?];
const syn: Synthetic[] = [
  // Source, expiry, operations, auth and outflow.
  ["swap within cap", tx([swapOp(100n, 100n)]), swapIntent(100n)],
  ["swap auth over cap", tx([swapOp(100n, 101n)]), swapIntent(100n)],
  ["contract not pinned", tx([swapOp(100n, 100n, EVIL)]), swapIntent(100n, EVIL)],
  ["function not in intent", tx([swapOp(100n, 100n)]), { ...swapIntent(100n), calls: [{ contract: ROUTER, fn: "add_liquidity" }] }],
  [
    "address credentials",
    tx([swapOp(100n, 100n, ROUTER, xdr.SorobanCredentials.sorobanCredentialsAddress(new xdr.SorobanAddressCredentials({ address: new Address(user).toScAddress(), nonce: xdr.Int64.fromString("1"), signatureExpirationLedger: 10, signature: xdr.ScVal.scvVoid() })))]),
    swapIntent(100n),
  ],
  ["undeclared asset", tx([swapOp(100n, 100n)]), { ...swapIntent(100n), spend: { [USDC]: "100" } }],
  ["other source", tx([swapOp(1n, 1n)], { source: sponsor }), swapIntent(1n)],
  ["muxed source", tx([swapOp(1n, 1n)], { source: new MuxedAccount(new Account(user, "41"), "5") }), swapIntent(1n)],
  ["long expiry", tx([swapOp(1n, 1n)], { maxTime: NOW + 7_200 }), swapIntent(1n)],
  ["set options", tx([Operation.setOptions({ masterWeight: 0 })]), { kind: "x", summary: "", spend: {}, ops: ["payment"] }],
  ["payment ok", tx([pay("5")]), payIntent("50000000")],
  ["payment over", tx([pay("5.0000001")]), payIntent("50000000")],
  ["third account op", tx([pay("1", friend, third)]), payIntent("50000000")],
  ["path payment ok", tx([Operation.pathPaymentStrictSend({ sendAsset: Asset.native(), sendAmount: "10", destination: user, destAsset: USDC_ASSET, destMin: "0.9", path: [] })]), { kind: "swap", summary: "", spend: { [XLM]: "100000000" }, receive: { [USDC]: "9000000" }, ops: ["pathPaymentStrictSend"] }],
  ["path payment low min", tx([Operation.pathPaymentStrictSend({ sendAsset: Asset.native(), sendAmount: "10", destination: user, destAsset: USDC_ASSET, destMin: "0.8", path: [] })]), { kind: "swap", summary: "", spend: { [XLM]: "100000000" }, receive: { [USDC]: "9000000" }, ops: ["pathPaymentStrictSend"] }],
  ["path payment elsewhere", tx([Operation.pathPaymentStrictSend({ sendAsset: Asset.native(), sendAmount: "10", destination: sponsor, destAsset: USDC_ASSET, destMin: "0.9", path: [] })]), { kind: "swap", summary: "", spend: { [XLM]: "100000000" }, receive: { [USDC]: "9000000" }, ops: ["pathPaymentStrictSend"] }],
  ["create account for friend", tx([Operation.createAccount({ destination: friend, startingBalance: "2" })]), { kind: "payment", summary: "", spend: { [XLM]: "20000000" }, ops: ["createAccount"], to: friend }],
  ["create account for another", tx([Operation.createAccount({ destination: third, startingBalance: "2" })]), { kind: "payment", summary: "", spend: { [XLM]: "20000000" }, ops: ["createAccount"], to: friend }],

  // Fee caps (§4.4).
  // At and one stroop over the pinned caps (FEES: the testnet policy's whole-fee cap and inclusion bid per operation).
  ["classic fee at the cap ok", tx([pay("1")], { fee: String(BID_CAP) }), payIntent("10000000")],
  ["inclusion over the cap", tx([pay("1")], { fee: String(BID_CAP + 1) }), payIntent("10000000")],
  ["two operations at the cap ok", tx([pay("1"), pay("1")], { fee: String(BID_CAP) }), payIntent("20000000")],
  ["soroban fee at the caps ok", tx([swapOp(100n, 100n)], { fee: String(BID_CAP), soroban: resources(FEE_CAP - BID_CAP) }), swapIntent(100n)],
  ["soroban fee over the cap", tx([swapOp(100n, 100n)], { fee: String(BID_CAP + 1), soroban: resources(FEE_CAP - BID_CAP) }), swapIntent(100n)],
  ["soroban inclusion over the cap", tx([swapOp(100n, 100n)], { fee: String(BID_CAP + 1), soroban: resources(FEE_CAP / 10) }), swapIntent(100n)],
  ["resource fee above fee", withFee(tx([swapOp(100n, 100n)], { soroban: resources(500_000) }), 400_000), swapIntent(100n)],

  // The sponsor only in an activation and as a trustline's sponsor (§4.4 rule 4; DESIGN-stellar-native §2.3).
  ["activate ok", tx(activateOps(), { source: sponsor }), activateIntent, { step: { feePayer: "sponsor", sponsorReason: "setup" } }],
  ["activate funds XLM", tx(activateOps("5"), { source: sponsor }), activateIntent],
  // The sponsor's activation is held to activationMaxFee, not a user's classic ceiling: four operations at the
  // inclusion cap pass under class ceilings that would refuse a user's classic transaction of that fee.
  ["activate at the inclusion cap per operation ok", tx(activateOps(), { source: sponsor, fee: String(BID_CAP) }), activateIntent, { feePolicy: CLASS_FEES }],
  ["a user's classic transaction at that fee", tx([pay("1"), pay("1"), pay("1"), pay("1")], { fee: String(BID_CAP) }), payIntent("40000000"), { feePolicy: CLASS_FEES }],
  ["activate above activationMaxFee", tx(activateOps(), { source: sponsor, fee: String(BID_CAP) }), activateIntent, { feePolicy: { ...CLASS_FEES, activationMaxFee: BigInt(4 * BID_CAP - 1) } }],
  // Held to activationMaxFee alone: a bid per operation above the user's inclusion cap is DyorHQ's to pay, so the
  // activation at activationMaxFee passes whatever that is per operation, and one stroop over it doesn't.
  ["activate at activationMaxFee, above the inclusion cap per operation ok", withFee(tx(activateOps(), { source: sponsor }), Number(FEES.activationMaxFee)), activateIntent, { step: { feePayer: "sponsor", sponsorReason: "setup" } }],
  ["activate one stroop over activationMaxFee", withFee(tx(activateOps(), { source: sponsor }), Number(FEES.activationMaxFee) + 1), activateIntent],
  ["setup trust ok", withFee(tx(sponsoredTrust(USDC_ASSET)), 0), sponsoredTrustIntent, SETUP],
  ["setup trust that declares a fee", tx(sponsoredTrust(USDC_ASSET)), sponsoredTrustIntent, SETUP],
  ["sponsor outside a setup or a trustline", tx([Operation.beginSponsoringFutureReserves({ sponsoredId: user, source: sponsor }), pay("1"), Operation.endSponsoringFutureReserves({ source: user })]), { ...payIntent("10000000"), ops: ["beginSponsoringFutureReserves", "payment", "endSponsoringFutureReserves"] }],
  ["sponsor creates an account in a trust", tx([Operation.beginSponsoringFutureReserves({ sponsoredId: user, source: sponsor }), Operation.createAccount({ destination: user, startingBalance: "0", source: sponsor }), Operation.endSponsoringFutureReserves({ source: user })]), { ...trustIntent, ops: ["beginSponsoringFutureReserves", "createAccount", "endSponsoringFutureReserves"] }],
  ["trust sponsoring another account", tx([Operation.beginSponsoringFutureReserves({ sponsoredId: third, source: sponsor }), Operation.changeTrust({ asset: USDC_ASSET, source: user }), Operation.endSponsoringFutureReserves({ source: user })]), sponsoredTrustIntent],
  ["sponsor pays out in activation", tx([Operation.beginSponsoringFutureReserves({ sponsoredId: user, source: sponsor }), Operation.payment({ destination: user, asset: Asset.native(), amount: "1", source: sponsor })]), { ...activateIntent, ops: ["beginSponsoringFutureReserves", "payment"] }],
  ["user-paid trust ok", tx([Operation.changeTrust({ asset: USDC_ASSET })]), trustIntent, { step: { feePayer: "user", sponsorReason: null } }],
  ["trust undeclared asset", tx([Operation.changeTrust({ asset: new Asset("EVIL", sponsor) })]), trustIntent],
  ["trust removed", tx([Operation.changeTrust({ asset: USDC_ASSET, limit: "0" })]), trustIntent],
  ["trust with a negative limit", withLimit(tx([Operation.changeTrust({ asset: USDC_ASSET })]), -1n), trustIntent],
  ["trust with a limit below the maximum", tx([Operation.changeTrust({ asset: USDC_ASSET, limit: "1000" })]), trustIntent],
  ["trust one stroop below the maximum", withLimit(tx([Operation.changeTrust({ asset: USDC_ASSET })]), 9_223_372_036_854_775_806n), trustIntent],
  ["setup trust with a limit below the maximum", withLimit(withFee(tx(sponsoredTrust(USDC_ASSET)), 0), 1n, 1), sponsoredTrustIntent, { ...SETUP, enables: [USDC] }],

  // Which asset a trustline may enable: the one the phone's form implies (a swap's bought token, an Earn withdrawal's
  // asset, the token the user chose to enable), never one the server added; none for a send.
  ["trust of the asset the action needs", tx([Operation.changeTrust({ asset: USDC_ASSET })]), trustIntent, { ...USER, enables: [USDC] }],
  ["trust of another asset than the action needs", tx([Operation.changeTrust({ asset: USDC_ASSET })]), trustIntent, { enables: [XLM] }],
  ["trust in an action that needs none", tx([Operation.changeTrust({ asset: USDC_ASSET })]), trustIntent, { enables: [] }],
  [
    "trust the intent declares but the action doesn't need",
    tx([Operation.changeTrust({ asset: new Asset("SPAM", third) })]),
    { ...trustIntent, trust: [`SPAM:${third}`] },
    { enables: [USDC] },
  ],
  ["setup trust of the asset the setup needs", withFee(tx(sponsoredTrust(USDC_ASSET)), 0), sponsoredTrustIntent, { ...SETUP, enables: [USDC] }],
  // The setup is bound to the one asset the build pins for it (the network's USDC): another USDC-coded classic, or any
  // other asset, is refused, though the sandwich is exact and the intent names it.
  [
    "setup trust of an asset the setup doesn't need",
    withFee(tx(sponsoredTrust(new Asset("USDC", third))), 0),
    { ...sponsoredTrustIntent, trust: [`USDC:${third}`] },
    { ...SETUP, enables: [USDC] },
  ],
  [
    "setup trust with its changeTrust outside the sandwich",
    withFee(tx([Operation.beginSponsoringFutureReserves({ sponsoredId: user, source: sponsor }), Operation.endSponsoringFutureReserves({ source: user }), Operation.changeTrust({ asset: USDC_ASSET, source: user })]), 0),
    sponsoredTrustIntent,
    { ...SETUP, enables: [USDC] },
  ],
  ["activation of an asset the setup doesn't need", tx(activateOps(), { source: sponsor }), activateIntent, { enables: [] }],
  // The activation under the setup's own binding (the one asset the build pins for it), as the phone runs it.
  ["activation under the setup's binding ok", tx(activateOps(), { source: sponsor }), activateIntent, { ...SETUP, enables: [USDC] }],
  [
    "activation of another asset than the setup's binding",
    tx(activateOps("0", new Asset("USDC", third)), { source: sponsor }),
    { ...activateIntent, trust: [`USDC:${third}`] },
    { ...SETUP, enables: [USDC] },
  ],
  // Under a binding, the bound asset too must be at the maximum limit, every changeTrust must be bound, and nothing is
  // removed.
  ["trust of the bound asset below the maximum", tx([Operation.changeTrust({ asset: USDC_ASSET, limit: "1000" })]), trustIntent, { ...USER, enables: [USDC] }],
  [
    "trust of a bound and an unbound asset in one transaction",
    tx([Operation.changeTrust({ asset: USDC_ASSET }), Operation.changeTrust({ asset: new Asset("SPAM", third) })]),
    { ...trustIntent, trust: [USDC_SPEC, `SPAM:${third}`] },
    { ...USER, enables: [USDC] },
  ],
  ["removal of the bound asset's trustline", tx([Operation.changeTrust({ asset: USDC_ASSET, limit: "0" })]), trustIntent, { ...USER, enables: [USDC] }],

  // Destinations and memos (§5.2).
  ["payment to another destination", tx([pay("5", third)]), payIntent("50000000")],
  ["payment without a confirmed destination", tx([pay("5")]), { ...payIntent("50000000"), to: undefined }],
  ["payment to a muxed destination", tx([pay("5", new MuxedAccount(new Account(friend, "0"), "7").accountId())]), payIntent("50000000")],
  ["memo text ok", tx([pay("5")], { memo: Memo.text("invoice 42") }), { ...payIntent("50000000"), memo: { type: "text", value: "invoice 42" } }],
  ["memo id ok", tx([pay("5")], { memo: Memo.id("18446744073709551615") }), { ...payIntent("50000000"), memo: { type: "id", value: "18446744073709551615" } }],
  ["memo hash ok", tx([pay("5")], { memo: Memo.hash("ab".repeat(32)) }), { ...payIntent("50000000"), memo: { type: "hash", value: "AB".repeat(32) } }],
  ["memo mismatch", tx([pay("5")], { memo: Memo.text("invoice 42") }), { ...payIntent("50000000"), memo: { type: "text", value: "invoice 43" } }],
  ["memo type mismatch", tx([pay("5")], { memo: Memo.id("42") }), { ...payIntent("50000000"), memo: { type: "text", value: "42" } }],
  ["memo the intent doesn't have", tx([pay("5")], { memo: Memo.text("hi") }), payIntent("50000000")],
  ["memo missing", tx([pay("5")]), { ...payIntent("50000000"), memo: { type: "text", value: "hi" } }],
  [
    "SAC transfer ok",
    tx([invoke(call(USDC, "transfer", [addr(user), addr(friend), i128(100n)]))]),
    callIntent("payment", USDC, "transfer", { [USDC]: "100" }, { to: friend }),
  ],
  [
    "SAC transfer to another to",
    tx([invoke(call(USDC, "transfer", [addr(user), addr(third), i128(100n)]))]),
    callIntent("payment", USDC, "transfer", { [USDC]: "100" }, { to: friend }),
  ],
  [
    "launch token transfer ok",
    tx([invoke(call(TOKEN, "transfer", [addr(user), addr(friend), i128(100n)]))]),
    callIntent("payment", TOKEN, "transfer", { [TOKEN]: "100" }, { to: friend }),
    { launchTokens: [TOKEN] },
  ],
  [
    "SAC transfer to a muxed address",
    tx([invoke(call(USDC, "transfer", [addr(user), addr(new MuxedAccount(new Account(friend, "0"), "7").accountId()), i128(100n)]))]),
    callIntent("payment", USDC, "transfer", { [USDC]: "100" }, { to: friend }),
  ],
  [
    "SAC transfer to a muxed address without a confirmed destination",
    tx([invoke(call(USDC, "transfer", [addr(user), addr(new MuxedAccount(new Account(friend, "0"), "7").accountId()), i128(100n)]))]),
    callIntent("payment", USDC, "transfer", { [USDC]: "100" }),
  ],
  [
    "transfer in another root to another account",
    tx([invoke(swapCall(100n), [pull(XLM, ROUTER, 100n)], [src(pull(USDC, third, 5n))])]),
    { ...swapIntent(100n), spend: { [XLM]: "100", [USDC]: "5" }, to: friend },
  ],

  // Call rules (§5.2).
  ["soroswap to another account", tx([invoke(swapCall(100n, 1n, third), [pull(XLM, ROUTER, 100n)])]), swapIntent(100n)],
  ["soroswap min below receive", tx([invoke(swapCall(100n, 9n), [pull(XLM, ROUTER, 100n)])]), swapIntent(100n, ROUTER, 10n)],
  ["soroswap min at receive ok", tx([invoke(swapCall(100n, 10n), [pull(XLM, ROUTER, 100n)])]), swapIntent(100n, ROUTER, 10n)],
  ["soroswap without a quoted minimum", tx([invoke(swapCall(100n, 10n), [pull(XLM, ROUTER, 100n)])]), { ...swapIntent(100n), receive: undefined }],
  ...(() => {
    const chain = (out: string) => xdr.ScVal.scvVec([xdr.ScVal.scvVec([xdr.ScVal.scvVec([addr(XLM), addr(USDC)]), xdr.ScVal.scvBytes(Buffer.alloc(32, 3)), addr(out)])]);
    const aqua = (who: string, outMin: bigint) => call(AQUARIUS, "swap_chained", [addr(who), chain(USDC), addr(XLM), u128(100n), u128(outMin)]);
    const intent = { ...callIntent("swap", AQUARIUS, "swap_chained", { [XLM]: "100" }), receive: { [USDC]: "10" } };
    return [
      ["aquarius swap ok", tx([invoke(aqua(user, 10n), [pull(XLM, AQUARIUS, 100n)])]), intent],
      ["aquarius out_min below receive", tx([invoke(aqua(user, 9n), [pull(XLM, AQUARIUS, 100n)])]), intent],
      ["aquarius for another user", tx([invoke(aqua(third, 10n), [pull(XLM, AQUARIUS, 100n)])]), intent],
    ] as Synthetic[];
  })(),
  ...(() => {
    const buy = (who: string, minOut: bigint) => call(LAUNCHPAD, "buy", [addr(who), addr(TOKEN), i128(1_000n), i128(minOut)]);
    const sell = (minOut: bigint) => call(LAUNCHPAD, "sell", [addr(user), addr(TOKEN), i128(500n), i128(minOut)]);
    const buyIntent = callIntent("launch_buy", LAUNCHPAD, "buy", { [XLM]: "1000" }, { receive: { [TOKEN]: "4000" } });
    const sellIntent = callIntent("launch_sell", LAUNCHPAD, "sell", { [TOKEN]: "500" }, { receive: { [XLM]: "90" } });
    const launch = call(LAUNCHPAD, "launch", [addr(user), addr(XLM), str("Deploy"), str("DPLY"), str("https://x.test/m.json"), u32(100), i128(0n), i128(0n)]);
    return [
      ["curve buy ok", tx([invoke(buy(user, 4_000n), [pull(XLM, LAUNCHPAD, 1_000n)])]), buyIntent],
      ["curve buy min_tokens_out below receive", tx([invoke(buy(user, 3_999n), [pull(XLM, LAUNCHPAD, 1_000n)])]), buyIntent],
      ["curve buy for another trader", tx([invoke(buy(third, 4_000n), [pull(XLM, LAUNCHPAD, 1_000n)])]), buyIntent],
      ["curve sell ok", tx([invoke(sell(90n), [pull(TOKEN, LAUNCHPAD, 500n)])]), sellIntent],
      ["curve sell min below receive", tx([invoke(sell(89n), [pull(TOKEN, LAUNCHPAD, 500n)])]), sellIntent],
      // A new v1 launch only while v2 isn't pinned: v1's rule binds none of what v2's does.
      ["launch create ok without v2 pins", tx([invoke(launch)]), callIntent("launch_create", LAUNCHPAD, "launch"), { v1Only: true }],
      ["v1 launch create with v2 pinned", tx([invoke(launch)]), callIntent("launch_create", LAUNCHPAD, "launch")],
      ["graduate ok", tx([invoke(call(LAUNCHPAD, "graduate", [addr(TOKEN)]))]), callIntent("launch_graduate", LAUNCHPAD, "graduate")],
      ["claim creator fees ok", tx([invoke(call(LAUNCHPAD, "claim_creator_fees", [addr(TOKEN)]))]), callIntent("launch_claim", LAUNCHPAD, "claim_creator_fees")],
      ["curve call with missing arguments", tx([invoke(call(LAUNCHPAD, "buy", [addr(user), addr(TOKEN), i128(1_000n)]))]), buyIntent],
    ] as Synthetic[];
  })(),
  ...(() => {
    const requests = xdr.ScVal.scvVec([
      xdr.ScVal.scvMap([
        new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol("address"), val: addr(USDC) }),
        new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol("amount"), val: i128(50n) }),
        new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol("request_type"), val: u32(0) }),
      ]),
    ]);
    const submit = (to: string) => call(POOL, "submit", [addr(user), addr(user), addr(to), requests]);
    const intent = callIntent("earn_deposit", POOL, "submit", { [USDC]: "50" });
    return [
      ["blend submit ok", tx([invoke(submit(user), [pull(USDC, POOL, 50n)])]), intent],
      ["blend submit to another account", tx([invoke(submit(third), [pull(USDC, POOL, 50n)])]), intent],
    ] as Synthetic[];
  })(),

  // Each call rule applies only to the role it was written for (CALL_CLASSES): a token's function on a router or the
  // launchpad's on a token is refused, whatever the intent names, and Blend's submit only deposits or withdraws.
  ["blend withdrawal ok", tx([invoke(call(POOL, "submit", [addr(user), addr(user), addr(user), blendRequests([1, 50n])]))]), callIntent("earn_withdraw", POOL, "submit", {}, { receive: { [USDC]: "50" } })],
  // A withdrawal asks Blend for what the review shows: the asset the intent receives, and at least its minimum (a
  // withdrawal of everything asks for more, and Blend pays it up to the supply).
  ...(() => {
    const withdraw = (...requests: [number, bigint, string?][]) => tx([invoke(call(POOL, "submit", [addr(user), addr(user), addr(user), blendRequests(...requests)]))]);
    const intent = callIntent("earn_withdraw", POOL, "submit", {}, { receive: { [USDC]: "50" } });
    return [
      ["blend withdrawal of another asset than the intent receives", withdraw([1, 50n, XLM]), intent],
      ["blend withdrawal below the minimum the intent receives", withdraw([1, 49n]), intent],
      ["blend withdrawal of one stroop", withdraw([1, 1n]), intent],
      ["blend withdrawal of nothing", withdraw([1, 0n]), intent],
      ["blend withdrawal of everything, asking for more than the minimum ok", withdraw([1, 51n]), intent],
      ["blend withdrawal whose requests together ask for the minimum ok", withdraw([1, 20n], [1, 30n]), intent],
      ["blend withdrawal of the asset received beside one of another asset", withdraw([1, 50n], [1, 50n, XLM]), intent],
      // Each request fits what the verifiers read; the two together don't, and both refuse that as out of range
      // rather than let the sum wrap or trap.
      ["blend withdrawal whose requests together overflow", withdraw([1, 2n ** 63n - 1n], [1, 2n ** 63n - 1n]), intent],
      // The asset is compared as written, byte for byte: a receive that names USDC with a Kelvin sign (U+212A) for its
      // K, which Unicode counts as the same text, is another asset than the USDC the request asks for.
      [
        "blend withdrawal under a receive that names the asset in another normalization",
        withdraw([1, 50n]),
        callIntent("earn_withdraw", POOL, "submit", {}, { receive: { [USDC.replace("K", "K")]: "50" } }),
      ],
      ["blend deposit under an intent that shows a receive", tx([invoke(call(POOL, "submit", [addr(user), addr(user), addr(user), blendRequests([0, 50n])]), [pull(USDC, POOL, 50n)])]), callIntent("earn_deposit", POOL, "submit", { [USDC]: "50" }, { receive: { [USDC]: "50" } })],
    ] as Synthetic[];
  })(),
  ["blend borrow", tx([invoke(call(POOL, "submit", [addr(user), addr(user), addr(user), blendRequests([4, 50n])]))]), callIntent("earn_deposit", POOL, "submit")],
  ["blend deposit beside a borrow", tx([invoke(call(POOL, "submit", [addr(user), addr(user), addr(user), blendRequests([0, 50n], [4, 50n])]), [pull(USDC, POOL, 50n)])]), callIntent("earn_deposit", POOL, "submit", { [USDC]: "50" })],
  ["blend submit with no request", tx([invoke(call(POOL, "submit", [addr(user), addr(user), addr(user), xdr.ScVal.scvVec([])]))]), callIntent("earn_deposit", POOL, "submit")],
  [
    "token transfer called on the Soroswap router",
    tx([invoke(call(ROUTER, "transfer", [addr(user), addr(friend), i128(100n)]))]),
    callIntent("payment", ROUTER, "transfer", {}, { to: friend }),
  ],
  ["launchpad graduate called on a token", tx([Operation.invokeHostFunction({ func: xdr.HostFunction.hostFunctionTypeInvokeContract(call(USDC, "graduate", [addr(TOKEN)])), auth: [] })]), callIntent("launch_graduate", USDC, "graduate")],
  ["launchpad graduate called on the Blend pool", tx([invoke(call(POOL, "graduate", [addr(TOKEN)]))]), callIntent("launch_graduate", POOL, "graduate")],
  ["launchpad graduate ok", tx([invoke(call(LAUNCHPAD, "graduate", [addr(TOKEN)]))]), callIntent("launch_graduate", LAUNCHPAD, "graduate")],
  [
    "approve on a launch token",
    tx([invoke(call(TOKEN, "approve", [addr(user), addr(ROUTER), i128(100n), u32(1000)]))]),
    callIntent("approve", TOKEN, "approve", { [TOKEN]: "100" }),
    { launchTokens: [TOKEN] },
  ],
  ["a launch token's claim on a pinned token", tx([invoke(call(USDC, "claim", [addr(user)]))]), callIntent("launch_claim", USDC, "claim")],
  ["a launch token's claim on a v1 launch token", tx([invoke(call(TOKEN, "claim", [addr(user)]))]), callIntent("launch_claim", TOKEN, "claim"), { launchTokens: [TOKEN] }],
  // The app signs no allowance: a token's approve is refused outright, whatever its spender and its declared spend.
  ["an approve is refused", tx([invoke(call(USDC, "approve", [addr(user), addr(ROUTER), i128(70n), u32(100)]))]), callIntent("approve", USDC, "approve", { [USDC]: "70" })],
  ["function without a rule", tx([invoke(call(ROUTER, "add_liquidity", [addr(user)]))]), callIntent("swap", ROUTER, "add_liquidity")],

  // Where a decoder or a comparison could tell the verifiers apart: an authorization is of the call itself only byte for
  // byte (a twin root that differs only in a string's Unicode normalization or an error's code holds a transfer to
  // another account), and a function name is read as written.
  ...(() => {
    const launch = (name: xdr.ScVal, uri: xdr.ScVal) =>
      call(LAUNCHPAD, "launch", [addr(user), addr(XLM), name, str("DPLY"), uri, u32(100), i128(0n), i128(0n)]);
    const uri = str("https://x.test/m.json");
    const withTwin = (ic: xdr.InvokeContractArgs, twin: xdr.InvokeContractArgs) => tx([invoke(ic, [], [src(inv(twin, [pull(USDC, third, 5n)]))])]);
    const error = (code: number) => xdr.ScVal.scvError(xdr.ScError.sceContract(code));
    const intent = callIntent("launch_create", LAUNCHPAD, "launch", { [USDC]: "5" }, { to: friend });
    // Judged by v1's rules (no v2 pins), which still take a v1 launch, so the authorization is what is compared.
    return [
      ["auth root that is the call in another normalization", withTwin(launch(str("Caf\u00e9"), uri), launch(str("Cafe\u0301"), uri)), intent, { v1Only: true }],
      ["auth root that is the call with another error code", withTwin(launch(str("Deploy"), error(1)), launch(str("Deploy"), error(2))), intent, { v1Only: true }],
      [
        "call to a function name with a byte-order mark",
        tx([invoke(call(USDC, "\ufefftransfer", [addr(user), addr(friend), i128(100n)]))]),
        callIntent("payment", USDC, "transfer", { [USDC]: "100" }, { to: friend }),
      ],
    ] as Synthetic[];
  })(),

  // Restores (§4.9).
  ["restore ok", tx([Operation.restoreFootprint({})], { soroban: resources(50_000, [instanceKey(LAUNCHPAD), balanceKey(TOKEN), codeKey(WASM)]) }), restoreIntent(), { launchTokens: [TOKEN] }],
  // The step a restore serves uses what it brings back (its footprint holds every restored entry): the phone ties a
  // restore to the step right after it (PlanBindings.Check.transaction), and these are the steps "restore ok" serves.
  [
    "launch token transfer that uses the restored data ok",
    tx([invoke(call(TOKEN, "transfer", [addr(user), addr(friend), i128(100n)]))], { soroban: resources(50_000, [instanceKey(LAUNCHPAD), balanceKey(TOKEN), codeKey(WASM)]) }),
    callIntent("payment", TOKEN, "transfer", { [TOKEN]: "100" }, { to: friend }),
    { launchTokens: [TOKEN] },
  ],
  ["restore with a footprint outside the allowlist", tx([Operation.restoreFootprint({})], { soroban: resources(50_000, [instanceKey(LAUNCHPAD), balanceKey(EVIL)]) }), restoreIntent()],
  ["restore of another WASM", tx([Operation.restoreFootprint({})], { soroban: resources(50_000, [codeKey("cd".repeat(32))]) }), restoreIntent()],
  // A restore brings back data, all of it written: one with no data restores nothing, and data read only can't be
  // restored, so neither serves a step (PlanBindings.Check.transaction refuses both too).
  ["restore with an empty footprint", tx([Operation.restoreFootprint({})], { soroban: resources(50_000, []) }), restoreIntent()],
  [
    "restore of data it only reads",
    tx([Operation.restoreFootprint({})], {
      soroban: new SorobanDataBuilder().setResourceFee(50_000).setReadOnly([instanceKey(LAUNCHPAD)]).setReadWrite([balanceKey(TOKEN)]).build(),
    }),
    restoreIntent(),
    { launchTokens: [TOKEN] },
  ],
  ["restore outside its own intent", tx([Operation.restoreFootprint({})], { soroban: resources(50_000, [instanceKey(LAUNCHPAD)]) }), restoreIntent("swap")],
  // A restore step is the restore alone: a server that answers one with a trustline of its choosing (which would hold
  // the user's own reserve) is refused, whatever its intent lists.
  [
    "restore that enables a trustline",
    tx([Operation.changeTrust({ asset: new Asset("SPAM", third) })]),
    { kind: "restore", summary: "", spend: {}, ops: ["changeTrust"], trust: [`SPAM:${third}`] },
  ],
  ["restore with a second operation", tx([Operation.restoreFootprint({}), pay("1")], { soroban: resources(50_000, [instanceKey(LAUNCHPAD)]) }), { ...restoreIntent(), ops: ["restoreFootprint", "payment"], to: friend, spend: { [XLM]: "10000000" } }],
  // A contract call is the transaction's only operation, as the network takes it.
  ["contract call with a second operation", tx([swapOp(100n, 100n), pay("1")]), { ...swapIntent(100n), ops: ["payment"], to: friend, spend: { [XLM]: "10000100" } }],
  // Any other step's footprint plays no part in the checks, unpinned contracts and all.
  [
    "soroban swap with a footprint ok",
    tx([invoke(swapCall(100n, 10n), [pull(XLM, ROUTER, 100n)])], { soroban: resources(50_000, [instanceKey(ROUTER), instanceKey(PAIR)]) }),
    swapIntent(100n, ROUTER, 10n),
  ],

  // Who pays (DESIGN-stellar-native §2.4): a fee of 0 is DyorHQ's to pay, whatever the server says; a step marked as
  // sponsored that declares a fee is refused (verifyFeePayer, PlanFees).
  // Who pays (DESIGN-stellar-native §2.4): the user, at the fee the step declares, except an account's setup and a
  // starter swap, whose own fee is 0 for DyorHQ's fee-bump.
  ["user-paid payment ok", tx([pay("1")]), payIntent("10000000"), USER],
  ["user-paid contract call ok", tx([swapOp(100n, 100n)], { soroban: resources(500_000) }), swapIntent(100n), USER],
  ["a payment with a fee of 0", withFee(tx([pay("1")]), 0), payIntent("10000000"), STARTER],
  ["sponsored step that declares a fee", tx([pay("1")]), payIntent("10000000"), STARTER],
  ["sponsored step that declares one stroop", withFee(tx([pay("1")]), 1), payIntent("10000000"), STARTER],
  ["starter swap with a fee of 0", withFee(tx([swapOp(100n, 100n)], { soroban: resources(500_000) }), 0), swapIntent(100n), STARTER],
  ["starter swap that declares a fee", tx([swapOp(100n, 100n)], { soroban: resources(500_000) }), swapIntent(100n), STARTER],
  ["starter swap with a resource fee at the cap", withFee(tx([swapOp(100n, 100n)], { soroban: resources(FEE_CAP) }), 0), swapIntent(100n), STARTER],
  ["starter swap with a resource fee above the cap", withFee(tx([swapOp(100n, 100n)], { soroban: resources(FEE_CAP + 1) }), 0), swapIntent(100n), STARTER],
  ["a fee of 0 the server calls the user's", withFee(tx([pay("1")]), 0), payIntent("10000000"), USER],
  ["a swap with a fee of 0 the server calls the user's", withFee(tx([swapOp(100n, 100n)], { soroban: resources(500_000) }), 0), swapIntent(100n), USER],
  ["a trustline with a fee of 0 and no sponsor", withFee(tx([Operation.changeTrust({ asset: USDC_ASSET })]), 0), trustIntent, SETUP],
  // A setup trustline is exactly the sponsor's sandwich around one changeTrust (DESIGN-stellar-native §2.3).
  [
    "setup trust in the wrong order",
    withFee(tx([Operation.changeTrust({ asset: USDC_ASSET, source: user }), Operation.beginSponsoringFutureReserves({ sponsoredId: user, source: sponsor }), Operation.endSponsoringFutureReserves({ source: user })]), 0),
    sponsoredTrustIntent,
    SETUP,
  ],
  [
    "setup trust with two trustlines",
    withFee(tx([Operation.beginSponsoringFutureReserves({ sponsoredId: user, source: sponsor }), Operation.changeTrust({ asset: USDC_ASSET, source: user }), Operation.changeTrust({ asset: new Asset("EURC", third), source: user }), Operation.endSponsoringFutureReserves({ source: user })]), 0),
    { ...sponsoredTrustIntent, trust: [USDC_SPEC, `EURC:${third}`] },
    SETUP,
  ],
  [
    "setup trust with no trustline",
    withFee(tx([Operation.beginSponsoringFutureReserves({ sponsoredId: user, source: sponsor }), Operation.endSponsoringFutureReserves({ source: user })]), 0),
    sponsoredTrustIntent,
    SETUP,
  ],
  [
    "setup trust with an extra operation",
    withFee(tx([...sponsoredTrust(USDC_ASSET), Operation.payment({ destination: friend, asset: Asset.native(), amount: "1" })]), 0),
    { ...sponsoredTrustIntent, ops: [...sponsoredTrustIntent.ops!, "payment"], to: friend, spend: { [XLM]: "10000000" } },
    SETUP,
  ],
  [
    "setup trust of another asset than the intent names",
    withFee(tx(sponsoredTrust(new Asset("EURC", third))), 0),
    { ...sponsoredTrustIntent, trust: [USDC_SPEC, `EURC:${third}`] },
    SETUP,
  ],
  ["setup flag on a user's transaction", tx([pay("1")]), payIntent("10000000"), { step: { feePayer: "sponsor", sponsorReason: "setup" } }],
  // The intent names one asset and the sandwich's changeTrust another: the setup shape refuses it at the asset itself.
  ["setup trust whose changeTrust isn't the asset the intent names", withFee(tx(sponsoredTrust(new Asset("EURC", third))), 0), sponsoredTrustIntent, SETUP],

  // A user-paid transaction's ceiling is its fee class's, read from what it calls (DESIGN-stellar-native §2.4): the
  // router is a swap, a SAC a token call, no contract a classic transaction. CLASS_FEES' ceilings, both sides of each.
  ["user-paid swap at its class ceiling ok", withFee(tx([swapOp(100n, 100n)], { soroban: resources(995_000) }), 1_000_000), swapIntent(100n), { ...USER, feePolicy: CLASS_FEES }],
  // Without user fee ceilings (testnet's policy, userCaps null), a user-paid step is checked for what it calls only:
  // far above every ceiling and FEES' whole-fee and inclusion caps, it passes; its resource fee must still fit its own
  // fee, and a step DyorHQ pays is still held to maxFee.
  ["user-paid swap far above every ceiling, with no user ceilings ok", withFee(tx([swapOp(100n, 100n)], { soroban: resources(40_000_000) }), 45_000_000), swapIntent(100n), { ...USER, feePolicy: NO_CEILINGS }],
  ["user-paid payment bidding above the inclusion cap, with no user ceilings ok", withFee(tx([pay("5")]), 2_000_000), payIntent("50000000"), { ...USER, feePolicy: NO_CEILINGS }],
  ["user-paid swap whose resource fee is above its own fee, with no user ceilings", withFee(tx([swapOp(100n, 100n)], { soroban: resources(1_000_001) }), 1_000_000), swapIntent(100n), { ...USER, feePolicy: NO_CEILINGS }],
  ["starter swap with a resource fee above maxFee, with no user ceilings", withFee(tx([swapOp(100n, 100n)], { soroban: resources(Number(FEES.maxFee) + 1) }), 0), swapIntent(100n), { ...STARTER, feePolicy: NO_CEILINGS }],
  ["user-paid swap above its class ceiling", withFee(tx([swapOp(100n, 100n)], { soroban: resources(995_000) }), 1_000_001), swapIntent(100n), { ...USER, feePolicy: CLASS_FEES }],
  ["user-paid swap whose resource fee is above its class's", withFee(tx([swapOp(100n, 100n)], { soroban: resources(995_001) }), 1_000_000), swapIntent(100n), { ...USER, feePolicy: CLASS_FEES }],
  [
    "user-paid token transfer above its class ceiling, under the swap's",
    withFee(tx([invoke(call(USDC, "transfer", [addr(user), addr(friend), i128(100n)]))], { soroban: resources(595_000) }), 600_000),
    callIntent("payment", USDC, "transfer", { [USDC]: "100" }, { to: friend }),
    { ...USER, feePolicy: CLASS_FEES },
  ],
  [
    "user-paid token transfer at its class ceiling ok",
    withFee(tx([invoke(call(USDC, "transfer", [addr(user), addr(friend), i128(100n)]))], { soroban: resources(495_000) }), 500_000),
    callIntent("payment", USDC, "transfer", { [USDC]: "100" }, { to: friend }),
    { ...USER, feePolicy: CLASS_FEES },
  ],
  ["user-paid classic payment at its class ceiling ok", tx([pay("1")], { fee: "1000" }), payIntent("10000000"), { ...USER, feePolicy: CLASS_FEES }],
  ["user-paid classic payment above its class ceiling", tx([pay("1")], { fee: "1001" }), payIntent("10000000"), { ...USER, feePolicy: CLASS_FEES }],
  ["a starter swap at fee 0 isn't held to the swap ceiling", withFee(tx([swapOp(100n, 100n)], { soroban: resources(5_000_000) }), 0), swapIntent(100n), { ...STARTER, feePolicy: CLASS_FEES }],
  ["setup flag on a user's transaction with a fee of 0", withFee(tx([pay("1")]), 0), payIntent("10000000"), { step: { feePayer: "sponsor", sponsorReason: "setup" } }],
];

// The authorization tree holds only the call itself and the user's own token spends beneath it: a nested call that is
// not a spend (a Blend withdrawal to a third party), a second root (any call, a token transfer to the confirmed
// address included) or a spend of another account's tokens is refused, whatever the outflow.
{
  const withdraw = call(POOL, "submit", [addr(user), addr(user), addr(third), xdr.ScVal.scvVec([])]);
  const pathSwap = (path: string[], minOut = 1n) => call(ROUTER, "swap_exact_tokens_for_tokens", [i128(100n), i128(minOut), xdr.ScVal.scvVec(path.map(addr)), addr(user), u64(9n)]);
  /** A token nobody pins: anyone can open a Soroswap pair for it, so a route through it runs its code. */
  const UNLISTED = StrKey.encodeContract(Buffer.alloc(32, 0x55));
  const aqua = (hops: [string, string, string][], outMin = 10n) =>
    call(AQUARIUS, "swap_chained", [
      addr(user),
      xdr.ScVal.scvVec(hops.map(([a, b, out]) => xdr.ScVal.scvVec([xdr.ScVal.scvVec([addr(a), addr(b)]), xdr.ScVal.scvBytes(Buffer.alloc(32, 3)), addr(out)]))),
      addr(XLM),
      u128(100n),
      u128(outMin),
    ]);
  const aquaIntent = (min = "10") => ({ ...callIntent("swap", AQUARIUS, "swap_chained", { [XLM]: "100" }), receive: { [USDC]: min } });
  syn.push(
    ["swap with a non-token call nested under its own authorization", tx([invoke(swapCall(100n), [pull(XLM, ROUTER, 100n), inv(withdraw)])]), swapIntent(100n)],
    ["swap with a non-token call nested under a token spend", tx([invoke(swapCall(100n), [inv(call(XLM, "transfer", [addr(user), addr(ROUTER), i128(100n)]), [inv(withdraw)])])]), swapIntent(100n)],
    ["swap with a second root authorizing another call", tx([invoke(swapCall(100n), [pull(XLM, ROUTER, 100n)], [src(inv(withdraw))])]), swapIntent(100n)],
    ["swap with a second root transferring to the confirmed address", tx([invoke(swapCall(100n), [pull(XLM, ROUTER, 100n)], [src(pull(USDC, friend, 5n))])]), { ...swapIntent(100n), spend: { [XLM]: "100", [USDC]: "5" }, to: friend }],
    ["swap with a nested spend of another account's tokens", tx([invoke(swapCall(100n), [pull(XLM, ROUTER, 100n), inv(call(USDC, "transfer", [addr(third), addr(friend), i128(5n)]))])]), swapIntent(100n)],
    ["swap with a nested spend with extra arguments", tx([invoke(swapCall(100n), [inv(call(XLM, "transfer", [addr(user), addr(ROUTER), i128(100n), u32(1)]))])]), swapIntent(100n)],
    ["blend submit with a nested withdrawal", tx([invoke(call(POOL, "submit", [addr(user), addr(user), addr(user), blendRequests([0, 50n])]), [pull(USDC, POOL, 50n), inv(withdraw)])]), callIntent("earn_deposit", POOL, "submit", { [USDC]: "50" })],
    // An allowance is never a spend, at any depth: an approve beneath a swap's own authorization is refused even where
    // the intent declares enough to cover it (an exact-out swap's slack).
    [
      "swap with an approve nested under its own authorization",
      tx([invoke(swapCall(100n), [pull(XLM, ROUTER, 100n), inv(call(XLM, "approve", [addr(user), addr(EVIL), i128(50n), u32(100)]))])]),
      swapIntent(150n),
    ],
    // Every token a swap's route runs is listed; the token sold and the token bought may be the user's own choice.
    ["soroswap through an unlisted middle token", tx([invoke(pathSwap([XLM, UNLISTED, USDC]), [pull(XLM, ROUTER, 100n)])]), swapIntent(100n)],
    ["soroswap through a listed middle token ok", tx([invoke(pathSwap([XLM, USDC, USDC]), [pull(XLM, ROUTER, 100n)])]), swapIntent(100n)],
    ["soroswap to an unlisted token the intent quotes ok", tx([invoke(pathSwap([XLM, USDC, UNLISTED]), [pull(XLM, ROUTER, 100n)])]), { ...swapIntent(100n), receive: { [UNLISTED]: "1" } }],
    ["soroswap to an unlisted token the intent doesn't quote", tx([invoke(pathSwap([XLM, UNLISTED]), [pull(XLM, ROUTER, 100n)])]), swapIntent(100n)],
    ["soroswap from an unlisted token the intent spends ok", tx([invoke(pathSwap([UNLISTED, XLM, USDC]), [pull(UNLISTED, ROUTER, 100n)])]), { ...swapIntent(100n), spend: { [UNLISTED]: "100" } }],
    ["aquarius through an unlisted hop token", tx([invoke(aqua([[XLM, UNLISTED, UNLISTED], [UNLISTED, USDC, USDC]]), [pull(XLM, AQUARIUS, 100n)])]), aquaIntent()],
    ["aquarius through listed hops ok", tx([invoke(aqua([[XLM, USDC, USDC], [USDC, XLM, USDC]]), [pull(XLM, AQUARIUS, 100n)])]), aquaIntent()],
    // A trade's minimum is positive wherever the call encodes one, whatever the intent quotes; a path payment needs one.
    ["soroswap with no minimum", tx([invoke(pathSwap([XLM, USDC], 0n), [pull(XLM, ROUTER, 100n)])]), swapIntent(100n, ROUTER, 0n)],
    ["aquarius with no minimum", tx([invoke(aqua([[XLM, USDC, USDC]], 0n), [pull(XLM, AQUARIUS, 100n)])]), aquaIntent("0")],
    [
      "curve buy with no minimum",
      tx([invoke(call(LAUNCHPAD, "buy", [addr(user), addr(TOKEN), i128(1_000n), i128(0n)]), [pull(XLM, LAUNCHPAD, 1_000n)])]),
      callIntent("launch_buy", LAUNCHPAD, "buy", { [XLM]: "1000" }, { receive: { [TOKEN]: "0" } }),
    ],
    [
      "curve sell with no minimum",
      tx([invoke(call(LAUNCHPAD, "sell", [addr(user), addr(TOKEN), i128(500n), i128(0n)]), [pull(TOKEN, LAUNCHPAD, 500n)])]),
      callIntent("launch_sell", LAUNCHPAD, "sell", { [TOKEN]: "500" }, { receive: { [XLM]: "0" } }),
    ],
    [
      "path payment without a quoted minimum",
      tx([Operation.pathPaymentStrictSend({ sendAsset: Asset.native(), sendAmount: "10", destination: user, destAsset: USDC_ASSET, destMin: "0.9", path: [] })]),
      { kind: "swap", summary: "", spend: { [XLM]: "100000000" }, ops: ["pathPaymentStrictSend"] },
    ],
  );
}

// ------------------------------------------------------------------------------------------------ v2 (§20.4)
// Judged against V2_FIXTURE's pins: launchpad-v2, the lp-locker and exec-soroswap, and the runtime WASM hash of
// launch-token-v2. Aquarius is off, and qa-exec-fail
// exists only on testnet-qa, so the testnet pins name neither.
const fixed = (n: number) => StrKey.encodeContract(Buffer.alloc(32, n));
const V2_FIXTURE = parseDeploymentV2("testnet-v2", {
  network: "testnet",
  deployment: "testnet",
  name: "testnet-v2",
  generation: 1,
  deployer: Keypair.fromRawEd25519Seed(Buffer.alloc(32, 11)).publicKey(),
  contracts: { launchpadV2: fixed(0x41), lpLocker: fixed(0x43), execSoroswap: fixed(0x44), disperse: fixed(0x4d) },
  wasmHashes: {
    disperse: "b6".repeat(32),
    launchpadV2: "b1".repeat(32),
    launchTokenV2: "a1".repeat(32),
    execSoroswap: "b2".repeat(32),
    lpLocker: "b3".repeat(32),
  },
  venues: [{ id: 0, kind: "Soroswap", executor: fixed(0x44), feeFraction: 0, enabled: true }],
  quotes: {},
  aquarius: { enabled: false, reason: "--aquarius off" },
  durations: { set: "production", launch: DURATION_SETS_V2.production.launch },
  ttl: { threshold: 120_960, extend_to: 518_400 },
  deployLedger: 1_000,
  deployedAt: "2026-10-15T00:00:00.000Z",
});
const SYNTHETIC = pinsOf(withDeploymentV2(TESTNET, V2_FIXTURE));
{
  const { launchpadV2: PAD2, lpLocker: LOCKER2, execSoroswap: EXEC2 } = V2_FIXTURE.contracts;
  const HASHES = V2_FIXTURE.runtimeWasmHashes;
  const LAUNCH_DURATIONS = V2_FIXTURE.durations.launch;
  /** A VenueInfo: its id, its kind (dyor_common::VenueKind: Soroswap 0, QaFail 3) and its executor. */
  type Venue = { id: number; kind: number; executor: string };
  const soroswap = (executor: string): Venue => ({ id: 0, kind: 0, executor });
  /** testnet-qa's failing venue as its deployment lists it (id 1, after Soroswap's; Aquarius is off): a real executor
   *  there, unknown to the testnet pins. */
  const QA_VENUE: Venue = { id: 1, kind: 3, executor: fixed(0x46) };
  /** A v2 launch token (a runtime contract) and a graduated launch's pool. */
  const TOKEN2 = fixed(0x47);
  const POOL2 = fixed(0x4a);
  /** A contract whose WASM is no pinned one. */
  const STRANGER = fixed(0x4b);
  const UNKNOWN_WASM = "ee".repeat(32);
  const TREASURY = Keypair.fromRawEd25519Seed(Buffer.alloc(32, 10)).publicKey();
  const FEE = TESTNET.maxLaunchFeeStroops; // 10 XLM (decision O6)

  const bool = (b: boolean) => xdr.ScVal.scvBool(b);
  const bytes = (hex: string) => xdr.ScVal.scvBytes(Buffer.from(hex, "hex"));
  const vec = (items: xdr.ScVal[]) => xdr.ScVal.scvVec(items);
  /** A contract struct: a map with its fields' names as symbols, in order. */
  const struct = (fields: Record<string, xdr.ScVal>) =>
    xdr.ScVal.scvMap(Object.keys(fields).sort().map((k) => new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol(k), val: fields[k] })));
  const durations = (d: object) => struct(Object.fromEntries(Object.entries(d).map(([k, v]) => [k, u64(BigInt(v))])));
  const venue = (v: Venue) => struct({ id: u32(v.id), kind: u32(v.kind), executor: addr(v.executor), params: struct({ fee_fraction: u32(0) }), enabled: bool(true) });
  /** A call no one's authorization covers: one anyone may make. */
  const bare = (ic: xdr.InvokeContractArgs) => Operation.invokeHostFunction({ func: xdr.HostFunction.hostFunctionTypeInvokeContract(ic), auth: [] });
  const runtime = (contract: string, hash: string) => ({ runtime: { [contract]: hash } });

  // launch(creator, p: LaunchParams, expected: LaunchTerms) on launchpad-v2, quoted in XLM.
  type TermsChange = { fee?: bigint; venue?: Venue; fallback?: Venue; locker?: string; wasm?: string; durations?: object; feeAsset?: string };
  const terms = (o: TermsChange = {}) =>
    struct({
      supply: i128(10_000_000_000_000_000n),
      fee_bps: u32(100),
      protocol_share_bps: u32(5_000),
      max_creator_fee_bps: u32(1_000),
      snipe_schedule: vec([9_800, 2_500, 300, 30].map(u32)),
      snipe_step_secs: u32(5),
      launch_fee: i128(o.fee ?? FEE),
      fee_asset: addr(o.feeAsset ?? XLM),
      quote: addr(XLM),
      phantom: i128(20_000_000_000n),
      threshold: i128(43_245_553_200n),
      venue: venue(o.venue ?? soroswap(EXEC2)),
      fallback: venue(o.fallback ?? soroswap(EXEC2)),
      venue_locked: bool(false),
      locker: addr(o.locker ?? LOCKER2),
      token_wasm_hash: bytes(o.wasm ?? HASHES.launchTokenV2),
      durations: durations(o.durations ?? LAUNCH_DURATIONS),
    });
  type ParamsChange = { initialBuy?: bigint; minOut?: bigint; symbol?: string; venue?: number; recipient?: string; exempt?: string[]; creatorFeeBps?: number; holderSharing?: boolean };
  const params = (o: ParamsChange = {}) =>
    struct({
      quote: addr(XLM),
      name: str("Deploy"),
      symbol: str(o.symbol ?? "DPLY"),
      uri: str("https://x.test/m.json"),
      creator_fee_bps: u32(o.creatorFeeBps ?? 100),
      venue: u32(o.venue ?? 0),
      holder_sharing: bool(o.holderSharing ?? true),
      creator_fee_recipient: o.recipient ? addr(o.recipient) : xdr.ScVal.scvVoid(),
      snipe_exempt: vec((o.exempt ?? []).map(addr)),
      initial_buy: i128(o.initialBuy ?? 0n),
      min_tokens_out: i128(o.minOut ?? 0n),
      nonce: u64(7n),
    });
  /** A launch whose authorization pays `fee` of XLM to `feeTo` and then an initial buy of `buy` XLM to `buyTo`. */
  const launch = (
    o: { who?: string; terms?: TermsChange; params?: Parameters<typeof params>[0]; fee?: bigint; feeTo?: string; buy?: bigint; buyTo?: string; footprint?: xdr.LedgerKey[] } = {},
  ) =>
    tx([
      invoke(call(PAD2, "launch", [addr(o.who ?? user), params(o.params), terms(o.terms)]), [
        ...((o.fee ?? FEE) > 0n ? [pull(XLM, o.feeTo ?? PAD2, o.fee ?? FEE)] : []),
        ...(o.buy ? [pull(XLM, o.buyTo ?? PAD2, o.buy)] : []),
      ]),
    ], o.footprint ? { soroban: resources(50_000, o.footprint) } : {});
  /** A launch's intent, showing what the user chose as launchpad_v2.ts's builder does: the creator-fee recipient (the
   *  user unless `to` names one), the snipe exemptions, the creator fee and holder sharing. */
  const launchIntent = (spend: bigint, receive?: Record<string, string>, o: { to?: string; display?: Record<string, string | number | boolean> } = {}) =>
    callIntent("launch_create", PAD2, "launch", { [XLM]: spend.toString() }, {
      ...(receive ? { receive } : {}),
      ...(o.to ? { to: o.to } : {}),
      display: { recipient: o.to ?? user, snipeExempt: "", creatorFeeBps: 100, holderSharing: true, ...o.display },
    });
  const BUY = 50_000_000n;
  const withBuy = { params: { initialBuy: BUY, minOut: 4_000n }, buy: BUY };

  const refund = (who: string) => tx([invoke(call(PAD2, "refund", [addr(who), addr(TOKEN2), i128(500n)]), [inv(call(TOKEN2, "burn", [addr(who), i128(500n)]))])]);
  const claimOwed = (who: string, signed = false) => {
    const ic = call(PAD2, "claim_owed", [addr(who), addr(XLM)]);
    return tx([signed ? invoke(ic) : bare(ic)]);
  };
  const rewards = (who: string, token = TOKEN2) => tx([invoke(call(token, "claim", [addr(who)]))]);

  syn.push(
    // launch: the terms are the pins, and the creator pays exactly their fee, at most 10 XLM, to the launchpad.
    ["v2 launch create ok", launch(), launchIntent(FEE)],
    // A launch built behind "v2 restore of a launch token's data and code ok": its footprint holds every restored entry.
    ["v2 launch create that uses the restored data ok", launch({ footprint: [instanceKey(PAD2), balanceKey(TOKEN2), codeKey(HASHES.launchTokenV2)] }), launchIntent(FEE)],
    ["v2 launch create with an initial buy ok", launch(withBuy), launchIntent(FEE + BUY, { [TOKEN2]: "4000" })],
    ["v2 launch fee to the treasury", launch({ feeTo: TREASURY }), launchIntent(FEE)],
    ["v2 launch fee to another address than the launchpad", launch({ feeTo: LOCKER2 }), launchIntent(FEE)],
    ["v2 launch fee other than the terms", launch({ fee: FEE - 1n }), launchIntent(FEE)],
    ["v2 launch without its fee", launch({ fee: 0n }), launchIntent(FEE)],
    ["v2 launch fee above the pinned bound", launch({ terms: { fee: FEE + 1n }, fee: FEE + 1n }), launchIntent(FEE + 1n)],
    ["v2 launch terms with an unpinned executor", launch({ terms: { venue: soroswap(EVIL) } }), launchIntent(FEE)],
    ["v2 launch terms with an unpinned fallback executor", launch({ terms: { fallback: soroswap(EVIL) } }), launchIntent(FEE)],
    // A launch on testnet-qa's failing venue, as testnet-qa's API builds it (CT-18's e2e).
    ["v2 launch terms with the qa-exec-fail venue on the testnet pins", launch({ params: { venue: QA_VENUE.id }, terms: { venue: QA_VENUE } }), launchIntent(FEE)],
    ["v2 launch terms with durations other than the pins", launch({ terms: { durations: { ...LAUNCH_DURATIONS, fallback_delay: 60 } } }), launchIntent(FEE)],
    ["v2 launch terms with another locker", launch({ terms: { locker: EVIL } }), launchIntent(FEE)],
    ["v2 launch terms with another token WASM", launch({ terms: { wasm: UNKNOWN_WASM } }), launchIntent(FEE)],
    ["v2 launch terms with the fee in another asset", launch({ terms: { feeAsset: USDC } }), launchIntent(FEE)],
    ["v2 launch for another creator", launch({ who: third }), launchIntent(FEE)],
    ["v2 launch with a ticker that is not letters or digits", launch({ params: { symbol: "DP-LY" } }), launchIntent(FEE)],
    ["v2 launch initial buy min below the quote", launch({ ...withBuy, params: { initialBuy: BUY, minOut: 3_999n } }), launchIntent(FEE + BUY, { [TOKEN2]: "4000" })],
    ["v2 launch initial buy paid to another address", launch({ ...withBuy, buyTo: TREASURY }), launchIntent(FEE + BUY, { [TOKEN2]: "4000" })],
    [
      "v1 launch arguments on the v2 launchpad",
      tx([invoke(call(PAD2, "launch", [addr(user), addr(XLM), str("Deploy"), str("DPLY"), str("https://x.test/m.json"), u32(100), i128(0n), i128(0n)]))]),
      callIntent("launch_create", PAD2, "launch"),
    ],
    // What the user chose: the creator-fee recipient is the confirmed one (intent.to) or the user, and the
    // exemptions, creator fee and sharing are the ones shown.
    ["v2 launch creator fees to a third party", launch({ params: { recipient: third } }), launchIntent(FEE)],
    ["v2 launch creator fees to the user named ok", launch({ params: { recipient: user } }), launchIntent(FEE)],
    ["v2 launch creator fees to the confirmed recipient ok", launch({ params: { recipient: friend } }), launchIntent(FEE, undefined, { to: friend })],
    ["v2 launch creator fees to another than the confirmed recipient", launch({ params: { recipient: third } }), launchIntent(FEE, undefined, { to: friend })],
    ["v2 launch creator fees to the user when a recipient was confirmed", launch(), launchIntent(FEE, undefined, { to: friend })],
    ["v2 launch showing another recipient", launch(), launchIntent(FEE, undefined, { display: { recipient: third } })],
    ["v2 launch with a snipe exemption not shown", launch({ params: { exempt: [third] } }), launchIntent(FEE)],
    ["v2 launch with its snipe exemptions shown ok", launch({ params: { exempt: [friend, third] } }), launchIntent(FEE, undefined, { display: { snipeExempt: `${friend},${third}` } })],
    ["v2 launch with snipe exemptions in another order", launch({ params: { exempt: [third, friend] } }), launchIntent(FEE, undefined, { display: { snipeExempt: `${friend},${third}` } })],
    ["v2 launch with another creator fee", launch({ params: { creatorFeeBps: 500 } }), launchIntent(FEE)],
    ["v2 launch with holder sharing other than shown", launch({ params: { holderSharing: false } }), launchIntent(FEE)],
    ["v2 launch without its settings shown", launch(), callIntent("launch_create", PAD2, "launch", { [XLM]: FEE.toString() })],
    ["v2 launch initial buy with no minimum", launch({ ...withBuy, params: { initialBuy: BUY, minOut: 0n } }), launchIntent(FEE + BUY, { [TOKEN2]: "0" })],
    [
      "v2 launch with a non-token call nested under its own authorization",
      tx([invoke(call(PAD2, "launch", [addr(user), params(), terms()]), [pull(XLM, PAD2, FEE), inv(call(PAD2, "transfer_creator_fee_recipient", [addr(TOKEN2), addr(third)]))])]),
      launchIntent(FEE),
    ],
    [
      "v2 curve buy with a creator-fee recipient change as a second root",
      tx([invoke(call(PAD2, "buy", [addr(user), addr(TOKEN2), i128(1_000n), i128(4_000n)]), [pull(XLM, PAD2, 1_000n)], [src(inv(call(PAD2, "transfer_creator_fee_recipient", [addr(TOKEN2), addr(third)])))])]),
      callIntent("launch_buy", PAD2, "buy", { [XLM]: "1000" }, { receive: { [TOKEN2]: "4000" } }),
    ],
    [
      "v2 claim rewards with a second root",
      tx([invoke(call(TOKEN2, "claim", [addr(user)]), [], [src(inv(call(POOL, "submit", [addr(user), addr(user), addr(third), xdr.ScVal.scvVec([])])))])]),
      callIntent("launch_claim_rewards", TOKEN2, "claim"),
      runtime(TOKEN2, HASHES.launchTokenV2),
    ],
    ["v2 curve buy ok", tx([invoke(call(PAD2, "buy", [addr(user), addr(TOKEN2), i128(1_000n), i128(4_000n)]), [pull(XLM, PAD2, 1_000n)])]), callIntent("launch_buy", PAD2, "buy", { [XLM]: "1000" }, { receive: { [TOKEN2]: "4000" } })],

    // refund: the holder's own tokens are burned, and the intent declares the burn.
    ["v2 refund ok", refund(user), callIntent("launch_refund", PAD2, "refund", { [TOKEN2]: "500" })],
    ["v2 refund for another holder", refund(third), callIntent("launch_refund", PAD2, "refund", { [TOKEN2]: "500" })],
    ["v2 refund above the spend", refund(user), callIntent("launch_refund", PAD2, "refund", { [TOKEN2]: "499" })],

    // Anyone's calls carry none of the user's authorization.
    ...(["graduate", "graduate_fallback", "mark_stuck", "rescue", "claim_creator_fees", "execute_recipient_change"].map((fn) =>
      [`v2 ${fn.replaceAll("_", " ")} ok`, tx([bare(call(PAD2, fn, [addr(TOKEN2)]))]), callIntent(`launch_${fn}`, PAD2, fn)] as Synthetic
    )),
    ["v2 graduate with your authorization", tx([invoke(call(PAD2, "graduate", [addr(TOKEN2)]))]), callIntent("launch_graduate", PAD2, "graduate")],
    ["v2 harvest ok", tx([bare(call(LOCKER2, "harvest", [addr(POOL2)]))]), callIntent("launch_harvest", LOCKER2, "harvest")],
    ["v2 harvest with your authorization", tx([invoke(call(LOCKER2, "harvest", [addr(POOL2)]))]), callIntent("launch_harvest", LOCKER2, "harvest")],

    // Claims act for the user and spend nothing.
    ["v2 claim owed ok", claimOwed(user), callIntent("launch_claim_owed", PAD2, "claim_owed")],
    ["v2 claim owed for another account", claimOwed(third), callIntent("launch_claim_owed", PAD2, "claim_owed")],
    ["v2 claim owed with a spend", claimOwed(user), callIntent("launch_claim_owed", PAD2, "claim_owed", { [XLM]: "1" })],
    ["v2 claim owed with your authorization", claimOwed(user, true), callIntent("launch_claim_owed", PAD2, "claim_owed")],
    ["v2 claim rewards ok", rewards(user), callIntent("launch_claim_rewards", TOKEN2, "claim"), runtime(TOKEN2, HASHES.launchTokenV2)],
    // The step "v2 restore of a launch token's data and code ok" serves: its footprint holds every restored entry.
    [
      "v2 claim rewards that uses the restored data ok",
      tx([invoke(call(TOKEN2, "claim", [addr(user)]))], { soroban: resources(50_000, [instanceKey(PAD2), balanceKey(TOKEN2), codeKey(HASHES.launchTokenV2)]) }),
      callIntent("launch_claim_rewards", TOKEN2, "claim"),
      runtime(TOKEN2, HASHES.launchTokenV2),
    ],
    ["v2 claim rewards for another account", rewards(third), callIntent("launch_claim_rewards", TOKEN2, "claim"), runtime(TOKEN2, HASHES.launchTokenV2)],
    ["v2 claim rewards with a spend", rewards(user), callIntent("launch_claim_rewards", TOKEN2, "claim", { [TOKEN2]: "1" }), runtime(TOKEN2, HASHES.launchTokenV2)],
    ["v2 claim rewards from an unknown runtime WASM", rewards(user, STRANGER), callIntent("launch_claim_rewards", STRANGER, "claim"), runtime(STRANGER, UNKNOWN_WASM)],
    ["v2 claim rewards from a runtime contract the phone didn't read", rewards(user), callIntent("launch_claim_rewards", TOKEN2, "claim")],

    // Recipient changes.
    ["v2 recipient transfer ok", tx([invoke(call(PAD2, "transfer_creator_fee_recipient", [addr(TOKEN2), addr(friend)]))]), callIntent("launch_recipient_transfer", PAD2, "transfer_creator_fee_recipient", {}, { to: friend })],
    [
      "v2 recipient transfer to another address than the one confirmed",
      tx([invoke(call(PAD2, "transfer_creator_fee_recipient", [addr(TOKEN2), addr(third)]))]),
      callIntent("launch_recipient_transfer", PAD2, "transfer_creator_fee_recipient", {}, { to: friend }),
    ],
    ["v2 recipient cancel ok", tx([invoke(call(PAD2, "cancel_recipient_change", [addr(TOKEN2), addr(user)]))]), callIntent("launch_recipient_cancel", PAD2, "cancel_recipient_change")],
    ["v2 recipient cancel for another account", tx([invoke(call(PAD2, "cancel_recipient_change", [addr(TOKEN2), addr(third)]))]), callIntent("launch_recipient_cancel", PAD2, "cancel_recipient_change")],

    // Restores: a v2 runtime contract's data and its pinned WASM, never an unknown one's.
    [
      "v2 restore of a launch token's data and code ok",
      tx([Operation.restoreFootprint({})], { soroban: resources(50_000, [instanceKey(PAD2), balanceKey(TOKEN2), codeKey(HASHES.launchTokenV2)]) }),
      restoreIntent(),
      runtime(TOKEN2, HASHES.launchTokenV2),
    ],
    ["v2 restore of an unknown runtime WASM's data", tx([Operation.restoreFootprint({})], { soroban: resources(50_000, [balanceKey(STRANGER)]) }), restoreIntent(), runtime(STRANGER, UNKNOWN_WASM)],
    // The phone read the stranger's WASM hash, which allows nothing: only a pinned WASM's code comes back.
    ["v2 restore of an unknown runtime WASM's code", tx([Operation.restoreFootprint({})], { soroban: resources(50_000, [codeKey(UNKNOWN_WASM)]) }), restoreIntent(), runtime(STRANGER, UNKNOWN_WASM)],
    // The executors are never called directly, and a rule applies only to its own role: the launchpad's graduate on an
    // executor, or v2's calls once v2 isn't pinned, are refused.
    ["graduate called on the Soroswap executor", tx([bare(call(EXEC2, "graduate", [addr(TOKEN2)]))]), callIntent("launch_v2_graduate", EXEC2, "graduate")],
    ["swap called on the Soroswap executor", tx([invoke(call(EXEC2, "swap_exact_tokens_for_tokens", [i128(1n), i128(1n), xdr.ScVal.scvVec([addr(XLM), addr(USDC)]), addr(user), u64(1n)]))]), callIntent("swap", EXEC2, "swap_exact_tokens_for_tokens", { [XLM]: "1" }, { receive: { [USDC]: "1" } })],
    ["v2 graduate ok", tx([bare(call(PAD2, "graduate", [addr(TOKEN2)]))]), callIntent("launch_v2_graduate", PAD2, "graduate")],
    ["graduate on launchpad v2 once v2 isn't pinned", tx([bare(call(PAD2, "graduate", [addr(TOKEN2)]))]), callIntent("launch_v2_graduate", PAD2, "graduate"), { v1Only: true }],
    ["harvest called on the launchpad", tx([bare(call(PAD2, "harvest", [addr(POOL2)]))]), callIntent("launch_v2_harvest", PAD2, "harvest")],
    ["a v2 launch token's claim ok", tx([invoke(call(TOKEN2, "claim", [addr(user)]))]), callIntent("launch_v2_claim_rewards", TOKEN2, "claim"), runtime(TOKEN2, HASHES.launchTokenV2)],
    ["a v2 launch token's claim with an unknown WASM", tx([invoke(call(STRANGER, "claim", [addr(user)]))]), callIntent("launch_v2_claim_rewards", STRANGER, "claim"), runtime(STRANGER, UNKNOWN_WASM)],
  );
}

// Every fee class's ceiling, both sides, read from what each transaction calls (the role and the function): a launch's
// trade apart from its creation and graduation, a Blend withdrawal apart from a deposit, a launch token's call as a
// token's, and each of v1's launchpad, launchpad v2, the lp-locker, Aquarius and a restore.
{
  const bases: [string, keyof NonNullable<FeeCaps["userCaps"]>][] = [
    ["launch token transfer ok", "token"],
    ["aquarius swap ok", "aquarius"],
    ["blend submit ok", "earnDeposit"],
    ["blend withdrawal ok", "earnWithdraw"],
    ["v2 launch create ok", "launchCreate"],
    ["curve buy ok", "launchTrade"],
    ["curve sell ok", "launchTrade"],
    ["v2 curve buy ok", "launchTrade"],
    ["v2 refund ok", "launchTrade"],
    ["launchpad graduate ok", "launchGraduate"],
    ["v2 graduate ok", "launchGraduate"],
    ["v2 harvest ok", "launchHarvest"],
    ["claim creator fees ok", "launchClaim"],
    ["v2 claim owed ok", "launchClaim"],
    ["v2 claim rewards ok", "launchClaim"],
    ["a v2 launch token's claim ok", "launchClaim"],
    ["restore ok", "restore"],
  ];
  for (const [name, cls] of bases) {
    const base = syn.find(([n]) => n === name);
    if (!base) throw new Error(`no vector named ${name}`);
    syn.push(...atTheCeiling(base, cls));
  }
}

for (const [name, t, intent, extra] of syn) {
  const { v1Only, ...rest } = extra ?? {};
  vectors.push(judge({ name, tx: t, intent, user, sponsor, pins: v1Only ? { ...SYNTHETIC, v2: null } : SYNTHETIC, now: NOW, ...rest }));
}

// ------------------------------------------------------------------------------------------------ Disperse
// docs/DESIGN-stellar-native.md §3.4, judged against the fixture's pinned Disperse: disperse(from, token, payouts) pays
// for the user, its list is the intent's payouts in order, and the user's authorization holds exactly one transfer of
// the token per payout, to its address and of its amount, with nothing else beneath the call.
{
  const DISPERSE = SYNTHETIC.disperse!;
  const HOLDER = fixed(0x4e); // a contract that receives
  type Row = [to: string, amount: bigint];
  const rows: Row[] = [[friend, 100n], [third, 250n], [HOLDER, 50n]];
  const struct = (fields: Record<string, xdr.ScVal>) =>
    xdr.ScVal.scvMap(Object.keys(fields).sort().map((k) => new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol(k), val: fields[k] })));
  const payout = ([to, amount]: Row) => struct({ to: addr(to), amount: i128(amount) });
  const dcall = (list: xdr.ScVal[], o: { from?: string; token?: string; contract?: string; fn?: string; more?: xdr.ScVal[] } = {}) =>
    call(o.contract ?? DISPERSE, o.fn ?? "disperse", [addr(o.from ?? user), addr(o.token ?? USDC), xdr.ScVal.scvVec(list), ...(o.more ?? [])]);
  const pulls = (list: Row[], token = USDC) => list.map(([to, amount]) => pull(token, to, amount));
  const sum = (list: Row[]) => list.reduce((n, [, amount]) => n + amount, 0n);
  const dIntent = (list: Row[] | null = rows, o: { token?: string; spend?: bigint; contract?: string } = {}): Intent => ({
    ...callIntent("disperse", o.contract ?? DISPERSE, "disperse", { [o.token ?? USDC]: (o.spend ?? sum(list ?? rows)).toString() }),
    ...(list ? { payouts: list.map(([to, amount]) => ({ to, amount: amount.toString() })) } : {}),
  });
  /** The call for `list`, authorized with `subs` beneath it (the transfers of `list` unless given). */
  const dtx = (list: Row[] = rows, subs: xdr.SorobanAuthorizedInvocation[] = pulls(list)) => tx([invoke(dcall(list.map(payout)), subs)]);
  const crowd: Row[] = Array.from({ length: 50 }, (_, i) => [Keypair.fromRawEd25519Seed(Buffer.alloc(32, 100 + i)).publicKey(), BigInt(1_000 + i)]);
  const muxedFriend = new MuxedAccount(new Account(friend, "0"), "7").accountId();
  const unpinned: Pins = { ...SYNTHETIC, allowed: SYNTHETIC.allowed.filter((a) => a !== DISPERSE), disperse: null };
  const cases: Synthetic[] = [
    ["disperse ok", dtx(), dIntent()],
    ["disperse of XLM ok", tx([invoke(dcall(rows.map(payout), { token: XLM }), pulls(rows, XLM))]), dIntent(rows, { token: XLM })],
    ["disperse of a token the intent spends ok", tx([invoke(dcall(rows.map(payout), { token: TOKEN }), pulls(rows, TOKEN))]), dIntent(rows, { token: TOKEN })],
    ["disperse of 50 payouts ok", dtx(crowd), dIntent(crowd)],
    ["disperse to the same address twice ok", dtx([[friend, 5n], [friend, 7n]]), dIntent([[friend, 5n], [friend, 7n]])],
    ["disperse within a larger declared spend ok", dtx(), dIntent(rows, { spend: 1_000n })],

    // The call.
    ["disperse for another account", tx([invoke(dcall(rows.map(payout), { from: third }), pulls(rows))]), dIntent()],
    ["disperse with an extra argument", tx([invoke(dcall(rows.map(payout), { more: [u32(1)] }), pulls(rows))]), dIntent()],
    ["disperse with an empty list", dtx([]), dIntent([])],
    ["disperse with a zero amount", dtx([[friend, 0n]]), dIntent([[friend, 0n]])],
    ["disperse with a negative amount", dtx([[friend, -5n]], []), { ...dIntent([[friend, 5n]]), payouts: [{ to: friend, amount: "-5" }] }],
    ["disperse to a muxed address", tx([invoke(dcall([struct({ to: addr(muxedFriend), amount: i128(100n) })]), [pull(USDC, friend, 100n)])]), dIntent([[friend, 100n]])],
    ["disperse with a payout that has another field", tx([invoke(dcall([struct({ to: addr(friend), amount: i128(100n), memo: u64(7n) })]), [pull(USDC, friend, 100n)])]), dIntent([[friend, 100n]])],
    ["disperse with a payout that is not a struct", tx([invoke(dcall([xdr.ScVal.scvVec([addr(friend), i128(100n)])]), [pull(USDC, friend, 100n)])]), dIntent([[friend, 100n]])],
    ["disperse with an amount that is not a number", tx([invoke(dcall([struct({ to: addr(friend), amount: str("100") })]), [pull(USDC, friend, 100n)])]), dIntent([[friend, 100n]])],
    // Nothing paid to the token's own contract or to Disperse itself comes back.
    ["disperse paying the Disperse contract", dtx([[friend, 100n], [DISPERSE, 50n]]), dIntent([[friend, 100n], [DISPERSE, 50n]])],
    ["disperse paying the token's own contract", dtx([[friend, 100n], [USDC, 50n]]), dIntent([[friend, 100n], [USDC, 50n]])],

    // The list is the one the user confirmed, payout for payout, in order.
    ["disperse with a payout to another address", dtx([[friend, 100n], [EVIL, 250n], [HOLDER, 50n]]), dIntent()],
    ["disperse with a payout of another amount", dtx([[friend, 100n], [third, 251n], [HOLDER, 49n]]), dIntent()],
    ["disperse with a payout more than confirmed", dtx([...rows, [EVIL, 1n]]), dIntent(rows, { spend: 401n })],
    ["disperse with a payout fewer than confirmed", dtx(rows.slice(0, 2)), dIntent()],
    ["disperse with the payouts in another order", dtx([rows[1], rows[0], rows[2]]), dIntent()],
    ["disperse without confirmed payouts", dtx(), dIntent(null)],
    ["disperse with a confirmed amount that is not a whole number", dtx(), { ...dIntent(), payouts: [{ to: friend, amount: "100.0" }, { to: third, amount: "250" }, { to: HOLDER, amount: "50" }] }],

    // The authorization: one transfer of the token per payout, in order, and nothing else beneath the call.
    ["disperse whose authorization pays another address", dtx(rows, pulls([[friend, 100n], [EVIL, 250n], [HOLDER, 50n]])), dIntent()],
    ["disperse whose authorization pays another amount", dtx(rows, pulls([[friend, 100n], [third, 249n], [HOLDER, 50n]])), dIntent()],
    ["disperse whose authorization moves another token", dtx(rows, [...pulls(rows.slice(0, 2)), pull(XLM, HOLDER, 50n)]), { ...dIntent(), spend: { [USDC]: "400", [XLM]: "50" } }],
    ["disperse whose authorization has a transfer more", dtx(rows, [...pulls(rows), pull(USDC, EVIL, 1n)]), dIntent(rows, { spend: 401n })],
    ["disperse whose authorization has a transfer fewer", dtx(rows, pulls(rows.slice(0, 2))), dIntent()],
    ["disperse whose authorization has the transfers in another order", dtx(rows, pulls([rows[1], rows[0], rows[2]])), dIntent()],
    [
      "disperse whose authorization nests a transfer under a transfer",
      dtx(rows, [inv(call(USDC, "transfer", [addr(user), addr(friend), i128(100n)]), [pull(USDC, third, 250n)]), pull(USDC, third, 250n), pull(USDC, HOLDER, 50n)]),
      dIntent(rows, { spend: 650n }),
    ],
    [
      "disperse whose authorization holds an allowance",
      dtx(rows, [...pulls(rows.slice(0, 2)), inv(call(USDC, "approve", [addr(user), addr(HOLDER), i128(50n), u32(100)]))]),
      dIntent(),
    ],
    ["disperse whose authorization spends another account's tokens", dtx(rows, [...pulls(rows.slice(0, 2)), inv(call(USDC, "transfer", [addr(third), addr(HOLDER), i128(50n)]))]), dIntent()],
    ["disperse without its authorization", tx([Operation.invokeHostFunction({ func: xdr.HostFunction.hostFunctionTypeInvokeContract(dcall(rows.map(payout))), auth: [] })]), dIntent()],
    ["disperse authorized twice", tx([invoke(dcall(rows.map(payout)), pulls(rows), [src(inv(dcall(rows.map(payout)), pulls(rows)))])]), dIntent(rows, { spend: 800n })],
    ["disperse with a second root", tx([invoke(dcall(rows.map(payout)), pulls(rows), [src(pull(USDC, friend, 5n))])]), dIntent(rows, { spend: 405n })],
    [
      "disperse with address credentials",
      tx([
        Operation.invokeHostFunction({
          func: xdr.HostFunction.hostFunctionTypeInvokeContract(dcall(rows.map(payout))),
          auth: [
            new xdr.SorobanAuthorizationEntry({
              credentials: xdr.SorobanCredentials.sorobanCredentialsAddress(
                new xdr.SorobanAddressCredentials({ address: new Address(user).toScAddress(), nonce: xdr.Int64.fromString("1"), signatureExpirationLedger: 10, signature: xdr.ScVal.scvVoid() }),
              ),
              rootInvocation: inv(dcall(rows.map(payout)), pulls(rows)),
            }),
          ],
        }),
      ]),
      dIntent(),
    ],

    // The total is within what the intent declares, in the asset it declares.
    ["disperse above the declared spend", dtx(), dIntent(rows, { spend: 399n })],
    ["disperse of an asset the intent doesn't declare", dtx(), dIntent(rows, { token: XLM })],
    // Each amount fits what the verifiers read; the total doesn't.
    ["disperse whose total is past any amount an intent can declare", dtx([[friend, 2n ** 62n], [third, 2n ** 62n]]), dIntent([[friend, 2n ** 62n], [third, 2n ** 62n]], { spend: 2n ** 63n - 1n })],
    ["disperse whose total is past any amount, of an asset the intent doesn't declare", dtx([[friend, 2n ** 62n], [third, 2n ** 62n]]), dIntent([[friend, 2n ** 62n], [third, 2n ** 62n]], { token: XLM, spend: 1n })],

    // Only the pinned Disperse, and only its one function, is judged by this rule.
    ["disperse through a contract nobody pins", tx([invoke(dcall(rows.map(payout), { contract: EVIL }), pulls(rows))]), dIntent(rows, { contract: EVIL })],
    ["disperse through another pinned contract", tx([invoke(dcall(rows.map(payout), { contract: ROUTER }), pulls(rows))]), dIntent(rows, { contract: ROUTER })],
    ["another function of the Disperse contract", tx([invoke(dcall(rows.map(payout), { fn: "transfer" }), pulls(rows))]), { ...dIntent(), calls: [{ contract: DISPERSE, fn: "transfer" }] }],
    ["disperse the intent doesn't name", dtx(), { ...dIntent(), calls: [{ contract: USDC, fn: "transfer" }] }],
    ["disperse where no Disperse is pinned", dtx(), dIntent(), { pins: unpinned }],
    ["disperse through a listed contract that isn't pinned as Disperse", dtx(), dIntent(), { pins: { ...SYNTHETIC, disperse: null } }],
    ["disperse where v2 isn't pinned ok", dtx(), dIntent(), { v1Only: true }],
  ];
  cases.push(...atTheCeiling(["disperse ok", dtx(), dIntent()], "disperse"));
  for (const [name, t, intent, extra] of cases) {
    const { v1Only, ...rest } = extra ?? {};
    vectors.push(judge({ name, tx: t, intent, user, sponsor, pins: v1Only ? { ...SYNTHETIC, v2: null } : SYNTHETIC, now: NOW, ...rest }));
  }
}

// ------------------------------------------------------------------------------------------------ limit orders
// A native offer on the Stellar DEX (orders.ts), judged against the intent's `order` field by field, its exact price
// fraction read from the envelope (TxVerifier.checkOrder). The listed classic assets travel with each vector.
{
  const EURC_SPEC = `EURC:${USDC_ASSET.getIssuer()}`;
  const EURC_ASSET = new Asset("EURC", USDC_ASSET.getIssuer());
  const LISTED = ["native", USDC_SPEC];
  const assetOf = (spec: string) => spec === "native" ? Asset.native() : spec === USDC_SPEC ? USDC_ASSET : EURC_ASSET;
  type O = { op: "manageSellOffer" | "manageBuyOffer"; selling: string; buying: string; amount: string; price: { n: number; d: number }; offerId: string };
  const offer = (o: O) => {
    const common = { selling: assetOf(o.selling), buying: assetOf(o.buying), price: o.price, offerId: o.offerId };
    const amount = (BigInt(o.amount) / 10_000_000n).toString() + "." + (BigInt(o.amount) % 10_000_000n).toString().padStart(7, "0");
    return o.op === "manageSellOffer" ? Operation.manageSellOffer({ ...common, amount }) : Operation.manageBuyOffer({ ...common, buyAmount: amount });
  };
  const oIntent = (o: O, extra: Partial<Intent> = {}): Intent => ({ kind: "limit_order", summary: "", spend: {}, ops: [o.op], order: o, ...extra });
  const SELL: O = { op: "manageSellOffer", selling: "native", buying: USDC_SPEC, amount: "100000000", price: { n: 1, d: 5 }, offerId: "0" };
  const BUY: O = { op: "manageBuyOffer", selling: USDC_SPEC, buying: "native", amount: "50000000", price: { n: 3, d: 7 }, offerId: "0" };
  const CANCEL: O = { op: "manageSellOffer", selling: USDC_SPEC, buying: EURC_SPEC, amount: "0", price: { n: 2, d: 3 }, offerId: "12345" };
  const cases: [string, Transaction, Intent][] = [
    ["limit sell order ok", tx([offer(SELL)]), oIntent(SELL)],
    ["limit buy order ok", tx([offer(BUY)]), oIntent(BUY)],
    ["cancel of an order of an unlisted asset ok", tx([offer(CANCEL)]), oIntent(CANCEL)],
    ["limit order at another price", tx([offer({ ...SELL, price: { n: 1, d: 4 } })]), oIntent(SELL)],
    ["limit order at an equal price written as another fraction", tx([offer({ ...SELL, price: { n: 2, d: 10 } })]), oIntent(SELL)],
    ["limit order of another amount", tx([offer({ ...SELL, amount: "100000001" })]), oIntent(SELL)],
    ["limit order buying another asset", tx([offer({ ...SELL, buying: EURC_SPEC })]), oIntent(SELL)],
    ["limit order of an unlisted asset", tx([offer({ ...SELL, buying: EURC_SPEC })]), oIntent({ ...SELL, buying: EURC_SPEC })],
    ["limit order changing another offer", tx([offer({ ...CANCEL, offerId: "999" })]), oIntent(CANCEL)],
    ["limit buy order the intent confirms as a sell", tx([offer({ ...SELL, op: "manageBuyOffer" })]), oIntent(SELL)],
    ["limit order beside another operation", tx([offer(SELL), offer(SELL)]), oIntent(SELL)],
    ["offer with no order in the intent", tx([offer(SELL)]), { kind: "swap", summary: "", spend: {}, ops: ["manageSellOffer"] }],
    ["new order of nothing", tx([offer({ ...SELL, amount: "0" })]), oIntent({ ...SELL, amount: "0" })],
    ["limit order selling and buying the same asset", tx([offer({ ...SELL, buying: "native" })]), oIntent({ ...SELL, buying: "native" })],
  ];
  for (const [name, t, intent] of cases) vectors.push(judge({ name, tx: t, intent, user, sponsor, pins: SYNTHETIC, now: NOW, listedClassic: LISTED }));
}

await Deno.mkdir(out, { recursive: true });
await Deno.writeTextFile(`${out}verifier.json`, JSON.stringify(vectors, null, 1) + "\n");

// ------------------------------------------------------------------------------------------------ runtime provenance
// Instance ledger entries (LedgerEntryData, as getLedgerEntries answers) and the WASM hash each counts by
// (verify.ts runtimeWasmHashOf, StellarCore RuntimeProvenance), against V2_FIXTURE's pins: an instance of a pinned v2
// runtime WASM counts only when the pinned singleton created it, and only as the contract asked for.
{
  const { launchpadV2: PAD2 } = V2_FIXTURE.contracts;
  const HASHES = V2_FIXTURE.runtimeWasmHashes;
  const pins = { launchpad: PAD2, runtimeWasmHashes: HASHES };
  const TOKEN2 = fixed(0x47);
  const slot = (name: string, val: xdr.ScVal) => new xdr.ScMapEntry({ key: xdr.ScVal.scvVec([xdr.ScVal.scvSymbol(name)]), val });
  const metadata = new xdr.ScMapEntry({
    key: xdr.ScVal.scvSymbol("METADATA"),
    val: xdr.ScVal.scvMap([new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol("decimal"), val: nativeToScVal(7, { type: "u32" }) })]),
  });
  const instance = (owner: string, wasm: string | null, storage: xdr.ScMapEntry[] | null) =>
    xdr.LedgerEntryData.contractData(
      new xdr.ContractDataEntry({
        ext: new xdr.ExtensionPoint(0),
        contract: new Address(owner).toScAddress(),
        key: xdr.ScVal.scvLedgerKeyContractInstance(),
        durability: xdr.ContractDataDurability.persistent(),
        val: xdr.ScVal.scvContractInstance(
          new xdr.ScContractInstance({
            executable: wasm ? xdr.ContractExecutable.contractExecutableWasm(Buffer.from(wasm, "hex")) : xdr.ContractExecutable.contractExecutableStellarAsset(),
            storage,
          }),
        ),
      }),
    );
  const cases: [string, xdr.LedgerEntryData, string][] = [
    ["launch token created by the pinned launchpad", instance(TOKEN2, HASHES.launchTokenV2, [metadata, slot("Launchpad", addrVal(PAD2)), slot("Locker", addrVal(fixed(0x43)))]), TOKEN2],
    ["launch token created by another launchpad", instance(TOKEN2, HASHES.launchTokenV2, [slot("Launchpad", addrVal(EVIL))]), TOKEN2],
    ["launch token naming no launchpad", instance(TOKEN2, HASHES.launchTokenV2, null), TOKEN2],
    ["launch token whose launchpad is stored under a bare symbol", instance(TOKEN2, HASHES.launchTokenV2, [new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol("Launchpad"), val: addrVal(PAD2) })]), TOKEN2],
    ["launch token naming the launchpad as its minter", instance(TOKEN2, HASHES.launchTokenV2, [slot("Minter", addrVal(PAD2))]), TOKEN2],
    ["entry of another contract than the one asked for", instance(fixed(0x4b), HASHES.launchTokenV2, [slot("Launchpad", addrVal(PAD2))]), TOKEN2],
    ["a Stellar Asset Contract", instance(USDC, null, null), USDC],
    ["v1 launch token, as read", instance(TOKEN, WASM, [slot("Launchpad", addrVal(EVIL))]), TOKEN],
    ["an unknown WASM, as read", instance(fixed(0x4b), "ee".repeat(32), null), fixed(0x4b)],
  ];
  const runtimeVectors = cases.map(([name, entry, contract]) => ({
    name,
    entry: entry.toXDR("base64"),
    contract,
    pins: { launchpadV2: PAD2, runtimeWasmHashes: HASHES, launchTokenWasmHash: WASM },
    expect: runtimeWasmHashOf(entry, contract, pins),
  }));
  await Deno.writeTextFile(`${out}runtime.json`, JSON.stringify(runtimeVectors, null, 1) + "\n");
}

// ------------------------------------------------------------------------------------------------ keys & ids
const msg = "DyorHQ Lite sign-in\nNetwork: testnet\nAddress: " + user + "\nNonce: abc\nIssued: 2026-10-11T00:00:00Z";
const sep53 = userKp.sign(Buffer.from(await sha256(SEP53_PREFIX + msg))).toString("base64");
const keys = {
  sep5: [
    { mnemonic: "illness spike retreat truth genius clock brain pass fit cave bargain toe", index: 0, address: "GDRXE2BQUC3AZNPVFSCEZ76NJ3WWL25FYFK6RGZGIEKWE4SOOHSUJUJ6", secret: "SBGWSG6BTNCKCOB3DIFBGCVMUPQFYPA2G4O34RMTB343OYPXU5DJDVMN" },
  ],
  sep53: { secret: userKp.secret(), message: msg, signature: sep53 },
  sac: [
    { asset: "native", network: "testnet", id: XLM },
    { asset: `USDC:${USDC_ASSET.getIssuer()}`, network: "testnet", id: USDC },
    { asset: "USDC:GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN", network: "mainnet", id: new Asset("USDC", "GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN").contractId("Public Global Stellar Network ; September 2015") },
  ],
};
await Deno.writeTextFile(`${out}keys.json`, JSON.stringify(keys, null, 1));

// The fee classes as the server has them (networks.ts): each role's callable functions and their class, the roles that
// exist only with v2's pins, and the class of every step kind. StellarCoreTests holds FeeClass to the same tables.
const sorted = <T>(o: Record<string, T>): Record<string, T> => Object.fromEntries(Object.entries(o).sort(([a], [b]) => (a < b ? -1 : 1)));
const classes = {
  classes: [...FEE_CLASSES],
  callClasses: sorted(Object.fromEntries(Object.entries(CALL_CLASSES).map(([role, fns]) => [role, sorted(fns)]))),
  v2OnlyRoles: [...V2_ONLY_ROLES].sort(),
  stepKinds: sorted({ ...STEP_KIND_CLASSES }),
  // The fee estimates without history (fees.ts DEFAULT_ESTIMATES), which the phone ships as StellarFeeDefaults.
  defaultEstimates: sorted(Object.fromEntries(Object.entries(DEFAULT_ESTIMATES).map(([kind, stroops]) => [kind, stroops.toString()]))),
};
await Deno.writeTextFile(`${out}classes.json`, JSON.stringify(classes, null, 1) + "\n");
console.log(`wrote ${vectors.length} verifier vectors (${vectors.filter((v) => v.expect.ok).length} ok) and key vectors to ${out}`);
