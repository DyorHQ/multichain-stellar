// Hybrid fees on the server (docs/DESIGN-stellar-parity.md §4, §12.5): the inclusion bid's clamp and the resource-fee
// margin; prepare() on a simulation recorded from testnet, whose headroom must reach the transaction a step declares;
// minBalance and spendable from Horizon's accounts (a Friendbot one, a sponsored mainnet one, offers' selling
// liabilities, an account that sponsors others); assertAffordable's order and codes; the estimates' history, defaults
// and cap; feeCeiling; the add-funds card; starterSwapEligibility's truth table; a starter swap's SDEX fallback, taken
// only when it qualifies; and the submit path: a fee above the cap is 422 fee_too_high when a step is built and when it
// is sent, a user-paid step is sent as signed and logged as the user's, and an activation reserves its sponsorship,
// releases it when RPC refused the transaction and keeps it when RPC didn't confirm it.
import { Account, Address, Asset, Contract, FeeBumpTransaction, Keypair, nativeToScVal, Operation, SorobanDataBuilder, Transaction, TransactionBuilder, xdr } from "@stellar/stellar-sdk";
import { assert, assertEquals, assertFalse, assertRejects, assertThrows } from "jsr:@std/assert@1";
import { fakeSql, OTHER, setTestEnv, SPONSOR, USER, XLM_SAC } from "../fixtures/routes/harness.ts";

setTestEnv();
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const fees = await import("../../supabase/functions/_shared/fees.ts");
const { classicBalances, invoke, sorobanDataOf, sv, withInclusionBid, withResourceMargin } = await import("../../supabase/functions/_shared/stellar.ts");
const { ApiError, clientIp } = await import("../../supabase/functions/_shared/http.ts");
const { buildStep, createPlan, registerBuilder, submitStep, uniqueStepIds } = await import("../../supabase/functions/_shared/plans.ts");
const { refusalError, settleSponsorship } = await import("../../supabase/functions/_shared/sponsor.ts");
// The send's and the swaps' builders, which register themselves.
await import("../../supabase/functions/_shared/account.ts");
const { starterFallback } = await import("../../supabase/functions/_shared/swap.ts");
const { CALL_CLASSES, MAINNET, TESTNET, STEP_KIND_CLASSES, feeClassOfKind } = await import("../../supabase/functions/_shared/networks.ts");
type StarterInput = import("../../supabase/functions/_shared/fees.ts").StarterInput;

const PASS = TESTNET.passphrase;
/** Testnet's policy with mainnet's user fee ceilings: what the ceiling tests run under (`withCeilings`), since testnet
 *  itself has none. */
const POLICY = { ...TESTNET.feePolicy, userCaps: MAINNET.feePolicy.userCaps!, planMaxFee: MAINNET.feePolicy.planMaxFee! };
/** Runs `test` with user-paid steps held to mainnet's fee ceilings on testnet (LITE_FEE_CEILINGS), the path mainnet
 *  takes; env vars are the process's, so it is set for this test only. */
function withCeilings(test: () => Promise<void> | void): () => Promise<void> {
  return async () => {
    Deno.env.set("LITE_FEE_CEILINGS", "mainnet");
    try {
      await test();
    } finally {
      Deno.env.delete("LITE_FEE_CEILINGS");
    }
  };
}
const ONE = 10_000_000n;
const USDC = TESTNET.assets.find((a) => a.id === "USDC")!;

// ------------------------------------------------------------------------------------------------ the network

/** Horizon accounts by address; RPC answers by method. Anything else is offline. */
const horizonAccounts = new Map<string, Record<string, unknown>>();
let rpc: (method: string, params: any) => unknown = () => {
  throw new Error("offline");
};

globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
  const req = input instanceof Request ? input : new Request(String(input), init);
  const url = new URL(req.url);
  if (url.host === "horizon-testnet.stellar.org" && url.pathname.startsWith("/accounts/")) {
    const a = horizonAccounts.get(url.pathname.split("/")[2]);
    return a ? Response.json(a) : Response.json({ title: "Resource Missing", status: 404 }, { status: 404 });
  }
  if (url.host === "horizon-testnet.stellar.org" && url.pathname === "/ledgers") {
    return Response.json({ _embedded: { records: [{ sequence: 5_200_000, base_reserve_in_stroops: 5_000_000, base_fee_in_stroops: 100 }] }, _links: {} });
  }
  if (url.host === "soroban-testnet.stellar.org") {
    const body = await req.json();
    try {
      return Response.json({ jsonrpc: "2.0", id: body.id, result: rpc(body.method, body.params) });
    } catch (err) {
      return Response.json({ jsonrpc: "2.0", id: body.id, error: { code: -32000, message: String((err as Error).message) } });
    }
  }
  return new Response("offline: unit tests make no network calls", { status: 503 });
}) as typeof fetch;

/** Horizon's account record, with the native balance and any trustlines. */
function horizonAccount(address: string, o: { xlm: string; selling?: string; subentries?: number; sponsoring?: number; sponsored?: number; lines?: Record<string, unknown>[] }) {
  return {
    id: address,
    account_id: address,
    sequence: "22096910953218048",
    subentry_count: o.subentries ?? 0,
    num_sponsoring: o.sponsoring ?? 0,
    num_sponsored: o.sponsored ?? 0,
    thresholds: { low_threshold: 0, med_threshold: 0, high_threshold: 0 },
    flags: { auth_required: false, auth_revocable: false, auth_immutable: false, auth_clawback_enabled: false },
    signers: [{ weight: 1, key: address, type: "ed25519_public_key" }],
    data: {},
    balances: [
      ...(o.lines ?? []),
      { balance: o.xlm, buying_liabilities: "0.0000000", selling_liabilities: o.selling ?? "0.0000000", asset_type: "native" },
    ],
  };
}

/** RPC's getLedgerEntries answer for an account entry at `seq`. */
function accountEntry(address: string, seq: bigint) {
  const key = xdr.LedgerKey.account(new xdr.LedgerKeyAccount({ accountId: Keypair.fromPublicKey(address).xdrAccountId() }));
  const val = xdr.LedgerEntryData.account(
    new xdr.AccountEntry({
      accountId: Keypair.fromPublicKey(address).xdrAccountId(),
      balance: xdr.Int64.fromString("100000000000"),
      seqNum: xdr.Int64.fromString(seq.toString()),
      numSubEntries: 0,
      inflationDest: null,
      flags: 0,
      homeDomain: "",
      thresholds: Buffer.from([1, 0, 0, 0]),
      signers: [],
      ext: new xdr.AccountEntryExt(0),
    }),
  );
  return { entries: [{ key: key.toXDR("base64"), xdr: val.toXDR("base64"), lastModifiedLedgerSeq: 1 }], latestLedger: 5_200_000 };
}

function position(address: string) {
  return classicBalances(address).then((a) => fees.positionOf(a, 5_000_000n)!);
}

// ------------------------------------------------------------------------------------------------ pure parts

Deno.test("the inclusion bid: getFeeStats' p90, at least 100, never capped here (a surge is refused when built); none when unsaid", () => {
  assertEquals([fees.inclusionBid("100"), fees.inclusionBid("150"), fees.inclusionBid("50")], [100n, 150n, 100n]);
  assertEquals([fees.inclusionBid("100001"), fees.inclusionBid("99999999")], [100_001n, 99_999_999n]);
  assertEquals([fees.inclusionBid(undefined), fees.inclusionBid("1e5"), fees.inclusionBid(150)], [null, null, null]);
});

Deno.test("a failed fee read keeps the last bids read; with none ever read, nothing is built (502 rpc_unavailable), never a guessed bid", async () => {
  fees.resetInclusionFees();
  rpc = () => {
    throw new Error("RPC down");
  };
  const e = await assertRejects(() => fees.inclusionFee("soroban"), ApiError);
  assertEquals([e.status, e.code], [502, "rpc_unavailable"]);
  rpc = (method) => {
    if (method === "getFeeStats") return { sorobanInclusionFee: { p90: "4200" }, inclusionFee: { p90: "300" }, latestLedger: 1 };
    throw new Error(`unexpected RPC ${method}`);
  };
  assertEquals([await fees.inclusionFee("soroban"), await fees.inclusionFee("classic")], [4_200n, 300n]);
  fees.resetInclusionFees();
  rpc = (method) => {
    if (method === "getFeeStats") return { sorobanInclusionFee: { p90: "4200" }, inclusionFee: { p90: "300" }, latestLedger: 1 };
    throw new Error(`unexpected RPC ${method}`);
  };
  await fees.inclusionFee("soroban");
  rpc = () => {
    throw new Error("RPC down");
  };
  const realNow = Date.now;
  Date.now = () => realNow() + 60_000;
  try {
    assertEquals(await fees.inclusionFee("soroban"), 4_200n, "the last bid read, a minute on");
  } finally {
    Date.now = realNow;
    fees.resetInclusionFees();
  }
});

Deno.test("the resource fee: the simulation's minimum × 1.15 + 50,000, rounded up", () => {
  assertEquals([withResourceMargin(0n), withResourceMargin(1_000n), withResourceMargin(123n), withResourceMargin(1_000_000n)], [50_000n, 51_150n, 50_142n, 1_200_000n]);
});

// ------------------------------------------------------------------------------------------------ resource headroom

/** Testnet's Friendbot account. */
const FRIENDBOT = "GAIH3ULLFQ4DGSECF2AR555KZ4KNDGEKN4AFI4SU2M7B43MGK3QJZNSR";
const ROUTER = TESTNET.contracts.soroswapRouter;

/** Testnet RPC's answer to simulateTransaction, recorded on 2026-10-15 at ledger 5,201,333, for a 1 XLM transfer
 *  through the XLM SAC from testnet's Friendbot account to the Soroswap router: the call the send builder makes for
 *  XLM sent to a contract. The router's XLM balance was archived, so the answer also restores it (the transaction
 *  data's list of archived entries), and its minimum resource fee pays that rent. */
const RECORDED_TRANSFER = {
  transactionData:
    "AAAAAQAAAAEAAAABAAAAAQAAAAYAAAAB15KLcsJwPM/q9+uf9O9NUEpVqLl5/JtFDqLIQrTRzmEAAAAUAAAAAQAAAAIAAAAAAAAAABB90WssODNIgi6BHveqzxTRmIpvAFRyVNM+Hm2GVuCcAAAABgAAAAHXkotywnA8z+r365/0701QSlWouXn8m0UOoshCtNHOYQAAABAAAAABAAAAAgAAAA8AAAAHQmFsYW5jZQAAAAASAAAAAZNB96A3rdOBHVxq1QCdsN/bmyGg5ds2aKjp92vcpnJPAAAAAQAEFeUAAAFwAAABcAAAAAAAC1br",
  events: [
    "AAAAAQAAAAAAAAAAAAAAAgAAAAAAAAADAAAADwAAAAdmbl9jYWxsAAAAAA0AAAAg15KLcsJwPM/q9+uf9O9NUEpVqLl5/JtFDqLIQrTRzmEAAAAPAAAACHRyYW5zZmVyAAAAEAAAAAEAAAADAAAAEgAAAAAAAAAAEH3Rayw4M0iCLoEe96rPFNGYim8AVHJU0z4ebYZW4JwAAAASAAAAAZNB96A3rdOBHVxq1QCdsN/bmyGg5ds2aKjp92vcpnJPAAAACgAAAAAAAAAAAAAAAACYloA=",
    "AAAAAQAAAAAAAAAB15KLcsJwPM/q9+uf9O9NUEpVqLl5/JtFDqLIQrTRzmEAAAABAAAAAAAAAAQAAAAPAAAACHRyYW5zZmVyAAAAEgAAAAAAAAAAEH3Rayw4M0iCLoEe96rPFNGYim8AVHJU0z4ebYZW4JwAAAASAAAAAZNB96A3rdOBHVxq1QCdsN/bmyGg5ds2aKjp92vcpnJPAAAADgAAAAZuYXRpdmUAAAAAAAoAAAAAAAAAAAAAAAAAmJaA",
    "AAAAAQAAAAAAAAAB15KLcsJwPM/q9+uf9O9NUEpVqLl5/JtFDqLIQrTRzmEAAAACAAAAAAAAAAIAAAAPAAAACWZuX3JldHVybgAAAAAAAA8AAAAIdHJhbnNmZXIAAAAB",
  ],
  minResourceFee: "743147",
  results: [
    {
      auth: [
        "AAAAAAAAAAAAAAAB15KLcsJwPM/q9+uf9O9NUEpVqLl5/JtFDqLIQrTRzmEAAAAIdHJhbnNmZXIAAAADAAAAEgAAAAAAAAAAEH3Rayw4M0iCLoEe96rPFNGYim8AVHJU0z4ebYZW4JwAAAASAAAAAZNB96A3rdOBHVxq1QCdsN/bmyGg5ds2aKjp92vcpnJPAAAACgAAAAAAAAAAAAAAAACYloAAAAAA",
      ],
      xdr: "AAAAAQ==",
    },
  ],
  stateChanges: [
    {
      type: "updated",
      key: "AAAAAAAAAAAQfdFrLDgzSIIugR73qs8U0ZiKbwBUclTTPh5thlbgnA==",
      before:
        "AE9dswAAAAAAAAAAEH3Rayw4M0iCLoEe96rPFNGYim8AVHJU0z4ebYZW4JwBIyuRcnOkBAAAAKIAAAHCAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAACAAAAAAAAAAAAAAAAAAAAAwAAAAAATOeHAAAAAGrD50YAAAAA",
      after:
        "AAAAAAAAAAAAAAAAEH3Rayw4M0iCLoEe96rPFNGYim8AVHJU0z4ebYZW4JwBIyuRcdsNhAAAAKIAAAHCAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAACAAAAAAAAAAAAAAAAAAAAAwAAAAAATOeHAAAAAGrD50YAAAAA",
    },
    {
      type: "created",
      key: "AAAABgAAAAHXkotywnA8z+r365/0701QSlWouXn8m0UOoshCtNHOYQAAABAAAAABAAAAAgAAAA8AAAAHQmFsYW5jZQAAAAASAAAAAZNB96A3rdOBHVxq1QCdsN/bmyGg5ds2aKjp92vcpnJPAAAAAQ==",
      before: null,
      after:
        "AAFVkAAAAAYAAAAAAAAAAdeSi3LCcDzP6vfrn/TvTVBKVai5efybRQ6iyEK00c5hAAAAEAAAAAEAAAACAAAADwAAAAdCYWxhbmNlAAAAABIAAAABk0H3oDet04EdXGrVAJ2w39ubIaDl2zZoqOn3a9ymck8AAAABAAAAEQAAAAEAAAADAAAADwAAAAZhbW91bnQAAAAAAAoAAAAAAAAAAAAAABdH3lGAAAAADwAAAAphdXRob3JpemVkAAAAAAAAAAAAAQAAAA8AAAAIY2xhd2JhY2sAAAAAAAAAAAAAAAA=",
    },
  ],
  latestLedger: 5201333,
};

