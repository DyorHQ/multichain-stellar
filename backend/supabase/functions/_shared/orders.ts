// Limit orders (DyorHQ on Stellar, plan step 3, design A): native offers on the Stellar DEX's own order book. The user
// places a ManageSellOffer (sell an amount of one asset at a price) or a ManageBuyOffer (buy an amount at a price); the
// network itself fills it, part-fills it and keeps the rest on the book until it fills or the user cancels it. No
// contract of ours holds anything: the amount sold stays in the user's account as selling liabilities, and each open
// order holds one base reserve (0.5 XLM) until it closes. DyorHQ takes no fee on a fill (the protocol has no fee hook).
//
// The price is stored on-chain as a fraction n/d of two 32-bit integers. The server turns the typed limit into an exact
// fraction (priceFraction) and the review shows what that fraction really means (`priceShown`), so the order the user
// confirms is the one the network keeps. Both verifiers bind the offer to the intent's `order` (verify.ts, TxVerifier):
// its operation, assets, amount, price fraction and offer id, with nothing else riding along.
import { Operation } from "@stellar/stellar-sdk";
import type { LimitOrderView, OrderFillView, OrdersView } from "./contract.ts";
import { resolveAsset, type ResolvedAsset } from "./assets.ts";
import { env } from "./env.ts";
import { baseReserve, positionOf } from "./fees.ts";
import { ApiError, bad } from "./http.ts";
import { assetById } from "./networks.ts";
import { createPlan, registerBuilder, type StepSpec } from "./plans.ts";
import { classicAsset, classicBalances, fromStroops, horizon, newTx, requireAccount, toStroops } from "./stellar.ts";
import type { Intent, OrderIntent } from "./verify.ts";

/** The most open orders one account may hold through DyorHQ (plan step 3): each holds a reserve, and the order list
 *  stays readable. */
export const MAX_OPEN_ORDERS = 20;
/** A price's numerator and denominator are int32s on-chain (Price { n: int32, d: int32 }). */
export const PRICE_PART_MAX = 2_147_483_647n;
/** The largest amount an offer can name, in base units (an int64). */
const MAX_AMOUNT = 9_223_372_036_854_775_807n;
/** How many decimal places a typed price may carry. A price past this is rounded by the fraction anyway, and longer
 *  input is refused rather than read. */
const PRICE_DECIMALS_MAX = 14;

export type OrderSide = "sell" | "buy";

/** An exact price as the network stores it. */
export interface Fraction {
  n: number;
  d: number;
}

function gcd(a: bigint, b: bigint): bigint {
  while (b !== 0n) [a, b] = [b, a % b];
  return a;
}

/** A typed price ("0.1234"), as numerator and denominator in lowest terms: null for anything but a plain positive
 *  decimal of at most PRICE_DECIMALS_MAX decimal places. */
function parseDecimal(price: string): { n: bigint; d: bigint } | null {
  const m = /^([0-9]{1,10})(?:\.([0-9]{1,14}))?$/.exec(price);
  if (!m) return null;
  const frac = m[2] ?? "";
  if (frac.length > PRICE_DECIMALS_MAX) return null;
  const d = 10n ** BigInt(frac.length);
  const n = BigInt(m[1]) * d + BigInt(frac || "0");
  if (n === 0n) return null;
  const g = gcd(n, d);
  return { n: n / g, d: d / g };
}

/** The fraction the network stores for a typed price: the price itself where its lowest terms fit two int32s, and
 *  otherwise the closest fraction that does (the best rational approximation, from the continued fraction's
 *  convergents and semiconvergents). Null for a price that isn't a positive decimal or whose closest fraction rounds to
 *  0 or past the largest price (PRICE_PART_MAX / 1). The review shows `priceShown(fraction)`, never the typed text. */
