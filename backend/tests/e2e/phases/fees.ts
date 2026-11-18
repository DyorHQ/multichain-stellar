// fees (docs/DESIGN-stellar-parity.md §1.1, §6.3, §6.4, §12.6; docs/DESIGN-stellar-native.md §2.4): GET
// /v1/fees is public. Max sends every stroop the account can spend to an address that doesn't exist yet: nothing is
// kept back for a fee, the sponsor's fee-bump pays it, and the account is left with exactly 0 XLM. With 0 XLM it still
// acts: it enables another asset (the reserve sponsored too), and only a plan that sends XLM it doesn't have is refused
// (409 not_enough_xlm). Friendbot's test XLM is one claim per address, ever: the auth phase claimed it, so the faucet
// refuses it (429 faucet_used), and the test's own Friendbot account restores its XLM. An account that existed before
// it signed in claims once (its fee is Friendbot's: `external`), then is refused too, and its USDC is enabled at
// DyorHQ's cost like anyone's. The public account view answers any address with no token, the claim left null.
import { Horizon, Keypair, Operation, TransactionBuilder } from "@stellar/stellar-sdk";
import { friendbotFund } from "../../../supabase/functions/_shared/account.ts";
import { loadAccount } from "../../../supabase/functions/_shared/stellar.ts";
import type { E2E } from "../lite_e2e.ts";
import { client, expectFeePaidBy, expectRefusal, logged, runAs, setUp, signIn } from "./auth.ts";

/** An account the network's Friendbot funds outside DyorHQ, as a wallet made elsewhere is: on the ledger once this
 *  answers. */
async function friendbotAccount(): Promise<Keypair> {
  const kp = Keypair.random();
  await friendbotFund(kp.publicKey());
  return kp;
}

/** Gives `to` Friendbot's grant through an account of the test's own, merged into it: not DyorHQ's faucet. */
async function topUp(t: E2E, to: string): Promise<void> {
  const funder = await friendbotAccount();
  const tx = new TransactionBuilder((await loadAccount(funder.publicKey()))!, { fee: "1000", networkPassphrase: t.config.passphrase })
    .addOperation(Operation.accountMerge({ destination: to }))
    .setTimeout(60)
    .build();
  tx.sign(funder);
  await new Horizon.Server(t.config.horizonUrl).submitTransaction(tx);
}