/** The headroom prepare() gives the recorded transfer: 267,749 instructions × 1.25 + 100,000; 368 bytes read and 368
 *  written, each × 1.2 + 1,000; the minimum resource fee, 743,147, × 1.15 + 50,000. */
const HEADROOM = { instructions: 434_687, readBytes: 1_442, writeBytes: 1_442, resourceFee: 904_620n };

function resourcesOf(tx: Transaction) {
  const data = sorobanDataOf(tx)!;
  const r = data.resources();
  return { instructions: r.instructions(), readBytes: r.diskReadBytes(), writeBytes: r.writeBytes(), resourceFee: BigInt(data.resourceFee().toString()) };
}

Deno.test("prepare(): the recorded simulation's resources and resource fee reach the assembled transaction with their headroom", async () => {
  rpc = (method) => {
    if (method === "simulateTransaction") return RECORDED_TRANSFER;
    throw new Error(`unexpected RPC ${method}`);
  };
  const recorded = new SorobanDataBuilder(RECORDED_TRANSFER.transactionData).build();
  const r = recorded.resources();
  assertEquals([r.instructions(), r.diskReadBytes(), r.writeBytes(), recorded.resourceFee().toString()], [267_749, 368, 368, "743147"]);

  const tx = await invoke(new Account(FRIENDBOT, "22096910953218048"), XLM_SAC, "transfer", [sv.addr(FRIENDBOT), sv.addr(ROUTER), sv.i128(ONE)]);
  assertEquals(resourcesOf(tx), HEADROOM);
  assertEquals(HEADROOM.resourceFee, withResourceMargin(743_147n));
  // The fee: the resource fee and the base fee the transaction was built with, 100 for its one operation.
  assertEquals(tx.fee, (HEADROOM.resourceFee + 100n).toString());
  // Everything else is the simulation's: the footprint, the archived entry it restores, the authorization.
  const data = sorobanDataOf(tx)!;
  assertEquals(data.resources().footprint().toXDR("base64"), r.footprint().toXDR("base64"));
  assertEquals(data.ext().toXDR("base64"), recorded.ext().toXDR("base64"));
  assertEquals((tx.operations[0] as Operation.InvokeHostFunction).auth?.map((a) => a.toXDR("base64")), RECORDED_TRANSFER.results[0].auth);

  // A step's inclusion bid changes the fee and nothing else.
  const bid = withInclusionBid(tx, 250n);
  assertEquals([resourcesOf(bid), bid.fee], [HEADROOM, (HEADROOM.resourceFee + 250n).toString()]);
  assertEquals(sorobanDataOf(bid)!.toXDR("base64"), data.toXDR("base64"));
});

Deno.test("a send built on the recorded simulation declares that headroom, and its maxFee is the fee it declares", async () => {
  horizonAccounts.set(FRIENDBOT, horizonAccount(FRIENDBOT, { xlm: "100000.0000000" }));
  rpc = (method) => {
    if (method === "getFeeStats") return { sorobanInclusionFee: { p90: "100" }, inclusionFee: { p90: "100" }, latestLedger: 1 };
    if (method === "getLedgerEntries") return accountEntry(FRIENDBOT, 22096910953218048n);
    if (method === "simulateTransaction") return RECORDED_TRANSFER;
    throw new Error(`unexpected RPC ${method}`);
  };
  replaceSql(fakeSql((q) => {
    if (q.startsWith("insert into lite.plans")) return [{ id: "3c0e2b9a-0000-4000-8000-000000000005", expires_at: new Date(Date.now() + 1_800_000) }];
    throw new Error(`unexpected query: ${q}`);
  }));
  const plan = await createPlan(FRIENDBOT, "payment", [{ label: "Send", spec: { kind: "payment", asset: "XLM", to: ROUTER, amount: ONE.toString(), memo: null, memoType: null } }]);
  const [step] = plan.steps;
  const tx = TransactionBuilder.fromXDR(step.xdr!, PASS) as Transaction;
  assertEquals(resourcesOf(tx), HEADROOM);
  const fee = (HEADROOM.resourceFee + 100n).toString();
  assertEquals([step.stepKind, step.feePayer, step.maxFee, tx.fee, plan.fees!.userMax], ["payment_token", "user", fee, fee, fee]);
});

Deno.test("minBalance and spendable from Horizon: Friendbot, sponsored mainnet, liabilities, sponsoring", async () => {
  const usdcLine = { balance: "5.2300000", limit: "922337203685.4775807", buying_liabilities: "0.0000000", selling_liabilities: "0.0000000", asset_type: "credit_alphanum4", asset_code: "USDC", asset_issuer: USDC.classic!.split(":")[1] };
  const cases: [string, Parameters<typeof horizonAccount>[1], [string, string]][] = [
    // Friendbot's 10,000 XLM with USDC enabled: 3 base reserves.
    ["friendbot", { xlm: "10000.0000000", subentries: 1, lines: [usdcLine] }, ["15000000", "99985000000"]],
    // Mainnet's sponsored setup: 0 XLM, its own 2 reserves and USDC's paid by the sponsor.
    ["sponsored", { xlm: "0.0000000", subentries: 1, sponsored: 3, lines: [{ ...usdcLine, sponsor: SPONSOR.publicKey() }] }, ["0", "0"]],
    // After a starter swap delivered 2 XLM.
    ["starter", { xlm: "2.0000000", subentries: 1, sponsored: 3, lines: [usdcLine] }, ["0", "20000000"]],
    // An offer selling 20 XLM: 2 subentries, and the 20 XLM are held.
    ["offers", { xlm: "100.0000000", selling: "20.0000000", subentries: 2 }, ["20000000", "780000000"]],
    // Sponsoring 2 entries elsewhere holds their reserves here.
    ["sponsoring", { xlm: "10.0000000", sponsoring: 2 }, ["20000000", "80000000"]],
    // Below its minimum: nothing to spend.
    ["short", { xlm: "1.2000000", subentries: 1 }, ["15000000", "0"]],
  ];
  for (const [name, o, [min, spendable]] of cases) {
    const address = Keypair.random().publicKey();
    horizonAccounts.set(address, horizonAccount(address, o));
    const p = await position(address);
    assertEquals([p.minBalance, p.spendable, p.baseReserve], [min, spendable, "5000000"], name);
  }
  // Liquidity-pool shares aren't balances.
  const pooled = Keypair.random().publicKey();
  horizonAccounts.set(pooled, horizonAccount(pooled, { xlm: "5.0000000", subentries: 2, lines: [{ balance: "1.0000000", liquidity_pool_id: "ab".repeat(32), asset_type: "liquidity_pool_shares" }] }));
  assertEquals((await classicBalances(pooled))!.balances.map((b) => b.asset), ["native"]);
  assertEquals(fees.positionOf(null, 5_000_000n), null);
});

Deno.test("assertAffordable: the fee first, then the reserve, then the XLM spent; detail for the copy", () => {
  const at = { spendable: 1_000_000n, minBalance: 15_000_000n };
  const refusal = (need: { fee: bigint; reserve: bigint; amount: bigint }) => {
    const e = assertThrows(() => fees.assertAffordable(at, need), ApiError);
    return [e.status, e.code, e.message, e.detail];
  };
  assertEquals(refusal({ fee: 1_000_001n, reserve: 0n, amount: 0n }), [409, "not_enough_xlm_for_fee", "Not enough XLM for the network fee.", { need: "1000001", spendable: "1000000" }]);
  // The fee alone is too much even when the amount would be too: the fee is named.
  assertEquals(refusal({ fee: 2_000_000n, reserve: 5_000_000n, amount: 9n * ONE })[1], "not_enough_xlm_for_fee");
  assertEquals(refusal({ fee: 10_000n, reserve: 5_000_000n, amount: 0n }), [409, "not_enough_xlm_for_reserve", "Not enough XLM for Stellar's minimum balance.", { need: "5010000", spendable: "1000000" }]);
  assertEquals(refusal({ fee: 10_000n, reserve: 0n, amount: 990_001n }), [
    409,
    "not_enough_xlm",
    "Not enough XLM. 1.5 XLM stays in your account.",
    { need: "1000001", spendable: "1000000", minBalance: "15000000" },
  ]);
  fees.assertAffordable(at, { fee: 10_000n, reserve: 0n, amount: 990_000n });
  fees.assertAffordable(at, { fee: 0n, reserve: 0n, amount: 0n });
});

Deno.test("estimates: history's p90 × 5/4, the defaults without it, never above maxFee; updatedAt the newest counted", () => {
  const none = fees.estimatesFrom([], POLICY.maxFee);
  assertEquals([none.estimates.trust, none.estimates.launch_create, none.estimates.launch_buy, none.updatedAt], [10_000n, 2_500_000n, fees.DEFAULT_ESTIMATES.launch_buy, null]);
  assert(Object.values(none.basis).every((b) => b === "default"));
  // v1's 14 kinds, a dispersal's batch, contracts v2's 15 and a limit order.
  assertEquals(Object.keys(none.estimates).length, 31);
  assertEquals(none.estimates.disperse, 500_000n);
  const at = (s: string) => new Date(`2026-10-14T${s}.000Z`);
  const est = fees.estimatesFrom([
    { stepKind: "trust", p90: 8_000n, latest: at("09:40:00") },
    { stepKind: "swap_soroswap", p90: 120_001n, latest: at("09:30:00") },
    { stepKind: "launch_graduate", p90: 40_000_000n, latest: at("08:00:00") },
    { stepKind: "faucet", p90: 1_000n, latest: at("10:00:00") },
    { stepKind: "payment", p90: 0n, latest: at("10:30:00") },
  ], POLICY.maxFee);
  assertEquals([est.estimates.trust, est.basis.trust], [10_000n, "history"]);
  assertEquals([est.estimates.swap_soroswap, est.basis.swap_soroswap], [150_002n, "history"]);
  assertEquals([est.estimates.launch_graduate, est.basis.launch_graduate], [POLICY.maxFee, "history"]);
  assertEquals([est.estimates.payment, est.basis.payment], [10_000n, "default"]);
  assertEquals(est.updatedAt, at("09:40:00"));
});

/** The network's bids: getFeeStats answers `p90` for both lanes; `account`'s entry is on the ledger. */
function bids(p90: string, account?: string) {
  fees.resetInclusionFees();
  rpc = (method) => {
    if (method === "getFeeStats") return { sorobanInclusionFee: { p90 }, inclusionFee: { p90 }, latestLedger: 1 };
    if (method === "getLedgerEntries" && account) return accountEntry(account, 22096910953218048n);
    throw new Error(`unexpected RPC ${method}`);
  };
}

Deno.test("feeCeiling: an activation's is the sponsor's cap; others are their estimate and today's bid, and half again, within their class ceiling", withCeilings(async () => {
  replaceSql(fakeSql((q) => {
    if (q.startsWith("select step_kind, percentile_disc(0.9)")) return [{ step_kind: "trust", p90: "8000", latest: new Date("2026-10-14T09:40:00Z") }];
    throw new Error(`unexpected query: ${q}`);
  }));
  bids("100");
  assertEquals(await fees.feeCeiling("activate"), POLICY.activationMaxFee);
  // Trust: 10,000 from the history (8,000 × 5/4) and the bid, and half again: 15,150, within classic's ceiling (20,000).
  assertEquals(await fees.feeCeiling("trust"), 15_150n);
  // launch_create: its default (2,500,000) and the bid, and half again, within its class's ceiling.
  assertEquals(await fees.feeCeiling("launch_create"), 3_750_150n);
  // A classic step's bid at a surge: 1,000 a operation, and half again with the estimate (16,500); at 5,000 it
  // reaches classic's ceiling (20,000).
  bids("1000");
  assertEquals(await fees.feeCeiling("trust"), 16_500n);
  bids("5000");
  assertEquals(await fees.feeCeiling("trust"), POLICY.userCaps.classic.maxFee);
  // A swap's route decides its size: a later Soroswap or Aquarius step is advertised at its class's ceiling. Any other
  // later step is never below its class's measured worst case (half its resource ceiling) with today's bid: a token
  // transfer restoring a balance inline isn't refused mid-plan.
  bids("100");
  assertEquals(await fees.feeCeiling("swap_soroswap"), POLICY.userCaps.swap.maxFee);
  assertEquals(await fees.feeCeiling("swap_aquarius"), POLICY.userCaps.aquarius.maxFee);
  assertEquals(await fees.feeCeiling("payment_token"), POLICY.userCaps.token.maxResourceFee / 2n + 100n);
  // A Disperse batch: at least its share of its class's ceiling by payout count; a full batch's is the whole ceiling.
  bids("100");
  const cap = POLICY.userCaps.disperse.maxFee;
  const batch = BigInt(TESTNET.limits.disperseBatch);
  assertEquals(await fees.feeCeiling("disperse"), cap);
  assertEquals(await fees.feeCeiling("disperse", TESTNET.limits.disperseBatch), cap);
  const one = await fees.feeCeiling("disperse", 1);
  const higher = (500_000n + 100n) * 3n / 2n > (cap + batch - 1n) / batch ? (500_000n + 100n) * 3n / 2n : (cap + batch - 1n) / batch;
  assertEquals(one, higher < cap ? higher : cap);
  fees.resetInclusionFees();
}));

