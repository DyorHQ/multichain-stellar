// Swap aggregation (docs/DESIGN-stellar-parity.md §6.8): the Stellar DEX (Horizon path finding), Soroswap (router) and
// Aquarius (find-path API) quote in parallel (SWAP_VENUES); every venue's route that both verifiers would sign is kept
// with the quote, the one that brings the most first, and /swap/build redeems the one the phone shows: the best. The
// swap pays its user (`to` and the minimum out are bound, as the verifiers' call rules check). Where activation is
// sponsored, a swap of a registry asset into XLM by an account with no XLM to spend is the account's one starter swap,
// which DyorHQ pays for (§4.3).
import { Address, Asset, Operation, xdr } from "@stellar/stellar-sdk";
import type { QuoteRoute, StarterSwapReason, SwapQuote, SwapRoute, SwapVenue } from "./contract.ts";
import { resolveAsset, ResolvedAsset } from "./assets.ts";
import { num, sql } from "./db.ts";
import { env } from "./env.ts";
import { baseReserve, positionOf, starterSwapEligibility, starterSwapOffered } from "./fees.ts";
import { ApiError, bad, notFound } from "./http.ts";
import { priceOf } from "./launchpad.ts";
import { assetById, contractAllowlist } from "./networks.ts";
import { createPlan, registerBuilder, StepSpec } from "./plans.ts";
import { referencePrices, usdOf } from "./refprices.ts";
import { starterUsed } from "./sponsor.ts";
import { classicAsset, classicBalances, fromStroops, horizon, invoke, newTx, requireAccount, sv, view } from "./stellar.ts";
import { Intent } from "./verify.ts";

export type Venue = SwapVenue;

export interface Route {
  venue: Venue;
  amountOut: string;
  /** Hops as contract ids (SDEX: classic specs). */
  path: string[];
  /** Aquarius: the swap chain from find-path. */
  chainXdr?: string;
}

/** A route as a quote stores it: its minimum out at the quote's slippage, and its price impact where known. */
interface PricedRoute extends Route {
  minOut: string;
  priceImpactBps: number | null;
  valueInUsd?: number | null;
  valueOutUsd?: number | null;
  totalLossBps?: number | null;
  maxAmountAtImpact?: string | null;
}

/** Price impact, in basis points, above which /swap/build refuses a buy unless the user's override is on
 *  (`acceptHighImpact`); a sell is never refused. The phone holds the same number (`StellarSwapImpact`). */
export const IMPACT_BLOCK_BPS = 1_500;
/** The impact the phone's warning starts at: `maxAmountAtImpact` is given past it, for an amount under it. */
export const IMPACT_HINT_BPS = 500;
/** What `maxAmountAtImpact` aims under: a little below IMPACT_HINT_BPS, so the amount it names, quoted again a moment
 *  later, still reads under 5% and not in the warning ("moves it under 5%"). */
export const HINT_TARGET_BPS = 490;

/** Whether a swap of `sellId` buys: it spends the network's XLM or USDC. Anything else sold (a launch coin, a pasted
 *  token, Blend's test USDC) is a sell, which the impact block never refuses, so a holder can always get out. */
export function isBuy(sellId: string): boolean {
  const net = env.network;
  return [assetById(net, "XLM")?.id, assetById(net, "USDC")?.id].includes(sellId);
}

const VENUE_NAMES: Record<Venue, string> = { sdex: "SDEX", soroswap: "Soroswap", aquarius: "Aquarius" };

/** The venues a quote asks, all at once: the Stellar DEX, Soroswap and Aquarius. The best is the route that brings the
 *  most (`pickBest`), whichever venue it is. A venue that doesn't answer within `VENUE_WAIT`, answers along another
 *  path, or offers a route both verifiers would refuse, is left out of the quote. */
export const SWAP_VENUES: readonly Venue[] = ["sdex", "soroswap", "aquarius"];

/** How long a quote waits for each venue: the Stellar DEX's path search, each Soroswap simulation, Aquarius's find-path.
 *  Every venue call for the amount and its price impact's small trades goes out in one round, and the best route's
 *  `maxAtImpact` hint, when there is one, takes one more round of at most this long: so a quote waits at most twice
 *  this for its venues. Tests shorten it. */
export const VENUE_WAIT = { ms: 8_000 };

/** `call`'s answer, or null when it hasn't come within `ms` (VENUE_WAIT.ms by default). The call isn't cancelled
 *  (Horizon's client and the RPC's simulation take no signal); its late answer is dropped. */
async function within<T>(call: Promise<T | null>, ms = VENUE_WAIT.ms): Promise<T | null> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const late = new Promise<null>((resolve) => (timer = setTimeout(() => resolve(null), Math.max(0, ms))));
  try {
    return await Promise.race([call.catch(() => null), late]);
  } finally {
    clearTimeout(timer);
  }
}

/** Every path Horizon finds on the Stellar DEX from `sell` to `buy` for `amountIn`, with what it brings, the best first. */
async function sdexRoutes(sell: ResolvedAsset, buy: ResolvedAsset, amountIn: bigint): Promise<Route[]> {
  if (!sell.classic || !buy.classic) return [];
  try {
    const call = horizon().strictSendPaths(classicAsset(sell.classic), fromStroops(amountIn), [classicAsset(buy.classic)]);
    const res = await call.call();
    const toSpec = (p: any) => (p.asset_type === "native" ? "native" : `${p.asset_code}:${p.asset_issuer}`);
    return res.records
      .sort((a: any, b: any) => Number(b.destination_amount) - Number(a.destination_amount))
      .map((r: any): Route => {
        const [i, f = ""] = String(r.destination_amount).split(".");
        const out = BigInt(i) * 10_000_000n + BigInt((f + "0000000").slice(0, 7));
        return { venue: "sdex", amountOut: out.toString(), path: [sell.classic!, ...r.path.map(toSpec), buy.classic!] };
      });
  } catch {
    return [];
  }
}