export function priceFraction(price: string): Fraction | null {
  const exact = parseDecimal(price);
  if (!exact) return null;
  // Past the largest price the network stores, or below its smallest (1 / PRICE_PART_MAX): refused, not clamped.
  if (exact.n > exact.d * PRICE_PART_MAX || exact.n * PRICE_PART_MAX < exact.d) return null;
  if (exact.n <= PRICE_PART_MAX && exact.d <= PRICE_PART_MAX) return { n: Number(exact.n), d: Number(exact.d) };
  // Convergents h/k of n/d; between two, the semiconvergents. Keep the last one within bounds.
  let [h0, h1, k0, k1] = [0n, 1n, 1n, 0n];
  let [num, den] = [exact.n, exact.d];
  let best: { n: bigint; d: bigint } | null = null;
  while (den !== 0n) {
    const a = num / den;
    const h2 = a * h1 + h0;
    const k2 = a * k1 + k0;
    if (h2 > PRICE_PART_MAX || k2 > PRICE_PART_MAX) {
      // The largest semiconvergent that still fits: (h0 + t·h1) / (k0 + t·k1), t < a.
      const tH = h1 === 0n ? a : (PRICE_PART_MAX - h0) / h1;
      const tK = k1 === 0n ? a : (PRICE_PART_MAX - k0) / k1;
      const t = [a - 1n, tH, tK].reduce((x, y) => (y < x ? y : x));
      if (t >= 1n) {
        const semi = { n: h0 + t * h1, d: k0 + t * k1 };
        // A semiconvergent is closer than the last convergent only when t ≥ a/2 (and = a/2 only sometimes): compare.
        const err = (f: { n: bigint; d: bigint }) => {
          const diff = f.n * exact.d - exact.n * f.d;
          return { num: diff < 0n ? -diff : diff, den: f.d * exact.d };
        };
        if (best === null) best = semi;
        else {
          const a1 = err(semi);
          const b1 = err(best);
          if (a1.num * b1.den < b1.num * a1.den) best = semi;
        }
      }
      break;
    }
    best = { n: h2, d: k2 };
    [h0, h1, k0, k1] = [h1, h2, k1, k2];
    [num, den] = [den, num - a * den];
  }
  if (!best || best.n === 0n || best.d === 0n) return null;
  return { n: Number(best.n), d: Number(best.d) };
}

/** What a stored fraction means as a price, to 14 significant decimal places at most, trailing zeros dropped: what the
 *  review shows. */
export function priceShown(f: Fraction, places = 14): string {
  const scale = 10n ** BigInt(places);
  const q = (BigInt(f.n) * scale) / BigInt(f.d);
  const int = q / scale;
  const frac = (q % scale).toString().padStart(places, "0").replace(/0+$/, "");
  return frac ? `${int}.${frac}` : int.toString();
}

/** What a sell order of `amount` of the asset sold brings at `price` (the asset bought per the asset sold), in base units
 *  of the asset bought, rounded down: what "You'll receive at least" shows. Both assets are classic (7 decimals). */
export function proceeds(amount: bigint, price: Fraction): bigint {
  return (amount * BigInt(price.n)) / BigInt(price.d);
}

/** A typed limit price, read: the fraction, or 400 bad_price. */
export function priceArg(v: unknown): Fraction {
  if (typeof v !== "string") throw bad("bad_price", "price is a decimal, as a string.");
  const f = priceFraction(v.trim());
  if (!f) throw bad("bad_price", "price must be a positive decimal the network can store.");
  return f;
}

/** A listed classic asset, the only kind a limit order may trade (the Stellar DEX holds classic assets only, and the
 *  verifiers bind both sides to the listed ones). */
async function listedClassic(id: string): Promise<ResolvedAsset & { classic: string }> {
  const asset = await resolveAsset(id);
  if (!asset.classic || !assetById(env.network, asset.id)) {
    throw bad("unsupported_asset", `${asset.code ?? id} can't be traded with a limit order. Pick a listed Stellar asset.`);
  }
  return asset as ResolvedAsset & { classic: string };
}

/** The listed classic assets, by spec ("native" or CODE:ISSUER): what a limit order may name on either side. Both
 *  verifiers take this list from the pins (OrderIntent.listed is never trusted alone). */
export function listedSpecs(): string[] {
  return env.network.assets.filter((a) => a.classic && a.listed !== false).map((a) => a.classic as string);
}

/** A Horizon asset ({asset_type, asset_code, asset_issuer}) as a spec. */
function horizonSpec(a: any): string {
  return a.asset_type === "native" ? "native" : `${a.asset_code}:${a.asset_issuer}`;
}

