// What a settled step delivered and where it counts (docs/DESIGN-stellar-parity.md §6.11, §12.5): amountOut from an
// SDEX path payment's result (fee-bumped too), Soroswap's Vec<i128>, Aquarius's u128, the curve's buy and sell, and what
// a Blend withdrawal paid (its pool's withdraw event, from a whole withdrawal recorded on testnet); the
// section of each intent kind; a failure's code as Horizon names it, the names the phone's copy is keyed on (§6.13);
// settle() recording status, fee, outcome, the plan step and the sponsorship; and GET /v1/tx/:hash answering the
// contract's TxStatus (fixture tx-status.json), a failure with its code.
import { Account, Asset, Keypair, nativeToScVal, Operation, TransactionBuilder, xdr } from "@stellar/stellar-sdk";
import { assertEquals } from "jsr:@std/assert@1";
import { fakeSql, setTestEnv, USER } from "../fixtures/routes/harness.ts";

setTestEnv();
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { outcomeOf, sectionOf, settle, trackTx } = await import("../../supabase/functions/_shared/plans.ts");
const { resultCode, txStatus } = await import("../../supabase/functions/_shared/stellar.ts");

const fixture = JSON.parse(await Deno.readTextFile(new URL("../fixtures/api/tx-status.json", import.meta.url)));

/** RPC's getTransaction answer for a withdrawal of a whole Earn position, sent on testnet on 2026-10-19 by the e2e
 *  earn phase on a package's local stack (ledger 5280952). Built when the account supplied 600001129 stroops of XLM,
 *  which it declared it receives; it landed 106 stroops of interest later, and Blend paid 600001235 (the pool's
 *  withdraw event; Horizon credits the account 60.0001235 XLM). Blend's submit returned the positions left: none. */
const WITHDRAW_ALL = JSON.parse(await Deno.readTextFile(new URL("../fixtures/rpc/get-transaction.earn-withdraw-all.json", import.meta.url)));
const BLEND_POOL = "CCEBVDYM32YNYCVNRXQKDFFPISJJCV557CDZEIRBEE4NCV4KHPQ44HGF";

/** RPC answers getTransaction with `result`. */
function rpcAnswers(result: unknown): void {
  globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
    const req = input instanceof Request ? input : new Request(String(input), init);
    const body = await req.json();
    if (body.method !== "getTransaction") throw new Error(`unexpected RPC ${body.method}`);
    return Response.json({ jsonrpc: "2.0", id: body.id, result });
  }) as typeof fetch;
}

/** A transaction result whose one operation is a pathPaymentStrictSend that delivered `amount`. */
function sdexResult(amount: string, feeBumped = false): string {
  const last = new xdr.SimplePaymentResult({ destination: Keypair.random().xdrAccountId(), asset: Asset.native().toXDRObject(), amount: xdr.Int64.fromString(amount) });
  const op = xdr.OperationResult.opInner(
    xdr.OperationResultTr.pathPaymentStrictSend(xdr.PathPaymentStrictSendResult.pathPaymentStrictSendSuccess(new xdr.PathPaymentStrictSendResultSuccess({ offers: [], last }))),
  );
  const fee = xdr.Int64.fromString("200");
  const result = feeBumped
    ? xdr.TransactionResultResult.txFeeBumpInnerSuccess(
      new xdr.InnerTransactionResultPair({
        transactionHash: Buffer.alloc(32),
        result: new xdr.InnerTransactionResult({ feeCharged: fee, result: xdr.InnerTransactionResultResult.txSuccess([op]), ext: new xdr.InnerTransactionResultExt(0) }),
      }),
    )
    : xdr.TransactionResultResult.txSuccess([op]);
  return new xdr.TransactionResult({ feeCharged: fee, result, ext: new xdr.TransactionResultExt(0) }).toXDR("base64");
}

Deno.test("amountOut: an SDEX path payment's last amount, from the result, fee-bumped or not", () => {
  assertEquals(outcomeOf("swap_sdex", { resultXdr: sdexResult("1903400") }), { amountOut: "1903400" });
  assertEquals(outcomeOf("swap_sdex", { resultXdr: sdexResult("77", true) }), { amountOut: "77" });
  assertEquals(outcomeOf("swap_sdex", { resultXdr: undefined }), { amountOut: null });
  assertEquals(outcomeOf("swap_sdex", { resultXdr: "not xdr" }), { amountOut: null });
});