/** Soroswap's output for `amountIn` along `path`, or null. */
async function soroswapOut(path: string[], amountIn: bigint): Promise<bigint | null> {
  try {
    const amounts = (await view(env.network.contracts.soroswapRouter, "router_get_amounts_out", [sv.i128(amountIn), sv.vec(path.map(sv.addr))])) as bigint[];
    return BigInt(amounts[amounts.length - 1]);
  } catch {
    return null;
  }
}

/** The paths Soroswap is asked along: direct, and through XLM or USDC. */
function soroswapPaths(sell: ResolvedAsset, buy: ResolvedAsset): string[][] {
  const hubs = env.network.assets.filter((a) => a.id === "XLM" || a.id === "USDC").map((a) => a.contract);
  const paths: string[][] = [[sell.contract, buy.contract]];
  for (const h of hubs) if (h !== sell.contract && h !== buy.contract) paths.push([sell.contract, h, buy.contract]);
  return paths;
}

/** What find-path brings, as base units: a whole number, as a JSON number within the exact range or a string of digits.
 *  Anything else (missing, a fraction, a number too large to be exact) is null, and the venue is left out. */
function wholeAmount(amount: unknown): string | null {
  if (typeof amount === "number") return Number.isSafeInteger(amount) && amount >= 0 ? String(amount) : null;
  return typeof amount === "string" && /^[0-9]+$/.test(amount) ? amount : null;
}

/** The hops of an Aquarius swap chain: each hop's pool tokens and the token it brings out; null for a chain that isn't
 *  (tokens, pool, token out) hops. */
function chainHops(chainXdr: string): { tokens: string[]; out: string }[] | null {
  try {
    const hops = xdr.ScVal.fromXDR(chainXdr, "base64").vec();
    if (!hops || hops.length === 0) return null;
    return hops.map((h) => {
      const hop = h.vec();
      const pool = hop?.length === 3 ? hop[0].vec() : null;
      if (!hop || !pool) throw new Error("not a hop");
      return { tokens: pool.map((t) => Address.fromScAddress(t.address()).toString()), out: Address.fromScAddress(hop[2].address()).toString() };
    });
  } catch {
    return null;
  }
}

/** The way an Aquarius chain goes, read from the chain itself: `sell`, then each hop's token out. Null unless its first
 *  pool holds `sell`, each next pool holds what the hop before brought, each hop brings out another of its pool's
 *  tokens, and the last brings `buy`: the chain the route's amount, path and minimum are about. */
function chainPath(chainXdr: string, sell: string, buy: string): string[] | null {
  const hops = chainHops(chainXdr);
  if (!hops) return null;
  const path = [sell];
  for (const hop of hops) {
    const from = path[path.length - 1];
    if (!hop.tokens.includes(from) || !hop.tokens.includes(hop.out) || hop.out === from) return null;
    path.push(hop.out);
  }
  return path[path.length - 1] === buy ? path : null;
}

async function quoteAquarius(sell: ResolvedAsset, buy: ResolvedAsset, amountIn: bigint): Promise<Route | null> {
  const api = env.network.apis.aquarius;
  if (!api || !env.network.contracts.aquariusRouter) return null;
  try {
    const res = await fetch(`${api}/find-path/`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ token_in_address: sell.contract, token_out_address: buy.contract, amount: amountIn.toString() }),
      signal: AbortSignal.timeout(VENUE_WAIT.ms),
    });
    if (!res.ok) return null;
    const body = await res.json();
    if (!body.success || typeof body.swap_chain_xdr !== "string") return null;
    const amountOut = wholeAmount(body.amount);
    const path = chainPath(body.swap_chain_xdr, sell.contract, buy.contract);
    if (amountOut === null || path === null) return null;
    return { venue: "aquarius", amountOut, path, chainXdr: body.swap_chain_xdr };
  } catch {
    return null;
  }
}

/** The tokens a route's contract call runs the code of, as both verifiers read them from the call (verify.ts
 *  routeListed, TxVerifier): a Soroswap path, or each hop's pool tokens and token out of an Aquarius chain; null for a
 *  chain that isn't (tokens, pool, token out) hops. None for the Stellar DEX: a path payment runs no token code. */
function routeTokens(route: Route): string[] | null {
  if (route.venue === "sdex") return [];
  if (route.venue === "soroswap") return route.path;
  return chainHops(String(route.chainXdr))?.flatMap((h) => [...h.tokens, h.out]) ?? null;
}

/** Whether both verifiers would sign `route`: every token it goes through is on the allowlist, but for the one sold and
 *  the one bought, the user's own choice. A route through any other token is never offered, since /swap/build would
 *  be refused for it (testnet's Aquarius routes XLM → USDC through AQUA and USDT). */
function signable(route: Route, sell: ResolvedAsset, buy: ResolvedAsset): boolean {
  const tokens = routeTokens(route);
  if (tokens === null) return false;
  const listed = new Set(Object.values(contractAllowlist(env.network)).flat());
  return tokens.every((t) => t === sell.contract || t === buy.contract || listed.has(t));
}