/** One of the account's open offers as Horizon lists it. Horizon keeps every offer as a sell offer (a buy offer is
 *  stored as the sell it implies), so an open order reads as: `amount` of `selling` left, at `price` of `buying` per
 *  `selling`. */
export interface OpenOffer {
  id: string;
  selling: string;
  buying: string;
  amount: string;
  price: Fraction;
  updatedAt: string | null;
}

/** Every open offer of `user`, newest first (at most 200: the cap is MAX_OPEN_ORDERS through DyorHQ, but the account may
 *  hold offers made elsewhere). */
export async function openOffers(user: string): Promise<OpenOffer[]> {
  const page = await horizon().offers().forAccount(user).order("desc").limit(200).call();
  return (page.records as any[]).map((o) => ({
    id: String(o.id),
    selling: horizonSpec(o.selling),
    buying: horizonSpec(o.buying),
    amount: toStroops(String(o.amount)),
    price: { n: Number(o.price_r?.n), d: Number(o.price_r?.d) },
    updatedAt: o.last_modified_time ?? null,
  }));
}

/** The account's latest trades on the book (fills of its orders and its own crossing ones), newest first. */
export async function recentFills(user: string, limit = 50): Promise<OrderFillView[]> {
  const page = await horizon().trades().forAccount(user).order("desc").limit(limit).call();
  return (page.records as any[])
    .filter((t) => t.trade_type === undefined || t.trade_type === "orderbook")
    .map((t): OrderFillView => {
      const base = t.base_account === user;
      // The side the user was on: what left the account and what came in.
      const sold = base ? { spec: horizonSpec({ asset_type: t.base_asset_type, asset_code: t.base_asset_code, asset_issuer: t.base_asset_issuer }), amount: t.base_amount } :
        { spec: horizonSpec({ asset_type: t.counter_asset_type, asset_code: t.counter_asset_code, asset_issuer: t.counter_asset_issuer }), amount: t.counter_amount };
      const bought = base ? { spec: horizonSpec({ asset_type: t.counter_asset_type, asset_code: t.counter_asset_code, asset_issuer: t.counter_asset_issuer }), amount: t.counter_amount } :
        { spec: horizonSpec({ asset_type: t.base_asset_type, asset_code: t.base_asset_code, asset_issuer: t.base_asset_issuer }), amount: t.base_amount };
      return {
        id: String(t.id),
        offerId: String((base ? t.base_offer_id : t.counter_offer_id) ?? "") || null,
        sold: sold.spec,
        soldAmount: toStroops(String(sold.amount)),
        bought: bought.spec,
        boughtAmount: toStroops(String(bought.amount)),
        at: String(t.ledger_close_time),
      };
    });
}

/** GET /v1/orders: the account's open orders and its latest fills, read from Horizon. */
export async function listOrders(user: string): Promise<OrdersView> {
  const [offers, fills] = await Promise.all([openOffers(user), recentFills(user)]);
  const listed = new Set(listedSpecs());
  const orders = offers.map((o): LimitOrderView => ({
    offerId: o.id,
    selling: o.selling,
    buying: o.buying,
    amount: o.amount,
    price: { n: o.price.n, d: o.price.d },
    priceShown: priceShown(o.price),
    receiveAtLeast: proceeds(BigInt(o.amount), o.price).toString(),
    listed: listed.has(o.selling) && listed.has(o.buying),
    updatedAt: o.updatedAt,
  }));
  return { orders, fills, maxOpenOrders: MAX_OPEN_ORDERS, reserveStroops: (await baseReserve()).toString() };
}

export interface LimitOrderInput {
  side: OrderSide;
  /** The asset given up. */
  sell: string;
  /** The asset received. */
  buy: string;
  /** side "sell": the amount of `sell` to sell; side "buy": the amount of `buy` to buy. Base units. */
  amount: bigint;
  /** side "sell": `buy` per `sell`; side "buy": `sell` per `buy` (ManageSellOffer's and ManageBuyOffer's own meaning). */
  price: Fraction;
}

/** What an order gives up at most, in base units of the asset sold: a sell's amount, or what a buy's amount costs at its
 *  price, rounded up. */
