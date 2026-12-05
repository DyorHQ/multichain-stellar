// The verifier is the line between "the server built it" and "the user signs it". The shared vectors
// (ios/Packages/StellarKit/Tests/StellarCoreTests/Vectors/verifier.json, from backend/tests/vectors/gen-vectors.ts) are
// judged again here and by the Swift verifier, which must agree on each; the tests below build transactions offline
// for the rules the vectors don't reach. Contracts v2 (DESIGN-stellar-contracts-v2 §20.4): the vectors cover every
// binding of a launch, a refund, a collect and the claims, calls anyone may make, and runtime contracts by WASM hash;
// the tests below cover where v2's pins come from.
import { Account, Address, Asset, Contract, Keypair, Memo, nativeToScVal, Operation, scValToNative, StrKey, Transaction, TransactionBuilder, xdr } from "@stellar/stellar-sdk";
import { assert, assertEquals, assertGreater, assertThrows } from "jsr:@std/assert@1";
import { BUNDLED_V2, DURATION_SETS_V2, parseDeploymentV2 } from "../../supabase/functions/_shared/deployments/index.ts";
import { TESTNET, withDeployment, withDeploymentV2 } from "../../supabase/functions/_shared/networks.ts";
import {
  FeeCaps,
  Intent,
  V2PinSource,
  v2Pins,
  v2PinsOf,
  verifyFeePayer,
  VerifyContext,
  verifyTransaction,
  VerifyError,
} from "../../supabase/functions/_shared/verify.ts";

const PASS = "Test SDF Network ; September 2015";
const user = Keypair.random().publicKey();
const sponsor = Keypair.random().publicKey();
const friend = Keypair.random().publicKey();
const ROUTER = new Contract("CCJUD55AG6W5HAI5LRVNKAE5WDP5XGZBUDS5WNTIVDU7O264UZZE7BRD").contractId();
const XLM = Asset.native().contractId(PASS);
const USDC_ASSET = new Asset("USDC", "GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5");
const USDC = USDC_ASSET.contractId(PASS);
const EVIL = "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526";
const FEES: FeeCaps = { maxFee: 30_000_000n, maxInclusionPerOp: 200_000n };

const ctx = { user, sponsor, passphrase: PASS, allowedContracts: new Set([ROUTER, XLM, USDC]), feePolicy: FEES, launchTokenWasmHash: "" };

// ------------------------------------------------------------------------------------------------ shared vectors

interface Vector {
  name: string;
  envelope: string;
  intent: Intent;
  user: string;
  sponsor: string;
  allowed: string[];
  launchTokens: string[];
  launchTokenWasmHash: string;
  feePolicy: { maxFee: string; maxInclusionPerOp: string; activationMaxFee?: string; userCaps?: Record<string, { maxFee: string; maxResourceFee: string }>; userCeilings?: false };
  /** The pinned contracts by role, which decide a transaction's fee class. */
  roles: Record<string, string[]>;
  v2: (V2PinSource & { maxLaunchFeeStroops: string }) | null;
  disperse: string | null;
  runtime: Record<string, string>;
  now: number;
  step?: { feePayer: string | null; sponsorReason: string | null };
  /** The assets a changeTrust may enable (PlanBindings.enables); null binds nothing. */
  enables?: string[] | null;
  /** The classic assets a limit order may trade, by spec; absent where no order is judged. */
  listedClassic?: string[];
  expect: { ok: boolean; reason?: string; outflow?: Record<string, string>; step?: { ok: boolean; payer?: string; reason?: string } };
}

const vectors: Vector[] = JSON.parse(
  await Deno.readTextFile(new URL("../../../ios/Packages/StellarKit/Tests/StellarCoreTests/Vectors/verifier.json", import.meta.url)),
);

/** `v`'s verdict, judged with its own pins and context, or with `change` made to that context. */
function judge(v: Vector, change: Partial<VerifyContext> = {}) {
  const tx = TransactionBuilder.fromXDR(v.envelope, PASS) as Transaction;
  const vctx = {
    user: v.user,
    sponsor: v.sponsor,
    passphrase: PASS,
    allowedContracts: new Set([...v.allowed, ...v.launchTokens]),
    now: v.now,
    feePolicy: {
      maxFee: BigInt(v.feePolicy.maxFee),
      maxInclusionPerOp: BigInt(v.feePolicy.maxInclusionPerOp),
      ...(v.feePolicy.activationMaxFee ? { activationMaxFee: BigInt(v.feePolicy.activationMaxFee) } : {}),
      ...(v.feePolicy.userCaps
        ? { userCaps: Object.fromEntries(Object.entries(v.feePolicy.userCaps).map(([c, cap]) => [c, { maxFee: BigInt(cap.maxFee), maxResourceFee: BigInt(cap.maxResourceFee) }])) as any }
        : {}),
      ...(v.feePolicy.userCeilings === false ? { userCaps: null } : {}),
    },
    roles: v.roles,
    launchTokenWasmHash: v.launchTokenWasmHash,
    v2: v.v2 ? v2Pins(v.v2, BigInt(v.v2.maxLaunchFeeStroops)) : null,
    runtimeContracts: v.runtime,
    disperse: v.disperse,
    enables: v.enables ? new Set(v.enables) : null,
    launchTokens: new Set(v.launchTokens),
    ...(v.listedClassic ? { listedClassic: new Set(v.listedClassic) } : {}),
    ...change,
  };
  let verdict: Vector["expect"];
  try {
    verdict = { ok: true, outflow: verifyTransaction(tx, v.intent, vctx).outflow };
  } catch (e) {
    if (!(e instanceof VerifyError)) throw e;
    verdict = { ok: false, reason: e.message };
  }
  if (v.step) {
    try {
      verdict.step = { ok: true, payer: verifyFeePayer(tx, v.intent, v.step, vctx) };
    } catch (e) {
      if (!(e instanceof VerifyError)) throw e;
      verdict.step = { ok: false, reason: e.message };
    }
  }
  return verdict;
}