function pickBest(routes: Route[]): Route | null {
  const valid = routes.filter((r) => BigInt(r.amountOut) > 0n);
  if (valid.length === 0) return null;
  return valid.reduce((a, b) => (BigInt(b.amountOut) > BigInt(a.amountOut) ? b : a));
}

/** The small trades a quote's price impact reads a route's spot rate from, as shares of the amount: a thousandth, a
 *  hundredth and a tenth (`spotOf`). */
export const PROBE_SHARES = [1_000n, 100n, 10n] as const;
/** The least a small trade must bring, in base units of the token bought, to be used for the spot rate: a venue rounds
 *  its output down, so a trade is read at the middle of what it may have brought (`rateOf`), off by up to half a unit,
 *  0.5% at 100 units. 0 is unknown. */
export const PROBE_MIN_UNITS = 100n;

/** A venue's answer to a quote: its route for the amount; for each of the small trades (`PROBE_SHARES`) what the
 *  route's own path or chain brings (`own`, null where the venue doesn't answer it that way); and for a Stellar DEX
 *  route, the best offer on the pair's order book (`book`), the spot rate of a direct path. Only the route's own way
 *  ever sets its spot: another pool, another chain or another venue never does. Every call goes out at once, each
 *  within VENUE_WAIT. */
export interface Answer {
  route: Route;
  own: (bigint | null)[];
  book?: Spot | null;
}

/** The small trades' amounts for `amountIn`: one for each of PROBE_SHARES, 0 for a share that rounds to nothing. */
function probeAmounts(amountIn: bigint): bigint[] {
  return PROBE_SHARES.map((d) => amountIn / d);
}

/** The best rate the Stellar DEX offers at size zero for selling `sell` for `buy` directly, in base units of `buy` a
 *  base unit of `sell` (both classic, of 7 decimals): the better of its order book's lowest ask among the offers selling
 *  `buy` for `sell` (Horizon's price is `sell` a `buy`, so the rate is its inverse) and the pair's liquidity pool (its
 *  reserves' ratio less its fee), as a path payment takes the better of the two. Null with neither. */
async function sdexBookSpot(sell: ResolvedAsset, buy: ResolvedAsset): Promise<Spot | null> {
  if (!sell.classic || !buy.classic) return null;
  const [sellAsset, buyAsset] = [classicAsset(sell.classic), classicAsset(buy.classic)];
  const book = horizon().orderbook(buyAsset, sellAsset).call().then((b) => {
    const best = (b.asks ?? [])[0] as { price_r?: { n: number; d: number } } | undefined;
    const [n, d] = [Number(best?.price_r?.n), Number(best?.price_r?.d)];
    return n > 0 && d > 0 ? d / n : null;
  }).catch(() => null);
  const pool = horizon().liquidityPools().forAssets(sellAsset, buyAsset).call().then((p) => {
    const found = (p.records ?? [])[0] as { fee_bp?: number; reserves?: { asset: string; amount: string }[] } | undefined;
    const reserve = (asset: string) => Number(found?.reserves?.find((r) => r.asset === asset)?.amount);
    const [inR, outR] = [reserve(sell.classic!), reserve(buy.classic!)];
    return inR > 0 && outR > 0 ? (outR / inR) * (1 - Number(found?.fee_bp ?? 30) / 10_000) : null;
  }).catch(() => null);
  const rates = (await Promise.all([book, pool])).filter((r): r is number => r !== null && r > 0);
  if (rates.length === 0) return null;
  const rate = Math.max(...rates);
  return { rate, high: rate };
}

/** The Stellar DEX: Horizon's best path for the amount; for each small trade, that same path's output when Horizon
 *  still finds it; and the pair's spot, its order book's and its liquidity pool's (`sdexBookSpot`). */
async function askSdex(sell: ResolvedAsset, buy: ResolvedAsset, amountIn: bigint, smalls: bigint[]): Promise<Answer | null> {
  const [full, book, ...little] = await Promise.all([
    within(sdexRoutes(sell, buy, amountIn)),
    within(sdexBookSpot(sell, buy)),
    ...smalls.map((x) => (x > 0n ? within(sdexRoutes(sell, buy, x)) : null)),
  ]);
  const route = full?.[0];
  if (!route) return null;
  const same = (l: Route[] | null) => l?.find((r) => r.path.join() === route.path.join());
  return { route, own: little.map((l) => (same(l) ? BigInt(same(l)!.amountOut) : null)), book };
}

/** Soroswap: the path that brings the most, direct or through XLM or USDC, and that path's output for each small
 *  trade. */
async function askSoroswap(sell: ResolvedAsset, buy: ResolvedAsset, amountIn: bigint, smalls: bigint[]): Promise<Answer | null> {
  const paths = soroswapPaths(sell, buy);
  const answers = await Promise.all(paths.map((p) =>
    Promise.all([within(soroswapOut(p, amountIn)), ...smalls.map((x) => (x > 0n ? within(soroswapOut(p, x)) : null))])
  ));
  const found = answers.flatMap(([out], i): Route[] => (out === null ? [] : [{ venue: "soroswap", amountOut: out.toString(), path: paths[i] }]))
    .filter((r) => signable(r, sell, buy));
  const best = pickBest(found);
  if (!best) return null;
  const own = answers[paths.indexOf(best.path)];
  return { route: best, own: smalls.map((_, k) => own[k + 1]) };
}

