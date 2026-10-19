// Moments v2 as the indexer recorded them (docs/DESIGN-stellar-contracts-v2.md §20.5, lite-indexer/v2_events.ts): the
// feed, a Moment's page by its NFT address, the editions and coins an account holds per Moment, and the Moments a
// creator published. The shapes and conventions are v1's (moments.ts, DESIGN-stellar-parity §6.9) where they apply:
// - Rows come from lite.moments (generation 2) with what the indexer adds up beside them (moment_collects,
//   moment_editions, moment_positions, moment_withdrawals and the collect events' own split in v2_events): no RPC call.
//   A Moment's live state, its expiry clocks and an account's vesting stay moments_v2.ts's reads (status, vesting).
// - Only the deployment's main Moments stack is served: a former v2 deployment's rows stay in the table, and
//   testnet-qa's failing stack is never in the app's feeds (F5). The feed lists `listed` Moments (DyorHQ's metadata
//   with an image); a Moment's page needs DyorHQ's metadata, as v1's does.
// - The feed and a Moment's page are viewer routes (§6.0), an account's editions too (`?address=` in the public view);
//   a creator's Moments are DyorHQ's history (session). In the public view what the account paid is null, as v1's
//   `spent` is.
// - The name and ticker are the NFT's (on chain); the title, description, place, date and media come from the
//   metadata, as v1's feed gives them. The coin and its pool are named once the Moment graduated: the coin's address is
//   fixed at publish, but the contract exists only from graduation.
// - A Moment's coin is a token like any other where the app names one (§6.6): Markets answer its page and its price
//   from its Soroswap pool (momentCoinMarket, momentCoinHistory); search, an account's balances and the asset lookup
//   name it from moment_coins.ts.
import type { MarketDetail, MarketRow, MomentDetailV2, MomentHoldingV2, MomentRowV2, MyMomentsV2, Period, PriceHistory, View } from "./contract.ts";
import { num, sql } from "./db.ts";
import { env } from "./env.ts";
import { bad, notFound } from "./http.ts";
import { type MomentViewer, takenText } from "./moments.ts";
import { durationsOf, type MomentsV2Durations, momentsV2Id, type MomentV2State, pinnedDurations, SUPPLY } from "./moments_v2.ts";
import { assetById, AssetInfo, NetworkConfig, PriceRef } from "./networks.ts";
import { referencePrices, RefPrice, usdOf } from "./refprices.ts";
import { besides } from "./moment_coins.ts";
import { isContractId, view } from "./stellar.ts";
import { imitates, symbolLooksReserved } from "./symbols.ts";

type Row = Record<string, any>;
type Prices = Record<PriceRef, RefPrice>;

/** The most rows one page of the feed takes. */
export const FEED_LIMIT_MAX = 100;

const known = (v: unknown): boolean => v !== null && v !== undefined;
const iso = (v: unknown): string => new Date(v as string).toISOString();
const isoOrNull = (v: unknown): string | null => (known(v) ? iso(v) : null);
const big = (v: unknown): bigint => BigInt(num(v).split(".")[0]);
/** A USD amount: to the cent. */
const usdAmount = (v: number): number => Math.round(v * 100) / 100 || 0;
/** A change as Markets write one (`Fraction`): six decimals. */
const fraction = (v: number): number => Math.round(v * 1e6) / 1e6 || 0;

const STATES: MomentV2State[] = ["collecting", "graduation_pending", "graduated", "expired"];

function stateOf(v: unknown): MomentV2State {
  return STATES.includes(v as MomentV2State) ? v as MomentV2State : "collecting";
}

/** `units` of `asset` in USD, to the cent; null without a price. */
function usdOfUnits(units: string, asset: AssetInfo | undefined, prices: Prices): number | null {
  const usd = usdOf(asset, prices);
  if (usd === null || !asset) return null;
  return usdAmount((Number(units) / 10 ** asset.decimals) * usd);
}

// ------------------------------------------------------------------------------------------------ rows

/** The Moment's terms' durations, as its publish event bound them; the deployment's pinned ones for a row without
 *  them (every v2 Moment binds the deployment's durations, so they are the same). */
export function durationsOfRow(r: Row, net: NetworkConfig): MomentsV2Durations {
  if (r.durations && typeof r.durations === "object") {
    try {
      return durationsOf(r.durations);
    } catch {
      // A key the publish event didn't carry: the pinned set below.
    }
  }
  return pinnedDurations(net);
}