Deno.test("every shared vector gets the verdict it records", () => {
  assertGreater(vectors.length, 30);
  for (const v of vectors) assertEquals(judge(v), v.expect, v.name);
});

Deno.test("the vectors cover every case of the design's list, with the verdict it gives", () => {
  const byName = new Map(vectors.map((v) => [v.name, v.expect]));
  const fails: [string, string][] = [
    ["sponsor outside a setup or a trustline", "the sponsor appears outside an account setup or a trustline"],
    ["inclusion over the cap", "the inclusion fee is above the limit"],
    ["soroban fee over the cap", "the network fee is above the limit"],
    ["resource fee above fee", "the resource fee is out of range"],
    ["activate funds XLM", "unexpected account creation"],
    ["payment to another destination", "the destination is not the one you confirmed"],
    ["memo mismatch", "the memo is not the one you confirmed"],
    ["SAC transfer to another to", "the destination is not the one you confirmed"],
    ["soroswap to another account", "swap output goes to another account"],
    ["soroswap min below receive", "the minimum received is lower than quoted"],
    ["curve buy min_tokens_out below receive", "the minimum received is lower than quoted"],
    ["blend submit to another account", "the call acts for another account"],
    ["restore with a footprint outside the allowlist", "the restore touches data outside the allowlist"],
  ];
  for (const [name, reason] of fails) assertEquals(byName.get(name), { ok: false, reason }, name);
  for (const name of ["classic fee at the cap ok", "activate ok", "user-paid trust ok", "setup trust ok", "restore ok"]) assertEquals(byName.get(name)?.ok, true, name);
  // Who pays is read from the transaction (DESIGN-stellar-native §2.4): the user, at the fee the step declares, except
  // an account's setup and a starter swap, whose own fee is 0; a fee of 0 on any other step is refused, whatever the
  // step says, and so is a step marked as sponsored that declares a fee.
  const only = "DyorHQ pays the network fee only of an account's setup and a starter swap";
  const notZero = "the sponsored step's own network fee is not zero";
  assertEquals(byName.get("user-paid payment ok")?.step, { ok: true, payer: "user" });
  assertEquals(byName.get("user-paid contract call ok")?.step, { ok: true, payer: "user" });
  assertEquals(byName.get("setup trust ok")?.step, { ok: true, payer: "setup" });
  assertEquals(byName.get("starter swap with a fee of 0")?.step, { ok: true, payer: "starter_swap" });
  assertEquals(byName.get("a swap with a fee of 0 the server calls the user's")?.step, { ok: true, payer: "starter_swap" });
  assertEquals(byName.get("a payment with a fee of 0")?.step, { ok: false, reason: only });
  assertEquals(byName.get("a fee of 0 the server calls the user's")?.step, { ok: false, reason: only });
  // A setup trustline is exactly the sponsor's sandwich around one changeTrust: any other shape is refused.
  const shape = "a setup trustline must be the sponsor's sandwich around one changeTrust";
  for (const name of [
    "a trustline with a fee of 0 and no sponsor",
    "setup trust in the wrong order",
    "setup trust with two trustlines",
    "setup trust with no trustline",
    "setup trust with an extra operation",
    "setup trust of another asset than the intent names",
  ]) {
    assertEquals(byName.get(name)?.step, { ok: false, reason: shape }, name);
  }
  assertEquals(byName.get("sponsored step that declares a fee")?.step, { ok: false, reason: notZero });
  assertEquals(byName.get("sponsored step that declares one stroop")?.step, { ok: false, reason: notZero });
  assertEquals(byName.get("starter swap that declares a fee")?.step, { ok: false, reason: notZero });
  assertEquals(byName.get("setup trust that declares a fee")?.step, { ok: false, reason: notZero });
  assertEquals(byName.get("setup flag on a user's transaction")?.step, { ok: false, reason: notZero });
  assertEquals(byName.get("starter swap with a resource fee above the cap")?.reason, "the resource fee is out of range");
  assertEquals(byName.get("starter swap with a resource fee at the cap")?.ok, true);
  assertEquals(byName.get("sponsor creates an account in a trust")?.reason, "the sponsor account runs an unexpected operation");
  assertEquals(byName.get("trust sponsoring another account")?.reason, "unexpected sponsorship");
});

Deno.test("the vectors cover which asset a trustline may enable and its limit, with the verdict each gives", () => {
  const byName = new Map(vectors.map((v) => [v.name, v.expect]));
  const notNeeded = "the transaction enables a token this action doesn't need";
  const notMax = "a trustline's limit must be the maximum";
  const removes = "the transaction removes a trustline";
  for (const name of [
    "trust of the asset the action needs",
    "setup trust of the asset the setup needs",
    "activation under the setup's binding ok",
  ]) assertEquals(byName.get(name)?.ok, true, name);
  const fails: [string, string][] = [
    ["trust of another asset than the action needs", notNeeded],
    ["trust in an action that needs none", notNeeded],
    ["trust the intent declares but the action doesn't need", notNeeded],
    ["setup trust of an asset the setup doesn't need", notNeeded],
    ["trust of a bound and an unbound asset in one transaction", notNeeded],
    ["activation of an asset the setup doesn't need", notNeeded],
    ["activation of another asset than the setup's binding", notNeeded],
    ["trust with a limit below the maximum", notMax],
    ["trust one stroop below the maximum", notMax],
    ["trust of the bound asset below the maximum", notMax],
    ["setup trust with a limit below the maximum", notMax],
    ["trust removed", removes],
    ["trust with a negative limit", removes],
    ["removal of the bound asset's trustline", removes],
  ];
  for (const [name, reason] of fails) {
    assertEquals(byName.get(name)?.ok, false, name);
    assertEquals(byName.get(name)?.reason, reason, name);
  }
  assertEquals(byName.get("setup trust with its changeTrust outside the sandwich")?.step?.ok, false);
});

