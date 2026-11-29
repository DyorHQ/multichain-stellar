// starter (docs/DESIGN-stellar-native.md §2.4), on a stack started with --starter-swap (LITE_STARTER_SWAP=1, the mainnet
// rehearsal): DyorHQ sets an account up with 0 XLM (feePayer sponsor, sponsorReason setup; Horizon's fee account the
// sponsor; the sponsorship settled `success`), and it holds only USDC. A USDC → XLM swap is then the account's one
// starter swap, which DyorHQ pays for (the sponsor fee-bumps it, on its own route or on an SDEX route that brings at
// least the minimum picked: tx_log.fee_payer sponsor, the sponsorship `success`); its state reads "used"; the next swap
// is the user's own (has_xlm); drained of XLM again, a third gets no sponsorship (used) and is refused before signing
// (not_enough_xlm_for_fee). On a stack started with --starter-fallback (the starter's cap at 50,000 stroops), the first
// swap is asked through Soroswap, whose fee-bump doesn't fit, and the build takes the quote's SDEX route instead. The
// phase signs in an account of its own; elsewhere it is skipped.
import { Asset, Horizon, Keypair, Operation, TransactionBuilder } from "@stellar/stellar-sdk";
import type { E2E } from "../lite_e2e.ts";
import { client, expectFeePaidBy, expectRefusal, logged, runAs, signIn } from "./auth.ts";

const FRIENDBOT = "https://friendbot.stellar.org";

/** Pays `amount` of the classic asset `spec` (CODE:ISSUER) to `to` from a Friendbot-funded account of the test's, which
 *  buys it with XLM on the SDEX on the way. */
async function deliver(t: E2E, to: string, spec: string, amount: string): Promise<void> {
  const funder = Keypair.random();
  const res = await fetch(`${FRIENDBOT}?addr=${funder.publicKey()}`);
  if (!res.ok) throw new Error(`Friendbot: ${res.status}`);
  await res.body?.cancel();
  const horizon = new Horizon.Server(t.config.horizonUrl);
  const [code, issuer] = spec.split(":");
  const tx = new TransactionBuilder(await horizon.loadAccount(funder.publicKey()), { fee: "1000", networkPassphrase: t.config.passphrase })
    .addOperation(Operation.pathPaymentStrictReceive({ sendAsset: Asset.native(), sendMax: "1000", destination: to, destAsset: new Asset(code, issuer), destAmount: amount, path: [] }))
    .setTimeout(60)
    .build();
  tx.sign(funder);
  await horizon.submitTransaction(tx);
}