Deno.test("every step kind the server prices has exactly one class, and a kind the table doesn't list has none", async () => {
  // The kinds the server builds: each one estimated, and the sponsor's activation (TxVerifier's FeeClass.stepKinds is the
  // same table, checked against classes.json).
  assertEquals(new Set(Object.keys(STEP_KIND_CLASSES)), new Set([...fees.ESTIMATED_KINDS, "activate"]));
  assertEquals(feeClassOfKind("launch_v2_harvest"), "launchHarvest", "a pool fee collection, apart from graduations");
  // No prefix classes anything: an unknown kind is never classic, a claim, or a deposit.
  for (const unknown of ["", "launch_mystery", "blend_submit_borrow", "payment ", "toString", "__proto__", "constructor"]) {
    assertEquals(feeClassOfKind(unknown), null, unknown);
  }
  bids("100");
  await assertRejects(() => fees.feeCeiling("launch_mystery" as never), Error, "no fee class");
  fees.resetInclusionFees();
});

Deno.test("the fee measurement samples a token's transfers only: an approval, which no call rule signs, never takes a transfer's place", async () => {
  // No role is called with approve (the verifiers refuse it at any depth), so measure-fees.ts would refuse every
  // approval it fetched; it neither scans a token's approve events nor ranks an approval ahead of a transfer.
  assertFalse(Object.values(CALL_CLASSES).some((fns) => Object.hasOwn(fns, "approve")), "no role takes approve");
  const source = await Deno.readTextFile(new URL("../../scripts/measure-fees.ts", import.meta.url));
  assertFalse(source.includes('symbolTopic("approve")'), "no approve events scanned");
  assertFalse(/eventKind\(e\) === "approve"/.test(source), "no approval ranked");
  assert(source.includes('[[symbolTopic("transfer"), "*", "*", "*"]]'), "a token's transfers are what it scans");
});

Deno.test("a starter swap falls back on the quote's SDEX route only for the network's USDC sold for XLM, the swap the phone binds as one", () => {
  const routes = [{ venue: "soroswap" }, { venue: "sdex" }];
  assertEquals(starterFallback(USDC.contract, routes[0], routes), routes[1]);
  assertEquals(starterFallback(USDC.contract, routes[1], routes), null, "the SDEX route itself has none");
  assertEquals(starterFallback(USDC.contract, routes[0], [routes[0]]), null, "a quote without an SDEX route");
  const other = TESTNET.assets.find((a) => a.classic !== null && a.id !== "USDC" && a.id !== "XLM");
  if (other) assertEquals(starterFallback(other.contract, routes[0], routes), null, `${other.id}: another asset sold`);
  assertEquals(starterFallback(XLM_SAC, routes[0], routes), null, "XLM sold");
});

Deno.test("the add-funds card: needsXlm under the floor, 2 XLM for a missing account, 1 XLM plus any reserve lacking", () => {
  const p = (balance: string, min: string, spendable: string) => ({ balance, minBalance: min, sellingLiabilities: "0", spendable, baseReserve: "5000000", reserves: { base: 2, subentries: 1, sponsoring: 0, sponsored: 0 } });
  const faucet = { amount: "10000", claimed: false };
  assertEquals(fees.firstFunding(null, POLICY, "unavailable", faucet), { needsXlm: true, suggestXlm: "20000000", starterSwap: "unavailable", faucet });
  assertEquals(fees.firstFunding(p("100000000000", "15000000", "99985000000"), POLICY, "unavailable", faucet).suggestXlm, "10000000");
  assertEquals(fees.firstFunding(p("100000000000", "15000000", "99985000000"), POLICY, null, null), { needsXlm: false, suggestXlm: "10000000", starterSwap: null, faucet: null });
  const short = fees.firstFunding(p("12000000", "15000000", "0"), POLICY, "unavailable", faucet);
  assertEquals([short.needsXlm, short.suggestXlm], [true, "13000000"]);
  assertEquals(fees.firstFunding(p("15999999", "15000000", "999999"), POLICY, null, null).needsXlm, true);
  assertEquals(fees.firstFunding(p("16000000", "15000000", "1000000"), POLICY, null, null).needsXlm, false);
});

Deno.test("a starter swap's refusals have their own codes: used once (409 starter_used), or a limit now (429 starter_unavailable)", () => {
  const used = refusalError("starter", "once");
  assertEquals([used.status, used.code, used.detail], [409, "starter_used", { limit: "once", kind: "starter" }]);
  for (const limit of ["attempts", "daily_count", "daily_fee", "ip", "ceiling"] as const) {
    const e = refusalError("starter", limit);
    assertEquals([e.status, e.code, e.detail], [429, "starter_unavailable", { limit, kind: "starter" }], limit);
  }
  // A setup's stay its own.
  assertEquals([refusalError("activate", "once").code, refusalError("activate", "ceiling").code], ["already_set_up", "sponsor_limit"]);
});

Deno.test("the starter swap is offered on mainnet, and on testnet only to rehearse it (LITE_STARTER_SWAP=1)", () => {
  const was = { network: Deno.env.get("LITE_NETWORK"), starter: Deno.env.get("LITE_STARTER_SWAP") };
  try {
    Deno.env.delete("LITE_STARTER_SWAP");
    assertEquals(fees.starterSwapOffered(), false, "testnet");
    Deno.env.set("LITE_STARTER_SWAP", "1");
    assertEquals(fees.starterSwapOffered(), true, "testnet, rehearsed");
    Deno.env.set("LITE_NETWORK", "mainnet");
    Deno.env.delete("LITE_STARTER_SWAP");
    assertEquals(fees.starterSwapOffered(), true, "mainnet");
  } finally {
    was.network === undefined ? Deno.env.delete("LITE_NETWORK") : Deno.env.set("LITE_NETWORK", was.network);
    was.starter === undefined ? Deno.env.delete("LITE_STARTER_SWAP") : Deno.env.set("LITE_STARTER_SWAP", was.starter);
  }
});

Deno.test("starterSwapEligibility: each condition in order, and the one case that is eligible", () => {
  const ok: StarterInput = { offered: true, buysXlm: true, sellsRegistryAsset: true, spendable: 0n, minOut: 10_000_000n, used: false };
  const verdict = (o: Partial<StarterInput>) => fees.starterSwapEligibility({ ...ok, ...o }, POLICY);
  assertEquals(verdict({}), { eligible: true, reason: null });
  assertEquals(verdict({ spendable: 499_999n, minOut: 10_000_001n }), { eligible: true, reason: null });
  assertEquals(verdict({ offered: false }), { eligible: false, reason: "activation" });
  assertEquals(verdict({ buysXlm: false }), { eligible: false, reason: "buy_not_xlm" });
  assertEquals(verdict({ sellsRegistryAsset: false }), { eligible: false, reason: "sell_not_registry" });
  assertEquals(verdict({ spendable: 500_000n }), { eligible: false, reason: "has_xlm" });
  assertEquals(verdict({ minOut: 9_999_999n }), { eligible: false, reason: "too_small" });
  assertEquals(verdict({ used: true }), { eligible: false, reason: "used" });
  // The first reason that applies is the one given.
  assertEquals(verdict({ offered: false, used: true, spendable: 9n * ONE }), { eligible: false, reason: "activation" });
  assertEquals(verdict({ spendable: 9n * ONE, minOut: 1n, used: true }), { eligible: false, reason: "has_xlm" });
  assertEquals(verdict({ minOut: 1n, used: true }), { eligible: false, reason: "too_small" });
});

// ------------------------------------------------------------------------------------------------ building and sending

/** The XLM SAC's transfer from `source`, declaring `resourceFee`, as prepare() would leave it. */
function costlyTransfer(source: string, resourceFee: bigint): Transaction {
  const data = new SorobanDataBuilder().setResources(1_000, 1_000, 1_000).setResourceFee(resourceFee).build();
  return new TransactionBuilder(new Account(source, "22096910953218048"), { fee: "100", networkPassphrase: PASS })
    .addOperation(new Contract(XLM_SAC).call("transfer", new Address(source).toScVal(), new Address(OTHER.publicKey()).toScVal(), nativeToScVal(ONE, { type: "i128" })))
    .setSorobanData(data)
    .setTimeout(600)
    .build();
}

const COSTLY_INTENT = { kind: "payment", summary: "Send 1 XLM", spend: { [XLM_SAC]: ONE.toString() }, calls: [{ contract: XLM_SAC, fn: "transfer" }], to: OTHER.publicKey() };

registerBuilder("test_costly", (user) => Promise.resolve({ tx: costlyTransfer(user, 40_000_000n), intent: COSTLY_INTENT }));

/** The database behind a plan with one built step: records every query and answers the plan's own. */
function planDb(planId: string, step: Record<string, unknown>, answer: (q: string, ps: unknown[]) => Record<string, unknown>[] | null = () => null) {
  const seen: { q: string; ps: unknown[] }[] = [];
  replaceSql(fakeSql((q, ps) => {
    seen.push({ q, ps });
    const own = answer(q, ps);
    if (own) return own;
    if (q === "select kind, steps, expires_at from lite.plans where id = ? and address = ?") {
      return ps[0] === planId ? [{ kind: "test", steps: [step], expires_at: new Date(Date.now() + 600_000) }] : [];
    }
    if (q.startsWith("update lite.plans set steps")) return [];
    if (q.startsWith("insert into lite.tx_log")) return [];
    throw new Error(`unexpected query: ${q}`);
  }));
  return seen;
}

/** A built step of `tx` (unsigned, as the API stores it). */
function builtStep(tx: Transaction, intent: unknown, extra: Record<string, unknown>) {
  return { id: "s1", label: "Test", spec: { kind: "test" }, status: "built", intent, xdr: tx.toEnvelope().toXDR("base64"), hash: tx.hash().toString("hex"), maxFee: tx.fee, ...extra };
}

/** RPC's sendTransaction answer: PENDING, or ERROR with a result code. */
function sendAnswer(hash: string, error?: "txBadSeq") {
  if (!error) return { status: "PENDING", hash, latestLedger: 5_200_000, latestLedgerCloseTime: "0" };
  const result = new xdr.TransactionResult({ feeCharged: xdr.Int64.fromString("0"), result: xdr.TransactionResultResult.txBadSeq(), ext: new xdr.TransactionResultExt(0) });
  return { status: "ERROR", hash, errorResultXdr: result.toXDR("base64"), latestLedger: 5_200_000, latestLedgerCloseTime: "0" };
}

Deno.test("a fee above its class ceiling is 422 fee_too_high when the step is built, before anything is stored", withCeilings(async () => {
  rpc = (method) => {
    if (method === "getFeeStats") return { sorobanInclusionFee: { p90: "100" }, inclusionFee: { p90: "100" }, latestLedger: 1 };
    throw new Error(`unexpected RPC ${method}`);
  };
  replaceSql(fakeSql((q) => {
    throw new Error(`unexpected query: ${q}`);
  }));
  const e = await assertRejects(() => createPlan(USER.publicKey(), "test", [{ label: "Costly", spec: { kind: "test_costly" } }]), ApiError);
  // A token transfer: the token class's ceiling (networks.ts TESTNET_USER_CAPS). Its own resource fee is above it, which
  // no surge explains: fee_above_ceiling, with its own words, not "try again in a minute".
  assertEquals([e.status, e.code, e.detail], [422, "fee_above_ceiling", { fee: "40000100", max: String(POLICY.userCaps.token.maxFee) }]);
  assert(!e.message.includes("Try again"), e.message);
}));

Deno.test("a signed step whose fee is above its class ceiling is 422 fee_too_high, and nothing is sent", withCeilings(async () => {
  const user = USER.publicKey();
  const tx = costlyTransfer(user, 40_000_000n);
  const planId = crypto.randomUUID();
  planDb(planId, builtStep(tx, COSTLY_INTENT, { stepKind: "payment_token", feePayer: "user", sponsorReason: null }));
  rpc = (method) => {
    throw new Error(`nothing may reach RPC (${method})`);
  };
  tx.sign(USER);
  const e = await assertRejects(() => submitStep(user, planId, "s1", tx.toEnvelope().toXDR("base64"), "198.51.100.1"), ApiError);
  assertEquals([e.status, e.code, e.detail], [422, "fee_too_high", { fee: "40000100", max: String(POLICY.userCaps.token.maxFee) }]);
}));

Deno.test("testnet has no user fee ceilings: a later step is advertised at twice its estimate, and a signed step far above mainnet's class ceiling is sent", async () => {
  replaceSql(fakeSql((q) => {
    if (q.startsWith("select step_kind, percentile_disc(0.9)")) return [{ step_kind: "trust", p90: "8000", latest: new Date("2026-10-14T09:40:00Z") }];
    throw new Error(`unexpected query: ${q}`);
  }));
  bids("5000");
  // Twice the estimate, what the phone's Max keeps back, whatever the bid; the sponsor's activation keeps its own cap.
  assertEquals(await fees.feeCeiling("trust"), 2n * 10_000n);
  assertEquals(await fees.feeCeiling("launch_create"), 2n * 2_500_000n);
  assertEquals(await fees.feeCeiling("swap_soroswap"), 2n * (await fees.feeEstimates()).estimates.swap_soroswap);
  assertEquals(await fees.feeCeiling("activate"), TESTNET.feePolicy.activationMaxFee);
  // 4 XLM of resource fee, far above mainnet's token ceiling: nothing refuses it for its fee, so it goes to the network.
  const user = USER.publicKey();
  const tx = costlyTransfer(user, 40_000_000n);
  const planId = crypto.randomUUID();
  planDb(planId, builtStep(tx, COSTLY_INTENT, { stepKind: "payment_token", feePayer: "user", sponsorReason: null }));
  const asked: string[] = [];
  rpc = (method) => {
    asked.push(method);
    throw new Error("the network is reached");
  };
  tx.sign(USER);
  try {
    await submitStep(user, planId, "s1", tx.toEnvelope().toXDR("base64"), "198.51.100.1");
  } catch (e) {
    assert(!(e instanceof ApiError && (e.code === "fee_too_high" || e.code === "self_check_failed")), `refused: ${(e as Error).message}`);
  }
  assert(asked.includes("sendTransaction"), `sent: ${asked.join(", ")}`);
});