Deno.test("amountOut: Soroswap's last amount, Aquarius's u128, the curve's tokens or quote out; others' return value", () => {
  assertEquals(outcomeOf("swap_soroswap", { returnValue: [100000000n, 18938032n] }), { amountOut: "18938032" });
  assertEquals(outcomeOf("swap_soroswap", { returnValue: [] }), { amountOut: null });
  assertEquals(outcomeOf("swap_aquarius", { returnValue: 18938032n }), { amountOut: "18938032" });
  assertEquals(outcomeOf("launch_buy", { returnValue: 120000000000n }), { amountOut: "120000000000" });
  assertEquals(outcomeOf("launch_buy", { returnValue: { tokens_out: 5n, used: 9n } }), { amountOut: "5" });
  assertEquals(outcomeOf("launch_sell", { returnValue: 4200n }), { amountOut: "4200" });
  assertEquals(outcomeOf("launch_sell", { returnValue: { quote_out: 7n } }), { amountOut: "7" });
  assertEquals(outcomeOf("launch_claim", { returnValue: 31n }), { amountOut: "31" });
  // A new launch's or Moment's id is no amount; a classic step returns nothing.
  assertEquals(outcomeOf("launch_create", { returnValue: "CBGQQP6JNUGWZAJVCWUAEEKIY7IR3PUBSKCYIZLE3DHVLLKRPYI33X2V" }), { amountOut: null });
  assertEquals(outcomeOf("payment", { returnValue: undefined }), { amountOut: null });
  assertEquals(outcomeOf(null, { returnValue: { a: 1 } }), { amountOut: null });
});

Deno.test("amountOut: a Blend withdrawal is what its pool's withdraw event paid, read from the settled transaction (its events, or its meta)", async () => {
  rpcAnswers(WITHDRAW_ALL);
  const settled = await txStatus(WITHDRAW_ALL.txHash);
  assertEquals([settled.status, settled.returnValue], ["SUCCESS", { collateral: {}, liabilities: {}, supply: {} }]);
  assertEquals(settled.events?.map((e) => [e.contract, e.topics[0]]), [[BLEND_POOL, "withdraw"], ["CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC", "transfer"]]);
  assertEquals(outcomeOf("blend_submit_withdraw", settled), { amountOut: "600001235" }, "what Blend paid, not the 600001129 declared");
  // An RPC that sends no `events`: the same event from the transaction's meta (v4 here).
  rpcAnswers({ ...WITHDRAW_ALL, events: undefined });
  assertEquals(outcomeOf("blend_submit_withdraw", await txStatus(WITHDRAW_ALL.txHash)), { amountOut: "600001235" });
  // A deposit delivers nothing; a withdraw event no Blend pool of the network emitted, or one that isn't an amount, is
  // no payment.
  assertEquals(outcomeOf("blend_submit_deposit", settled), { amountOut: null });
  const event = settled.events![0];
  assertEquals(outcomeOf("blend_submit_withdraw", { events: [{ ...event, contract: "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC" }] }), { amountOut: null });
  assertEquals(outcomeOf("blend_submit_withdraw", { events: [{ ...event, data: "600001235" }] }), { amountOut: null });
  assertEquals(outcomeOf("blend_submit_withdraw", { events: [] }), { amountOut: null });
  assertEquals(outcomeOf("blend_submit_withdraw", {}), { amountOut: null });
});

Deno.test("settle: a withdrawal of a whole Earn position records what Blend paid", async () => {
  const seen = settleDb(null);
  rpcAnswers(WITHDRAW_ALL);
  const row = { hash: WITHDRAW_ALL.txHash, status: "pending", plan_id: null, step_id: null, step_kind: "blend_submit_withdraw", fee_payer: "user" };
  const settled = await settle(row, await txStatus(WITHDRAW_ALL.txHash));
  assertEquals([settled.status, settled.ledger, settled.result], ["success", 5_280_952, { amountOut: "600001235" }]);
  const update = seen.find((s) => s.q.startsWith("update lite.tx_log set status"))!;
  assertEquals(update.ps.slice(0, 2), ["success", 5_280_952]);
  assertEquals(update.ps[4], { amountOut: "600001235" });
});

