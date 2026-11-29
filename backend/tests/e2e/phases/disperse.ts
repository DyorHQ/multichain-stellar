// disperse (docs/DESIGN-stellar-native.md §3): what each recipient needs (the bulk check), the refusals before signing
// (XLM under 1 XLM to a new account, a classic asset to a missing account or one without its trustline, an M… address, a
// contract that doesn't exist, more than the balance, one payout, more than 100), then three dispersals through the
// Disperse contract, each paid by the user: XLM to 3 recipients (two new accounts and a contract that exists: USDC's
// asset contract), XLM to 100 new accounts (2 batches of 50) and USDC to 50 accounts that enabled it (one full batch of
// a classic asset). Each batch's events, return value, fee and declared instructions are measured against the network's
// limits; every recipient's balance is read back; Activity lists one row per batch with its recipients.
import { Account, Asset, Keypair, MuxedAccount, Operation, rpc, StrKey, Transaction, TransactionBuilder, xdr } from "@stellar/stellar-sdk";
import type { E2E } from "../lite_e2e.ts";
import { client, expectFeePaidBy, expectRefusal, logged, setUp } from "./auth.ts";

/** A transaction's events and return value may total this many bytes (the network's limit, read 2026-11-15). */
const EVENTS_LIMIT = 16_384;
const INSTRUCTIONS_LIMIT = 400_000_000;

interface Measured {
  payouts: number;
  eventsBytes: number;
  returnBytes: number;
  feeCharged: bigint;
  maxFee: bigint;
  instructions: number;
  envelopeBytes: number;
}

const xlm = (stroops: bigint) => (Number(stroops) / 1e7).toFixed(4);