/** A payment of 1 XLM to OTHER from `user`, at `fee`. */
function onePayment(user: string, fee: string): Transaction {
  return new TransactionBuilder(new Account(user, "22096910953218048"), { fee, networkPassphrase: PASS })
    .addOperation(Operation.payment({ destination: OTHER.publicKey(), asset: Asset.native(), amount: "1" }))
    .setTimeout(600)
    .build();
}

const ONE_PAYMENT_INTENT = { kind: "payment", summary: "Send 1 XLM", spend: { [XLM_SAC]: ONE.toString() }, ops: ["payment"], to: OTHER.publicKey() };

Deno.test("a step built as DyorHQ's under the earlier rule, or flagged as DyorHQ's for any other reason, is 409 stale_step: nothing is reserved or sent", async () => {
  const user = USER.publicKey();
  for (const [reason, spec] of [
    ["network_fee", { kind: "payment" }],
    ["setup", { kind: "payment" }],
    ["starter_swap", { kind: "payment" }],
    [null, { kind: "payment" }],
  ] as const) {
    const tx = onePayment(user, "0");
    const planId = crypto.randomUUID();
    const seen = planDb(planId, { ...builtStep(tx, ONE_PAYMENT_INTENT, { stepKind: "payment", feePayer: "sponsor", sponsorReason: reason }), spec });
    rpc = (method) => {
      throw new Error(`nothing may reach RPC (${method})`);
    };
    tx.sign(USER);
    const e = await assertRejects(() => submitStep(user, planId, "s1", tx.toEnvelope().toXDR("base64"), "198.51.100.1"), ApiError);
    assertEquals([e.status, e.code], [409, "stale_step"], String(reason));
    assertEquals(seen.some((q) => q.q.includes("lite.reserve_sponsorship(")), false, String(reason));
  }
});

Deno.test("a user-paid step that declares a fee of 0 is 409 stale_step: DyorHQ's fee-bump pays nothing of the user's", async () => {
  const user = USER.publicKey();
  const tx = onePayment(user, "0");
  const planId = crypto.randomUUID();
  const seen = planDb(planId, builtStep(tx, ONE_PAYMENT_INTENT, { stepKind: "payment", feePayer: "user", sponsorReason: null }));
  rpc = (method) => {
    throw new Error(`nothing may reach RPC (${method})`);
  };
  tx.sign(USER);
  const e = await assertRejects(() => submitStep(user, planId, "s1", tx.toEnvelope().toXDR("base64"), "198.51.100.1"), ApiError);
  assertEquals([e.status, e.code], [409, "stale_step"]);
  assertEquals(seen.map((s) => s.q), ["select kind, steps, expires_at from lite.plans where id = ? and address = ?"]);
});

Deno.test("a failed sponsorship's reserves are reset when it settles, so the ceiling counts only its fee", async () => {
  const queries: string[] = [];
  replaceSql(fakeSql((q) => {
    queries.push(q);
    return [];
  }));
  await settleSponsorship("ab".repeat(32), "failed", "100");
  assert(queries.some((q) => q.startsWith("update lite.sponsorships set reserves = 0")), queries.join("\n"));
  queries.length = 0;
  await settleSponsorship("cd".repeat(32), "success", "100");
  assertEquals(queries.some((q) => q.startsWith("update lite.sponsorships set reserves = 0")), false, "a success keeps its reserves");
});

Deno.test("a user-paid step is sent exactly as signed and logged as the user's, with its kind and section", async () => {
  const user = USER.publicKey();
  const tx = new TransactionBuilder(new Account(user, "22096910953218048"), { fee: "100", networkPassphrase: PASS })
    .addOperation(Operation.payment({ destination: OTHER.publicKey(), asset: Asset.native(), amount: "1" }))
    .setTimeout(600)
    .build();
  const intent = { kind: "payment", summary: "Send 1 XLM", spend: { [XLM_SAC]: ONE.toString() }, ops: ["payment"], to: OTHER.publicKey() };
  const planId = crypto.randomUUID();
  const seen = planDb(planId, builtStep(tx, intent, { stepKind: "payment", feePayer: "user", sponsorReason: null }));
  tx.sign(USER);
  const signed = tx.toEnvelope().toXDR("base64");
  const sent: string[] = [];
  rpc = (method, params) => {
    if (method !== "sendTransaction") throw new Error(`unexpected RPC ${method}`);
    sent.push(params.transaction);
    return sendAnswer(tx.hash().toString("hex"));
  };
  const answer = await submitStep(user, planId, "s1", signed, "198.51.100.1");
  assertEquals(answer, { hash: tx.hash().toString("hex"), status: "pending" });
  assertEquals(sent, [signed]);
  const log = seen.find((s) => s.q.startsWith("insert into lite.tx_log"))!;
  assertEquals(log.ps.slice(0, 6), [tx.hash().toString("hex"), tx.hash().toString("hex"), user, planId, "s1", "payment"]);
  assertEquals(log.ps.slice(7), ["100", "user", "payment", "spot"]);
  const saved = seen.filter((s) => s.q.startsWith("update lite.plans set steps")).at(-1)!.ps[0] as { status: string; txHash: string }[];
  assertEquals([saved[0].status, saved[0].txHash], ["submitted", tx.hash().toString("hex")]);
});

Deno.test("a step the network has is answered with its hash, even when logging it fails afterwards", async () => {
  // Fails before the fix: the log's insert threw after sendTransaction, the phone got a 500 for a transaction on the
  // network, and a dispersal's batch read as never sent.
  const user = USER.publicKey();
  const tx = new TransactionBuilder(new Account(user, "22096910953218050"), { fee: "100", networkPassphrase: PASS })
    .addOperation(Operation.payment({ destination: OTHER.publicKey(), asset: Asset.native(), amount: "1" }))
    .setTimeout(600)
    .build();
  const intent = { kind: "payment", summary: "Send 1 XLM", spend: { [XLM_SAC]: ONE.toString() }, ops: ["payment"], to: OTHER.publicKey() };
  const planId = crypto.randomUUID();
  planDb(planId, builtStep(tx, intent, { stepKind: "payment", feePayer: "user", sponsorReason: null }), (q) => {
    if (q.startsWith("insert into lite.tx_log")) throw new Error("connection reset");
    return null;
  });
  tx.sign(USER);
  let sent = 0;
  rpc = (method, params) => {
    if (method !== "sendTransaction") throw new Error(`unexpected RPC ${method}`);
    sent++;
    return sendAnswer(TransactionBuilder.fromXDR(params.transaction, PASS).hash().toString("hex"));
  };
  const errors: unknown[][] = [];
  const original = console.error;
  console.error = (...args: unknown[]) => errors.push(args);
  try {
    const answer = await submitStep(user, planId, "s1", tx.toEnvelope().toXDR("base64"), "198.51.100.1");
    assertEquals(sent, 1);
    assertEquals(answer, { hash: tx.hash().toString("hex"), status: "pending" });
    assertEquals(errors.length, 1, "the failure is logged");
    assertEquals(errors[0][0], "submit: sent, bookkeeping failed");
  } finally {
    console.error = original;
  }
});

Deno.test("a setup trustline's fee-bump bids at most the inclusion cap, as a keeper's: a surge makes the setup wait, DyorHQ pays no rate above it", async () => {
  const user = Keypair.random();
  horizonAccounts.set(user.publicKey(), horizonAccount(user.publicKey(), { xlm: "0.0000000", sponsored: 2 }));
  let stored: Record<string, unknown>[] = [];
  const reserved: unknown[][] = [];
  const sent: string[] = [];
  fees.resetInclusionFees();
  rpc = (method, params) => {
    // A surge: the going bid is five times the cap.
    if (method === "getFeeStats") return { sorobanInclusionFee: { p90: "50000" }, inclusionFee: { p90: "50000" }, latestLedger: 1 };
    if (method === "getLedgerEntries") return accountEntry(user.publicKey(), 22096910953218048n);
    if (method === "sendTransaction") {
      sent.push(params.transaction);
      return sendAnswer(TransactionBuilder.fromXDR(params.transaction, PASS).hash().toString("hex"));
    }
    throw new Error(`unexpected RPC ${method}`);
  };
  const planId = "3c0e2b9a-0000-4000-8000-00000000000e";
  replaceSql(fakeSql((q, ps) => {
    if (q.startsWith("select lite.sponsorship_refusal(")) return [{ refusal: null }];
    if (q.startsWith("insert into lite.plans")) {
      stored = ps[2] as Record<string, unknown>[];
      return [{ id: planId, expires_at: new Date(Date.now() + 1_800_000) }];
    }
    if (q === "select kind, steps, expires_at from lite.plans where id = ? and address = ?") return [{ kind: "trust", steps: stored, expires_at: new Date(Date.now() + 600_000) }];
    if (q.startsWith("select id, refusal from lite.reserve_sponsorship(")) {
      reserved.push(ps);
      return [{ id: "8e1f6d2a-0000-4000-8000-00000000000e", refusal: null }];
    }
    if (q.startsWith("update lite.sponsorships set status = 'sent'") || q.startsWith("update lite.plans set steps") || q.startsWith("insert into lite.tx_log")) return [];
    if (q.startsWith("select token from lite.launches")) return [];
    throw new Error(`unexpected query: ${q}`);
  }));
  const plan = await createPlan(user.publicKey(), "trust", [{ label: "Enable USDC", spec: { kind: "trust", asset: USDC.classic!, setup: true } }]);
  const tx = TransactionBuilder.fromXDR(plan.steps[0].xdr!, PASS) as Transaction;
  tx.sign(user);
  await submitStep(user.publicKey(), planId, "s1", tx.toEnvelope().toXDR("base64"), "198.51.100.14");
  const cap = POLICY.maxInclusionPerOp;
  const fb = TransactionBuilder.fromXDR(sent[0], PASS) as FeeBumpTransaction;
  // Three operations and the bump, each at the cap (10,000), not at the going 50,000.
  assertEquals([reserved[0][3], fb.fee], [String(4n * cap), String(4n * cap)]);
  fees.resetInclusionFees();
});

Deno.test("an account's setup trustline is DyorHQ's, once: its reserve and fee are reserved as the setup, and the sponsor signs only when it is sent", async () => {
  const user = Keypair.random();
  horizonAccounts.set(user.publicKey(), horizonAccount(user.publicKey(), { xlm: "0.0000000", sponsored: 2 }));
  let stored: Record<string, unknown>[] = [];
  const asked: unknown[][] = [];
  const reserved: unknown[][] = [];
  const sent: string[] = [];
  rpc = (method, params) => {
    if (method === "getFeeStats") return { sorobanInclusionFee: { p90: "100" }, inclusionFee: { p90: "100" }, latestLedger: 1 };
    if (method === "getLedgerEntries") return accountEntry(user.publicKey(), 22096910953218048n);
    if (method === "sendTransaction") {
      sent.push(params.transaction);
      return sendAnswer(TransactionBuilder.fromXDR(params.transaction, PASS).hash().toString("hex"));
    }
    throw new Error(`unexpected RPC ${method}`);
  };
  const planId = "3c0e2b9a-0000-4000-8000-000000000008";
  replaceSql(fakeSql((q, ps) => {
    if (q.startsWith("select lite.sponsorship_refusal(")) {
      asked.push(ps);
      return [{ refusal: null }];
    }
    if (q.startsWith("insert into lite.plans")) {
      stored = ps[2] as Record<string, unknown>[];
      return [{ id: planId, expires_at: new Date(Date.now() + 1_800_000) }];
    }
    if (q === "select kind, steps, expires_at from lite.plans where id = ? and address = ?") return [{ kind: "trust", steps: stored, expires_at: new Date(Date.now() + 600_000) }];
    if (q.startsWith("select id, refusal from lite.reserve_sponsorship(")) {
      reserved.push(ps);
      return [{ id: "8e1f6d2a-0000-4000-8000-000000000008", refusal: null }];
    }
    if (q.startsWith("update lite.sponsorships set status = 'sent'") || q.startsWith("update lite.plans set steps") || q.startsWith("insert into lite.tx_log")) return [];
    if (q.startsWith("select token from lite.launches")) return [];
    throw new Error(`unexpected query: ${q}`);
  }));
  const plan = await createPlan(user.publicKey(), "trust", [{ label: "Enable USDC", spec: { kind: "trust", asset: USDC.classic!, setup: true } }]);
  const [step] = plan.steps;
  assertEquals([step.stepKind, step.feePayer, step.sponsorReason, step.maxFee, step.reserveDelta], ["trust", "sponsor", "setup", "0", 0]);
  assertEquals(plan.fees, { userMax: "0", sponsored: true, newReserves: 0 });
  assertEquals(step.intent?.ops, ["beginSponsoringFutureReserves", "changeTrust", "endSponsoringFutureReserves"]);
  // Offered only while DyorHQ could send it: the setup's limits were asked, with no IP yet (none is known until sent).
  assertEquals([asked[0][1], asked[0][2]], ["activate", null]);
  const tx = TransactionBuilder.fromXDR(step.xdr!, PASS) as Transaction;
  // The user's transaction, its own fee 0: the sponsor's operation in it, and no signature of the sponsor's on it.
  assertEquals([tx.source, tx.fee, tx.signatures.length], [user.publicKey(), "0", 0]);
  assertEquals(tx.operations.map((op) => [op.type, op.source]), [
    ["beginSponsoringFutureReserves", SPONSOR.publicKey()],
    ["changeTrust", user.publicKey()],
    ["endSponsoringFutureReserves", user.publicKey()],
  ]);
  tx.sign(user);
  await submitStep(user.publicKey(), planId, "s1", tx.toEnvelope().toXDR("base64"), "198.51.100.8");
  // Reserved as the account's setup: the fee-bump's fee (100 for each of the three operations and the bump) and one
  // base reserve (0.5 XLM).
  assertEquals(reserved.length, 1);
  assertEquals([reserved[0][1], reserved[0][3], reserved[0][8]], ["activate", "400", "5000000"]);
  const fb = TransactionBuilder.fromXDR(sent[0], PASS) as FeeBumpTransaction;
  const inner = fb.innerTransaction;
  assertEquals([fb.feeSource, fb.fee, inner.fee], [SPONSOR.publicKey(), "400", "0"]);
  // Who signed, by key, not by count: the user and the sponsor (its sponsoring operation) on the inner transaction, the
  // sponsor on the fee-bump, and nobody else.
  const signedBy = (hash: Buffer, sigs: xdr.DecoratedSignature[], kp: Keypair) => sigs.some((s) => kp.verify(hash, s.signature()));
  assert(signedBy(inner.hash(), inner.signatures, user), "the inner transaction carries the user's signature");
  assert(signedBy(inner.hash(), inner.signatures, SPONSOR), "the inner transaction carries the sponsor's signature");
  assertEquals(inner.signatures.length, 2, "no other signature");
  assert(signedBy(fb.hash(), fb.signatures, SPONSOR), "the fee-bump carries the sponsor's signature");
  assertEquals(signedBy(fb.hash(), fb.signatures, user), false, "the user never signs the fee-bump");
});