/** How far a Moment got to its threshold, from 0 to 1, as moments_v2.ts progressOf reads it live: 1 once it completed
 *  (graduated, pending graduation, or expired after completing); while it collects its reserve over the threshold;
 *  once it expired without completing, the reserve its expiry split between the creator and the treasury. */
export function progressOfRow(r: Row): number {
  const threshold = big(r.threshold);
  if (threshold <= 0n) return 0;
  const state = stateOf(r.state);
  if (known(r.completed_at) || state === "graduated" || state === "graduation_pending") return 1;
  const reached = state === "expired" ? big(r.expiry_creator_share) + big(r.expiry_treasury_share) : big(r.reserve);
  const below = reached < threshold ? reached : threshold - 1n;
  return Number((below * 1_000_000n) / threshold) / 1_000_000;
}

/** A photo or a video, as recorded (from DyorHQ's metadata); null without it. */
function mediaTypeOf(r: Row): "image" | "video" | null {
  return r.media_type === "image" || r.media_type === "video" ? r.media_type : null;
}

/** A lite.moments row of generation 2 as the API's MomentRowV2; a graduated Moment whose pool the indexer has read
 *  also gives its coin's FDV (`fdvUsd`: the whole supply at the pool's latest price, in USD). */
export function momentRowV2Of(r: Row, prices: Prices, now: number, net: NetworkConfig = env.network): MomentRowV2 {
  const quote = assetById(net, String(r.quote));
  const state = stateOf(r.state);
  const graduated = state === "graduated";
  const price = num(r.price);
  const usdcUsd = usdOf(quote, prices);
  const fdv = graduated && known(r.pool_price)
    ? { fdvUsd: usdcUsd === null ? null : usdAmount(Number(num(r.pool_price)) * (Number(SUPPLY) / 1e7) * usdcUsd) }
    : {};
  return {
    generation: 2,
    nft: String(r.nft),
    number: known(r.number) ? Number(r.number) : null,
    creator: String(r.creator),
    uri: String(r.uri ?? ""),
    name: String(r.name ?? ""),
    symbol: String(r.symbol ?? ""),
    title: r.title ?? null,
    description: r.description ?? null,
    place: r.place ?? null,
    takenOn: takenText(r.taken_at, r.taken_on),
    mediaUrl: r.media_url ?? null,
    mediaType: mediaTypeOf(r),
    posterUrl: r.poster_url ?? null,
    price,
    quote: String(r.quote),
    quoteCode: quote?.code ?? "USDC",
    priceUsd: usdOfUnits(price, quote, prices),
    threshold: num(r.threshold),
    totalGross: num(r.total_gross),
    reserve: num(r.reserve),
    progress: progressOfRow(r),
    minted: Number(r.minted ?? 0),
    collects: Number(r.collects ?? 0),
    collectors: Number(r.collectors ?? 0),
    creatorAllocBps: Number(r.creator_alloc_bps ?? 0),
    platformBps: known(r.platform_bps) ? Number(r.platform_bps) : null,
    royaltyBps: known(r.royalty_bps) ? Number(r.royalty_bps) : null,
    deadline: iso(r.deadline),
    state,
    open: state === "collecting" && new Date(r.deadline).getTime() > now,
    coin: graduated && known(r.coin) ? String(r.coin) : null,
    pool: graduated && known(r.pool) ? String(r.pool) : null,
    durations: durationsOfRow(r, net),
    publishedAt: iso(r.created_at),
    completedAt: isoOrNull(r.completed_at),
    graduatedAt: isoOrNull(r.graduated_at),
    expiredAt: isoOrNull(r.expired_at),
    ...fdv,
  };
}

// ------------------------------------------------------------------------------------------------ arguments

export type MomentFilterV2 = "all" | "collecting" | "closed";

/** ?cursor= of the feed: a nextCursor it answered ("page-N"); page 1 without one. */
export function feedPage(cursor: string | null): number {
  if (!cursor) return 1;
  const page = Number(/^page-([1-9][0-9]{0,5})$/.exec(cursor)?.[1] ?? NaN);
  if (!Number.isInteger(page)) throw bad("bad_arg", "cursor is a nextCursor this route answered.");
  return page;
}