/** Aquarius: find-path's chain for the amount, and its output for each small trade when find-path answers it with the
 *  same chain (testnet's answers a small XLM → USDC trade through AQUA and USDT instead: unknown, never another chain's
 *  rate). */
async function askAquarius(sell: ResolvedAsset, buy: ResolvedAsset, amountIn: bigint, smalls: bigint[]): Promise<Answer | null> {
  const [route, ...little] = await Promise.all([within(quoteAquarius(sell, buy, amountIn)), ...smalls.map((x) => (x > 0n ? within(quoteAquarius(sell, buy, x)) : null))]);
  if (!route) return null;
  return { route, own: little.map((l) => (l && l.chainXdr === route.chainXdr ? BigInt(l.amountOut) : null)) };
}

/** A trade along one way: what `size` brings (`out`), in base units. */
export interface Point {
  size: bigint;
  out: bigint;
}

/** A spot rate read from small trades, in base units out per base unit in: `rate`, and `high`, the most it can be
 *  given the venues' rounding (each output a whole unit more), for telling a route that beats it. */
export interface Spot {
  rate: number;
  high: number;
}

/** `p`'s rate, read at the middle of what it may have brought before the venue rounded it down (`extra` ½ unit), or at
 *  the most (1). */
const rateOf = (p: Point, extra = 0.5) => (Number(p.out) + extra) / Number(p.size);

/** The spot rate a route's own small trades say its way has: the two smallest usable ones (bringing PROBE_MIN_UNITS;
 *  never dropped, the route takes them itself), extrapolated to a trade of size zero along a constant-product curve
 *  through both (to first order the line through them: r0 = r_s + (r_s − r_b)·s/(b − s); exact for a constant-product
 *  pool, so a far pair reads true too). `own`: for a pool (Soroswap, Aquarius), the route's own trade for the amount, a
 *  second point when only one small trade is usable, never alone; none for an order book, whose tenth and trade say
 *  little of its top. A lone thousandth is its own spot; a lone hundredth or tenth says too little, and none is unknown:
 *  null.
 *  Accepted: a dust-size buy of a coarse token (a few thousandths of a XLM) can read its impact a little high, its
 *  small trades bringing barely PROBE_MIN_UNITS read at the middle of their rounding. */
export function spotOf(points: Point[], own: Point | null, thousandth: bigint): Spot | null {
  const usable = points.filter((p) => p.size > 0n && p.out >= PROBE_MIN_UNITS).sort((a, b) => (a.size < b.size ? -1 : 1));
  if (own && own.out >= PROBE_MIN_UNITS && usable.length === 1) usable.push(own);
  if (usable.length === 0) return null;
  if (usable.length === 1) {
    const [only] = usable;
    return only.size === thousandth ? { rate: rateOf(only), high: rateOf(only, 1) } : null;
  }
  const [s, b] = usable;
  return { rate: extrapolate(s, b, 0.5), high: extrapolate(s, b, 1) };
}

/** The rate at size zero of the constant-product curve through `s` and the larger `b`, each read with `extra` units
 *  (`rateOf`). rate(v) = K / (D + v): out_b − out_s = K·(b/(D+b) − s/(D+s)), so rate(0) = r_s·(1 + s·(r_s − r_b)/(out_b
 *  − out_s)). A curve that doesn't fall (the rounding can make it read so), or outputs that don't grow, give the better
 *  of the two rates. */
function extrapolate(s: Point, b: Point, extra: number): number {
  const [rs, rb] = [rateOf(s, extra), rateOf(b, extra)];
  const gain = Number(b.out) - Number(s.out);
  if (!(rs > rb) || !(gain > 0)) return Math.max(rs, rb);
  return rs * (1 + (Number(s.size) * (rs - rb)) / gain);
}

/** A route's price impact in basis points, as Monad works it out for its pools: how much worse its rate for
 *  `amountIn` (`amountOut`) is than the spot rate it is measured against (`spot`). Null for none, and for a route
 *  whose rate beats the spot's highest: that spot then misses the route's own way, so its impact is unknown, never 0. */
export function priceImpact(amountOut: string | bigint, amountIn: bigint, spot: Spot | null): number | null {
  // A trade that brings fewer units than a small trade must says too little of its own rate: unknown.
  if (!spot || amountIn <= 0n || !(spot.rate > 0) || BigInt(amountOut) < PROBE_MIN_UNITS) return null;
  const out = Number(BigInt(amountOut));
  // Beats it even at the least the route may have brought (beyond a float's rounding): unknown.
  if (out / Number(amountIn) > spot.high * (1 + 1e-9)) return null;
  // Read at the middle of its rounding, as the small trades are.
  const rate = (out + 0.5) / Number(amountIn);
  return Math.max(0, Math.round((1 - rate / spot.rate) * 10_000));
}

/** The spot rate each route is measured against, from its own way only: a Stellar DEX direct pair's best offer, its
 *  order book's or its liquidity pool's (a route that beats it is unknown), else its own small trades (`spotOf`). Another pool, chain or venue never sets it, so a thin pool priced better elsewhere
 *  never makes a deep route read high, nor a deep one elsewhere a thin route read low. Null: unknown, which the phone
 *  holds to a 1.5 s confirm and never blocks. */