Deno.test("a user-paid step at exactly its class ceiling is built; one stroop of bid above the inclusion cap is 422 fee_too_high", withCeilings(async () => {
  // A token transfer declaring the token class's whole resource fee: with the network's p90 at the inclusion cap (10,000)
  // its fee is the class ceiling exactly; one stroop more of bid is refused before anything is stored.
  const cap = POLICY.userCaps.token;
  const user = USER.publicKey();
  registerBuilder("test_at_the_token_cap", (u) => {
    const tx = new TransactionBuilder(new Account(u, "22096910953218048"), { fee: "100", networkPassphrase: PASS })
      .addOperation(Operation.invokeContractFunction({ contract: XLM_SAC, function: "transfer", args: [nativeToScVal(Address.fromString(u)), nativeToScVal(Address.fromString(OTHER.publicKey())), nativeToScVal(1n, { type: "i128" })] }))
      .setSorobanData(new SorobanDataBuilder().setResourceFee(Number(cap.maxResourceFee)).build())
      .setTimeout(600)
      .build();
    return Promise.resolve({ tx, intent: { kind: "payment", summary: "", spend: { [XLM_SAC]: "1" }, calls: [{ contract: XLM_SAC, fn: "transfer" }], to: OTHER.publicKey() } });
  });
  for (const [p90, ok] of [["10000", true], ["10001", false]] as const) {
    fees.resetInclusionFees();
    rpc = (method) => {
      if (method === "getFeeStats") return { sorobanInclusionFee: { p90 }, inclusionFee: { p90 }, latestLedger: 1 };
      throw new Error(`unexpected RPC ${method}`);
    };
    replaceSql(fakeSql((q) => {
      if (q.startsWith("insert into lite.plans")) return [{ id: "3c0e2b9a-0000-4000-8000-000000000009", expires_at: new Date(Date.now() + 1_800_000) }];
      throw new Error(`unexpected query: ${q}`);
    }));
    horizonAccounts.set(user, horizonAccount(user, { xlm: "100.0000000", subentries: 0 }));
    if (ok) {
      const plan = await createPlan(user, "test", [{ label: "At the cap", spec: { kind: "test_at_the_token_cap" } }]);
      assertEquals([plan.steps[0].feePayer, plan.steps[0].maxFee], ["user", cap.maxFee.toString()]);
    } else {
      const e = await assertRejects(() => createPlan(user, "test", [{ label: "Over", spec: { kind: "test_at_the_token_cap" } }]), ApiError);
      assertEquals([e.status, e.code, e.detail], [422, "fee_too_high", { fee: (cap.maxFee + 1n).toString(), max: cap.maxFee.toString() }]);
    }
  }
  fees.resetInclusionFees();
}));

/** DyorHQ's setup of `user`: the sponsor's transaction, as the activate builder makes it. */
function setupTx(user: string): Transaction {
  const sp = SPONSOR.publicKey();
  return new TransactionBuilder(new Account(sp, "1000"), { fee: "100", networkPassphrase: PASS })
    .addOperation(Operation.beginSponsoringFutureReserves({ sponsoredId: user, source: sp }))
    .addOperation(Operation.createAccount({ destination: user, startingBalance: "0", source: sp }))
    .addOperation(Operation.changeTrust({ asset: new Asset("USDC", USDC.classic!.split(":")[1]), source: user }))
    .addOperation(Operation.endSponsoringFutureReserves({ source: user }))
    .setTimeout(600)
    .build();
}

const SETUP_INTENT = {
  kind: "activate",
  summary: "Create your Stellar account",
  spend: {},
  ops: ["beginSponsoringFutureReserves", "createAccount", "changeTrust", "endSponsoringFutureReserves"],
  trust: [USDC.classic!],
};

Deno.test("an account's setup reserves its sponsorship first, and releases it when nothing reached the network", async () => {
  const user = Keypair.random();
  const tx = setupTx(user.publicKey());
  const planId = crypto.randomUUID();
  const seen = planDb(planId, builtStep(tx, SETUP_INTENT, { stepKind: "activate", feePayer: "sponsor", sponsorReason: "setup" }), (q) => {
    if (q.startsWith("select id, refusal from lite.reserve_sponsorship(")) return [{ id: "8e1f6d2a-0000-4000-8000-000000000001", refusal: null }];
    if (q.startsWith("update lite.sponsorships set status = 'released'")) return [];
    return null;
  });
  rpc = (method) => {
    if (method !== "sendTransaction") throw new Error(`unexpected RPC ${method}`);
    return sendAnswer(tx.hash().toString("hex"), "txBadSeq");
  };
  tx.sign(user);
  const e = await assertRejects(() => submitStep(user.publicKey(), planId, "s1", tx.toEnvelope().toXDR("base64"), "198.51.100.2"), ApiError);
  assertEquals([e.status, e.code], [422, "tx_rejected"]);
  const reserve = seen.find((s) => s.q.startsWith("select id, refusal from lite.reserve_sponsorship("))!;
  assertEquals(reserve.ps.slice(0, 2), [user.publicKey(), "activate"]);
  assert(/^[0-9a-f]{64}$/.test(String(reserve.ps[2])) && reserve.ps[2] !== "198.51.100.2", "the IP is stored only as its HMAC");
  assertEquals(reserve.ps[3], "400");
  assertEquals(seen.find((s) => s.q.startsWith("update lite.sponsorships set status = 'released'"))?.ps, ["8e1f6d2a-0000-4000-8000-000000000001"]);
  assertEquals(seen.some((s) => s.q.startsWith("insert into lite.tx_log")), false);
  const saved = seen.filter((s) => s.q.startsWith("update lite.plans set steps")).at(-1)!.ps[0] as { status: string }[];
  assertEquals(saved[0].status, "failed");
});

Deno.test("a step that fails before it is sent is stored as failed with its error's message, URLs stripped", async () => {
  // The plan, its steps' errors included, is answered to the phone: a database or RPC error's URL never is.
  const user = Keypair.random();
  const tx = setupTx(user.publicKey());
  const planId = crypto.randomUUID();
  const seen = planDb(planId, builtStep(tx, SETUP_INTENT, { stepKind: "activate", feePayer: "sponsor", sponsorReason: "setup" }), (q) => {
    if (q.startsWith("select id, refusal from lite.reserve_sponsorship(")) {
      throw new Error("connect ECONNREFUSED (postgres://lite_api:not-a-password@db.example.test:5432/postgres)");
    }
    return null;
  });
  rpc = (method) => {
    throw new Error(`unexpected RPC ${method}`);
  };
  tx.sign(user);
  await assertRejects(() => submitStep(user.publicKey(), planId, "s1", tx.toEnvelope().toXDR("base64"), "198.51.100.2"), Error, "ECONNREFUSED");
  const saved = seen.filter((s) => s.q.startsWith("update lite.plans set steps")).at(-1)!.ps[0] as { status: string; error?: string }[];
  assertEquals([saved[0].status, saved[0].error], ["failed", "connect ECONNREFUSED (<url>"]);
  assertEquals(seen.some((s) => s.q.startsWith("insert into lite.tx_log")), false);
});

Deno.test("a sponsorship DyorHQ can't give is refused before anything is sent: 429 sponsor_limit", async () => {
  const user = Keypair.random();
  const tx = setupTx(user.publicKey());
  const planId = crypto.randomUUID();
  const seen = planDb(planId, builtStep(tx, SETUP_INTENT, { stepKind: "activate", feePayer: "sponsor", sponsorReason: "setup" }), (q) => {
    if (q.startsWith("select id, refusal from lite.reserve_sponsorship(")) return [{ id: null, refusal: "ip" }];
    return null;
  });
  rpc = (method) => {
    throw new Error(`nothing may reach RPC (${method})`);
  };
  tx.sign(user);
  const e = await assertRejects(() => submitStep(user.publicKey(), planId, "s1", tx.toEnvelope().toXDR("base64"), "198.51.100.3"), ApiError);
  assertEquals([e.status, e.code, e.detail], [429, "sponsor_limit", { limit: "ip", kind: "activate" }]);
  assertEquals(seen.some((s) => s.q.startsWith("update lite.sponsorships")), false);
});

Deno.test("the IP a sponsorship counts against: Cloudflare's, else the right-most X-Forwarded-For entry, never one the caller wrote", () => {
  const ip = (headers: Record<string, string>) => clientIp(new Request("http://127.0.0.1/lite/v1/tx/submit", { method: "POST", headers }));
  assertEquals(ip({ "cf-connecting-ip": "203.0.113.7", "x-forwarded-for": "198.51.100.9, 203.0.113.7" }), "203.0.113.7");
  // A caller's own X-Forwarded-For entries come first; the proxy in front appends the address it saw.
  assertEquals(ip({ "x-forwarded-for": "198.51.100.9, 203.0.113.7" }), "203.0.113.7");
  assertEquals(ip({ "x-forwarded-for": "198.51.100.9,203.0.113.7 , " }), "203.0.113.7");
  assertEquals(ip({ "x-forwarded-for": "203.0.113.7" }), "203.0.113.7");
  assertEquals([ip({ "cf-connecting-ip": " " }), ip({})], ["unknown", "unknown"]);
  // A cf-connecting-ip that isn't an IP literal is nobody's: never the X-Forwarded-For entry in its place.
  assertEquals(ip({ "cf-connecting-ip": "not-an-ip", "x-forwarded-for": "198.51.100.9" }), "unknown");
});

Deno.test("a setup RPC didn't confirm may land all the same: it counts as sent, and keeps its sponsorship until it settles", async () => {
  const user = Keypair.random();
  const tx = setupTx(user.publicKey());
  const planId = crypto.randomUUID();
  const id = "8e1f6d2a-0000-4000-8000-000000000004";
  const seen = planDb(planId, builtStep(tx, SETUP_INTENT, { stepKind: "activate", feePayer: "sponsor", sponsorReason: "setup" }), (q) => {
    if (q.startsWith("select id, refusal from lite.reserve_sponsorship(")) return [{ id, refusal: null }];
    if (q.startsWith("update lite.sponsorships set status = 'sent'")) return [];
    return null;
  });
  rpc = (method) => {
    if (method !== "sendTransaction") throw new Error(`unexpected RPC ${method}`);
    throw new Error("upstream request timeout");
  };
  tx.sign(user);
  const hash = tx.hash().toString("hex");
  assertEquals(await submitStep(user.publicKey(), planId, "s1", tx.toEnvelope().toXDR("base64"), "198.51.100.4"), { hash, status: "pending" });
  // Never released: settling the transaction settles its sponsorship, success or failed (outcome.test.ts).
  assertEquals(seen.some((s) => s.q.startsWith("update lite.sponsorships set status = 'released'")), false);
  assertEquals(seen.find((s) => s.q.startsWith("update lite.sponsorships set status = 'sent'"))?.ps, [hash, id]);
  const log = seen.find((s) => s.q.startsWith("insert into lite.tx_log"))!;
  assertEquals([log.ps[0], ...log.ps.slice(7)], [hash, "400", "sponsor", "activate", "account"]);
  const saved = seen.filter((s) => s.q.startsWith("update lite.plans set steps")).at(-1)!.ps[0] as { status: string; txHash: string }[];
  assertEquals([saved[0].status, saved[0].txHash], ["submitted", hash]);
});

// ------------------------------------------------------------------------------------------------ the starter swap

/** A starter swap of 3 USDC into XLM through Soroswap (at least 2 XLM out), with its SDEX route to fall back on, whose
 *  minimum out is `sdexMinOut`. */