function nftArg(v: string): string {
  if (!isContractId(v)) throw notFound("Moment");
  return v;
}

// ------------------------------------------------------------------------------------------------ reads

/** The main stack's v2 Moments (`m`), as every read here serves them. */
function ofTheStack(contract: string) {
  return sql()`m.generation = 2 and m.contract = ${contract}`;
}

/** GET /v1/moments/v2: listed v2 Moments, newest first, a page at a time. `collecting` holds the Moments still taking
 *  collects before their deadline; `closed` every other one (window closed, graduating, graduated, expired). */
export async function feedV2(
  filter: MomentFilterV2,
  limit: number,
  page: number,
  now: number = Date.now(),
  net: NetworkConfig = env.network,
): Promise<{ moments: MomentRowV2[]; nextCursor: string | null }> {
  const contract = momentsV2Id(net);
  const at = new Date(now);
  const collecting = sql()`coalesce(m.state, 'collecting') = 'collecting' and m.deadline > ${at}`;
  const where = filter === "collecting" ? sql()`and ${collecting}` : filter === "closed" ? sql()`and not (${collecting})` : sql()``;
  const [rows, prices] = await Promise.all([
    sql()`
      select m.* from lite.moments m
       where ${ofTheStack(contract)} and m.listed and m.title is not null ${where}
       order by m.created_at desc, m.nft desc
       limit ${limit + 1} offset ${(page - 1) * limit}`,
    referencePrices(now, net),
  ]);
  return {
    moments: rows.slice(0, limit).map((r) => momentRowV2Of(r, prices, now, net)),
    nextCursor: rows.length > limit ? `page-${page + 1}` : null,
  };
}

/** What each Moment of `rows` has earned its creator, by NFT address (base units of USDC): the creator's share of every
 *  collect, as each collect event split it, and of an expired Moment's reserve. */
async function earnedBy(rows: Row[], contract: string): Promise<Map<string, bigint>> {
  const nfts = rows.map((r) => String(r.nft));
  const out = new Map<string, bigint>(rows.map((r) => [String(r.nft), big(r.expiry_creator_share)]));
  if (nfts.length === 0) return out;
  const split = await sql()`
    select subject as nft, coalesce(sum((data ->> 'creator_in')::numeric), 0) as earned from lite.v2_events
     where contract = ${contract} and kind = 'collect' and subject = any(${nfts}::text[])
     group by subject`;
  for (const s of split) out.set(String(s.nft), (out.get(String(s.nft)) ?? 0n) + big(s.earned));
  return out;
}

/** GET /v1/moments/v2/:nft: the Moment, its newest 50 collects, who collected most, what its creator has earned and,
 *  for the viewer's account, the editions it holds, the coins it was promised and has claimed, and (owner view) what it
 *  paid. 404 for an address that is no v2 Moment of the main stack, and for one published without DyorHQ's
 *  metadata. */
export async function momentDetailV2(nft: string, v: MomentViewer, now: number = Date.now(), net: NetworkConfig = env.network): Promise<MomentDetailV2> {
  const contract = momentsV2Id(net);
  const id = nftArg(nft);
  const rows = await sql()`select m.* from lite.moments m where m.nft = ${id} and ${ofTheStack(contract)}`;
  if (rows.length === 0 || !known(rows[0].title)) throw notFound("Moment");
  const r = rows[0];
  const [collects, largest, earned, prices, you] = await Promise.all([
    sql()`select collector, quantity, first_token_id, ts from lite.moment_collects where nft = ${id} order by ts desc, event_id desc limit 50`,
    sql()`
      select collector, sum(quantity)::int as editions from lite.moment_collects where nft = ${id}
       group by collector order by editions desc, min(ts) asc limit 1`,
    earnedBy([r], contract),
    referencePrices(now, net),
    yours(id, v),
  ]);
  return {
    moment: momentRowV2Of(r, prices, now, net),
    collectors: collects.map((c) => ({ collector: String(c.collector), quantity: Number(c.quantity), firstTokenId: Number(c.first_token_id), ts: iso(c.ts) })),
    collectorsSummary: {
      count: Number(r.collectors ?? 0),
      largest: largest.length ? { address: String(largest[0].collector), editions: Number(largest[0].editions) } : null,
    },
    you,
    creatorEarned: (earned.get(id) ?? 0n).toString(),
    view: v.scope,
  };
}