export function references(amountIn: bigint, answers: Answer[]): Map<Route, Spot | null> {
  const smalls = probeAmounts(amountIn);
  return new Map(answers.map((a) => {
    // A direct pair's spot is its book's and pool's: a curve through two of a book's trades overshoots its top. Neither,
    // unknown.
    const direct = a.route.venue === "sdex" && a.route.path.length === 2;
    if (direct) return [a.route, a.book ?? null];
    const points = a.own.flatMap((out, k) => (out !== null && out > 0n ? [{ size: smalls[k], out }] : []));
    const pool = a.route.venue !== "sdex";
    // A Stellar DEX path through another asset crosses order books: once its hundredth and tenth are both past a book's
    // top, a fit through them lands under that top and reads low. Without a usable thousandth, unknown.
    if (!pool && !points.some((p) => p.size === smalls[0] && p.out >= PROBE_MIN_UNITS)) return [a.route, null];
    return [a.route, spotOf(points, pool ? { size: amountIn, out: BigInt(a.route.amountOut) } : null, smalls[0])];
  }));
}

/** What one whole unit of `asset` is worth in US dollars, as the app shows it: a registry asset through its reference
 *  price (mainnet prices, also on testnet), a DyorHQ launch coin as its price in its quote asset times that asset's
 *  price. Null when unknown. */
async function usdPerUnit(asset: ResolvedAsset, ref: Awaited<ReturnType<typeof referencePrices>>): Promise<number | null> {
  const registry = assetById(env.network, asset.id);
  if (registry) return usdOf(registry, ref);
  if (asset.kind !== "launch") return null;
  const rows = await sql()`select quote, last_price, pool_token, pool_quote, graduated, token_reserve, quote_reserve from lite.launches where token = ${asset.contract}`;
  if (rows.length === 0) return null;
  const quoteUsd = usdOf(assetById(env.network, rows[0].quote as string), ref);
  const price = Number(num(priceOf(rows[0] as any)));
  return quoteUsd === null || !Number.isFinite(price) || price <= 0 ? null : price * quoteUsd;
}

/** `units` of an asset of `decimals` at `usd` a unit, unrounded; null for an unknown price. */
function usdExact(units: string | bigint, decimals: number, usd: number | null): number | null {
  return usd === null ? null : (Number(BigInt(units)) / 10 ** decimals) * usd;
}

/** A dollar value to the cent, as the screens show it. */
function cents(usd: number | null): number | null {
  return usd === null ? null : Math.round(usd * 100) / 100;
}

/** What `route`'s venue brings for `amount` along the very same path or chain; null when it doesn't answer, or answers
 *  along another. */
async function sameWayOut(route: Route, sell: ResolvedAsset, buy: ResolvedAsset, amount: bigint, ms: number): Promise<bigint | null> {
  switch (route.venue) {
    case "soroswap":
      return await within(soroswapOut(route.path, amount), ms);
    case "sdex": {
      const same = (await within(sdexRoutes(sell, buy, amount), ms))?.find((r) => r.path.join() === route.path.join());
      return same ? BigInt(same.amountOut) : null;
    }
    case "aquarius": {
      const found = await within(quoteAquarius(sell, buy, amount), ms);
      return found && found.chainXdr === route.chainXdr ? BigInt(found.amountOut) : null;
    }
  }
}

/** At most how many amounts `maxAtImpact` asks the best route's venue for, one after another. */
export const HINT_PROBES = 4;

/** About the most of `amountIn` the best route sells at HINT_TARGET_BPS of impact or less, measured against the rate
 *  its own impact is (`reference`) as `priceImpact` measures it: at most HINT_PROBES amounts asked along the route's own path or chain,
 *  the first where a pool's curve would put it (from the route's own impact), then halving the gap, all within one
 *  VENUE_WAIT. An amount that doesn't answer counts as too much, and a venue's output rounds down, so the hint can
 *  understate but never overstates. Null when the route's own impact is under it already, or no amount asked fits. */
async function maxAtImpact(route: Route, reference: Spot | null, sell: ResolvedAsset, buy: ResolvedAsset,
  amountIn: bigint, impactBps: number | null): Promise<string | null> {
  if (impactBps === null || impactBps < IMPACT_HINT_BPS || !reference) return null;
  const deadline = Date.now() + VENUE_WAIT.ms;
  const h = BigInt(HINT_TARGET_BPS);
  const i = BigInt(Math.min(impactBps, 9_999));
  // A constant-product pool's impact is x / (depth + x): from the impact at amountIn, the amount at the hint's.
  let next = (amountIn * (10_000n - i) * h) / (i * (10_000n - h));
  let [fits, over] = [0n, amountIn];
  for (let n = 0; n < HINT_PROBES; n++) {
    const left = deadline - Date.now();
    if (left <= 0 || next <= fits || next >= over) break;
    const out = await sameWayOut(route, sell, buy, next, left).catch(() => null);
    const impact = out === null ? null : priceImpact(out, next, reference);
    if (impact !== null && impact <= HINT_TARGET_BPS) fits = next;
    else over = next;
    next = (fits + over) / 2n;
  }
  return fits > 0n ? fits.toString() : null;
}

function minOut(amountOut: string, slippageBps: number): string {
  return ((BigInt(amountOut) * BigInt(10_000 - slippageBps)) / 10_000n).toString();
}

/** What a swap needs to know of the user's account: whether it can receive `buy` without a new trustline (the
 *  classic asset to enable first, or null), and the XLM it can spend. */