Deno.test("sections: swaps by their sides, sends spot, setup and restores account, then each area's own", () => {
  const LAUNCH = "CBGQQP6JNUGWZAJVCWUAEEKIY7IR3PUBSKCYIZLE3DHVLLKRPYI33X2V";
  const launches = new Set([LAUNCH]);
  const swap = (spend: string, receive: string) => ({ kind: "swap", spend: { [spend]: "1" }, receive: { [receive]: "1" } });
  assertEquals(sectionOf(swap("CXLM", "CUSDC"), launches), "spot");
  assertEquals(sectionOf(swap("CXLM", LAUNCH), launches), "launch");
  assertEquals(sectionOf(swap(LAUNCH, "CXLM"), launches), "launch");
  const of = (kind: string) => sectionOf({ kind, spend: {} }, launches);
  assertEquals(
    ["payment", "trust", "activate", "faucet", "restore", "earn_deposit", "earn_withdraw", "launch_buy", "launch_create", "moment_collect", "moment_publish", "approve", "bridge_out", "other"].map(of),
    ["spot", "account", "account", "account", "account", "earn", "earn", "launch", "launch", "moments", "moments", "bridge", "bridge", null],
  );
});

/** A transaction result: `code`, or txFailed with these operations' results. */
function resultOf(code: xdr.TransactionResultResult | xdr.OperationResult[]): xdr.TransactionResult {
  const result = Array.isArray(code) ? xdr.TransactionResultResult.txFailed(code) : code;
  return new xdr.TransactionResult({ feeCharged: xdr.Int64.fromString("100"), result, ext: new xdr.TransactionResultExt(0) });
}

const opResult = (tr: xdr.OperationResultTr) => xdr.OperationResult.opInner(tr);
const LOW_RESERVE = opResult(xdr.OperationResultTr.changeTrust(xdr.ChangeTrustResult.changeTrustLowReserve()));
const PAID = opResult(xdr.OperationResultTr.payment(xdr.PaymentResult.paymentSuccess()));

Deno.test("a failure's code is Horizon's (§6.13): the transaction's own, else the first failed operation's, whatever the operation", () => {
  const code = (r: xdr.TransactionResultResult | xdr.OperationResult[]) => resultCode(resultOf(r));
  // The fee: not enough XLM for it, or a bid the network has outgrown.
  assertEquals([code(xdr.TransactionResultResult.txInsufficientBalance()), code(xdr.TransactionResultResult.txInsufficientFee())], ["tx_insufficient_balance", "tx_insufficient_fee"]);
  // Stellar's minimum balance, whichever operation needed the reserve.
  assertEquals(code([LOW_RESERVE]), "op_low_reserve");
  assertEquals(code([opResult(xdr.OperationResultTr.createAccount(xdr.CreateAccountResult.createAccountLowReserve()))]), "op_low_reserve");
  // Not enough of what is sent.
  assertEquals(code([opResult(xdr.OperationResultTr.payment(xdr.PaymentResult.paymentUnderfunded()))]), "op_underfunded");
  assertEquals(code([opResult(xdr.OperationResultTr.pathPaymentStrictSend(xdr.PathPaymentStrictSendResult.pathPaymentStrictSendUnderfunded()))]), "op_underfunded");
  // The first operation that failed names it.
  assertEquals(code([PAID, LOW_RESERVE]), "op_low_reserve");
  // A fee-bump's is its inner transaction's.
  const bumped = xdr.TransactionResultResult.txFeeBumpInnerFailed(
    new xdr.InnerTransactionResultPair({
      transactionHash: Buffer.alloc(32),
      result: new xdr.InnerTransactionResult({ feeCharged: xdr.Int64.fromString("100"), result: xdr.InnerTransactionResultResult.txFailed([LOW_RESERVE]), ext: new xdr.InnerTransactionResultExt(0) }),
    }),
  );
  assertEquals(code(bumped), "op_low_reserve");
  // Where Horizon's names aren't the code's own words.
  assertEquals(
    [
      code(xdr.TransactionResultResult.txNoAccount()),
      code([xdr.OperationResult.opNoAccount()]),
      code([opResult(xdr.OperationResultTr.createAccount(xdr.CreateAccountResult.createAccountAlreadyExist()))]),
      code([opResult(xdr.OperationResultTr.pathPaymentStrictSend(xdr.PathPaymentStrictSendResult.pathPaymentStrictSendUnderDestmin()))]),
      code([opResult(xdr.OperationResultTr.invokeHostFunction(xdr.InvokeHostFunctionResult.invokeHostFunctionTrapped()))]),
      code([opResult(xdr.OperationResultTr.invokeHostFunction(xdr.InvokeHostFunctionResult.invokeHostFunctionResourceLimitExceeded()))]),
      code([opResult(xdr.OperationResultTr.restoreFootprint(xdr.RestoreFootprintResult.restoreFootprintInsufficientRefundableFee()))]),
    ],
    ["tx_no_source_account", "op_no_source_account", "op_already_exists", "op_under_dest_min", "function_trapped", "resource_limit_exceeded", "insufficient_refundable_fee"],
  );
  assertEquals([code(xdr.TransactionResultResult.txBadSeq()), code(xdr.TransactionResultResult.txTooLate())], ["tx_bad_seq", "tx_too_late"]);
});