Deno.test("the vectors cover v2's bindings (§20.4), with the verdict each gives", () => {
  const byName = new Map(vectors.map((v) => [v.name, v.expect]));
  const fails: [string, string][] = [
    // The launch fee: to the launchpad, exactly the terms', at most the pinned 10 XLM.
    ["v2 launch fee to the treasury", "the launch fee goes to another address than the launchpad"],
    ["v2 launch fee to another address than the launchpad", "the launch fee goes to another address than the launchpad"],
    ["v2 launch fee other than the terms", "the launch fee is not the one in the terms"],
    ["v2 launch without its fee", "the launch fee is not the one in the terms"],
    ["v2 launch fee above the pinned bound", "the launch fee is above the limit"],
    // The terms: pinned executors, locker, token WASM and durations; never testnet-qa's failing venue.
    ["v2 launch terms with an unpinned executor", "the launch terms name a venue this app doesn't pin"],
    ["v2 launch terms with an unpinned fallback executor", "the launch terms name a venue this app doesn't pin"],
    ["v2 launch terms with the qa-exec-fail venue on the testnet pins", "the launch terms name a venue this app doesn't pin"],
    ["v2 launch terms with durations other than the pins", "the launch terms are not the ones this app pins"],
    ["v2 launch terms with another locker", "the launch terms are not the ones this app pins"],
    ["v2 launch terms with another token WASM", "the launch terms are not the ones this app pins"],
    ["v2 launch for another creator", "the call acts for another account"],
    ["v2 launch with a ticker that is not letters or digits", "the ticker is not 2 to 10 letters or digits"],
    ["v1 launch arguments on the v2 launchpad", "the call's arguments are not as expected"],
    // Refunds and claims act for the user; claims spend nothing.
    ["v2 refund for another holder", "the call acts for another account"],
    ["v2 claim rewards for another account", "the call acts for another account"],
    ["v2 claim owed for another account", "the call acts for another account"],
    ["v2 claim owed with a spend", "a claim must not spend anything"],
    ["v2 claim rewards with a spend", "a claim must not spend anything"],
    // Calls anyone may make carry none of the user's authorization.
    ["v2 graduate with your authorization", "a call anyone may make carries your authorization"],
    ["v2 claim owed with your authorization", "a call anyone may make carries your authorization"],
    ["v2 harvest with your authorization", "a call anyone may make carries your authorization"],
    // Runtime contracts only by a pinned WASM hash.
    ["v2 restore of an unknown runtime WASM's data", "the restore touches data outside the allowlist"],
    ["v2 restore of an unknown runtime WASM's code", "the restore touches data outside the allowlist"],
  ];
  for (const [name, reason] of fails) assertEquals(byName.get(name), { ok: false, reason }, name);
  const stranger = vectors.find((v) => v.name === "v2 claim rewards from an unknown runtime WASM")!;
  assertEquals(stranger.expect, { ok: false, reason: `contract ${Object.keys(stranger.runtime)[0]} is not on the allowlist` });
  for (
    const name of [
      "v2 launch create ok",
      "v2 launch create with an initial buy ok",
      "v2 refund ok",
      "v2 claim rewards ok",
      "v2 claim owed ok",
      "v2 graduate ok",
      "v2 harvest ok",
      "v2 recipient transfer ok",
      "v2 restore of a launch token's data and code ok",
    ]
  ) assertEquals(byName.get(name)?.ok, true, name);
  // The fee and the initial buy are what the launch takes; the refund's outflow is its burn.
  const XLM_SAC = Asset.native().contractId(PASS);
  assertEquals(byName.get("v2 launch create ok")?.outflow, { [XLM_SAC]: "100000000" });
  assertEquals(byName.get("v2 launch create with an initial buy ok")?.outflow, { [XLM_SAC]: "150000000" });
  assertEquals(Object.values(byName.get("v2 refund ok")!.outflow!), ["500"]);
  // Every v2 vector is judged against the testnet pins: 10 XLM, and no qa-exec-fail.
  for (const v of vectors.filter((v) => v.name.startsWith("v2 "))) {
    assertEquals(v.v2?.maxLaunchFeeStroops, "100000000", v.name);
    assertEquals(Object.keys(v.v2!.contracts).includes("qaExecFail"), false, v.name);
  }
});

Deno.test("the vectors keep the cases where a decoder or a comparison could tell the two verifiers apart", () => {
  const byName = new Map(vectors.map((v) => [v.name, v.expect]));
  const fails: [string, string][] = [
    // An authorization is of the call itself only byte for byte: a twin root is a second call.
    ["auth root that is the call in another normalization", "the transaction asks you to authorize a call other than this one"],
    ["auth root that is the call with another error code", "the transaction asks you to authorize a call other than this one"],
    // A function name is read as written.
    ["call to a function name with a byte-order mark", "call \ufefftransfer is not part of this action"],
    // A trust limit is positive.
    ["trust removed", "the transaction removes a trustline"],
    ["trust with a negative limit", "the transaction removes a trustline"],
    // A withdrawal's asset is compared with the intent's receive as written, byte for byte.
    ["blend withdrawal under a receive that names the asset in another normalization", "the withdrawal asks for another asset than the one you confirmed"],
    // Summed amounts past an i64 are out of range on both sides, never wrapped.
    ["blend withdrawal whose requests together overflow", "amount out of range"],
  ];
  for (const [name, reason] of fails) assertEquals(byName.get(name), { ok: false, reason }, name);
  assertEquals(byName.get("soroban swap with a footprint ok")?.ok, true);
});

