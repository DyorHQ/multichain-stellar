// activity (docs/DESIGN-stellar-parity.md §6.10, §12.6), after the swap, launch and earn phases:
// - every item carries its section and its words; a transaction its hash and payer, the user's settled ones their fee,
//   a settled swap what it delivered and what it bought (by its real code, never a stand-in, §9), newest first;
// - filters: section=spot&kind=swap&period=day gives the day's spot swaps only; section=earn&market=<pool>:<asset> that
//   market's deposits and withdrawals only; market=<launch coin> the items about that coin. The Earn and launch checks
//   run whenever the account logged a deposit or a launch trade (the earn and launch phases ran), indexed or not;
// - a bad filter is 400, and without a session, 401 (DyorHQ's history);
// - Recent Activity's whole history (WP-43): a payment into the account from a wallet of the test's own, made outside
//   DyorHQ, lists with ?onchain=1 as a deposit with its transaction hash, under Deposits too; every transaction lists
//   once; and the pages (?limit=, next, ?cursor=) list the same items in the same order as one page does.
import { Asset, Horizon, Keypair, Operation, TransactionBuilder } from "@stellar/stellar-sdk";
import { friendbotFund } from "../../../supabase/functions/_shared/account.ts";
import { loadAccount } from "../../../supabase/functions/_shared/stellar.ts";
import type { E2E } from "../lite_e2e.ts";
import { client, expectRefusal, setUp } from "./auth.ts";

/** Pays `to` `amount` XLM from a wallet of the test's own that Friendbot funds: a payment DyorHQ never sees. Its hash. */
async function payFromElsewhere(t: E2E, to: string, amount: string): Promise<string> {
  const wallet = Keypair.random();
  await friendbotFund(wallet.publicKey());
  const tx = new TransactionBuilder((await loadAccount(wallet.publicKey()))!, { fee: "1000", networkPassphrase: t.config.passphrase })
    .addOperation(Operation.payment({ destination: to, asset: Asset.native(), amount }))
    .setTimeout(60)
    .build();
  tx.sign(wallet);
  return (await new Horizon.Server(t.config.horizonUrl).submitTransaction(tx)).hash;
}

/** The old stand-in for a token's name (§9), spelled in two parts so the placeholder scan finds it only where it would
 *  be a placeholder. */
const PLACEHOLDER = ["TOK", "EN"].join("");