/** The viewer's part in the Moment `nft`: the editions it holds, the coins it was promised as a collector and claimed,
 *  and in the owner view what it paid (null in the public view); null with no account named. */
async function yours(nft: string, v: MomentViewer): Promise<MomentDetailV2["you"]> {
  if (v.address === null) return null;
  const [held, position] = await Promise.all([
    sql()`select token_id from lite.moment_editions where contract = ${nft} and owner = ${v.address} order by token_id`,
    sql()`select entitlement, collector_claimed, gross from lite.moment_positions where nft = ${nft} and account = ${v.address}`,
  ]);
  const p = position[0];
  return {
    editions: held.map((e) => Number(e.token_id)),
    entitlement: num(p?.entitlement),
    claimed: num(p?.collector_claimed),
    spent: v.scope === "owner" ? num(p?.gross) : null,
  };
}

/** The v2 Moments `address` holds editions of or was promised coins in, newest first: per Moment, the editions it
 *  holds, its entitlement as a collector and what it has claimed, and (owner view) what it paid. Only Moments with
 *  DyorHQ's metadata, as the feed and a Moment's page: one published without it has no page. */
export async function ownedV2(address: string, scope: View, now: number = Date.now(), net: NetworkConfig = env.network): Promise<MomentHoldingV2[]> {
  const contract = momentsV2Id(net);
  const [editions, positions] = await Promise.all([
    sql()`
      select e.contract as nft, e.token_id from lite.moment_editions e join lite.moments m on m.nft = e.contract
       where e.owner = ${address} and m.title is not null and ${ofTheStack(contract)}
       order by e.token_id
       limit 2000`,
    sql()`
      select p.nft, p.entitlement, p.collector_claimed, p.gross from lite.moment_positions p join lite.moments m on m.nft = p.nft
       where p.account = ${address} and p.entitlement > 0 and m.title is not null and ${ofTheStack(contract)}`,
  ]);
  const held = new Map<string, number[]>();
  for (const e of editions) held.set(String(e.nft), [...(held.get(String(e.nft)) ?? []), Number(e.token_id)]);
  const promised = new Map(positions.map((p) => [String(p.nft), p]));
  const nfts = [...new Set([...held.keys(), ...promised.keys()])];
  if (nfts.length === 0) return [];
  const [rows, prices] = await Promise.all([
    sql()`select m.* from lite.moments m where m.nft = any(${nfts}::text[]) and m.title is not null and ${ofTheStack(contract)} order by m.created_at desc, m.nft desc limit 200`,
    referencePrices(now, net),
  ]);
  return rows.map((r) => {
    const p = promised.get(String(r.nft));
    return {
      moment: momentRowV2Of(r, prices, now, net),
      editions: held.get(String(r.nft)) ?? [],
      entitlement: num(p?.entitlement),
      claimed: num(p?.collector_claimed),
      spent: scope === "owner" ? num(p?.gross) : null,
    };
  });
}

/** Adds `amount` to `map[key]`, keeping base units as decimal strings. */
function addTo(map: Record<string, string>, key: string, amount: bigint): void {
  map[key] = (BigInt(map[key] ?? "0") + amount).toString();
}

/** GET /v1/moments/v2/mine: the v2 Moments `user` published, each with what it has earned them (proceeds: their share
 *  of every collect, and of an expired Moment's reserve) and what they withdrew; the Moments they hold editions of or
 *  coins in; and the totals: editions held, the Moments they are from, what the user paid collecting and earned
 *  publishing, per quote. */