function starterSpec(sdexMinOut: bigint) {
  const swap = { sell: "USDC", buy: "XLM", amountIn: (3n * ONE).toString(), chainXdr: null };
  return {
    kind: "swap_soroswap",
    ...swap,
    minOut: (2n * ONE).toString(),
    path: [USDC.contract, XLM_SAC],
    starter: true,
    fallback: { label: "Swap via SDEX", spec: { kind: "swap_sdex", ...swap, minOut: sdexMinOut.toString(), path: [USDC.classic!, "native"] } },
  };
}

/** The starter swap rehearsed on testnet (LITE_STARTER_SWAP); `user` set up by DyorHQ with 3 USDC and no XLM to
 *  spend; Soroswap's route simulating at `minResourceFee` (by default one whose fee-bump, 1,085,200 stroops, is above
 *  starterInnerFeeMax); no starter used yet, and the sponsorship check answering `refusal`. */
function starterNetwork(user: string, o: { minResourceFee?: string; refusal?: string | null } = {}) {
  Deno.env.set("LITE_STARTER_SWAP", "1");
  const usdcLine = { balance: "3.0000000", limit: "922337203685.4775807", buying_liabilities: "0.0000000", selling_liabilities: "0.0000000", asset_type: "credit_alphanum4", asset_code: "USDC", asset_issuer: USDC.classic!.split(":")[1], sponsor: SPONSOR.publicKey() };
  horizonAccounts.set(user, horizonAccount(user, { xlm: "0.0000000", subentries: 1, sponsored: 3, lines: [usdcLine] }));
  rpc = (method) => {
    if (method === "getFeeStats") return { sorobanInclusionFee: { p90: "100" }, inclusionFee: { p90: "100" }, latestLedger: 1 };
    if (method === "getLedgerEntries") return accountEntry(user, 22096910953218048n);
    if (method === "simulateTransaction") {
      const data = new SorobanDataBuilder().setResources(2_000_000, 3_000, 1_000).build().toXDR("base64");
      return { latestLedger: 1, minResourceFee: o.minResourceFee ?? "900000", transactionData: data, results: [{ auth: [], xdr: xdr.ScVal.scvVoid().toXDR("base64") }], events: [] };
    }
    throw new Error(`unexpected RPC ${method}`);
  };
  replaceSql(fakeSql((q) => {
    if (q.startsWith("select 1 from lite.sponsorships where address = ? and kind = 'starter'")) return [];
    if (q.startsWith("select lite.sponsorship_refusal(")) return [{ refusal: o.refusal ?? null }];
    if (q.startsWith("insert into lite.plans")) return [{ id: "3c0e2b9a-0000-4000-8000-000000000006", expires_at: new Date(Date.now() + 1_800_000) }];
    throw new Error(`unexpected query: ${q}`);
  }));
}

Deno.test("a starter swap its own route makes too costly for DyorHQ takes its SDEX route, named for it, when that route qualifies", async () => {
  const user = Keypair.random().publicKey();
  starterNetwork(user);
  try {
    // The SDEX route brings at least the 2 XLM the user picked (2.5): the phone's binding holds.
    const plan = await createPlan(user, "swap", [{ label: "Swap via Soroswap", spec: starterSpec(25_000_000n) }]);
    const [step] = plan.steps;
    assertEquals([step.label, step.stepKind, step.feePayer, step.sponsorReason], ["Swap via SDEX", "swap_sdex", "sponsor", "starter_swap"]);
    assertEquals([plan.fees!.userMax, plan.fees!.sponsored], ["0", true]);
    const op = (TransactionBuilder.fromXDR(step.xdr!, PASS) as Transaction).operations[0] as Operation.PathPaymentStrictSend;
    assertEquals([op.type, op.destMin], ["pathPaymentStrictSend", "2.5000000"]);
    // As PlanBindings checks it: the step's receive is at least the minimum the screen bound (the picked route's).
    assert(BigInt(step.intent!.receive![XLM_SAC]) >= 2n * ONE, "the fallback binds no lower minimum than the one shown");
  } finally {
    Deno.env.delete("LITE_STARTER_SWAP");
  }
});

Deno.test("a starter swap takes the quote's SDEX route even below the picked route's minimum: the phone binds the lesser of the two", async () => {
  const user = Keypair.random().publicKey();
  starterNetwork(user);
  try {
    // 1.5 XLM is less than the 2 XLM of the picked route: the quote showed both, and the phone binds a starter swap to
    // the lesser (LiteStore.swapPlan), so the SDEX route goes out as DyorHQ's.
    const plan = await createPlan(user, "swap", [{ label: "Swap via Soroswap", spec: starterSpec(15_000_000n) }]);
    const [step] = plan.steps;
    assertEquals([step.label, step.stepKind, step.feePayer, step.sponsorReason], ["Swap via SDEX", "swap_sdex", "sponsor", "starter_swap"]);
    assertEquals(step.intent!.receive![XLM_SAC], "15000000");
  } finally {
    Deno.env.delete("LITE_STARTER_SWAP");
  }
});

Deno.test("a starter swap the request's IP has used up is the user's own swap at the build, so trying again never builds the same sponsored step", async () => {
  const user = Keypair.random().publicKey();
  starterNetwork(user, { minResourceFee: "100000" });
  const asked: (string | null)[] = [];
  replaceSql(fakeSql((q, ps) => {
    if (q.startsWith("select 1 from lite.sponsorships where address = ? and kind = 'starter'")) return [];
    // The IP's daily count refuses; every other limit holds.
    if (q.startsWith("select lite.sponsorship_refusal(")) {
      asked.push(ps[2] as string | null);
      return [{ refusal: ps[2] === null ? null : "ip" }];
    }
    if (q.startsWith("insert into lite.plans")) return [{ id: "3c0e2b9a-0000-4000-8000-00000000000b", expires_at: new Date(Date.now() + 1_800_000) }];
    throw new Error(`unexpected query: ${q}`);
  }));
  try {
    // With the request's IP, the build asks every limit the send will: the IP's refuses, so the swap is the user's, and
    // with no XLM to spend, refused for its fee, in a swap's words (detail.action).
    const e = await assertRejects(() => createPlan(user, "swap", [{ label: "Swap via Soroswap", spec: starterSpec(25_000_000n) }], "198.51.100.9"), ApiError);
    assertEquals([e.status, e.code, (e.detail as { action?: string }).action], [409, "not_enough_xlm_for_fee", "swap"]);
    assert(asked.length > 0 && asked.every((ip) => ip !== null), "the IP reached the build's check");
  } finally {
    Deno.env.delete("LITE_STARTER_SWAP");
  }
});

Deno.test("a starter swap refused at the send is the starter's own refusal, saying whether the account can pay: a limit, or the sponsor short of XLM", async () => {
  const kp = Keypair.random();
  const user = kp.publicKey();
  const planId = "3c0e2b9a-0000-4000-8000-00000000000c";
  for (const at of ["limit", "sponsor_short"] as const) {
    starterNetwork(user, { minResourceFee: "100000" });
    let stored: Record<string, unknown>[] = [];
    const released: unknown[] = [];
    replaceSql(fakeSql((q, ps) => {
      if (q.startsWith("select 1 from lite.sponsorships where address = ? and kind = 'starter'")) return [];
      if (q.startsWith("select lite.sponsorship_refusal(")) return [{ refusal: null }];
      if (q.startsWith("insert into lite.plans")) {
        stored = ps[2] as Record<string, unknown>[];
        return [{ id: planId, expires_at: new Date(Date.now() + 1_800_000) }];
      }
      if (q === "select kind, steps, expires_at from lite.plans where id = ? and address = ?") return [{ kind: "swap", steps: stored, expires_at: new Date(Date.now() + 600_000) }];
      // A limit reached between the build and the send, or the sponsorship reserved and the fee-bump refused for the
      // sponsor's XLM.
      if (q.startsWith("select id, refusal from lite.reserve_sponsorship(")) {
        return at === "limit" ? [{ id: null, refusal: "ceiling" }] : [{ id: "8e1f6d2a-0000-4000-8000-00000000000c", refusal: null }];
      }
      if (q.startsWith("update lite.sponsorships set status = 'released'")) {
        released.push(ps);
        return [];
      }
      if (q.startsWith("update lite.plans set steps")) return [];
      throw new Error(`unexpected query: ${q}`);
    }));
    const base = rpc;
    rpc = (method, params) => {
      if (method === "sendTransaction") {
        const result = new xdr.TransactionResult({ feeCharged: xdr.Int64.fromString("0"), result: xdr.TransactionResultResult.txInsufficientBalance(), ext: new xdr.TransactionResultExt(0) });
        return { status: "ERROR", hash: "00".repeat(32), errorResultXdr: result.toXDR("base64"), latestLedger: 5_200_000, latestLedgerCloseTime: "0" };
      }
      return base(method, params);
    };
    try {
      const plan = await createPlan(user, "swap", [{ label: "Swap via Soroswap", spec: starterSpec(25_000_000n) }]);
      const [step] = plan.steps;
      assertEquals([step.feePayer, step.sponsorReason], ["sponsor", "starter_swap"]);
      const tx = TransactionBuilder.fromXDR(step.xdr!, PASS) as Transaction;
      tx.sign(kp);
      const e = await assertRejects(() => submitStep(user, planId, step.id, tx.toEnvelope().toXDR("base64"), "198.51.100.10"), ApiError);
      // Never the setup's sponsor_limit; and an account with no XLM can't pay the swap's fee itself.
      assertEquals([e.status, e.code, (e.detail as { canPay?: boolean }).canPay], [429, "starter_unavailable", false], at);
      if (at === "sponsor_short") assertEquals(released.length, 1, "the sponsorship goes back when nothing reached the network");
    } finally {
      Deno.env.delete("LITE_STARTER_SWAP");
    }
  }
});

Deno.test("a starter swap DyorHQ won't pay now (a limit refuses it) is built as the user's own swap, which the account's XLM then decides", async () => {
  const user = Keypair.random().publicKey();
  for (const refusal of ["attempts", "daily_count", "ceiling", "once"]) {
    starterNetwork(user, { minResourceFee: "100000", refusal });
    try {
      // Never "sponsor_limit" for the user: the swap is the user's, and with no XLM to spend, refused for its fee.
      const e = await assertRejects(() => createPlan(user, "swap", [{ label: "Swap via Soroswap", spec: starterSpec(25_000_000n) }]), ApiError);
      assertEquals([e.status, e.code], [409, "not_enough_xlm_for_fee"], refusal);
    } finally {
      Deno.env.delete("LITE_STARTER_SWAP");
    }
  }
  // Without a refusal, the same swap is DyorHQ's, at a fee of 0.
  starterNetwork(user, { minResourceFee: "100000" });
  try {
    const plan = await createPlan(user, "swap", [{ label: "Swap via Soroswap", spec: starterSpec(25_000_000n) }]);
    assertEquals([plan.steps[0].feePayer, plan.steps[0].sponsorReason, plan.steps[0].maxFee], ["sponsor", "starter_swap", "0"]);
  } finally {
    Deno.env.delete("LITE_STARTER_SWAP");
  }
});

Deno.test("an SDEX route out under starterMinXlmOut isn't a starter swap: the step stays the user's, refused for its fee", withCeilings(async () => {
  const user = Keypair.random().publicKey();
  starterNetwork(user);
  try {
    // 0.5 XLM is under the starter's 1 XLM: nothing marked as DyorHQ's for the user to sign, and the Soroswap route the
    // user would pay for (1,085,100 stroops, within the swap class's ceiling) is more than the account can spend:
    // refused before anything is stored or signed, in a swap's words.
    const e = await assertRejects(() => createPlan(user, "swap", [{ label: "Swap via Soroswap", spec: starterSpec(5_000_000n) }]), ApiError);
    assertEquals([e.status, e.code, e.detail], [409, "not_enough_xlm_for_fee", { need: "1085100", spendable: "0", action: "swap" }]);
  } finally {
    Deno.env.delete("LITE_STARTER_SWAP");
  }
}));

// ------------------------------------------------------------------------------------------------ restores

const { NeedsRestore } = await import("../../supabase/functions/_shared/stellar.ts");

/** A restore preamble for `contracts`' instances: what a simulation answers when they are archived. */
function preamble(contracts: string[]) {
  const keys = contracts.map((c) =>
    xdr.LedgerKey.contractData(new xdr.LedgerKeyContractData({ contract: new Address(c).toScAddress(), key: xdr.ScVal.scvLedgerKeyContractInstance(), durability: xdr.ContractDataDurability.persistent() }))
  );
  return { minResourceFee: "5000", transactionData: new SorobanDataBuilder().setReadWrite(keys).setResources(0, 2_000, 2_000).build().toXDR("base64") };
}

/** A contract outside the allowlist. */
const STRANGER = "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526";
let archived: string[] = [];
registerBuilder("test_archived", () => Promise.reject(new NeedsRestore(preamble(archived))));
// A step of a real kind (launch_claim; launchpad.ts, whose builder isn't loaded here) whose simulation finds archived data.
registerBuilder("launch_claim", () => Promise.reject(new NeedsRestore(preamble(archived))));