export default async function activity(t: E2E): Promise<string> {
  await setUp(t);
  const me = t.user.publicKey();
  const { call } = client(t, t.token);

  const all = await call("GET", "/activity");
  const items = all.body?.items as any[];
  if (all.status !== 200 || !items?.length) throw new Error(`/activity → ${all.status} ${JSON.stringify(all.body).slice(0, 200)}`);
  if (new RegExp(`\\b${PLACEHOLDER}\\b|"Token"`).test(JSON.stringify(items))) throw new Error("an item names a token by a stand-in");
  if (items.some((i, n) => n > 0 && i.at > items[n - 1].at)) throw new Error("the items aren't newest first");
  for (const i of items) {
    if (!i.section || !i.title) throw new Error(`an item without its section or words: ${JSON.stringify(i)}`);
    if (i.type !== "tx") continue;
    if (i.hash !== i.id || !i.feePayer) throw new Error(`a transaction without its hash or payer: ${JSON.stringify(i)}`);
    if (i.feePayer === "user" && i.status !== "pending" && i.feeCharged === null) throw new Error(`a settled transaction without its fee: ${JSON.stringify(i)}`);
    if (i.kind === "swap" && i.status === "success" && (!i.result?.amountOut || !i.symbol)) throw new Error(`a swap without its outcome: ${JSON.stringify(i)}`);
  }

  // The day's spot swaps.
  const swaps = (await call("GET", "/activity?section=spot&kind=swap&period=day")).body.items as any[];
  const since = Date.now() - 86_400_000;
  if (!swaps.length || swaps.some((i) => i.section !== "spot" || i.kind !== "swap" || Date.parse(i.at) < since)) throw new Error(`the day's spot swaps: ${JSON.stringify(swaps.slice(0, 3))}`);

  // An Earn market's history: its deposits and withdrawals only.
  const [deposit] = await t.db`select intent from lite.tx_log where address = ${me} and kind = 'earn_deposit' and status = 'success' limit 1`;
  let earn = "no Earn market (the earn phase didn't run)";
  if (deposit) {
    const pool = deposit.intent.calls.find((c: any) => c.fn === "submit").contract;
    const asset = Object.keys(deposit.intent.spend)[0];
    const market = (await call("GET", `/activity?section=earn&market=${pool}:${asset}`)).body.items as any[];
    if (!market.length || market.some((i) => !["earn_deposit", "earn_withdraw"].includes(i.kind) || i.ref?.market !== `${pool}:${asset}`)) throw new Error(`the Earn market's history: ${JSON.stringify(market.slice(0, 3))}`);
    // The phone's market id runs the pool and the asset together.
    const keyed = (await call("GET", `/activity?section=earn&market=${pool}${asset}`)).body.items as any[];
    if (JSON.stringify(keyed.map((i) => i.id)) !== JSON.stringify(market.map((i) => i.id))) throw new Error("the market's id, run together, finds other items");
    earn = `${market.length} item(s) in the Earn market`;
  }

  // A launch coin's items: the coin of the account's latest logged trade.
  const [coin] = await t.db`
    select intent -> 'display' ->> 'token' as token from lite.tx_log
     where address = ${me} and kind in ('launch_buy', 'launch_sell') and status = 'success' order by created_at desc limit 1`;
  let launch = "no launch coin (the launch phase didn't run)";
  if (coin?.token) {
    const about = (await call("GET", `/activity?market=${coin.token}`)).body.items as any[];
    if (!about.length || about.some((i) => i.ref?.token !== coin.token)) throw new Error(`the coin's items: ${JSON.stringify(about.slice(0, 3))}`);
    launch = `${about.length} item(s) about the launch coin`;
  }

  // A deposit from another wallet: on the ledger, never through DyorHQ.
  const elsewhere = await payFromElsewhere(t, me, "5");
  let whole: any[] = [];
  for (let k = 0; k < 10 && !whole.some((i) => i.hash === elsewhere); k++) {
    if (k > 0) await new Promise((r) => setTimeout(r, 2_000));
    const r = await call("GET", "/activity?onchain=1&limit=200");
    if (r.status !== 200 || r.body.onchain !== "read") throw new Error(`/activity?onchain=1 → ${r.status} ${JSON.stringify(r.body).slice(0, 200)}`);
    whole = r.body.items;
  }
  const received = whole.filter((i) => i.hash === elsewhere);
  if (received.length !== 1 || received[0].type !== "chain" || received[0].kind !== "deposit" || received[0].title !== "Received XLM" || received[0].display?.amount !== "5") {
    throw new Error(`the deposit from another wallet: ${JSON.stringify(received)}`);
  }
  // Each transaction once: DyorHQ's logged ones are theirs, never also the ledger's.
  const hashes = whole.map((i) => i.hash).filter(Boolean);
  const twice = hashes.filter((h, i) => hashes.indexOf(h) !== i);
  if (twice.length) throw new Error(`a transaction listed twice: ${JSON.stringify(whole.filter((i) => twice.includes(i.hash)).map((i) => [i.type, i.kind, i.title, i.hash.slice(0, 12)]))}`);
  const logged = await t.db`select hash from lite.tx_log where address = ${me}`;
  const missing = logged.map((r) => r.hash).filter((h) => !hashes.includes(h));
  if (whole.length < 200 && missing.length) throw new Error(`logged transactions missing from the history: ${missing.join(", ")}`);
  const deposits = (await call("GET", "/activity?onchain=1&kind=deposit,faucet")).body.items as any[];
  if (!deposits.some((i) => i.hash === elsewhere) || deposits.some((i) => !["deposit", "faucet"].includes(i.kind))) throw new Error(`Deposits: ${JSON.stringify(deposits.slice(0, 3))}`);
  // Pages of 3 list what one page lists, in order.
  const paged: any[] = [];
  let next: string | null = null;
  do {
    const r = await call("GET", `/activity?onchain=1&limit=3${next ? `&cursor=${next}` : ""}`);
    if (r.status !== 200) throw new Error(`a page → ${r.status} ${JSON.stringify(r.body).slice(0, 200)}`);
    paged.push(...r.body.items);
    next = r.body.next;
  } while (next && paged.length < 400);
  if (whole.length < 200 && JSON.stringify(paged.map((i) => i.id)) !== JSON.stringify(whole.map((i) => i.id))) {
    throw new Error(`pages of 3 differ from one page: ${paged.length} vs ${whole.length}`);
  }
  expectRefusal(await call("GET", "/activity?cursor=nope"), 400, "bad_arg", "/activity?cursor=nope");

  expectRefusal(await call("GET", "/activity?period=year"), 400, "bad_arg", "/activity?period=year");
  expectRefusal(await call("GET", "/activity?market=nope"), 400, "bad_arg", "/activity?market=nope");
  const anonymous = await client(t, null).call("GET", "/activity");
  if (anonymous.status !== 401) throw new Error(`/activity without a session → ${anonymous.status}`);

  const sections = [...new Set(items.map((i) => i.section))].join(", ");
  return `${items.length} item(s) (${sections}), each with its section and words, fees and outcomes; ${swaps.length} spot swap(s) today; ${earn}; ${launch}; ` +
    `a deposit from another wallet listed once among ${whole.length} with the ledger's, the same in pages of 3; 401 without a session`;
}