export async function mineV2(user: string, now: number = Date.now(), net: NetworkConfig = env.network): Promise<MyMomentsV2> {
  const contract = momentsV2Id(net);
  const [createdRows, collected, prices] = await Promise.all([
    sql()`
      select m.* from lite.moments m
       where m.creator = ${user} and m.title is not null and ${ofTheStack(contract)}
       order by m.created_at desc, m.nft desc limit 200`,
    ownedV2(user, "owner", now, net),
    referencePrices(now, net),
  ]);
  const nfts = createdRows.map((r) => String(r.nft));
  const [earned, withdrawals] = await Promise.all([
    earnedBy(createdRows, contract),
    nfts.length
      ? sql()`
          select nft, coalesce(sum(amount), 0) as withdrawn from lite.moment_withdrawals
           where role = 'creator' and nft = any(${nfts}::text[]) group by nft`
      : Promise.resolve([] as Row[]),
  ]);
  const withdrawn = new Map(withdrawals.map((w) => [String(w.nft), num(w.withdrawn)]));
  const quoteId = (quote: string) => assetById(net, quote)?.id ?? quote;

  const earnedByQuote: Record<string, string> = {};
  const created = createdRows.map((r) => {
    const row = momentRowV2Of(r, prices, now, net);
    const proceeds = earned.get(row.nft) ?? 0n;
    if (proceeds > 0n) addTo(earnedByQuote, quoteId(row.quote), proceeds);
    return {
      ...row,
      proceeds: proceeds.toString(),
      proceedsUsd: usdOfUnits(proceeds.toString(), assetById(net, row.quote), prices),
      withdrawn: withdrawn.get(row.nft) ?? "0",
    };
  });
  const spentByQuote: Record<string, string> = {};
  for (const c of collected) if (BigInt(c.spent ?? "0") > 0n) addTo(spentByQuote, quoteId(c.moment.quote), BigInt(c.spent!));
  return {
    created,
    collected,
    totals: {
      editions: collected.reduce((n, c) => n + c.editions.length, 0),
      moments: collected.filter((c) => c.editions.length > 0).length,
      spentByQuote,
      earnedByQuote,
    },
  };
}

// ------------------------------------------------------------------------------------------------ the coin's market

/** A day, in milliseconds: a coin graduated less than a day ago is new (it has no 24h change yet). */
const DAY = 86_400_000;
/** How long a pool's reserves and the coin's supply, read live, are kept. */
export const POOL_TTL_MS = 30_000;

/** A graduated Moment's pool as it stands: USDC per coin (human units, as a decimal string) and the coins in circulation
 *  (base units); null when the pool can't be read. */
export interface CoinPool {
  usdcPerCoin: string;
  supply: bigint | null;
}

/** The coin's price at an earlier time, as the indexer recorded it from its pool: USDC a coin, and USDC's reference
 *  price in USD then. */
export interface CoinPriceThen {
  usdcPerCoin: number;
  usdcUsd: number;
}

/** The Moment `nft`'s coin's price at `at` (its 24h change, momentCoinMarket): the last the indexer recorded from its
 *  pool by then (lite.moment_pool_prices, migration 20261018000014), with USDC's reference price then (`ref`); null when
 *  none was recorded by then, either price is unknown, or the prices can't be read (before the migration). */
export async function coinPriceAt(nft: string, ref: PriceRef, at: Date): Promise<CoinPriceThen | null> {
  try {
    const [p] = await sql()`
      select p.price, lite.ref_usd_at(${ref}, ${at}::timestamptz) as quote_usd from lite.moment_pool_prices p
       where p.nft = ${nft} and p.ts <= ${at} order by p.ts desc, p.event_id desc limit 1`;
    if (!p || !known(p.price) || !known(p.quote_usd)) return null;
    return { usdcPerCoin: Number(num(p.price)), usdcUsd: Number(num(p.quote_usd)) };
  } catch (err) {
    console.warn("moment coin: the pool's recorded price couldn't be read", String((err as Error)?.message ?? err).slice(0, 200));
    return null;
  }
}

const SCALE = 10n ** 18n;

/** a / b as a decimal string of up to 18 decimals, rounded down: a price from two reserves of 7-decimal assets. */
export function ratioText(a: bigint, b: bigint): string {
  const v = (a * SCALE) / b;
  const frac = (v % SCALE).toString().padStart(18, "0").replace(/0+$/, "");
  return `${v / SCALE}${frac ? `.${frac}` : ""}`;
}

/** A USD price as Markets write one: six significant digits. */
const usdPrice = (v: number): number => Number(v.toPrecision(6));

const pools = new Map<string, { at: number; pool: CoinPool | null }>();

/** Forgets the pools read so far (tests). */
export function forgetCoinPools(): void {
  pools.clear();
}

/** The pool `pool` of the coin `coin`, read live (its reserves, and which of its two tokens is the coin) with the coin's
 *  supply, kept POOL_TTL_MS; null, also kept, when the pool can't be read or is empty. A supply that can't be read is
 *  null on its own: the price still stands. */