Deno.test("a simulation that finds archived data puts a user-paid restore step before the step, which waits to be built", withCeilings(async () => {
  const user = USER.publicKey();
  horizonAccounts.set(user, horizonAccount(user, { xlm: "10000.0000000" }));
  rpc = (method) => {
    if (method === "getFeeStats") return { sorobanInclusionFee: { p90: "100" }, inclusionFee: { p90: "100" }, latestLedger: 1 };
    if (method === "getLedgerEntries") return accountEntry(user, 22096910953218048n);
    throw new Error(`unexpected RPC ${method}`);
  };
  replaceSql(fakeSql((q) => {
    if (q.startsWith("insert into lite.plans")) return [{ id: "3c0e2b9a-0000-4000-8000-000000000004", expires_at: new Date(Date.now() + 1_800_000) }];
    throw new Error(`unexpected query: ${q}`);
  }));
  archived = [ROUTER];
  const plan = await createPlan(user, "test", [{ label: "Swap", spec: { kind: "test_archived" } }]);
  const [restore, waiting] = plan.steps;
  assertEquals([restore.id, restore.label, restore.status, restore.stepKind, restore.feePayer, restore.reserveDelta], ["s1r", "Restore archived data for Swap", "built", "restore", "user", 0]);
  assertEquals([restore.intent?.kind, restore.intent?.ops, restore.intent?.display], ["restore", ["restoreFootprint"], { for: "Swap" }]);
  const tx = TransactionBuilder.fromXDR(restore.xdr!, PASS) as Transaction;
  assertEquals([tx.source, tx.operations[0].type, tx.fee], [user, "restoreFootprint", (100n + withResourceMargin(5_000n)).toString()]);
  assertEquals([waiting.id, waiting.status, waiting.xdr], ["s1", "pending", undefined]);
  assertEquals(plan.fees!.userMax, (BigInt(restore.maxFee!) + BigInt(waiting.maxFee!)).toString());

  // A first step pushed behind the restore was priced as built: it waits held to its class's ceiling, not an estimate.
  archived = [ROUTER];
  const claim = await createPlan(user, "test", [{ label: "Claim", spec: { kind: "launch_claim" } }]);
  assertEquals([claim.steps[1].id, claim.steps[1].stepKind, claim.steps[1].maxFee], ["s1", "launch_claim", String(POLICY.userCaps.launchClaim.maxFee)]);

  // A later step whose simulation finds archived data during the run waits behind its restore with the ceiling its
  // plan advertised, not its class's.
  replaceSql(fakeSql((q) => {
    if (q === "select kind, steps, expires_at from lite.plans where id = ? and address = ?") {
      return [{ kind: "test", steps: [
        { id: "s1", label: "Enable", spec: { kind: "trust", asset: USDC.classic! }, status: "done" },
        { id: "s2", label: "Claim", spec: { kind: "launch_claim" }, status: "pending", ceiling: "123456" },
      ], expires_at: new Date(Date.now() + 600_000) }];
    }
    if (q.startsWith("update lite.plans set steps")) return [];
    throw new Error(`unexpected query: ${q}`);
  }));
  const later = await buildStep(user, MAX_PLAN, "s2");
  assertEquals(later.steps.map((s) => [s.id, s.status, s.stepKind]), [["s1", "done", "trust"], ["s2r", "built", "restore"], ["s2", "pending", "launch_claim"]]);
  assertEquals(later.steps[2].maxFee, "123456");

  // A stored plan that names a step twice is never shown: the phone finds a step by its id.
  replaceSql(fakeSql((q) => {
    if (q === "select kind, steps, expires_at from lite.plans where id = ? and address = ?") {
      return [{ kind: "test", steps: [
        { id: "s1", label: "Enable", spec: { kind: "trust", asset: USDC.classic! }, status: "done" },
        { id: "s2", label: "Claim", spec: { kind: "launch_claim" }, status: "pending", ceiling: "123456" },
        { id: "s2r", label: "Restore", spec: { kind: "test_archived" }, status: "pending" },
      ], expires_at: new Date(Date.now() + 600_000) }];
    }
    if (q.startsWith("update lite.plans set steps")) return [];
    throw new Error(`unexpected query: ${q}`);
  }));
  // buildAt names its restore s2r2 beside a stored s2r: no two steps share an id, so the plan is shown.
  const unique = await buildStep(user, MAX_PLAN, "s2");
  assertEquals(unique.steps.map((s) => s.id), ["s1", "s2r2", "s2", "s2r"]);
  // Two later steps under one id: the step built is shown in no plan (500 plan_invalid).
  const twice = [
    { id: "s1", label: "Enable", spec: { kind: "trust", asset: USDC.classic! }, status: "done" },
    { id: "s2", label: "Claim", spec: { kind: "launch_claim" }, status: "pending", ceiling: "123456" },
    { id: "s3", label: "Enable", spec: { kind: "trust", asset: USDC.classic! }, status: "pending" },
    { id: "s3", label: "Enable again", spec: { kind: "trust", asset: USDC.classic! }, status: "pending" },
  ];
  replaceSql(fakeSql((q) => {
    if (q === "select kind, steps, expires_at from lite.plans where id = ? and address = ?") return [{ kind: "test", steps: twice, expires_at: new Date(Date.now() + 600_000) }];
    if (q.startsWith("update lite.plans set steps")) return [];
    throw new Error(`unexpected query: ${q}`);
  }));
  const dup = await assertRejects(() => buildStep(user, MAX_PLAN, "s2"), ApiError);
  assertEquals([dup.status, dup.code], [500, "plan_invalid"]);

  // Data that isn't the app's own is never restored by a user's step: the step's 409 needs_restore stands.
  archived = [STRANGER];
  const e = await assertRejects(() => createPlan(user, "test", [{ label: "Swap", spec: { kind: "test_archived" } }]), ApiError);
  assertEquals([e.status, e.code], [409, "needs_restore"]);
}));

// ------------------------------------------------------------------------------------------------ protocol upkeep

const ttl = await import("../../supabase/functions/_shared/ttl.ts");
const { env } = await import("../../supabase/functions/_shared/env.ts");

Deno.test("the rent rotation: each entry once, never-checked first, then the oldest check, at most perRun", () => {
  const e = (id: string) => ({ id });
  const last = new Map([["a", 300], ["b", 100], ["d", 100]]);
  assertEquals(ttl.rotation([e("a"), e("b"), e("c"), e("a"), e("d")], last, 3).map((x) => x.id), ["c", "b", "d"]);
  assertEquals(ttl.rotation([e("a"), e("b")], new Map(), 400).map((x) => x.id), ["a", "b"]);
  const policy = { thresholdDays: 10 };
  assertEquals([ttl.needsExtending(1_000 + 10 * 17_280 - 1, 1_000, policy), ttl.needsExtending(1_000 + 10 * 17_280, 1_000, policy)], [true, false]);
});

/** A contract-data key as [contract, durability, the DataKey variant's name and values]. */
function described(k: xdr.LedgerKey) {
  const d = k.contractData();
  return [Address.fromScAddress(d.contract()).toString(), d.durability().name, (d.key().vec() ?? []).map((v) => v.switch().name === "scvSymbol" ? v.sym().toString() : v.switch().name === "scvU32" ? v.u32() : Address.fromScVal(v).toString())];
}

Deno.test("the keys the keeper keeps alive: a launch's Launch and Curve entries, a quote's settings and protocol fees, persistent, in their contracts", () => {
  const pad = TESTNET.contracts.launchpad!;
  const token = "CBGQQP6JNUGWZAJVCWUAEEKIY7IR3PUBSKCYIZLE3DHVLLKRPYI33X2V";
  assertEquals(ttl.launchKeys(pad, token).map(described), [[pad, "persistent", ["Launch", token]], [pad, "persistent", ["Curve", token]]]);
  assertEquals(described(ttl.quoteKey(pad, XLM_SAC)), [pad, "persistent", ["Quote", XLM_SAC]]);
  assertEquals(described(ttl.quoteKey(pad, USDC.contract)), [pad, "persistent", ["Quote", USDC.contract]]);
  assertEquals(described(ttl.protocolFeesKey(pad, USDC.contract)), [pad, "persistent", ["ProtocolFees", USDC.contract]]);
});

Deno.test("what the keeper keeps alive: the deployment's instances and code, each quote's settings and protocol fees, and live launches", async () => {
  const pad = TESTNET.contracts.launchpad!;
  const [quiet, graduated, pool] = ["CBGQQP6JNUGWZAJVCWUAEEKIY7IR3PUBSKCYIZLE3DHVLLKRPYI33X2V", "CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526", ROUTER];
  replaceSql(fakeSql((q, ps) => {
    if (q.startsWith("select l.token, l.pair from lite.launches l")) {
      assertEquals(ps, [90]);
      return [{ token: quiet, pair: null }, { token: graduated, pair: pool }];
    }
    // Contracts v2's rows (migration 20261015000012) aren't here: v2's own entries are its paths and quotes.
    if (q === "select to_regclass(?) is not null as present") return [{ present: false }];
    throw new Error(`unexpected query: ${q}`);
  }));
  // Soroswap's code isn't read here: v2's paths go without it.
  rpc = (method) => {
    throw new Error(`unexpected RPC ${method}`);
  };
  const entries = await ttl.upkeepEntries();
  // After v1's, testnet's v2 deployment adds its own (ttl.ts v2UpkeepEntries, tested in indexer_v2.test.ts).
  const v2 = await ttl.v2UpkeepEntries(env.network);
  assert(v2.length > 0, "testnet has a v2 deployment");
  assertEquals(entries.slice(entries.length - v2.length).map((e) => e.label), v2.map((e) => e.label));
  assertEquals(entries.slice(0, entries.length - v2.length).map((e) => e.label), [
    "instance launchpad",
    "code launchpad",
    "code launch token",
    "quote launchpad XLM",
    "protocol fees XLM",
    "quote launchpad USDC",
    "protocol fees USDC",
    `instance ${quiet}`,
    `launch ${quiet}`,
    `curve ${quiet}`,
    `instance ${graduated}`,
    `launch ${graduated}`,
    `curve ${graduated}`,
    `instance pool ${pool}`,
  ]);
  const key = (label: string) => entries.find((e) => e.label === label)!.key.toXDR("base64");
  assertEquals(key("quote launchpad XLM"), ttl.quoteKey(pad, XLM_SAC).toXDR("base64"));
  assertEquals(key("protocol fees USDC"), ttl.protocolFeesKey(pad, USDC.contract).toXDR("base64"));
  assertEquals(key("quote launchpad USDC"), ttl.quoteKey(pad, USDC.contract).toXDR("base64"));
});

Deno.test("an upkeep run: checks the oldest first, extends the low entries from the keeper's account with prepare()'s headroom, logs it, records each check", withCeilings(async () => {
  const latest = 1_000_000;
  const low = ttl.instanceKey(ROUTER);
  const fine = ttl.instanceKey(TESTNET.contracts.launchpad!);
  const gone = ttl.instanceKey(TESTNET.contracts.soroswapFactory);
  // Past its TTL, so archived, though RPC still returns it: no extension can reach it.
  const lapsed = ttl.quoteKey(TESTNET.contracts.launchpad!, XLM_SAC);
  const keeperAddress = SPONSOR.publicKey();
  const sent: Transaction[] = [];
  rpc = (method, params) => {
    switch (method) {
      case "getFeeStats":
        return { sorobanInclusionFee: { p90: "100" }, inclusionFee: { p90: "100" }, latestLedger: latest };
      case "getLedgerEntries": {
        const keys = (params.keys as string[]).map((k) => xdr.LedgerKey.fromXDR(k, "base64"));
        if (keys[0].switch().name === "account") return accountEntry(keeperAddress, 77n);
        const live = new Map([[low.toXDR("base64"), latest + 17_280], [fine.toXDR("base64"), latest + 20 * 17_280], [lapsed.toXDR("base64"), latest - 1]]);
        const entries = keys.filter((k) => live.has(k.toXDR("base64"))).map((k) => ({
          key: k.toXDR("base64"),
          xdr: xdr.LedgerEntryData.contractData(new xdr.ContractDataEntry({ ext: new xdr.ExtensionPoint(0), contract: k.contractData().contract(), key: k.contractData().key(), durability: k.contractData().durability(), val: xdr.ScVal.scvVoid() })).toXDR("base64"),
          lastModifiedLedgerSeq: 1,
          liveUntilLedgerSeq: live.get(k.toXDR("base64")),
        }));
        return { entries, latestLedger: latest };
      }
      case "simulateTransaction": {
        const tx = TransactionBuilder.fromXDR(params.transaction, PASS) as Transaction;
        const fp = (tx.toEnvelope().v1().tx().ext().sorobanData() as xdr.SorobanTransactionData).resources().footprint();
        return { latestLedger: latest, minResourceFee: "20000", transactionData: new SorobanDataBuilder().setReadOnly(fp.readOnly()).setResources(0, 500, 0).build().toXDR("base64"), results: [{ auth: [], xdr: xdr.ScVal.scvVoid().toXDR("base64") }], events: [] };
      }
      case "sendTransaction": {
        const tx = TransactionBuilder.fromXDR(params.transaction, PASS) as Transaction;
        sent.push(tx);
        return { status: "PENDING", hash: tx.hash().toString("hex"), latestLedger: latest, latestLedgerCloseTime: "0" };
      }
      case "getTransaction": {
        const result = new xdr.TransactionResult({ feeCharged: xdr.Int64.fromString("70150"), result: xdr.TransactionResultResult.txSuccess([]), ext: new xdr.TransactionResultExt(0) });
        const meta = new xdr.TransactionMeta(3, new xdr.TransactionMetaV3({ ext: new xdr.ExtensionPoint(0), txChangesBefore: [], operations: [], txChangesAfter: [], sorobanMeta: null }));
        return { status: "SUCCESS", latestLedger: latest, latestLedgerCloseTime: "0", oldestLedger: 1, oldestLedgerCloseTime: "0", ledger: latest + 1, createdAt: "0", applicationOrder: 1, feeBump: false, envelopeXdr: sent[0].toEnvelope().toXDR("base64"), resultXdr: result.toXDR("base64"), resultMetaXdr: meta.toXDR("base64") };
      }
    }
    throw new Error(`unexpected RPC ${method}`);
  };
  const seen: { q: string; ps: unknown[] }[] = [];
  replaceSql(fakeSql((q, ps) => {
    seen.push({ q, ps });
    if (q.startsWith("select key, checked_at from lite.ttl_checks")) return [{ key: fine.toXDR("base64"), checked_at: new Date("2026-10-01T00:00:00Z") }];
    if (q === "select to_regclass(?) is not null as present") return [{ present: true }];
    if (q.startsWith("insert into lite.keeper_log") || q.startsWith("insert into lite.ttl_checks") || q.startsWith("delete from lite.ttl_checks")) return [];
    throw new Error(`unexpected query: ${q}`);
  }));
  const entries = [{ key: fine, label: "instance launchpad" }, { key: low, label: "instance router" }, { key: gone, label: "instance factory" }, { key: lapsed, label: "quote launchpad XLM" }];
  const report = await ttl.upkeep(entries, { thresholdDays: 10, extendToDays: 30, perRun: 400, idleDays: 90 }, Date.now() + 10_000);
  assertEquals([report.entries, report.checked, report.low, report.extended, report.missing, report.fee, report.hashes.length], [4, 4, 1, 1, 2, "70150", 1]);
  // One extension, from the keeper's account, of the low entry only.
  assertEquals(sent.length, 1);
  const op = sent[0].operations[0] as any;
  const fp = (sent[0].toEnvelope().v1().tx().ext().sorobanData() as xdr.SorobanTransactionData).resources().footprint();
  assertEquals([sent[0].source, op.type, op.extendTo, fp.readOnly().map((k) => k.toXDR("base64"))], [keeperAddress, "extendFootprintTtl", 30 * 17_280, [low.toXDR("base64")]]);
  // What it declares: the simulation's 0 instructions, 500 bytes read and 0 written with prepare()'s headroom, its
  // minimum resource fee of 20,000 × 1.15 + 50,000, and the inclusion bid of 100.
  assertEquals([resourcesOf(sent[0]), sent[0].fee], [{ instructions: 100_000, readBytes: 1_600, writeBytes: 1_000, resourceFee: 73_000n }, "73100"]);
  const logged = seen.find((s) => s.q.startsWith("insert into lite.keeper_log"))!;
  assertEquals(logged.ps.slice(0, 3), [sent[0].hash().toString("hex"), "ttl", keeperAddress]);
  // Every entry checked is recorded (in the order checked: never-checked first), the extended one at its new TTL; the
  // checks of entries no longer kept go.
  const [f, l, g, x] = [fine, low, gone, lapsed].map((k) => k.toXDR("base64"));
  const recorded = seen.find((s) => s.q.startsWith("insert into lite.ttl_checks"))!;
  assertEquals(recorded.ps, [
    [l, g, x, f],
    ["instance router", "instance factory", "quote launchpad XLM", "instance launchpad"],
    [latest + 30 * 17_280, null, latest - 1, latest + 20 * 17_280],
  ]);
  assertEquals(seen.find((s) => s.q.startsWith("delete from lite.ttl_checks"))!.ps, [[f, l, g, x]]);
}));