export default async function disperse(t: E2E): Promise<string> {
  await setUp(t);
  t.config ??= await t.api("GET", "/config");
  const { api, ONE, runPlan } = t;
  const { call } = client(t, t.token);
  const user = t.user.publicKey();
  const contract = t.config.contracts?.disperse;
  if (!contract) throw new Error("this deployment has no Disperse contract (config.contracts.disperse)");
  if (!(t.config.allowlist.disperse ?? []).includes(contract)) throw new Error("the allowlist doesn't list Disperse");
  const server = new rpc.Server(t.config.rpcUrl, { allowHttp: String(t.config.rpcUrl).startsWith("http://") });
  const usdc = t.config.assets.find((a: any) => a.id === "USDC");
  const usdcAsset = new Asset(usdc.classic.split(":")[0], usdc.classic.split(":")[1]);
  const fresh = (n: number) => Array.from({ length: n }, () => Keypair.random());
  const contractAddress = () => StrKey.encodeContract(Buffer.from(crypto.getRandomValues(new Uint8Array(32))));
  // Contracts that exist and that a dispersal may pay: for XLM, USDC's token contract; for USDC, XLM's. Never the asset's
  // own contract or Disperse itself (recipient_lost).
  const xlmContract = t.config.assets.find((a: any) => a.id === "XLM").contract as string;
  const usdcContract = usdc.contract as string;

  /** What the plan's steps did on chain, batch by batch. */
  async function measure(statuses: any[]): Promise<Measured[]> {
    const out: Measured[] = [];
    for (const status of statuses) {
      const r = (await server.getTransaction(status.hash)) as rpc.Api.GetSuccessfulTransactionResponse;
      const events = (r.events?.contractEventsXdr ?? []).flat();
      const tx = new Transaction(r.envelopeXdr, t.config.passphrase);
      const data = tx.toEnvelope().v1().tx().ext().sorobanData();
      const call = (tx.operations[0] as any).func.invokeContract() as xdr.InvokeContractArgs;
      out.push({
        payouts: call.args()[2].vec()!.length,
        eventsBytes: events.reduce((n, e) => n + e.toXDR().length, 0),
        returnBytes: r.returnValue ? r.returnValue.toXDR().length : 0,
        feeCharged: BigInt(status.feeCharged),
        maxFee: BigInt(tx.fee),
        instructions: data.resources().instructions(),
        envelopeBytes: r.envelopeXdr.toXDR().length,
      });
    }
    return out;
  }

  /** Plans and runs one dispersal, and checks each batch: its step, its log row, who paid, and what the call returned. */
  async function run(asset: string, payouts: { to: string; amount: bigint }[]): Promise<Measured[]> {
    const body = { asset, payouts: payouts.map((p) => ({ to: p.to, amount: p.amount.toString() })) };
    const plan = await api("POST", "/disperse", body);
    const batches = Math.ceil(payouts.length / 50);
    if (plan.kind !== "disperse" || plan.steps.length !== batches) throw new Error(`the plan: ${plan.kind}, ${plan.steps.length} steps for ${payouts.length} payouts`);
    const first = plan.steps[0];
    const want = body.payouts.slice(0, 50);
    if (first.stepKind !== "disperse" || first.feePayer !== "user" || JSON.stringify(first.intent.payouts) !== JSON.stringify(want)) {
      throw new Error(`the first step: ${JSON.stringify({ ...first, xdr: undefined }).slice(0, 400)}`);
    }
    if (plan.steps.slice(1).some((s: any) => s.xdr)) throw new Error("a later batch was built before the one before it confirmed");
    const statuses = await runPlan(plan);
    for (let i = 0; i < statuses.length; i++) {
      const s = statuses[i];
      const total = payouts.slice(i * 50, (i + 1) * 50).reduce((n, p) => n + p.amount, 0n);
      if (s.feePayer !== "user" || s.result?.amountOut !== total.toString()) throw new Error(`batch ${i + 1}'s status: ${JSON.stringify(s)}`);
      await expectFeePaidBy(t, s.hash, user, BigInt(s.feeCharged));
      const row = await logged(t, s.hash);
      if (row.fee_payer !== "user" || row.step_kind !== "disperse" || row.section !== "spot") throw new Error(`batch ${i + 1}'s log row: ${JSON.stringify(row)}`);
    }
    const measured = await measure(statuses);
    for (const m of measured) {
      if (m.eventsBytes + m.returnBytes > EVENTS_LIMIT) throw new Error(`a batch of ${m.payouts} emitted ${m.eventsBytes + m.returnBytes} bytes of events`);
    }
    return measured;
  }

  /** Each account's balance on the ledger: XLM, or the classic asset's trustline. Null where the entry is missing. */
  async function balances(addresses: string[], asset: Asset | null): Promise<(bigint | null)[]> {
    const keyOf = (a: string) => {
      const accountId = Keypair.fromPublicKey(a).xdrAccountId();
      return asset
        ? xdr.LedgerKey.trustline(new xdr.LedgerKeyTrustLine({ accountId, asset: asset.toTrustLineXDRObject() }))
        : xdr.LedgerKey.account(new xdr.LedgerKeyAccount({ accountId }));
    };
    const found = new Map<string, bigint>();
    for (let i = 0; i < addresses.length; i += 200) {
      const r = await server.getLedgerEntries(...addresses.slice(i, i + 200).map(keyOf));
      for (const e of r.entries) found.set(e.key.toXDR("base64"), BigInt((asset ? e.val.trustLine().balance() : e.val.account().balance()).toString()));
    }
    return addresses.map((a) => found.get(keyOf(a).toXDR("base64")) ?? null);
  }

  // 1. The bulk check: a new address, the user's own account and a contract, for XLM and for USDC.
  const [stranger] = fresh(1);
  const someContract = contractAddress();
  const asked = [stranger.publicKey(), user, someContract];
  const checkedXlm = await api("POST", "/disperse/check", { asset: "XLM", recipients: asked });
  const checkedUsdc = await api("POST", "/disperse/check", { asset: "USDC", recipients: asked });
  const expectXlm = [
    { address: asked[0], kind: "account", exists: false, trusts: null },
    { address: user, kind: "account", exists: true, trusts: null },
    { address: someContract, kind: "contract", exists: false, trusts: null },
  ];
  const expectUsdc = [{ ...expectXlm[0], trusts: false }, { ...expectXlm[1], trusts: true }, expectXlm[2]];
  if (JSON.stringify(checkedXlm.recipients) !== JSON.stringify(expectXlm)) throw new Error(`the XLM check: ${JSON.stringify(checkedXlm)}`);
  if (JSON.stringify(checkedUsdc.recipients) !== JSON.stringify(expectUsdc)) throw new Error(`the USDC check: ${JSON.stringify(checkedUsdc)}`);

  // 2. Refused before anything is built. Every recipient's problem comes before the balance: each is the list's to fix,
  //    whatever the account holds, and a contract that doesn't exist would keep anything sent to it.
  // A dispersal pays at least 2: each refused payout goes with one the user could make, 1 stroop to its own account.
  const one = (to: string, amount: bigint) => [{ to: user, amount: "1" }, { to, amount: amount.toString() }];
  const muxed = new MuxedAccount(new Account(user, "0"), "7").accountId();
  expectRefusal(await call("POST", "/disperse", { asset: "XLM", payouts: one(stranger.publicKey(), ONE / 2n) }), 400, "too_small", "0.5 XLM to an account that doesn't exist");
  expectRefusal(await call("POST", "/disperse", { asset: "USDC", payouts: one(stranger.publicKey(), 100n) }), 409, "recipient_missing", "USDC to an account that doesn't exist");
  expectRefusal(await call("POST", "/disperse", { asset: "XLM", payouts: one(muxed, ONE) }), 400, "muxed_unsupported", "a payout to an M… address");
  expectRefusal(await call("POST", "/disperse/check", { asset: "XLM", recipients: [muxed] }), 400, "muxed_unsupported", "the check of an M… address");
  expectRefusal(await call("POST", "/disperse", { asset: "XLM", payouts: one(someContract, ONE) }), 409, "recipient_no_contract", "XLM to a contract that doesn't exist");
  expectRefusal(await call("POST", "/disperse", { asset: "USDC", payouts: one(someContract, 10n ** 15n) }), 409, "recipient_no_contract", "a contract that doesn't exist, before the balance");
  expectRefusal(await call("POST", "/disperse", { asset: "USDC", payouts: one(user, 10n ** 15n) }), 409, "not_enough_balance", "more USDC than the account holds");
  expectRefusal(await call("POST", "/disperse", { asset: "XLM", payouts: [] }), 400, "bad_payouts", "an empty list");
  expectRefusal(await call("POST", "/disperse", { asset: "XLM", payouts: [{ to: user, amount: "1" }] }), 422, "too_few_payouts", "one payout");
  expectRefusal(await call("POST", "/disperse", { asset: "XLM", payouts: Array.from({ length: 101 }, () => ({ to: someContract, amount: "1" })) }), 400, "too_many_payouts", "101 payouts");

  // 3. XLM to 3: two new accounts (the first also paid a second time, under 1 XLM, once it exists) and a contract that
  //    exists (USDC's asset contract, which holds XLM sent to it as its balance).
  const [a, b] = fresh(2);
  const existingContract: string = usdc.contract;
  if (!StrKey.isValidContract(existingContract)) throw new Error(`USDC's asset contract in the config: ${existingContract}`);
  const three = [
    { to: a.publicKey(), amount: ONE },
    { to: b.publicKey(), amount: (5n * ONE) / 2n },
    { to: existingContract, amount: (3n * ONE) / 10n },
  ];
  const m3 = await run("XLM", three);
  const got3 = await balances([a.publicKey(), b.publicKey()], null);
  if (got3[0] !== ONE || got3[1] !== (5n * ONE) / 2n) throw new Error(`the two new accounts hold ${got3}`);
  await run("XLM", [{ to: a.publicKey(), amount: ONE / 10n }, { to: a.publicKey(), amount: ONE / 5n }]);
  if ((await balances([a.publicKey()], null))[0] !== ONE + (3n * ONE) / 10n) throw new Error("the same recipient listed twice wasn't paid both amounts");

  // 4. XLM to 100 new accounts, 2 XLM each: two batches of 50, each creating its accounts.
  const crowd = fresh(100);
  const m100 = await run("XLM", crowd.map((k) => ({ to: k.publicKey(), amount: 2n * ONE })));
  if (m100.length !== 2) throw new Error(`100 payouts went in ${m100.length} transactions, not 2`);
  const got100 = await balances(crowd.map((k) => k.publicKey()), null);
  if (got100.some((v) => v !== 2n * ONE)) throw new Error(`${got100.filter((v) => v !== 2n * ONE).length} of the 100 new accounts don't hold 2 XLM`);

  // 5. USDC to 50 of them once they enabled it: a full batch of a classic asset to accounts with its trustline.
  const fifty = crowd.slice(0, 50);
  expectRefusal(await call("POST", "/disperse", { asset: "USDC", payouts: one(fifty[0].publicKey(), 100n) }), 409, "recipient_no_trust", "USDC to an account without its trustline");
  for (let i = 0; i < fifty.length; i += 10) {
    await Promise.all(fifty.slice(i, i + 10).map(async (k) => {
      const tx = new TransactionBuilder(await server.getAccount(k.publicKey()), { fee: "1000", networkPassphrase: t.config.passphrase })
        .addOperation(Operation.changeTrust({ asset: usdcAsset })).setTimeout(120).build();
      tx.sign(k);
      const sent = await server.sendTransaction(tx);
      if (sent.status === "ERROR") throw new Error(`a recipient's trustline was refused: ${sent.errorResult?.result().switch().name}`);
    }));
  }
  for (let i = 0; i < 40 && (await balances(fifty.map((k) => k.publicKey()), usdcAsset)).some((v) => v === null); i++) await new Promise((r) => setTimeout(r, 1_500));
  const q = await api("POST", "/swap/quote", { sell: "XLM", buy: "USDC", amount: (50n * ONE).toString(), slippageBps: 300 });
  await runPlan(await api("POST", "/swap/build", { quoteId: q.quoteId }));
  const each = 10_000n; // 0.001 USDC
  const m50 = await run("USDC", fifty.map((k, i) => ({ to: k.publicKey(), amount: each + BigInt(i) })));
  const got50 = await balances(fifty.map((k) => k.publicKey()), usdcAsset);
  if (got50.some((v, i) => v !== each + BigInt(i))) throw new Error("a USDC recipient doesn't hold what it was sent");

  // 6. Activity: one row per batch, with its recipients.
  const activity = await api("GET", "/activity?kind=disperse&limit=20");
  const rows = activity.items.filter((i: any) => i.kind === "disperse");
  const usdcRow = rows.find((i: any) => i.symbol === "USDC");
  if (rows.length !== 5 || !usdcRow || usdcRow.payouts?.length !== 50 || usdcRow.title !== "Sent USDC" || !/ USDC to 50 recipients$/.test(usdcRow.subtitle ?? "")) {
    throw new Error(`Activity lists ${rows.length} dispersals; the USDC one: ${JSON.stringify({ ...usdcRow, payouts: usdcRow?.payouts?.length })}`);
  }

  const line = (name: string, ms: Measured[]) =>
    `${name}: ` + ms.map((m) => `${m.payouts} payouts, events ${m.eventsBytes} + return ${m.returnBytes} of ${EVENTS_LIMIT} bytes, fee ${xlm(m.feeCharged)} XLM (declared ${xlm(m.maxFee)}), ` +
      `${(m.instructions / 1e6).toFixed(1)}M of ${INSTRUCTIONS_LIMIT / 1e6}M instructions declared, envelope ${m.envelopeBytes} bytes`).join(" | ");
  return [line("XLM to 3 (2 new accounts, 1 contract)", m3), line("XLM to 100 new accounts", m100), line("USDC to 50 accounts with its trustline", m50)].join("\n       ") +
    "\n       refusals before signing: too_small, recipient_missing, recipient_no_trust, muxed_unsupported, recipient_no_contract (before the balance), not_enough_balance, bad_payouts, too_few_payouts, too_many_payouts; Activity lists a row per batch with its recipients";
}