export async function coinPool(pool: string, coin: string, now: number = Date.now(), read: typeof view = view): Promise<CoinPool | null> {
  const hit = pools.get(pool);
  if (hit && now - hit.at < POOL_TTL_MS && now >= hit.at) return hit.pool;
  let out: CoinPool | null = null;
  try {
    const [reserves, token0, supply] = await Promise.all([
      read(pool, "get_reserves"),
      read(pool, "token_0"),
      read(coin, "total_supply").catch(() => null),
    ]);
    const coinFirst = String(token0) === coin;
    const coins = BigInt(reserves[coinFirst ? 0 : 1]);
    const usdc = BigInt(reserves[coinFirst ? 1 : 0]);
    out = coins > 0n && usdc > 0n ? { usdcPerCoin: ratioText(usdc, coins), supply: supply === null || supply === undefined ? null : BigInt(supply) } : null;
  } catch (err) {
    console.warn("moment coin: the pool couldn't be read", String((err as Error)?.message ?? err).slice(0, 200));
  }
  if (pools.size >= 500) pools.clear();
  pools.set(pool, { at: now, pool: out });
  return out;
}

/** The poster (the photo, or the video's poster) a Moment's coin shows as its logo, in its market row and the asset
 *  search (routes/assets.ts); null without one. */
export function coinImage(r: Row): string | null {
  if (known(r.poster_url)) return String(r.poster_url);
  return r.media_type === "image" && known(r.media_url) ? String(r.media_url) : null;
}

/** A v2 Moment's coin as exactly a MarketRow (§6.6): named by the Moment's ticker and name, its art for a logo, a
 *  DyorHQ Moment's coin (`badges` ["moment"]), priced from its pool (`pool`, read live) in USDC and so in USD once the
 *  Moment graduated; before that, or with its pool unread, it has no market (`priceSource` none). A ticker that reads
 *  as a reserved one (symbols.ts) is not verified and carries the lookAlike badge with the ticker it reads as
 *  (`imitates`), as a launch's does (launchpad.ts): the contract takes any ticker. With USDC's reference price unknown,
 *  the pool's price stands in USDC with no USD price, and the row is stale, as a launch's is when its quote's price is.
 *  New for a day after graduation, with no 24h change; after that its 24h change is in USD against the price the
 *  indexer recorded a day before (`dayAgo`, coinPriceAt), as a launch's is. No 24h volume. */
export function momentCoinRowOf(r: Row, pool: CoinPool | null, prices: Prices, now: number, net: NetworkConfig = env.network,
                                dayAgo: CoinPriceThen | null = null): MarketRow {
  const usdc = assetById(net, String(r.quote));
  const usdcUsd = usdOf(usdc, prices);
  const graduated = stateOf(r.state) === "graduated";
  const priced = graduated && pool !== null;
  const priceUsd = priced && usdcUsd !== null ? usdPrice(Number(pool!.usdcPerCoin) * usdcUsd) : null;
  const graduatedAt = known(r.graduated_at) ? new Date(r.graduated_at).getTime() : null;
  const lookAlike = symbolLooksReserved(String(r.symbol ?? ""), net);
  const isNew = graduatedAt !== null && now - graduatedAt < DAY;
  const then = dayAgo === null ? 0 : dayAgo.usdcPerCoin * dayAgo.usdcUsd;
  const change24h = !isNew && priced && usdcUsd !== null && then > 0 ? fraction((Number(pool!.usdcPerCoin) * usdcUsd) / then - 1) : null;
  return {
    id: String(r.coin),
    kind: "moment",
    contract: String(r.coin),
    classic: null,
    code: String(r.symbol ?? ""),
    name: String(r.name ?? ""),
    decimals: 7,
    logo: null,
    image: coinImage(r),
    verified: !lookAlike,
    badges: lookAlike ? ["moment", "lookAlike"] : ["moment"],
    ...imitates(String(r.symbol ?? ""), lookAlike, net),
    note: null,
    priceUsd,
    change24h,
    isNew,
    volume24hUsd: null,
    marketCapUsd: priceUsd !== null && pool!.supply !== null ? usdAmount((Number(pool!.supply) / 1e7) * priceUsd) : null,
    priceSource: priced ? { kind: "pool", quote: usdc?.code ?? "USDC", quotePrice: pool!.usdcPerCoin, at: new Date(now).toISOString() } : { kind: "none", at: null },
    stale: priced && (usdcUsd === null || prices[usdc!.priceRef!].stale === true),
    launch: null,
  };
}