Deno.test("a plan whose steps share an id is never shown: the phone finds each step by its id", () => {
  assertEquals(uniqueStepIds([{ id: "s1" }, { id: "s1r" }, { id: "s2" }]), true);
  assertEquals(uniqueStepIds([{ id: "s1" }, { id: "s2" }, { id: "s1" }]), false);
});

// ------------------------------------------------------------------------------------------------ Max and later steps

const MAX_PLAN = "3c0e2b9a-0000-4000-8000-00000000000a";

/** The database for plans made from the fee defaults (no history): every plan stored is answered with an id. */
function noHistory() {
  replaceSql(fakeSql((q) => {
    if (q.startsWith("select step_kind, percentile_disc(0.9)")) return [];
    if (q.startsWith("insert into lite.plans")) return [{ id: MAX_PLAN, expires_at: new Date(Date.now() + 1_800_000) }];
    throw new Error(`unexpected query: ${q}`);
  }));
}

/** A Disperse batch as its builder would make it: a contract call declaring `resourceFee`, sending its payouts' XLM. */
registerBuilder("disperse", (u, spec) => {
  const total = (spec.payouts as { amount: string }[]).reduce((sum, p) => sum + BigInt(p.amount), 0n);
  const tx = new TransactionBuilder(new Account(u, "22096910953218048"), { fee: "100", networkPassphrase: PASS })
    .addOperation(Operation.invokeContractFunction({ contract: XLM_SAC, function: "transfer", args: [nativeToScVal(Address.fromString(u)), nativeToScVal(Address.fromString(OTHER.publicKey())), nativeToScVal(total, { type: "i128" })] }))
    .setSorobanData(new SorobanDataBuilder().setResourceFee(400_000).build())
    .setTimeout(600)
    .build();
  return Promise.resolve({ tx, intent: { kind: "payment", summary: "", spend: { [XLM_SAC]: total.toString() }, calls: [{ contract: XLM_SAC, fn: "transfer" }], to: OTHER.publicKey() } });
});

Deno.test("Max keeps back what the server counts: an XLM swap behind an Enable step, and an XLM dispersal of full batches, each accepted at the phone's Max", withCeilings(async () => {
  noHistory();
  const user = Keypair.random().publicKey();
  bids("100", user);
  horizonAccounts.set(user, horizonAccount(user, { xlm: "100.0000000" }));
  const spendable = 99n * ONE;
  // What the phone keeps back (LiteStore.maxAmount): each step at its kind's ceiling as GET /v1/fees serves it, an
  // Enable step's for each new reserve, and the reserves.
  const served = (await fees.feesView()).ceilings;
  const reserve = 5_000_000n;

  // A swap of XLM into USDC, not enabled yet: Enable, then the swap.
  const keep = BigInt(served.swap_soroswap!) + BigInt(served.trust!) + reserve;
  const swap = (amountIn: bigint) => [
    { label: "Enable USDC", spec: { kind: "trust", asset: USDC.classic! } },
    { label: "Swap", spec: { kind: "swap_soroswap", sell: "XLM", buy: "USDC", amountIn: amountIn.toString() } },
  ];
  const plan = await createPlan(user, "swap", swap(spendable - keep));
  assertEquals(plan.steps[1].maxFee, served.swap_soroswap, "the later step is advertised at the ceiling the phone kept back");
  // The server counts the built Enable at its own fee, under its ceiling: the phone's Max leaves that much unspent,
  // never less than the server needs.
  const slack = BigInt(served.trust!) - BigInt(plan.steps[0].maxFee!);
  assert(slack >= 0n, `the Enable's fee ${plan.steps[0].maxFee} is within its ceiling ${served.trust}`);
  await createPlan(user, "swap", swap(spendable - keep + slack));
  const over = await assertRejects(() => createPlan(user, "swap", swap(spendable - keep + slack + 1n)), ApiError);
  assertEquals(over.code, "not_enough_xlm");

  // A dispersal of three full batches of XLM: three of the batch ceiling, which bounds the built first batch too.
  const size = TESTNET.limits.disperseBatch;
  const batches = (amount: bigint) =>
    Array.from({ length: 3 }, (_, b) => ({
      label: `Batch ${b + 1}`,
      spec: { kind: "disperse", asset: "XLM", payouts: Array.from({ length: size }, (_, i) => ({ to: OTHER.publicKey(), amount: (b === 2 && i === size - 1 ? amount - BigInt(size * 3 - 1) : 1n).toString() })) },
    }));
  const keepBatches = 3n * BigInt(served.disperse!);
  assertEquals(BigInt(served.disperse!), POLICY.userCaps.disperse.maxFee, "a full batch's ceiling is its class's");
  const dispersal = await createPlan(user, "disperse", batches(spendable - keepBatches));
  assertEquals(dispersal.steps.slice(1).map((s) => s.maxFee), [served.disperse, served.disperse]);
  fees.resetInclusionFees();
}));

Deno.test("a later step's advertised ceiling follows today's bid, so a surge doesn't refuse it after the steps before it went out", withCeilings(async () => {
  noHistory();
  const user = Keypair.random().publicKey();
  horizonAccounts.set(user, horizonAccount(user, { xlm: "100.0000000" }));
  const steps = [
    { label: "Enable USDC", spec: { kind: "trust", asset: USDC.classic! } },
    { label: "Swap", spec: { kind: "swap_sdex", sell: "XLM", buy: "USDC", amountIn: ONE.toString() } },
  ];
  for (const [p90, ceiling] of [["100", "15150"], ["1000", "16500"], ["9000", String(POLICY.userCaps.classic.maxFee)]] as const) {
    bids(p90, user);
    const plan = await createPlan(user, "swap", steps);
    assertEquals(plan.steps[1].maxFee, ceiling, `bid ${p90}`);
    assert(BigInt(plan.steps[1].maxFee!) >= BigInt(p90), "a classic step at today's bid fits its ceiling");
  }
  fees.resetInclusionFees();
}));

Deno.test("a later step built above the ceiling the plan advertised is 422 before anything is stored: fee_too_high for the bid, fee_above_advertised for its own size, both of which may pass later", withCeilings(async () => {
  const user = USER.publicKey();
  registerBuilder("test_later", (u, spec) => {
    const tx = new TransactionBuilder(new Account(u, "22096910953218048"), { fee: "100", networkPassphrase: PASS })
      .addOperation(Operation.invokeContractFunction({ contract: XLM_SAC, function: "transfer", args: [nativeToScVal(Address.fromString(u)), nativeToScVal(Address.fromString(OTHER.publicKey())), nativeToScVal(1n, { type: "i128" })] }))
      .setSorobanData(new SorobanDataBuilder().setResourceFee(Number(spec.resourceFee)).build())
      .setTimeout(600)
      .build();
    return Promise.resolve({ tx, intent: { kind: "payment", summary: "", spend: { [XLM_SAC]: "1" }, calls: [{ contract: XLM_SAC, fn: "transfer" }], to: OTHER.publicKey() } });
  });
  // Today's bid at the inclusion cap: 45,000 of resource fee fits the step's ceiling (50,000), the bid takes it over.
  bids("10000", user);
  horizonAccounts.set(user, horizonAccount(user, { xlm: "100.0000000" }));
  // Within its class's ceiling, its own size above the advertised one is fee_above_advertised (try again shortly), not
  // fee_above_ceiling (the class's ceiling, which trying again won't change).
  for (const [resourceFee, code] of [[45_000, "fee_too_high"], [60_000, "fee_above_advertised"]] as const) {
    const done = { id: "s1", label: "Enable", spec: { kind: "trust", asset: USDC.classic! }, status: "done" };
    const later = { id: "s2", label: "Send", spec: { kind: "test_later", resourceFee }, status: "pending", ceiling: "50000" };
    replaceSql(fakeSql((q) => {
      if (q === "select kind, steps, expires_at from lite.plans where id = ? and address = ?") return [{ kind: "test", steps: [done, later], expires_at: new Date(Date.now() + 600_000) }];
      if (q.startsWith("select step_kind, percentile_disc(0.9)")) return [];
      throw new Error(`unexpected query: ${q}`);
    }));
    const e = await assertRejects(() => buildStep(user, MAX_PLAN, "s2"), ApiError);
    assertEquals([e.status, e.code, e.detail], [422, code, { fee: String(resourceFee + 10_000), max: "50000" }], String(resourceFee));
  }
  // A later step the account can't pay for is refused with the plan's kind, as at createPlan, so a swap's copy never
  // sends the user to a swap for its fee.
  fees.resetInclusionFees();
  bids("100", user);
  horizonAccounts.set(user, horizonAccount(user, { xlm: "1.0000000" }));
  const done = { id: "s1", label: "Enable", spec: { kind: "trust", asset: USDC.classic! }, status: "done" };
  const later = { id: "s2", label: "Swap", spec: { kind: "test_later", resourceFee: 30_000 }, status: "pending", ceiling: "50000" };
  replaceSql(fakeSql((q) => {
    if (q === "select kind, steps, expires_at from lite.plans where id = ? and address = ?") return [{ kind: "swap", steps: [done, later], expires_at: new Date(Date.now() + 600_000) }];
    if (q.startsWith("select step_kind, percentile_disc(0.9)")) return [];
    throw new Error(`unexpected query: ${q}`);
  }));
  const short = await assertRejects(() => buildStep(user, MAX_PLAN, "s2"), ApiError);
  assertEquals([short.status, short.code, (short.detail as { action?: string }).action], [409, "not_enough_xlm_for_fee", "swap"]);
  fees.resetInclusionFees();
}));

Deno.test("the card's starter state asks what the build would: a Soroswap swap's fee within the starter's cap, and the request's IP", async () => {
  const { accountView } = await import("../../supabase/functions/_shared/account.ts");
  const user = Keypair.random().publicKey();
  for (const [refusal, ip, state] of [[null, "198.51.100.11", "available"], ["once", "198.51.100.11", "used"], ["ip", "198.51.100.11", "unavailable"], ["ceiling", null, "unavailable"]] as const) {
    starterNetwork(user);
    const asked: unknown[][] = [];
    replaceSql(fakeSql((q, ps) => {
      if (q.startsWith("select lite.sponsorship_refusal(")) {
        asked.push(ps);
        return [{ refusal }];
      }
      if (q.startsWith("select step_kind, percentile_disc(0.9)")) return [];
      // The account's launch coins and its faucet claim: none.
      return [];
    }));
    try {
      const view = await accountView(user, "owner", ip);
      assertEquals(view.firstFunding?.starterSwap, state, String(refusal));
      // The fee asked: a Soroswap swap's estimate (its default, 500,000), within the starter's cap; the IP as given.
      assertEquals([asked[0][1], asked[0][3]], ["starter", "500000"], String(refusal));
      assertEquals(asked[0][2] === null, ip === null, "the request's IP, hashed, when there is one");
    } finally {
      Deno.env.delete("LITE_STARTER_SWAP");
    }
  }
});

Deno.test("a keeper's bid is the network's p90, never above the inclusion cap: a surge makes it wait, never pay any rate", async () => {
  bids("150");
  assertEquals(await fees.keeperBid(), 150n);
  bids("2000000");
  assertEquals(await fees.keeperBid(), POLICY.maxInclusionPerOp);
  fees.resetInclusionFees();
});