/** The authorization tree, swap routes, minimums, what an Earn withdrawal asks Blend for and what the user typed into a
 *  v2 launch, with the verdict each gives (StellarCoreTests' testCoversTheBindingCases keeps the same list). */
const BINDING_CASES: [string, string | null][] = [
  // Only the call itself is authorized, with the user's own token spends beneath it; an allowance is never one.
  ["swap with a non-token call nested under its own authorization", "the transaction asks you to authorize a call that is not a spend of your tokens"],
  ["swap with an approve nested under its own authorization", "the transaction asks you to authorize a call that is not a spend of your tokens"],
  ["swap with a non-token call nested under a token spend", "the transaction asks you to authorize a call that is not a spend of your tokens"],
  ["swap with a nested spend of another account's tokens", "the transaction asks you to authorize a call that is not a spend of your tokens"],
  ["swap with a nested spend with extra arguments", "the transaction asks you to authorize a call that is not a spend of your tokens"],
  ["blend submit with a nested withdrawal", "the transaction asks you to authorize a call that is not a spend of your tokens"],
  ["v2 launch with a non-token call nested under its own authorization", "the transaction asks you to authorize a call that is not a spend of your tokens"],
  ["swap with a second root authorizing another call", "the transaction asks you to authorize a call other than this one"],
  ["swap with a second root transferring to the confirmed address", "the transaction asks you to authorize a call other than this one"],
  ["transfer in another root to another account", "the transaction asks you to authorize a call other than this one"],
  ["v2 curve buy with a creator-fee recipient change as a second root", "the transaction asks you to authorize a call other than this one"],
  ["v2 claim rewards with a second root", "the transaction asks you to authorize a call other than this one"],
  // Every token a route runs is listed, but for the user's own sold and bought tokens.
  ["soroswap through an unlisted middle token", "the swap route goes through a token this app doesn't list"],
  ["soroswap to an unlisted token the intent doesn't quote", "the swap route goes through a token this app doesn't list"],
  ["aquarius through an unlisted hop token", "the swap route goes through a token this app doesn't list"],
  ["soroswap through a listed middle token ok", null],
  ["soroswap to an unlisted token the intent quotes ok", null],
  ["soroswap from an unlisted token the intent spends ok", null],
  ["aquarius through listed hops ok", null],
  // A minimum above 0 wherever a trade encodes one; a path payment's intent quotes one.
  ["soroswap with no minimum", "the transaction sets no minimum received"],
  ["aquarius with no minimum", "the transaction sets no minimum received"],
  ["curve buy with no minimum", "the transaction sets no minimum received"],
  ["curve sell with no minimum", "the transaction sets no minimum received"],
  ["v2 launch initial buy with no minimum", "the transaction sets no minimum received"],
  ["path payment without a quoted minimum", "the minimum received is lower than quoted"],
  // An Earn withdrawal asks Blend for the asset the intent receives, and its requests together for at least the minimum.
  ["blend withdrawal of another asset than the intent receives", "the withdrawal asks for another asset than the one you confirmed"],
  ["blend withdrawal of the asset received beside one of another asset", "the withdrawal asks for another asset than the one you confirmed"],
  ["blend withdrawal under a receive that names the asset in another normalization", "the withdrawal asks for another asset than the one you confirmed"],
  ["blend withdrawal whose requests together overflow", "amount out of range"],
  ["blend withdrawal below the minimum the intent receives", "the minimum received is lower than quoted"],
  ["blend withdrawal of one stroop", "the minimum received is lower than quoted"],
  ["blend withdrawal of nothing", "the call's arguments are not as expected"],
  ["blend deposit under an intent that shows a receive", "the minimum received is lower than quoted"],
  ["blend withdrawal of everything, asking for more than the minimum ok", null],
  ["blend withdrawal whose requests together ask for the minimum ok", null],
  // A v2 launch's recipient is intent.to (the user when absent); its exemptions, fee and sharing the ones shown.
  ["v2 launch creator fees to a third party", "the creator fees go to another address than the one you confirmed"],
  ["v2 launch creator fees to another than the confirmed recipient", "the creator fees go to another address than the one you confirmed"],
  ["v2 launch creator fees to the user when a recipient was confirmed", "the creator fees go to another address than the one you confirmed"],
  ["v2 launch showing another recipient", "the creator fees go to another address than the one you confirmed"],
  ["v2 launch without its settings shown", "the creator fees go to another address than the one you confirmed"],
  ["v2 launch with a snipe exemption not shown", "the launch settings are not the ones shown"],
  ["v2 launch with snipe exemptions in another order", "the launch settings are not the ones shown"],
  ["v2 launch with another creator fee", "the launch settings are not the ones shown"],
  ["v2 launch with holder sharing other than shown", "the launch settings are not the ones shown"],
  ["v2 launch creator fees to the user named ok", null],
  ["v2 launch creator fees to the confirmed recipient ok", null],
  ["v2 launch with its snipe exemptions shown ok", null],
  // Once v2 is pinned, a new launch is v2's: v1's launch, which binds none of the above, is refused.
  ["v1 launch create with v2 pinned", "this generation no longer takes new launches"],
  ["launch create ok without v2 pins", null],
];