async function holder(user: string, buy: ResolvedAsset): Promise<{ enable: string | null; spendable: bigint }> {
  const [acct, reserve] = await Promise.all([classicBalances(user), baseReserve()]);
  const line = buy.classic && buy.classic !== "native" ? buy.classic : null;
  return {
    enable: line && !acct?.balances.some((b) => b.asset === line) ? line : null,
    spendable: BigInt(positionOf(acct, reserve)?.spendable ?? "0"),
  };
}

/** Whether this would be the account's starter swap (DESIGN-stellar-native §2.4: mainnet only), from the quote's
 *  facts. */
async function starterSwapFor(user: string, sell: ResolvedAsset, buy: ResolvedAsset, spendable: bigint, out: string): Promise<{ eligible: boolean; reason: StarterSwapReason | null }> {
  const input = {
    offered: starterSwapOffered(),
    buysXlm: buy.id === "XLM",
    sellsRegistryAsset: Boolean(assetById(env.network, sell.id)) && sell.id !== "XLM",
    spendable,
    minOut: BigInt(out),
    used: false,
  };
  const policy = env.network.feePolicy;
  const first = starterSwapEligibility(input, policy);
  if (!first.eligible) return first;
  return starterSwapEligibility({ ...input, used: await starterUsed(user) }, policy);
}

/** POST /v1/swap/quote: every route of `venues` (Swap's, SWAP_VENUES) for `amountIn` of `sellId`, the best first. */
export async function quote(user: string, sellId: string, buyId: string, amountIn: bigint, slippageBps: number,
  venues: readonly Venue[] = SWAP_VENUES): Promise<SwapQuote> {
  const sell = await resolveAsset(sellId);
  const buy = await resolveAsset(buyId);
  if (sell.contract === buy.contract) throw bad("same_asset", "Pick two different assets.");
  if (slippageBps < 1 || slippageBps > 1_000) throw bad("bad_slippage", "Slippage must be between 0.01% and 10%.");
  // One round: every venue's route and its price impact's small trades are asked at once, each within VENUE_WAIT.
  const smalls = probeAmounts(amountIn);
  const ask = (venue: Venue, find: () => Promise<Answer | null>) => (venues.includes(venue) ? find() : Promise.resolve(null));
  const [asked, account] = await Promise.all([
    Promise.all([
      ask("sdex", () => askSdex(sell, buy, amountIn, smalls)),
      ask("soroswap", () => askSoroswap(sell, buy, amountIn, smalls)),
      ask("aquarius", () => askAquarius(sell, buy, amountIn, smalls)),
    ]),
    holder(user, buy),
  ]);
  const answers = asked.filter((a): a is Answer => a !== null);
  const reference = references(amountIn, answers);
  const routes = answers.map((a) => a.route).filter((r) => BigInt(r.amountOut) > 0n && signable(r, sell, buy));
  const best = pickBest(routes);
  if (!best) throw new ApiError(404, "no_route", `No route from ${sell.code} to ${buy.code} right now.`);
  const ranked = [best, ...routes.filter((r) => r !== best).sort((a, b) => (BigInt(b.amountOut) > BigInt(a.amountOut) ? 1 : -1))];
  // Values in dollars, as the screens show them, and for the best route only, the most it sells within the hint's
  // impact: a price unknown, or a read that fails, leaves them null and never refuses the quote.
  const [usdIn, usdOut] = await referencePrices()
    .then((ref) => Promise.all([usdPerUnit(sell, ref), usdPerUnit(buy, ref)]))
    .catch(() => [null, null] as const);
  const valueIn = usdExact(amountIn, sell.decimals, usdIn);
  const priced: PricedRoute[] = ranked.map((r) => {
    const valueOut = usdExact(r.amountOut, buy.decimals, usdOut);
    return {
      ...r,
      minOut: minOut(r.amountOut, slippageBps),
      priceImpactBps: priceImpact(r.amountOut, amountIn, reference.get(r) ?? null),
      valueInUsd: cents(valueIn),
      valueOutUsd: cents(valueOut),
      totalLossBps: valueIn !== null && valueOut !== null && valueIn > 0 ? Math.round((1 - valueOut / valueIn) * 10_000) : null,
    };
  });
  priced[0].maxAmountAtImpact = await maxAtImpact(best, reference.get(best) ?? null, sell, buy, amountIn, priced[0].priceImpactBps)
    .catch(() => null);
  impactSeen.quotes++;
  if (priced[0].priceImpactBps === null) {
    impactSeen.unknown++;
    console.warn(`swap: the best route's price impact is unknown (${sell.id} → ${buy.id}; ${impactSeen.unknown} of ${impactSeen.quotes} quotes in this isolate)`);
  }
  const starterSwap = await starterSwapFor(user, sell, buy, account.spendable, priced[0].minOut);
  const request = { sell: sell.id, buy: buy.id, amountIn: amountIn.toString(), slippageBps };
  const [head, ...rest] = priced;
  const rows = await sql()`
    insert into lite.swap_quotes (address, request, best, alternatives)
    values (${user}, ${sql().json(request)}, ${sql().json(head as any)}, ${sql().json(rest as any)})
    returning id, expires_at`;
  const legacy = ({ venue, amountOut, path, chainXdr }: PricedRoute): SwapRoute => ({ venue, amountOut, path, ...(chainXdr ? { chainXdr } : {}) });
  const routeView = (r: PricedRoute, i: number): QuoteRoute => ({
    venue: r.venue,
    amountOut: r.amountOut,
    minOut: r.minOut,
    priceImpactBps: r.priceImpactBps,
    path: r.path,
    best: i === 0,
    valueInUsd: r.valueInUsd ?? null,
    valueOutUsd: r.valueOutUsd ?? null,
    totalLossBps: r.totalLossBps ?? null,
    maxAmountAtImpact: r.maxAmountAtImpact ?? null,
  });
  return {
    quoteId: rows[0].id as string,
    sell: sell.id,
    buy: buy.id,
    amountIn: amountIn.toString(),
    slippageBps,
    best: { ...legacy(head), minOut: head.minOut },
    alternatives: rest.map(legacy),
    expiresAt: new Date(rows[0].expires_at as Date).toISOString(),
    routes: priced.map(routeView),
    needsEnable: account.enable ? [buy.id] : [],
    starterSwap,
  };
}