function sellNeed(input: LimitOrderInput): bigint {
  if (input.side === "sell") return input.amount;
  const n = input.amount * BigInt(input.price.n);
  const d = BigInt(input.price.d);
  return (n + d - 1n) / d;
}

/** POST /v1/orders/limit: a new order, after a user-paid trust step when the asset bought isn't enabled. Refused when
 *  the account already holds MAX_OPEN_ORDERS offers, can't spare the order's reserve, or hasn't the amount sold free. */
export async function placeLimitOrder(user: string, input: LimitOrderInput, ip: string | null = null) {
  const sell = await listedClassic(input.sell);
  const buy = await listedClassic(input.buy);
  if (sell.classic === buy.classic) throw bad("same_asset", "Pick two different assets.");
  if (input.amount <= 0n || input.amount > MAX_AMOUNT) throw bad("bad_amount", "amount is out of range.");
  const need = sellNeed(input);
  if (need <= 0n || need > MAX_AMOUNT) throw bad("bad_amount", "This order is too small or too large for the network.");
  const [acct, reserve, offers] = await Promise.all([classicBalances(user), baseReserve(), openOffers(user)]);
  if (!acct) throw new ApiError(409, "account_missing", "Set up your account first.");
  if (offers.length >= MAX_OPEN_ORDERS) {
    throw new ApiError(409, "too_many_orders", `You have ${offers.length} open orders. Cancel one to place another.`, { max: MAX_OPEN_ORDERS });
  }
  // The amount sold must be free: the balance less what the account's other offers already hold (and, for XLM, its
  // reserves and the new order's own).
  const position = positionOf(acct, reserve);
  if (sell.classic === "native") {
    const spendable = BigInt(position?.spendable ?? "0");
    if (need + reserve > spendable) {
      throw new ApiError(409, "not_enough_xlm", "Not enough XLM for this order and its 0.5 XLM reserve.", { need: (need + reserve).toString(), spendable: spendable.toString() });
    }
  } else {
    const line = acct.balances.find((b) => b.asset === sell.classic);
    const free = line ? BigInt(line.balance) - BigInt(line.selling ?? "0") : 0n;
    if (need > free) throw new ApiError(409, "insufficient_balance", `Not enough ${sell.code} for this order.`, { need: need.toString(), free: free.toString() });
    if (reserve > BigInt(position?.spendable ?? "0")) {
      throw new ApiError(409, "not_enough_xlm_for_reserve", "Each open order holds 0.5 XLM until it closes. Add a little XLM first.", { need: reserve.toString() });
    }
  }
  const steps: { label: string; spec: StepSpec }[] = [];
  if (buy.classic !== "native" && !acct.balances.some((b) => b.asset === buy.classic)) {
    steps.push({ label: `Enable ${buy.code}`, spec: { kind: "trust", asset: buy.classic } });
  }
  steps.push({
    label: input.side === "sell" ? `Limit sell ${sell.code}` : `Limit buy ${buy.code}`,
    spec: {
      kind: "limit_order",
      op: input.side === "sell" ? "manageSellOffer" : "manageBuyOffer",
      sell: sell.id,
      buy: buy.id,
      amount: input.amount.toString(),
      price: input.price,
      offerId: "0",
    },
  });
  return await createPlan(user, "limit_order", steps, ip);
}

/** The account's own open offer `offerId`, or 404. */
async function ownOffer(user: string, offerId: string): Promise<OpenOffer> {
  if (!/^[1-9][0-9]{0,18}$/.test(offerId)) throw bad("bad_arg", "offerId is an offer's id.");
  const offer = (await openOffers(user)).find((o) => o.id === offerId);
  if (!offer) throw new ApiError(404, "not_found", "That order isn't open any more. It may have filled or been cancelled.");
  return offer;
}

/** POST /v1/orders/cancel: one ManageSellOffer of amount 0 on the account's own open offer, at its own assets and
 *  price. Any open offer of the account may be cancelled, one placed elsewhere included: a cancel moves nothing. */
export async function cancelLimitOrder(user: string, offerId: string, ip: string | null = null) {
  const offer = await ownOffer(user, offerId);
  return await createPlan(user, "limit_cancel", [{
    label: "Cancel order",
    spec: { kind: "limit_order", op: "manageSellOffer", sellSpec: offer.selling, buySpec: offer.buying, amount: "0", price: offer.price, offerId: offer.id },
  }], ip);
}