Deno.test("the vectors cover the authorization tree, swap routes, minimums and what the user typed, with the verdict each gives", () => {
  const byName = new Map(vectors.map((v) => [v.name, v.expect]));
  for (const [name, reason] of BINDING_CASES) {
    if (reason === null) assertEquals(byName.get(name)?.ok, true, name);
    else assertEquals(byName.get(name), { ok: false, reason }, name);
  }
});

// ------------------------------------------------------------------------------------------------ offline transactions

function tx(ops: xdr.Operation[], source = user, timeout = 300, memo?: Memo) {
  const b = new TransactionBuilder(new Account(source, "41"), { fee: "100", networkPassphrase: PASS, memo }).setTimeout(timeout);
  ops.forEach((o) => b.addOperation(o));
  return b.build();
}

function withFee(t: Transaction, fee: number): Transaction {
  const envelope = t.toEnvelope();
  envelope.v1().tx().fee(fee);
  return new Transaction(envelope, PASS);
}

function call(contract: string, fn: string, args: xdr.ScVal[]): xdr.InvokeContractArgs {
  return new xdr.InvokeContractArgs({ contractAddress: new Address(contract).toScAddress(), functionName: fn, args });
}

function inv(c: xdr.InvokeContractArgs, subs: xdr.SorobanAuthorizedInvocation[] = []): xdr.SorobanAuthorizedInvocation {
  return new xdr.SorobanAuthorizedInvocation({ function: xdr.SorobanAuthorizedFunction.sorobanAuthorizedFunctionTypeContractFn(c), subInvocations: subs });
}

function sourceAuth(root: xdr.SorobanAuthorizedInvocation): xdr.SorobanAuthorizationEntry {
  return new xdr.SorobanAuthorizationEntry({ credentials: xdr.SorobanCredentials.sorobanCredentialsSourceAccount(), rootInvocation: root });
}

const i128 = (n: bigint) => nativeToScVal(n, { type: "i128" });
const addr = (a: string) => new Address(a).toScVal();

function swapOp(amount: bigint, authAmount: bigint, contract = ROUTER, creds?: xdr.SorobanCredentials) {
  const c = call(contract, "swap_exact_tokens_for_tokens", [i128(amount), i128(1n), xdr.ScVal.scvVec([addr(XLM), addr(USDC)]), addr(user), nativeToScVal(9n, { type: "u64" })]);
  const transfer = call(XLM, "transfer", [addr(user), addr(contract), i128(authAmount)]);
  const entry = creds
    ? new xdr.SorobanAuthorizationEntry({ credentials: creds, rootInvocation: inv(c, [inv(transfer)]) })
    : sourceAuth(inv(c, [inv(transfer)]));
  return Operation.invokeHostFunction({ func: xdr.HostFunction.hostFunctionTypeInvokeContract(c), auth: [entry] });
}

const swapIntent = (spend: bigint): Intent => ({
  kind: "swap",
  summary: "",
  spend: { [XLM]: spend.toString() },
  receive: { [USDC]: "1" },
  calls: [{ contract: ROUTER, fn: "swap_exact_tokens_for_tokens" }],
});

Deno.test("accepts a Soroban swap whose authorized outflow matches the intent", () => {
  const r = verifyTransaction(tx([swapOp(100n, 100n)]), swapIntent(100n), ctx);
  assertEquals(r.outflow[XLM], "100");
});

Deno.test("rejects when the auth tree spends more than declared", () => {
  assertThrows(() => verifyTransaction(tx([swapOp(100n, 101n)]), swapIntent(100n), ctx), VerifyError, "spends more");
});

Deno.test("rejects a contract that isn't pinned", () => {
  const intent: Intent = { ...swapIntent(100n), calls: [{ contract: EVIL, fn: "swap_exact_tokens_for_tokens" }] };
  assertThrows(() => verifyTransaction(tx([swapOp(100n, 100n, EVIL)]), intent, ctx), VerifyError, "allowlist");
});

Deno.test("rejects a function the intent doesn't name", () => {
  const intent: Intent = { ...swapIntent(100n), calls: [{ contract: ROUTER, fn: "add_liquidity" }] };
  assertThrows(() => verifyTransaction(tx([swapOp(100n, 100n)]), intent, ctx), VerifyError, "not part of this action");
});

Deno.test("rejects auth that needs another address's signature", () => {
  const creds = xdr.SorobanCredentials.sorobanCredentialsAddress(
    new xdr.SorobanAddressCredentials({ address: new Address(user).toScAddress(), nonce: xdr.Int64.fromString("1"), signatureExpirationLedger: 10, signature: xdr.ScVal.scvVoid() }),
  );
  assertThrows(() => verifyTransaction(tx([swapOp(100n, 100n, ROUTER, creds)]), swapIntent(100n), ctx), VerifyError, "another address");
});

Deno.test("rejects an undeclared asset in the auth tree", () => {
  assertThrows(() => verifyTransaction(tx([swapOp(100n, 100n)]), { ...swapIntent(100n), spend: { [USDC]: "100" } }, ctx), VerifyError, "doesn't declare");
});

Deno.test("rejects a transaction from another account", () => {
  assertThrows(() => verifyTransaction(tx([swapOp(1n, 1n)], Keypair.random().publicKey()), swapIntent(1n), ctx), VerifyError, "not from your account");
});

Deno.test("rejects long-lived transactions", () => {
  assertThrows(() => verifyTransaction(tx([swapOp(1n, 1n)], user, 7_200), swapIntent(1n), ctx), VerifyError, "short expiry");
  assertThrows(() => verifyTransaction(tx([swapOp(1n, 1n)], user, 0), swapIntent(1n), ctx), VerifyError, "short expiry");
});