/** The main stack's v2 Moment whose coin is `coin`, or null: its coin's address is fixed at publish, so a Moment that
 *  hasn't graduated names it too. Null too when the database can't say: the id is then unknown, as a launch the
 *  launch rows can't list is. */
async function momentOfCoin(coin: string, net: NetworkConfig): Promise<Row | null> {
  if (!isContractId(coin) || !net.deploymentV2 || !net.contracts.momentsV2) return null;
  const contract = momentsV2Id(net);
  const rows = await besides("the coin's Moment", () => sql()`select m.* from lite.moments m where m.coin = ${coin} and ${ofTheStack(contract)} limit 1`);
  return rows[0] ?? null;
}

/** GET /v1/markets/:id for a v2 Moment's coin: its row, its About (a Soroban token of 7 decimals) and its Moment; null
 *  for any other id, which Markets answer themselves. A coin graduated more than a day ago is priced a day ago too, for
 *  its 24h change. */
export async function momentCoinMarket(coin: string, net: NetworkConfig = env.network, now: number = Date.now()): Promise<MarketDetail | null> {
  const r = await momentOfCoin(coin, net);
  if (!r) return null;
  const graduated = stateOf(r.state) === "graduated" && known(r.pool);
  const ref = assetById(net, String(r.quote))?.priceRef;
  const dayOld = graduated && ref !== undefined && known(r.graduated_at) && new Date(r.graduated_at).getTime() <= now - DAY;
  const [pool, prices, dayAgo] = await Promise.all([
    graduated ? coinPool(String(r.pool), coin, now) : Promise.resolve(null),
    referencePrices(now, net),
    dayOld ? coinPriceAt(String(r.nft), ref!, new Date(now - DAY)) : Promise.resolve(null),
  ]);
  return {
    row: momentCoinRowOf(r, pool, prices, now, net, dayAgo),
    about: { contract: coin, classic: null, issuer: null, decimals: 7, homeDomain: null },
    moment: momentRowV2Of(r, prices, now, net),
  };
}

/** How far back each range reaches (§6.6); `all` from graduation. */
const RANGE_MS: Record<Period, number | null> = { day: DAY, week: 7 * DAY, month: 30 * DAY, all: null };

/** A range's prices the indexer recorded, at most this many one by one; past that, one a bucket. */
export const COIN_POINTS_MAX = 300;

/** The coin's prices the indexer recorded from its pool over `range` (lite.moment_pool_prices, migration
 *  20261018000014), in USD, oldest first: every recorded price from the later of the range's start and the graduation,
 *  each at its time (a ledger's last), when there are at most COIN_POINTS_MAX of them, else per bucket of `intervalS` the last price by the
 *  bucket's end, carried forward, as launchHistory gives a launch's; each times USDC's reference price then (a price
 *  either is unknown for is left out). A range that starts after the graduation starts with the price it carries in.
 *  `complete` once the pool was read from its graduation. Null when the prices can't be read (before the migration). */