/** POST /v1/orders/edit: the account's own open offer, with a new amount left to sell and a new price (both as Horizon
 *  keeps the offer: `selling` sold, `buying` per `selling`). Only an order of listed assets may be edited. */
export async function editLimitOrder(user: string, offerId: string, amount: bigint, price: Fraction, ip: string | null = null) {
  const offer = await ownOffer(user, offerId);
  const listed = new Set(listedSpecs());
  if (!listed.has(offer.selling) || !listed.has(offer.buying)) throw bad("unsupported_asset", "This order trades an asset DyorHQ doesn't list. Cancel it instead.");
  if (amount <= 0n || amount > MAX_AMOUNT) throw bad("bad_amount", "amount is out of range.");
  const acct = await classicBalances(user);
  if (offer.selling !== "native") {
    const line = acct?.balances.find((b) => b.asset === offer.selling);
    // This offer's own liabilities are freed by the edit: count them as free.
    const free = line ? BigInt(line.balance) - BigInt(line.selling ?? "0") + BigInt(offer.amount) : 0n;
    if (amount > free) throw new ApiError(409, "insufficient_balance", "Not enough balance for this order.", { need: amount.toString(), free: free.toString() });
  }
  return await createPlan(user, "limit_edit", [{
    label: "Edit order",
    spec: { kind: "limit_order", op: "manageSellOffer", sellSpec: offer.selling, buySpec: offer.buying, amount: amount.toString(), price, offerId: offer.id },
  }], ip);
}

/** A limit order step's facts: by asset id for a new order (sell, buy), by spec for an edit or cancel of an offer that
 *  exists (sellSpec, buySpec). */
async function stepAssets(spec: StepSpec): Promise<{ selling: string; buying: string; sellCode: string; buyCode: string }> {
  if (typeof spec.sellSpec === "string" && typeof spec.buySpec === "string") {
    const code = (s: string) => (s === "native" ? "XLM" : s.split(":")[0]);
    return { selling: spec.sellSpec, buying: spec.buySpec, sellCode: code(spec.sellSpec), buyCode: code(spec.buySpec) };
  }
  const sell = await listedClassic(String(spec.sell));
  const buy = await listedClassic(String(spec.buy));
  return { selling: sell.classic, buying: buy.classic, sellCode: sell.code, buyCode: buy.code };
}

/** A limit order step's intent: the one offer operation, bound to these facts (verify.ts OrderIntent). */
export function orderIntent(order: OrderIntent, sellCode: string, buyCode: string): Intent {
  const price = priceShown(order.price);
  const amount = fromStroops(order.amount);
  const summary = order.amount === "0" ? `Cancel order ${order.offerId}` :
    order.op === "manageSellOffer" ? `${order.offerId === "0" ? "Sell" : "Change order to sell"} ${amount} ${sellCode} at ${price} ${buyCode} each` :
    `Buy ${amount} ${buyCode} at ${price} ${sellCode} each`;
  return {
    kind: "limit_order",
    summary,
    spend: {},
    ops: [order.op],
    order,
    display: { op: order.op, sell: sellCode, buy: buyCode, amount: order.amount, price, offerId: order.offerId },
  };
}

registerBuilder("limit_order", async (user, spec) => {
  const { selling, buying, sellCode, buyCode } = await stepAssets(spec);
  const price = spec.price as Fraction;
  const op = spec.op === "manageBuyOffer" ? "manageBuyOffer" : "manageSellOffer";
  const amount = String(spec.amount);
  const offerId = String(spec.offerId ?? "0");
  const acct = await requireAccount(user);
  const params = { selling: classicAsset(selling), buying: classicAsset(buying), price: { n: price.n, d: price.d }, offerId };
  const operation = op === "manageSellOffer" ?
    Operation.manageSellOffer({ ...params, amount: fromStroops(amount) }) :
    Operation.manageBuyOffer({ ...params, buyAmount: fromStroops(amount) });
  const tx = newTx(acct).addOperation(operation).build();
  const intent = orderIntent({ op, selling, buying, amount, price: { n: price.n, d: price.d }, offerId }, sellCode, buyCode);
  return { tx, intent };
});