Deno.test("rejects SetOptions, AccountMerge and friends", () => {
  const intent: Intent = { kind: "payment", summary: "", spend: {}, ops: ["payment"] };
  assertThrows(() => verifyTransaction(tx([Operation.setOptions({ masterWeight: 0 })]), intent, ctx), VerifyError, "not part of this action");
  assertThrows(() => verifyTransaction(tx([Operation.accountMerge({ destination: sponsor })]), { ...intent, ops: ["accountMerge"] }, ctx), VerifyError, "not allowed");
});

Deno.test("classic payment: amount cap, op source and the confirmed destination", () => {
  const pay = (amount: string, source?: string, destination = friend) => Operation.payment({ destination, asset: Asset.native(), amount, source });
  const intent: Intent = { kind: "payment", summary: "", spend: { [XLM]: "50000000" }, ops: ["payment"], to: friend };
  verifyTransaction(tx([pay("5")]), intent, ctx);
  assertThrows(() => verifyTransaction(tx([pay("5.0000001")]), intent, ctx), VerifyError, "spends more");
  assertThrows(() => verifyTransaction(tx([pay("1", Keypair.random().publicKey())]), intent, ctx), VerifyError, "third account");
  assertThrows(() => verifyTransaction(tx([pay("1", undefined, sponsor)]), intent, ctx), VerifyError, "not the one you confirmed");
});

Deno.test("path payment must pay the user at least the quoted minimum", () => {
  const op = (destination: string, destMin: string) =>
    Operation.pathPaymentStrictSend({ sendAsset: Asset.native(), sendAmount: "10", destination, destAsset: USDC_ASSET, destMin, path: [] });
  const intent: Intent = { kind: "swap", summary: "", spend: { [XLM]: "100000000" }, receive: { [USDC]: "9000000" }, ops: ["pathPaymentStrictSend"] };
  verifyTransaction(tx([op(user, "0.9")]), intent, ctx);
  assertThrows(() => verifyTransaction(tx([op(user, "0.8")]), intent, ctx), VerifyError, "minimum received");
  assertThrows(() => verifyTransaction(tx([op(sponsor, "0.9")]), intent, ctx), VerifyError, "another account");
});

Deno.test("the sponsor appears only in an activation and a trustline: it begins sponsorship, and in an activation creates the account", () => {
  const ops = (asset: Asset) => [
    Operation.beginSponsoringFutureReserves({ sponsoredId: user, source: sponsor }),
    Operation.changeTrust({ asset, source: user }),
    Operation.endSponsoringFutureReserves({ source: user }),
  ];
  const trust = [`USDC:${USDC_ASSET.getIssuer()}`];
  const intent: Intent = { kind: "activate", summary: "", spend: {}, ops: ["beginSponsoringFutureReserves", "changeTrust", "endSponsoringFutureReserves"], trust };
  verifyTransaction(tx(ops(USDC_ASSET)), intent, ctx);
  // A trustline DyorHQ sponsors (DESIGN-stellar-native §2.3): the same sandwich, in the user's own transaction.
  verifyTransaction(tx(ops(USDC_ASSET)), { ...intent, kind: "trust" }, ctx);
  assertThrows(() => verifyTransaction(tx(ops(USDC_ASSET)), { ...intent, kind: "swap" }, ctx), VerifyError, "the sponsor appears outside an account setup or a trustline");
  const creates = [Operation.beginSponsoringFutureReserves({ sponsoredId: user, source: sponsor }), Operation.createAccount({ destination: user, startingBalance: "0", source: sponsor }), Operation.endSponsoringFutureReserves({ source: user })];
  assertThrows(() => verifyTransaction(tx(creates), { ...intent, kind: "trust", ops: ["beginSponsoringFutureReserves", "createAccount", "endSponsoringFutureReserves"] }, ctx), VerifyError, "sponsor account runs");
  assertThrows(() => verifyTransaction(tx(ops(new Asset("EVIL", sponsor))), intent, ctx), VerifyError, "unexpected trustline");
  const sneaky = [...ops(USDC_ASSET), Operation.payment({ destination: user, asset: Asset.native(), amount: "1", source: sponsor })];
  assertThrows(() => verifyTransaction(tx(sneaky), { ...intent, ops: [...intent.ops!, "payment"] }, ctx), VerifyError, "sponsor account runs");
  // A plain trustline, at the user's own cost, still verifies.
  verifyTransaction(tx([Operation.changeTrust({ asset: USDC_ASSET })]), { ...intent, kind: "trust", ops: ["changeTrust"] }, ctx);
});

Deno.test("the app signs no allowance: a token's approve is refused, whatever its spender or declared spend", () => {
  const pinned = { ...ctx, roles: { token: [USDC, XLM], soroswapRouter: [ROUTER] } };
  const c = call(USDC, "approve", [addr(user), addr(ROUTER), i128(500n), nativeToScVal(100, { type: "u32" })]);
  const approve = Operation.invokeHostFunction({ func: xdr.HostFunction.hostFunctionTypeInvokeContract(c), auth: [sourceAuth(inv(c))] });
  const intent: Intent = { kind: "approve", summary: "", spend: { [USDC]: "500" }, calls: [{ contract: USDC, fn: "approve" }] };
  assertThrows(() => verifyTransaction(tx([approve]), intent, pinned), VerifyError, "function approve is not on the allowlist");
});