/** How many quotes this isolate answered, and how many of them with the best route's impact unknown: each unknown one
 *  is logged with the count, so the logs show how often the block can't tell. */
export const impactSeen = { quotes: 0, unknown: 0 };

function swapSpec(req: { sell: string; buy: string; amountIn: string }, r: PricedRoute | (Route & { minOut: string })): StepSpec {
  return { kind: `swap_${r.venue}`, sell: req.sell, buy: req.buy, amountIn: req.amountIn, minOut: r.minOut, path: r.path, chainXdr: r.chainXdr ?? null };
}

/** A swap step's label: the venue it goes through. */
function swapLabel(venue: Venue): string {
  return `Swap via ${VENUE_NAMES[venue]}`;
}

/** A stored route's price impact, null when unknown (a quote stored before impacts were kept, or none measured). */
function storedImpact(route: { priceImpactBps?: unknown }): number | null {
  return typeof route.priceImpactBps === "number" ? route.priceImpactBps : null;
}

/** Whether a route of a swap selling `sellId` is past the block: a buy whose impact is above IMPACT_BLOCK_BPS. Null
 *  when it isn't; its impact when it is. */
function blockedImpact(sellId: string, route: { priceImpactBps?: unknown }): number | null {
  const impact = storedImpact(route);
  return isBuy(sellId) && impact !== null && impact > IMPACT_BLOCK_BPS ? impact : null;
}

/** POST /v1/swap/build: the route of `venue` (the best when absent), after a user-paid trust step when the bought asset
 *  isn't enabled. A buy (`isBuy`) whose stored impact is above IMPACT_BLOCK_BPS is refused, 422
 *  `price_impact_too_high`, unless `acceptHighImpact` (the user's override), which the step records; a sell, or a route
 *  stored without an impact, is never refused. A starter swap is marked for DyorHQ to pay, with the quote's SDEX route
 *  to fall back on (§4.3, `starterFallbackStep`), which the plan takes when the picked route's fee-bump doesn't fit and
 *  the SDEX route qualifies (plans.ts); the phone binds a starter to the lesser of the two minimums, and holds it to the
 *  stricter of the two impacts. `ip`: the request's, for the sponsor's limits. */
export async function buildSwap(user: string, quoteId: string, venue?: Venue, ip: string | null = null, acceptHighImpact = false) {
  return await createPlan(user, "swap", await swapSteps(user, quoteId, venue, acceptHighImpact), ip);
}

/** buildSwap's steps, before the plan is made of them. */
export async function swapSteps(user: string, quoteId: string, venue?: Venue, acceptHighImpact = false): Promise<{ label: string; spec: StepSpec }[]> {
  if (!/^[0-9a-f-]{36}$/.test(quoteId)) throw notFound("Quote");
  const rows = await sql()`select request, best, alternatives, expires_at from lite.swap_quotes where id = ${quoteId} and address = ${user}`;
  if (rows.length === 0) throw notFound("Quote");
  if ((rows[0].expires_at as Date).getTime() < Date.now() - 60_000) throw new ApiError(410, "quote_expired", "This price is out of date. Get a new quote.");
  const req = rows[0].request as { sell: string; buy: string; amountIn: string; slippageBps?: number };
  const quoted = [rows[0].best, ...((rows[0].alternatives ?? []) as unknown[])] as (Route & { minOut?: string; priceImpactBps?: number | null })[];
  // Quotes stored before every route kept its minimum carry one only for the best.
  const routes = quoted.map((r) => ({ ...r, minOut: r.minOut ?? minOut(r.amountOut, req.slippageBps ?? 100) }));
  const route = venue ? routes.find((r) => r.venue === venue) : routes[0];
  if (!route) throw bad("bad_arg", `This quote has no ${VENUE_NAMES[venue!]} route.`);
  const over = blockedImpact(req.sell, route);
  if (over !== null && !acceptHighImpact) {
    throw new ApiError(422, "price_impact_too_high", "This swap would move the price too much. Swap a smaller amount.", { impactBps: over, maxBps: IMPACT_BLOCK_BPS });
  }
  // A swap always names a minimum above 0 (both verifiers refuse one of 0): an output that rounds to nothing is refused.
  if (!/^[0-9]+$/.test(String(route.minOut)) || BigInt(route.minOut) <= 0n) {
    throw bad("bad_amount", "This amount is too small to swap: the least it would bring rounds to 0.");
  }
  const sell = await resolveAsset(req.sell);
  const buy = await resolveAsset(req.buy);
  const account = await holder(user, buy);
  const steps: { label: string; spec: StepSpec }[] = [];
  if (account.enable) steps.push({ label: `Enable ${buy.code}`, spec: { kind: "trust", asset: account.enable } });
  const spec = swapSpec(req, route);
  if (over !== null) spec.acceptedImpactBps = over;
  const starter = await starterSwapFor(user, sell, buy, account.spendable, route.minOut);
  if (starter.eligible) {
    spec.starter = true;
    spec.fallback = starterFallbackStep(req, sell.contract, route, routes, acceptHighImpact);
  }
  steps.push({ label: swapLabel(route.venue), spec });
  return steps;
}