export async function indexedCoinPoints(r: Row, range: Period, intervalS: number, now: number, net: NetworkConfig = env.network): Promise<{ points: PriceHistory["points"]; complete: boolean } | null> {
  const ref = assetById(net, String(r.quote))?.priceRef;
  if (!ref || !known(r.graduated_at)) return { points: [], complete: false };
  const nft = String(r.nft);
  const graduated = new Date(r.graduated_at);
  const reach = RANGE_MS[range];
  const start = reach === null || now - reach < graduated.getTime() ? graduated : new Date(now - reach);
  const until = new Date(now);
  const usd = (rows: readonly Row[], at: string) =>
    rows.flatMap((p) => (known(p.price) && known(p.quote_usd) ? [{ t: iso(p[at]), usd: usdPrice(Number(num(p.price)) * Number(num(p.quote_usd))) }] : []));
  try {
    const [recorded, carried, first] = await Promise.all([
      // The last of a ledger's events: a graduation's deposit and sync, or a trade's sync, are one price at one time.
      sql()`
        select distinct on (p.ts) p.ts, p.price, lite.ref_usd_at(${ref}, p.ts) as quote_usd from lite.moment_pool_prices p
         where p.nft = ${nft} and p.ts >= ${start} and p.ts <= ${until}
         order by p.ts, p.event_id desc limit ${COIN_POINTS_MAX + 1}`,
      start > graduated
        ? sql()`
            select ${start}::timestamptz as ts, p.price, lite.ref_usd_at(${ref}, ${start}::timestamptz) as quote_usd from lite.moment_pool_prices p
             where p.nft = ${nft} and p.ts < ${start} order by p.ts desc, p.event_id desc limit 1`
        : Promise.resolve([]),
      sql()`select min(ts) as first from lite.moment_pool_prices where nft = ${nft}`,
    ]);
    const complete = known(first[0]?.first) && new Date(first[0].first).getTime() <= graduated.getTime();
    if (recorded.length <= COIN_POINTS_MAX) return { points: [...usd(carried, "ts"), ...usd(recorded, "ts")], complete };
    const width = `${intervalS} seconds`;
    const buckets = await sql()`
      select b.bucket,
             (select p.price from lite.moment_pool_prices p
               where p.nft = ${nft} and p.ts <= least(b.bucket + ${width}::interval, ${until}::timestamptz)
               order by p.ts desc, p.event_id desc limit 1) as price,
             lite.ref_usd_at(${ref}, b.bucket) as quote_usd
        from generate_series(date_bin(${width}::interval, ${start}::timestamptz, timestamptz 'epoch'), ${until}::timestamptz, ${width}::interval) as b(bucket)
       order by b.bucket`;
    return { points: usd(buckets, "bucket"), complete };
  } catch (err) {
    console.warn("moment coin: the pool's recorded prices couldn't be read", String((err as Error)?.message ?? err).slice(0, 200));
    return null;
  }
}

/** The price points a Moment's coin has (USD, oldest first): those the indexer recorded from its pool (`indexed`), else
 *  its pool's opening price at graduation, when that falls in the range (the USDC and coins the graduation seeded it
 *  with); then its price now, read live, after the last of them. */
export function momentCoinPoints(r: Row, pool: CoinPool | null, usdcUsd: number | null, range: Period, now: number, indexed: PriceHistory["points"] = []): PriceHistory["points"] {
  if (stateOf(r.state) !== "graduated") return [];
  const points: PriceHistory["points"] = [...indexed];
  const reach = RANGE_MS[range];
  const at = known(r.graduated_at) ? new Date(r.graduated_at).getTime() : null;
  const seeded = big(r.usdc_used) > 0n && big(r.pool_coins) > 0n;
  if (!points.length && usdcUsd !== null && at !== null && seeded && (reach === null || at >= now - reach) && at < now) {
    points.push({ t: new Date(at).toISOString(), usd: usdPrice(Number(ratioText(big(r.usdc_used), big(r.pool_coins))) * usdcUsd) });
  }
  const last = points.length ? new Date(points[points.length - 1].t).getTime() : null;
  if (pool && usdcUsd !== null && (last === null || last < now)) points.push({ t: new Date(now).toISOString(), usd: usdPrice(Number(pool.usdcPerCoin) * usdcUsd) });
  return points;
}

/** GET /v1/markets/:id/history for a v2 Moment's coin (momentCoinPoints over indexedCoinPoints); null for any other id.
 *  Complete once its pool was read from its graduation. */
export async function momentCoinHistory(coin: string, range: Period, intervalS: number, net: NetworkConfig = env.network, now: number = Date.now()): Promise<PriceHistory | null> {
  const r = await momentOfCoin(coin, net);
  if (!r) return null;
  const graduated = stateOf(r.state) === "graduated" && known(r.pool);
  const [pool, prices, indexed] = await Promise.all([
    graduated ? coinPool(String(r.pool), coin, now) : Promise.resolve(null),
    referencePrices(now, net),
    graduated ? indexedCoinPoints(r, range, intervalS, now, net) : Promise.resolve(null),
  ]);
  const usdcUsd = usdOf(assetById(net, String(r.quote)), prices);
  return { id: coin, range, intervalS, source: "pool", complete: indexed?.complete ?? false, points: momentCoinPoints(r, pool, usdcUsd, range, now, indexed?.points ?? []) };
}