Deno.test("fee caps: the network's policy applies when the context names none", () => {
  const pay = Operation.payment({ destination: friend, asset: Asset.native(), amount: "1" });
  const intent: Intent = { kind: "payment", summary: "", spend: { [XLM]: "10000000" }, ops: ["payment"], to: friend };
  const { feePolicy: _caps, ...envCtx } = ctx;
  // Testnet has no user fee ceilings (networks.ts): a user's payment bidding far above mainnet's inclusion cap passes.
  verifyTransaction(withFee(tx([pay]), 10_001), intent, envCtx);
  verifyTransaction(withFee(tx([pay]), 50_000_000), intent, envCtx);
  // Held to mainnet's (LITE_FEE_CEILINGS), its maxInclusionPerOp is 0.001 XLM, under the classic ceiling of 0.002 XLM.
  Deno.env.set("LITE_FEE_CEILINGS", "mainnet");
  try {
    verifyTransaction(withFee(tx([pay]), 10_000), intent, envCtx);
    assertThrows(() => verifyTransaction(withFee(tx([pay]), 10_001), intent, envCtx), VerifyError, "inclusion fee is above the limit");
  } finally {
    Deno.env.delete("LITE_FEE_CEILINGS");
  }
  const tight = { ...ctx, feePolicy: { ...FEES, maxFee: 150n } };
  assertThrows(() => verifyTransaction(withFee(tx([pay]), 151), intent, tight), VerifyError, "network fee is above the limit");
});

Deno.test("memo: the one the user confirmed, or none", () => {
  const pay = Operation.payment({ destination: friend, asset: Asset.native(), amount: "1" });
  const intent: Intent = { kind: "payment", summary: "", spend: { [XLM]: "10000000" }, ops: ["payment"], to: friend };
  verifyTransaction(tx([pay], user, 300, Memo.text("12345")), { ...intent, memo: { type: "text", value: "12345" } }, ctx);
  verifyTransaction(tx([pay], user, 300, Memo.id("12345")), { ...intent, memo: { type: "id", value: "12345" } }, ctx);
  assertThrows(() => verifyTransaction(tx([pay], user, 300, Memo.text("12345")), intent, ctx), VerifyError, "memo");
  assertThrows(() => verifyTransaction(tx([pay]), { ...intent, memo: { type: "text", value: "12345" } }, ctx), VerifyError, "memo");
  assertThrows(() => verifyTransaction(tx([pay], user, 300, Memo.id("12345")), { ...intent, memo: { type: "id", value: "012345" } }, ctx), VerifyError, "memo");
});

Deno.test("who pays: setup only from the sponsor in an activation or its trustline; DyorHQ for a starter swap's fee of 0; the user otherwise", () => {
  const pay = Operation.payment({ destination: friend, asset: Asset.native(), amount: "1" });
  const intent: Intent = { kind: "swap", summary: "", spend: {}, ops: ["payment"], to: friend };
  const sponsored = { feePayer: "sponsor", sponsorReason: "starter_swap" };
  assertEquals(verifyFeePayer(withFee(tx([pay]), 0), intent, sponsored, ctx), "starter_swap");
  // Read from the transaction, not from the step's word.
  assertEquals(verifyFeePayer(withFee(tx([pay]), 0), intent, { feePayer: "user" }, ctx), "starter_swap");
  assertEquals(verifyFeePayer(withFee(tx([pay]), 0), intent, {}, ctx), "starter_swap");
  // A fee of 0 on anything but a setup trustline or a starter swap: DyorHQ pays for nothing else.
  assertThrows(() => verifyFeePayer(withFee(tx([pay]), 0), { ...intent, kind: "payment" }, sponsored, ctx), VerifyError, "only of an account's setup and a starter swap");
  for (const fee of [1, 100, 1_000_000]) {
    assertThrows(() => verifyFeePayer(withFee(tx([pay]), fee), intent, sponsored, ctx), VerifyError, "the sponsored step's own network fee is not zero");
  }
  assertEquals(verifyFeePayer(tx([pay]), intent, { feePayer: "user" }, ctx), "user");
  assertThrows(() => verifyFeePayer(tx([pay]), { ...intent, kind: "activate" }, { feePayer: "sponsor", sponsorReason: "setup" }, ctx), VerifyError, "not zero");
  assertEquals(verifyFeePayer(tx([pay], sponsor), { ...intent, kind: "activate" }, {}, ctx), "setup");
  assert(vectors.some((v) => v.step));
});

// ------------------------------------------------------------------------------------------------ v2's pins

const fixed = (n: number) => StrKey.encodeContract(Buffer.alloc(32, n));

/** A v2 deployment file as deploy-contracts-v2.ts's deploymentRecord() writes it. */
function v2File(deployment: "testnet" | "testnet-qa"): Record<string, unknown> {
  const qa = deployment === "testnet-qa";
  const set = qa ? "testnet-qa" : "production";
  const hash = (n: number) => n.toString(16).padStart(2, "0").repeat(32);
  return {
    network: "testnet",
    deployment,
    name: `${deployment}-v2`,
    generation: 1,
    deployer: Keypair.fromRawEd25519Seed(Buffer.alloc(32, 11)).publicKey(),
    contracts: {
      launchpadV2: fixed(0x41),
      lpLocker: fixed(0x43),
      execSoroswap: fixed(0x44),
      ...(qa ? { qaExecFail: fixed(0x46) } : {}),
    },
    wasmHashes: {
      launchpadV2: hash(1),
      launchTokenV2: hash(2),
      execSoroswap: hash(3),
      lpLocker: hash(4),
      ...(qa ? { qaExecFail: hash(9) } : {}),
    },
    venues: [{ id: 0, kind: "Soroswap", executor: fixed(0x44), feeFraction: 0, enabled: true }, ...(qa ? [{ id: 1, kind: "QaFail", executor: fixed(0x46), feeFraction: 0, enabled: true }] : [])],
    quotes: {},
    aquarius: { enabled: false, reason: "--aquarius off" },
    durations: { set, ...DURATION_SETS_V2[set] },
    ttl: { threshold: 120_960, extend_to: 518_400 },
    deployLedger: 1_000,
    deployedAt: "2026-10-15T00:00:00.000Z",
  };
}