/** Records every query; answers the settle's own. */
function settleDb(steps: unknown[] | null) {
  const seen: { q: string; ps: unknown[] }[] = [];
  replaceSql(fakeSql((q, ps) => {
    seen.push({ q, ps });
    if (q.startsWith("update lite.tx_log set status")) return [{ hash: ps.at(-1) }];
    if (q === "select steps from lite.plans where id = ?") return steps ? [{ steps }] : [];
    if (q.startsWith("update lite.plans set steps") || q.startsWith("update lite.sponsorships")) return [];
    if (q.startsWith("select hash, status, plan_id")) return [{ hash: fixture.hash, status: "pending", plan_id: null, step_id: null, step_kind: "swap_soroswap", fee_payer: "user" }];
    throw new Error(`unexpected query: ${q}`);
  }));
  return seen;
}

Deno.test("settle: the status, ledger, fee charged and amountOut; the plan step done; a sponsor's transaction settles its sponsorship", async () => {
  const planId = crypto.randomUUID();
  const seen = settleDb([{ id: "s1", label: "Swap", spec: { kind: "swap_sdex" }, status: "submitted" }]);
  const row = { hash: "ab".repeat(32), status: "pending", plan_id: planId, step_id: "s1", step_kind: "swap_sdex", fee_payer: "sponsor" };
  const settled = await settle(row, { status: "SUCCESS", ledger: 5_201_234, feeCharged: "200", resultXdr: sdexResult("20000000", true) });
  assertEquals([settled.status, settled.fee_charged, settled.result], ["success", "200", { amountOut: "20000000" }]);
  const update = seen.find((s) => s.q.startsWith("update lite.tx_log set status"))!;
  assertEquals(update.ps, ["success", 5_201_234, "200", null, { amountOut: "20000000" }, "ab".repeat(32)]);
  const steps = seen.find((s) => s.q.startsWith("update lite.plans set steps"))!.ps[0] as { status: string }[];
  assertEquals(steps[0].status, "done");
  assertEquals(seen.find((s) => s.q.startsWith("update lite.sponsorships"))!.ps, ["success", "200", "ab".repeat(32)]);

  // A failed one delivers nothing, and fails its step.
  const seen2 = settleDb([{ id: "s1", label: "Swap", spec: { kind: "swap_sdex" }, status: "submitted" }]);
  const failed = await settle({ ...row, fee_payer: "user" }, { status: "FAILED", ledger: 5_201_235, feeCharged: "100", error: "op_under_dest_min" });
  assertEquals([failed.status, failed.result, failed.error], ["failed", { amountOut: null }, "op_under_dest_min"]);
  assertEquals((seen2.find((s) => s.q.startsWith("update lite.plans set steps"))!.ps[0] as { status: string }[])[0].status, "failed");
  assertEquals(seen2.some((s) => s.q.startsWith("update lite.sponsorships")), false);
});