export default async function starter(t: E2E): Promise<string | null> {
  t.config ??= await client(t, null).api("GET", "/config");
  if (t.config.activation !== "sponsored" || t.config.fees?.starterSwap !== true) return null;
  const kp = Keypair.random();
  const address = kp.publicKey();
  const token = await signIn(t, kp);
  // Sponsorships are capped per IP and day, and the API takes the IP Cloudflare gives it (http.ts clientIp). The local
  // stack has no Cloudflare in front, so the run sets that header itself: a TEST-NET-2 address of its own (RFC 5737),
  // and earlier runs on the same stack don't use up its cap.
  const from = { "cf-connecting-ip": `198.51.100.${1 + Math.floor(Math.random() * 254)}` };
  const { api, call } = client(t, token, from);
  const run = (plan: any) => runAs(t, kp, token, plan, [], from);
  const sponsor = t.config.sponsor;
  const sponsorships = (kind: string) => t.db`select status, fee_charged from lite.sponsorships where address = ${address} and kind = ${kind} order by created_at`;

  // 1. Setup, paid by DyorHQ.
  const act = await api("POST", "/account/activate");
  const setup = act.steps?.[0];
  if (setup?.stepKind !== "activate" || setup.feePayer !== "sponsor" || setup.sponsorReason !== "setup" || act.fees.userMax !== "0" || !act.fees.sponsored) {
    throw new Error(`the setup plan: ${JSON.stringify(act).slice(0, 400)}`);
  }
  const [created] = await run(act);
  await expectFeePaidBy(t, created.hash, sponsor, BigInt(created.feeCharged));
  if (created.feePayer !== "sponsor" || (await logged(t, created.hash)).fee_payer !== "sponsor") throw new Error("the setup isn't logged as the sponsor's");
  const [setupRow] = await sponsorships("activate");
  if (setupRow?.status !== "success") throw new Error(`the setup's sponsorship: ${JSON.stringify(setupRow)}`);
  const fresh = await api("GET", "/account");
  if (fresh.xlm.spendable !== "0" || fresh.reserves.sponsoredByDyorHQ !== 3 || fresh.firstFunding.starterSwap !== "available") {
    throw new Error(`the new account: ${JSON.stringify({ xlm: fresh.xlm, reserves: fresh.reserves, firstFunding: fresh.firstFunding })}`);
  }
  const again = await api("POST", "/account/activate");
  if (again.status !== "active") throw new Error(`a second setup: ${JSON.stringify(again).slice(0, 200)}`);

  // 2. USDC arrives; selling some for XLM is the starter swap, which DyorHQ pays for.
  const usdc = t.config.assets.find((a: any) => a.id === "USDC");
  await deliver(t, address, usdc.classic, "3");
  // Quoted, then built through the SDEX route when there is one (testnet's AMM quote APIs can trail their pools), or,
  // to take the fallback, through Soroswap.
  const fallback = BigInt(t.config.fees.starterInnerFeeMax) <= 50_000n;
  const swap = async (amount: string, expected: { eligible: boolean; reason: string | null }, venue?: string) => {
    const q = await api("POST", "/swap/quote", { sell: "USDC", buy: "XLM", amount, slippageBps: 300 });
    if (JSON.stringify(q.starterSwap) !== JSON.stringify(expected)) throw new Error(`starterSwap ${JSON.stringify(q.starterSwap)}, expected ${JSON.stringify(expected)}`);
    if (venue && !q.routes.some((r: any) => r.venue === venue)) throw new Error(`no ${venue} route quoted: ${JSON.stringify(q.routes.map((r: any) => r.venue))}`);
    if (venue && !q.routes.some((r: any) => r.venue === "sdex")) throw new Error("no SDEX route quoted to fall back on");
    return { quoteId: q.quoteId, ...(venue ? { venue } : q.routes.some((r: any) => r.venue === "sdex") ? { venue: "sdex" } : {}) };
  };
  const plan1 = await api("POST", "/swap/build", await swap("10000000", { eligible: true, reason: null }, fallback ? "soroswap" : undefined));
  const s1 = plan1.steps[0];
  if (s1.feePayer !== "sponsor" || s1.sponsorReason !== "starter_swap" || BigInt(s1.maxFee) > BigInt(t.config.fees.starterInnerFeeMax) || plan1.fees.userMax !== "0") {
    throw new Error(`the starter step: ${JSON.stringify({ ...s1, xdr: undefined, intent: undefined })}`);
  }
  // Asked through Soroswap with the starter's cap at 50,000: its fee-bump doesn't fit, and the quote's SDEX route does.
  if (fallback && (s1.stepKind !== "swap_sdex" || s1.label !== "Swap via SDEX")) {
    throw new Error(`the starter didn't take its SDEX fallback: ${JSON.stringify({ ...s1, xdr: undefined, intent: undefined })}`);
  }
  const [first] = await run(plan1);
  await expectFeePaidBy(t, first.hash, sponsor, BigInt(first.feeCharged));
  const firstRow = await logged(t, first.hash);
  if (first.feePayer !== "sponsor" || firstRow.fee_payer !== "sponsor" || !first.result?.amountOut) throw new Error(`the starter swap: ${JSON.stringify(first)} ${JSON.stringify(firstRow)}`);
  const starters = await sponsorships("starter");
  if (starters.length !== 1 || starters[0].status !== "success" || String(starters[0].fee_charged) !== first.feeCharged) throw new Error(`the starter's sponsorship: ${JSON.stringify(starters)}`);
  const used = (await api("GET", "/account")).firstFunding.starterSwap;
  if (used !== "used") throw new Error(`after the starter swap, its state is ${used}`);

  // 3. With XLM to spend, the next swap is the user's own.
  const plan2 = await api("POST", "/swap/build", await swap("5000000", { eligible: false, reason: "has_xlm" }));
  if (plan2.steps[0].feePayer !== "user") throw new Error("the second swap isn't user-paid");
  const [second] = await run(plan2);
  await expectFeePaidBy(t, second.hash, address, BigInt(second.feeCharged));

  // 4. Drained of XLM again (Max to a new account, then the rest), a third gets no sponsorship and is refused.
  const fees = await client(t, null).api("GET", "/fees");
  let xlm = (await api("GET", "/account")).xlm;
  const away = Keypair.random().publicKey();
  // Max keeps back what the server counts for the send: its kind's ceiling (GET /v1/fees ceilings).
  const keep = BigInt(fees.ceilings.payment);
  await run(await api("POST", "/send", { asset: "XLM", to: away, amount: (BigInt(xlm.spendable) - keep).toString() }));
  // The rest less one send's fee. The bid is the network's p90, kept 30 s, so it can move between the read and the
  // send: a send refused not_enough_xlm names what it counted (need: the amount, the fee and any reserve), and the
  // rest goes again less that fee and reserve; one refused not_enough_xlm_for_fee means what is left is already below
  // a send's fee, which is all this step needs.
  xlm = (await api("GET", "/account")).xlm;
  let rest = BigInt(xlm.spendable) - BigInt((await client(t, null).api("GET", "/fees")).inclusionFee.classic);
  for (let tries = 1; rest > 0n; tries++) {
    const sent = await call("POST", "/send", { asset: "XLM", to: away, amount: rest.toString() });
    const refused = sent.body?.error;
    if (sent.status === 200) {
      await run(sent.body);
      break;
    }
    if (sent.status === 409 && refused?.code === "not_enough_xlm_for_fee") break;
    if (tries === 3 || sent.status !== 409 || refused?.code !== "not_enough_xlm") {
      throw new Error(`sending the rest (${rest} stroops): ${sent.status} ${JSON.stringify(sent.body).slice(0, 300)}`);
    }
    rest = BigInt(refused.detail.spendable) - (BigInt(refused.detail.need) - rest);
  }
  xlm = (await api("GET", "/account")).xlm;
  const third = await call("POST", "/swap/build", await swap("10000000", { eligible: false, reason: "used" }));
  expectRefusal(third, 409, "not_enough_xlm_for_fee", `a third swap with ${xlm.spendable} stroops spendable`);
  if ((await sponsorships("starter")).length !== 1) throw new Error("a second starter sponsorship was reserved");

  return `setup paid by DyorHQ (fee ${created.feeCharged}); the starter swap sponsored once${fallback ? " through its SDEX fallback" : ""} (fee ${first.feeCharged}, sponsorship success); the second user-paid; drained to ${xlm.spendable} stroops, a third refused (used, not_enough_xlm_for_fee)`;
}