Deno.test("v2's pins come from the deployment: its own executors (qa-exec-fail on testnet-qa only), its durations and the 10 XLM bound", () => {
  const testnet = v2PinsOf(withDeploymentV2(TESTNET, parseDeploymentV2("testnet-v2", v2File("testnet"))))!;
  assertEquals([testnet.launchpad, testnet.locker], [fixed(0x41), fixed(0x43)]);
  assertEquals(testnet.executors, [fixed(0x44)]);
  assertEquals(testnet.durations, { launch: DURATION_SETS_V2.production.launch });
  assertEquals(testnet.maxLaunchFeeStroops, 100_000_000n);
  // testnet-qa's API builds launches on its failing venue (CT-18's e2e); the app's pins never name it (finding F4).
  const qaDeployment = parseDeploymentV2("testnet-qa-v2", v2File("testnet-qa"));
  const qaNet = withDeploymentV2(TESTNET, qaDeployment);
  const qa = v2PinsOf(qaNet)!;
  assertEquals(qa.executors, [fixed(0x44), fixed(0x46)]);
  assertEquals(qa.durations.launch, DURATION_SETS_V2["testnet-qa"].launch);
  // The shared vector's failing venue is testnet-qa's as its deployment lists it: its id, kind QaFail (3) and executor.
  const qaVenue = qaDeployment.venues.find((v) => v.kind === "QaFail")!;
  const qaLaunch = vectors.find((v) => v.name === "v2 launch terms with the qa-exec-fail venue on the testnet pins")!;
  const launch = (TransactionBuilder.fromXDR(qaLaunch.envelope, PASS) as Transaction).operations[0] as Operation.InvokeHostFunction;
  const [, launchParams, launchTerms] = launch.func.invokeContract().args().map((a) => scValToNative(a));
  assertEquals(launchParams.venue, qaVenue.id);
  assertEquals([launchTerms.venue.id, launchTerms.venue.kind, launchTerms.venue.executor], [qaVenue.id, 3, qaVenue.executor]);
  // A network whose v2 deployment is taken away has no v2 pins.
  assertEquals(v2PinsOf(withDeploymentV2(qaNet, null)), null);
});

Deno.test("testnet's v2 pins are the owner's deployment (deployments/testnet-v2.json): its singletons, runtime WASMs, production durations and the 10 XLM bound", () => {
  const file = JSON.parse(Deno.readTextFileSync(new URL("../../supabase/functions/_shared/deployments/testnet-v2.json", import.meta.url)));
  assertEquals(BUNDLED_V2["testnet-v2"], file, "the functions serve the owner's file");
  const pins = v2PinsOf(withDeployment(TESTNET, "testnet"))!;
  assertEquals([pins.launchpad, pins.locker], [
    "CAEEBNR6DDXCRCHBDUGPG5AWND5L2PHHEK4A77PDPHR4MTS5XVFRTMPS",
    "CDIZ4NTKKCEETUL6RUPHCI35IRHAB7RKB5EOZFGHN7ZFPBXPCNCCWDMP",
  ]);
  // Soroswap only (O7): the one executor a launch's terms may name.
  assertEquals(pins.executors, ["CA7RDHGNXATQNQSIPA5P7U36NY33OPMLWICI4FFWXPYXZIWTAEBHV5BF"]);
  assertEquals(pins.runtimeWasmHashes, {
    launchTokenV2: "f09bc5743aaf94626d04f5831759abf7ed9d03fa42f3ac791b7d9d747a256707",
  });
  assertEquals(pins.durations, { launch: DURATION_SETS_V2.production.launch });
  assertEquals(pins.maxLaunchFeeStroops, 100_000_000n);
  // The phone pins the same (PinnedContracts+Testnet.swift, StellarCoreTests checks it there).
  const swift = Deno.readTextFileSync(new URL("../../../ios/Packages/StellarKit/Sources/StellarCore/Network/PinnedContracts+Testnet.swift", import.meta.url));
  for (const id of [pins.launchpad, pins.locker, ...Object.values(pins.runtimeWasmHashes)]) assert(swift.includes(`"${id}"`), id);
});

Deno.test("without v2's pins v2's contracts are no call target, and a runtime contract's hash allows nothing", () => {
  const byName = new Map(vectors.map((v) => [v.name, v]));
  // launchpad-v2 is called only as launchpad-v2: without v2's pins, no rule takes its functions.
  assertEquals(judge(byName.get("v2 launch create ok")!, { v2: null }), { ok: false, reason: "function launch is not on the allowlist" });
  const rewards = byName.get("v2 claim rewards ok")!;
  assertEquals(judge(rewards, { v2: null }), { ok: false, reason: `contract ${Object.keys(rewards.runtime)[0]} is not on the allowlist` });
});

Deno.test("the server's launch tokens (plans.ts allowlists the ones the indexer saw the launchpads create) take the same rules", () => {
  const rewards = vectors.find((v) => v.name === "v2 claim rewards ok")!;
  const token = Object.keys(rewards.runtime)[0];
  // The server's own check names no verified tokens: an allowed contract no role pins is a launch token of either
  // generation.
  assertEquals(judge(rewards, { runtimeContracts: {}, allowedContracts: new Set([...rewards.allowed, token]), launchTokens: undefined }), { ok: true, outflow: {} });
  const other = vectors.find((v) => v.name === "v2 claim rewards for another account")!;
  assertEquals(judge(other, { runtimeContracts: {}, allowedContracts: new Set([...other.allowed, token]), launchTokens: undefined }), {
    ok: false,
    reason: "the call acts for another account",
  });
});