export default async function fees(t: E2E): Promise<string> {
  await setUp(t);
  const anonymous = client(t, null);
  const { call } = client(t, t.token);
  const user = t.user.publicKey();

  // GET /v1/fees: public and cached, an estimate for every step kind, none above the cap.
  const f = await anonymous.call("GET", "/fees");
  if (f.status !== 200 || f.headers.get("cache-control") !== "public, max-age=30") throw new Error(`GET /v1/fees: ${f.status} ${f.headers.get("cache-control")}`);
  const fees = f.body;
  const cap = BigInt(t.config.fees.maxFee);
  const kinds = Object.keys(fees.estimates);
  if (kinds.length < 18 || kinds.some((k) => BigInt(fees.estimates[k]) <= 0n || BigInt(fees.estimates[k]) > cap)) throw new Error(`estimates: ${JSON.stringify(fees.estimates)}`);
  if (BigInt(fees.baseReserve) <= 0n || BigInt(fees.inclusionFee.classic) < 100n) throw new Error(`fees: ${JSON.stringify(fees)}`);

  // Max: everything spendable, to an address that doesn't exist. Nothing is kept back: the fee isn't the account's.
  const sponsor = t.config.sponsor;
  const before = (await t.api("GET", "/account")).xlm;
  const max = BigInt(before.spendable);
  if (max <= 0n) throw new Error(`nothing to send: ${JSON.stringify(before)}`);
  const to = Keypair.random().publicKey();
  const plan = await t.api("POST", "/send", { asset: "XLM", to, amount: max.toString() });
  const step = plan.steps[0];
  if (step.feePayer !== "sponsor" || step.sponsorReason !== "network_fee" || step.maxFee !== "0" || plan.fees.userMax !== "0") throw new Error(`the Max send: ${JSON.stringify(step).slice(0, 300)}`);
  if (step.intent.to !== to || step.intent.ops?.[0] !== "createAccount") throw new Error(`the Max send: ${JSON.stringify(step.intent).slice(0, 300)}`);
  const [sent] = await t.runPlan(plan);
  if (sent.feePayer !== "sponsor") throw new Error(`the Max send was paid by ${sent.feePayer}`);
  await expectFeePaidBy(t, sent.hash, sponsor, BigInt(sent.feeCharged));
  const after = (await t.api("GET", "/account")).xlm;
  if (after.balance !== (BigInt(before.balance) - max).toString() || after.spendable !== "0") {
    throw new Error(`after Max, ${after.balance} XLM (${after.spendable} spendable), expected ${BigInt(before.balance) - max} and 0`);
  }
  const row = await logged(t, sent.hash);
  if (row.fee_payer !== "sponsor" || row.step_kind !== "payment") throw new Error(`the Max send's log row: ${JSON.stringify(row)}`);
  const [sponsorship] = await t.db`select kind, status, fee_charged::text as charged from lite.sponsorships where tx_hash = ${sent.hash}`;
  if (sponsorship?.kind !== "fee" || sponsorship.status !== "success" || sponsorship.charged !== String(sent.feeCharged)) throw new Error(`the Max send's sponsorship: ${JSON.stringify(sponsorship)}`);

  // With 0 XLM the account still acts: another asset enabled, its reserve DyorHQ's, its balance still 0.
  const trust = await t.api("POST", "/account/trust", { asset: "BUSDC" });
  const enable = trust.steps[0];
  if (enable.stepKind !== "trust" || enable.feePayer !== "sponsor" || enable.reserveDelta !== 0 || trust.fees.newReserves !== 0) throw new Error(`the trust step: ${JSON.stringify(enable).slice(0, 300)}`);
  const [enabled] = await t.runPlan(trust);
  await expectFeePaidBy(t, enabled.hash, sponsor, BigInt(enabled.feeCharged));
  const broke = await t.api("GET", "/account");
  if (broke.xlm.balance !== after.balance || broke.xlm.minBalance !== after.minBalance || !broke.balances.find((b: any) => b.asset === "BUSDC")?.enabled) {
    throw new Error(`after enabling an asset with 0 XLM: ${JSON.stringify(broke.xlm)}`);
  }
  if (broke.reserves.sponsoredByDyorHQ !== 4) throw new Error(`reserves sponsored: ${broke.reserves.sponsoredByDyorHQ}, expected the account's 2, USDC's and this one`);
  // Only XLM the account doesn't have is refused, before anything is signed.
  const refused = await call("POST", "/send", { asset: "XLM", to, amount: "1" });
  expectRefusal(refused, 409, "not_enough_xlm", "a send of 1 stroop with 0 XLM");
  if (refused.body.error.detail.spendable !== "0" || refused.body.error.detail.need !== "1") throw new Error(`the refusal's detail: ${JSON.stringify(refused.body.error.detail)}`);

  // The account claimed its test XLM once (auth): the faucet refuses a second claim, and the test restores the XLM itself.
  const funding = (await t.api("GET", "/account")).firstFunding;
  if (funding.faucet?.claimed !== true || funding.needsXlm !== true) throw new Error(`with 0 XLM after its claim: ${JSON.stringify(funding)}`);
  const again = await call("POST", "/account/faucet");
  expectRefusal(again, 429, "faucet_used", "the faucet after the account's claim");
  if (again.body.error.message !== "You already claimed your test XLM.") throw new Error(`faucet_used says ${JSON.stringify(again.body.error.message)}`);
  await topUp(t, user);
  const restored = (await t.api("GET", "/account")).xlm;
  if (BigInt(restored.balance) - BigInt(after.balance) < 9_999n * t.ONE) throw new Error(`the top-up added ${BigInt(restored.balance) - BigInt(after.balance)}`);

  // An account that existed before it signed in (an imported wallet) and never claimed: one claim, Friendbot's fee.
  const imported = await friendbotAccount();
  const importedToken = await signIn(t, imported);
  const other = client(t, importedToken);
  const fresh = await other.api("GET", "/account");
  if (fresh.firstFunding.faucet?.claimed !== false) throw new Error(`an imported account before its claim: ${JSON.stringify(fresh.firstFunding)}`);
  const faucet = await other.api("POST", "/account/faucet");
  const claimed = await other.api("GET", "/account");
  if (BigInt(claimed.xlm.balance) - BigInt(fresh.xlm.balance) < 9_999n * t.ONE) throw new Error(`the faucet added ${BigInt(claimed.xlm.balance) - BigInt(fresh.xlm.balance)}`);
  if ((await logged(t, faucet.hash)).fee_payer !== "external") throw new Error("the faucet's row isn't paid by an external account");
  if (claimed.firstFunding.faucet?.claimed !== true) throw new Error(`an imported account after its claim: ${JSON.stringify(claimed.firstFunding)}`);
  expectRefusal(await other.call("POST", "/account/faucet"), 429, "faucet_used", "a second claim");
  // Its setup is USDC alone, sponsored like anyone's: its own XLM pays neither the fee nor the reserve.
  const setup = await other.api("POST", "/account/activate");
  if (setup.kind !== "trust" || setup.steps[0].feePayer !== "sponsor") throw new Error(`an imported account's setup: ${JSON.stringify(setup).slice(0, 200)}`);
  const [trusted] = await runAs(t, imported, importedToken, setup);
  await expectFeePaidBy(t, trusted.hash, sponsor, BigInt(trusted.feeCharged));
  const set = await other.api("GET", "/account");
  if (set.xlm.balance !== claimed.xlm.balance || set.xlm.spendable !== claimed.xlm.spendable || set.reserves.sponsoredByDyorHQ !== 1) {
    throw new Error(`an imported account after USDC: ${JSON.stringify(set.xlm)}, ${set.reserves.sponsoredByDyorHQ} sponsored`);
  }

  // The public view: any address, no token, the same shape; DyorHQ's own records left out.
  for (const address of [user, to]) {
    const v = await anonymous.call("GET", `/account?address=${address}`);
    if (v.status !== 200 || v.body.view !== "public" || v.headers.get("cache-control") !== "public, max-age=15") throw new Error(`public view of ${address}: ${v.status} ${JSON.stringify(v.body).slice(0, 200)}`);
    if (!v.body.exists || "starterSwap" in v.body.firstFunding || v.body.firstFunding.faucet?.claimed !== null) throw new Error(`public view of ${address}: ${JSON.stringify(v.body.firstFunding)}`);
  }
  expectRefusal(await anonymous.call("GET", "/account"), 400, "address_required", "GET /v1/account with neither a token nor ?address=");

  return `Max sent all ${Number(max) / 1e7} XLM, leaving exactly 0 (fee ${sent.feeCharged}, the sponsor's); with 0 XLM an asset was enabled (fee and reserve the sponsor's) and a send of 1 stroop refused; the claim was used (faucet_used); an imported account claimed 10,000 XLM once and enabled USDC at DyorHQ's cost; public views served`;
}