/** A starter swap's fallback step (`starterFallback`'s SDEX route) held to the same block as the picked route: none
 *  for a buy whose SDEX route is above IMPACT_BLOCK_BPS without the user's override, and with the override, the SDEX
 *  route's own impact recorded on it as accepted. */
export function starterFallbackStep<R extends Route & { minOut: string; priceImpactBps?: number | null }>(
  req: { sell: string; buy: string; amountIn: string }, sold: string, picked: R, routes: R[], acceptHighImpact: boolean,
): { label: string; spec: StepSpec } | null {
  const sdex = starterFallback(sold, picked, routes);
  if (!sdex) return null;
  const over = blockedImpact(req.sell, sdex);
  if (over !== null && !acceptHighImpact) return null;
  const spec = swapSpec(req, sdex);
  if (over !== null) spec.acceptedImpactBps = over;
  return { label: swapLabel("sdex"), spec };
}

/** A starter swap's route to fall back on, should the picked route's fee-bump not fit DyorHQ's cap: the quote's SDEX
 *  route, whose minimum the quote showed, and only for a swap of the network's USDC (`sold`, its contract) into XLM, the
 *  one the phone binds as a starter by its own facts (LiteStore.isStarterSwap). The phone holds any other swap's every
 *  step to the picked route's minimum, so it would refuse that swap's SDEX route below it. Null for none. */
export function starterFallback<R extends { venue: string }>(sold: string, picked: R, routes: R[]): R | null {
  if (picked.venue === "sdex" || sold !== assetById(env.network, "USDC")?.contract) return null;
  return routes.find((r) => r.venue === "sdex") ?? null;
}

/** A swap step's intent, as lite.tx_log keeps it: with the impact the user's override accepted (`acceptedImpactBps`),
 *  when the step was built past the block. */
export function swapIntent(user: string, sell: ResolvedAsset, buy: ResolvedAsset, spec: StepSpec, venue: string): Intent {
  const amountIn = String(spec.amountIn);
  const out = String(spec.minOut);
  const display: Record<string, string | number> = { venue, sell: sell.code, buy: buy.code, amountIn, minOut: out };
  if (typeof spec.acceptedImpactBps === "number") display.acceptedImpactBps = spec.acceptedImpactBps;
  return {
    kind: "swap",
    summary: `Swap ${fromStroops(amountIn, sell.decimals)} ${sell.code} for at least ${fromStroops(out, buy.decimals)} ${buy.code}`,
    spend: { [sell.contract]: amountIn },
    receive: { [buy.contract]: out },
    display,
    to: user,
  };
}

registerBuilder("swap_sdex", async (user, spec) => {
  const sell = await resolveAsset(String(spec.sell));
  const buy = await resolveAsset(String(spec.buy));
  const path = (spec.path as string[]).slice(1, -1).map(classicAsset) as Asset[];
  const acct = await requireAccount(user);
  const tx = newTx(acct)
    .addOperation(
      Operation.pathPaymentStrictSend({
        sendAsset: classicAsset(sell.classic!),
        sendAmount: fromStroops(String(spec.amountIn)),
        destination: user,
        destAsset: classicAsset(buy.classic!),
        destMin: fromStroops(String(spec.minOut)),
        path,
      }),
    )
    .build();
  const intent = swapIntent(user, sell, buy, spec, VENUE_NAMES.sdex);
  intent.ops = ["pathPaymentStrictSend"];
  return { tx, intent };
});

registerBuilder("swap_soroswap", async (user, spec) => {
  const sell = await resolveAsset(String(spec.sell));
  const buy = await resolveAsset(String(spec.buy));
  const router = env.network.contracts.soroswapRouter;
  const path = spec.path as string[];
  const deadline = BigInt(Math.floor(Date.now() / 1000) + 600);
  const acct = await requireAccount(user);
  const tx = await invoke(acct, router, "swap_exact_tokens_for_tokens", [
    sv.i128(String(spec.amountIn)),
    sv.i128(String(spec.minOut)),
    sv.vec(path.map(sv.addr)),
    sv.addr(user),
    sv.u64(deadline),
  ]);
  const intent = swapIntent(user, sell, buy, spec, VENUE_NAMES.soroswap);
  intent.calls = [{ contract: router, fn: "swap_exact_tokens_for_tokens" }];
  return { tx, intent };
});

registerBuilder("swap_aquarius", async (user, spec) => {
  const sell = await resolveAsset(String(spec.sell));
  const buy = await resolveAsset(String(spec.buy));
  const router = env.network.contracts.aquariusRouter!;
  const chain = xdr.ScVal.fromXDR(String(spec.chainXdr), "base64");
  const acct = await requireAccount(user);
  const tx = await invoke(acct, router, "swap_chained", [sv.addr(user), chain, sv.addr(sell.contract), sv.u128(String(spec.amountIn)), sv.u128(String(spec.minOut))]);
  const intent = swapIntent(user, sell, buy, spec, VENUE_NAMES.aquarius);
  intent.calls = [{ contract: router, fn: "swap_chained" }];
  return { tx, intent };
});