Deno.test("GET /v1/tx/:hash settles a landed swap and answers the contract's TxStatus (tx-status.json)", async () => {
  settleDb(null);
  const envelope = new TransactionBuilder(new Account(USER.publicKey(), "1"), { fee: "100", networkPassphrase: "Test SDF Network ; September 2015" })
    .addOperation(Operation.bumpSequence({ bumpTo: "2" }))
    .setTimeout(600)
    .build()
    .toEnvelope()
    .toXDR("base64");
  const returnValue = nativeToScVal([100000000n, 18938032n], { type: ["i128", "i128"] as any });
  const meta = new xdr.TransactionMeta(
    3,
    new xdr.TransactionMetaV3({
      ext: new xdr.ExtensionPoint(0),
      txChangesBefore: [],
      operations: [],
      txChangesAfter: [],
      sorobanMeta: new xdr.SorobanTransactionMeta({ ext: new xdr.SorobanTransactionMetaExt(0), events: [], returnValue, diagnosticEvents: [] }),
    }),
  );
  const result = new xdr.TransactionResult({ feeCharged: xdr.Int64.fromString("41210"), result: xdr.TransactionResultResult.txSuccess([]), ext: new xdr.TransactionResultExt(0) });
  globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
    const req = input instanceof Request ? input : new Request(String(input), init);
    const body = await req.json();
    if (body.method !== "getTransaction") throw new Error(`unexpected RPC ${body.method}`);
    return Response.json({
      jsonrpc: "2.0",
      id: body.id,
      result: {
        status: "SUCCESS",
        latestLedger: 5_201_300,
        latestLedgerCloseTime: "1791971000",
        oldestLedger: 5_100_000,
        oldestLedgerCloseTime: "1791000000",
        ledger: 5_201_234,
        createdAt: "1791970900",
        applicationOrder: 1,
        feeBump: false,
        envelopeXdr: envelope,
        resultXdr: result.toXDR("base64"),
        resultMetaXdr: meta.toXDR("base64"),
      },
    });
  }) as typeof fetch;
  const status = await trackTx(USER.publicKey(), fixture.hash);
  assertEquals(JSON.parse(JSON.stringify(status, (_k, v) => (typeof v === "bigint" ? v.toString() : v))), fixture);
});

Deno.test("GET /v1/tx/:hash answers a failure with Horizon's code: a trustline Stellar's minimum balance couldn't hold is op_low_reserve", async () => {
  const seen = settleDb(null);
  const envelope = new TransactionBuilder(new Account(USER.publicKey(), "1"), { fee: "100", networkPassphrase: "Test SDF Network ; September 2015" })
    .addOperation(Operation.changeTrust({ asset: new Asset("USDC", Keypair.random().publicKey()) }))
    .setTimeout(600)
    .build()
    .toEnvelope()
    .toXDR("base64");
  const meta = new xdr.TransactionMeta(3, new xdr.TransactionMetaV3({ ext: new xdr.ExtensionPoint(0), txChangesBefore: [], operations: [], txChangesAfter: [], sorobanMeta: null }));
  globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
    const req = input instanceof Request ? input : new Request(String(input), init);
    const body = await req.json();
    if (body.method !== "getTransaction") throw new Error(`unexpected RPC ${body.method}`);
    return Response.json({
      jsonrpc: "2.0",
      id: body.id,
      result: {
        status: "FAILED",
        latestLedger: 5_201_300,
        latestLedgerCloseTime: "1791971000",
        oldestLedger: 5_100_000,
        oldestLedgerCloseTime: "1791000000",
        ledger: 5_201_236,
        createdAt: "1791970900",
        applicationOrder: 1,
        feeBump: false,
        envelopeXdr: envelope,
        resultXdr: resultOf([LOW_RESERVE]).toXDR("base64"),
        resultMetaXdr: meta.toXDR("base64"),
      },
    });
  }) as typeof fetch;
  const status = await trackTx(USER.publicKey(), fixture.hash);
  assertEquals(status, { hash: fixture.hash, status: "failed", ledger: 5_201_236, error: "op_low_reserve", feeCharged: "100", feePayer: "user", result: { amountOut: null } });
  assertEquals(seen.find((s) => s.q.startsWith("update lite.tx_log set status"))!.ps.slice(0, 4), ["failed", 5_201_236, "100", "op_low_reserve"]);
});
