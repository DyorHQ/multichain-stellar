// Holdings (docs/DESIGN-stellar-parity.md §6.5): everything an account holds, valued at today's prices, for Home's
// balance card, My Holdings, the allocation ring and Portfolio's assets. A viewer route (§6.0): the owner's view with a
// token, the public view of ?address= without one.
// - spot: XLM and every trustline (liquidity-pool shares aside), the registry's assets as themselves and any other as
//   an unverified classic asset, named from the asset directory (directory.ts) and priced only in the registry.
// - earn: the account's Blend positions (earn.ts).
// - launch: the DyorHQ launch tokens it holds, counted here only. For the owner, the indexed balance
//   (lite.token_balances, and every launch it traded) is confirmed by a live balance(), at most 50 at once; when that
//   read fails, the indexed one stands, marked stale. The public view reads the indexed balances only: no RPC call for
//   an unauthenticated caller. Each is valued at its launch's price (launchpad.ts), and says whether its ticker reads as
//   a reserved one (`lookAlike`, with the ticker it reads as: `imitates`), as its launch's row does: a launch token
//   moves without a trustline, so anyone can send one to any account.
// - moments: the v2 Moments it has a stake in (editions, the coin in the account, coins owed as a collector or as the
//   creator), each worth its coins (held and owed) at its pool's price once graduated, as Monad counts a Moment's coins;
//   nothing before (no market yet). A Moment published without DyorHQ's metadata isn't one: it has no page. For the
//   owner, a Moment's coin in the account and the coins owed are read live together, at one ledger, as Monad reads them
//   in one multicall (a claim moves coins from one to the other); the public view reads both indexed
//   (lite.moment_coin_balances, lite.moment_positions), and takes off the owed coins the claims whose coins the coin's
//   index holds before the Moments' index does (the coins minted to the account, lite.v2_events), so neither view
//   counts a claim twice. Each pool's price is read live and kept 30 s for every caller, the public view's too: one
//   read per graduated Moment, however many accounts hold its coin; its 24-hour change is against the price the indexer
//   recorded from the pool a day before, as its coin page's. Each says whether its coin's ticker reads as a reserved one
//   (`lookAlike`, with the ticker it reads as: `imitates`), as its coin's market row does: the Moments contract takes any
//   ticker. Then the retired v1 Moments' editions (moments.ts), which have no coin.
// Each part is read on its own: one that fails is "failed" in `parts`, its total null, and so is the account's total.
// Whether the account exists is never a guess: Horizon's answer (the spot part's) or, when Horizon couldn't read it,
// RPC's; when neither answers, the request fails (502) rather than say it doesn't.
// change24h is Σ value × c / (1 + c) over the priced holdings with a 24-hour change c: the USD the account's value moved
// by; pct is that over the value a day ago. It is complete when every part was read and every holding has both.
// The public view leaves DyorHQ's history null (Earn's record, a launch's cost basis and P&L), answers every account
// alike, member or not, and is kept 15 s per address.
import type postgres from "postgres";
import type { EarnPosition, Edition, Holdings, LaunchHolding, MomentHolding, MomentRowV2, SpotHolding, Usd, View } from "./contract.ts";
import { classicAssetInfo } from "./assets.ts";
import { num, sql } from "./db.ts";
import { directory } from "./directory.ts";
import { positions } from "./earn.ts";
import { env } from "./env.ts";
import { baseReserve, positionOf as xlmPositionOf } from "./fees.ts";
import { ApiError } from "./http.ts";
import { Fill, launchRowOf, positionOf, PriceContext, scaled, unitsText } from "./launchpad.ts";
import { owned } from "./moments.ts";
import { momentsV2Id, SUPPLY } from "./moments_v2.ts";
import { coinPriceAt, momentRowV2Of } from "./moments_v2_feed.ts";
import { AssetInfo, assetById, NetworkConfig, PriceRef } from "./networks.ts";
import { pricingOf, referencePrices, RefPrice, REFS, usdOf } from "./refprices.ts";
import { usd4 } from "./stats.ts";
import { ClassicAccount, classicBalances, Keypair, rpcServer, sv, view, viewAt, xdr } from "./stellar.ts";
import { imitates, symbolLooksReserved } from "./symbols.ts";

type Row = postgres.Row;

const DAY = 86_400_000;
/** Live balance() reads under way at once. */
export const LIVE_READS = 50;
/** The most launch tokens a holdings answer lists. */
const LAUNCH_MAX = 500;

const big = (v: unknown): bigint => BigInt(num(v).split(".")[0]);
const known = (v: unknown): boolean => v !== null && v !== undefined;
/** A USD amount: to the cent. */
const usdAmount = (v: number): number => Math.round(v * 100) / 100 || 0;
/** A change: 4 decimals. */
const fraction4 = (v: number): number => Math.round(v * 10_000) / 10_000 || 0;
/** A coin's 24-hour change: 6 decimals, as Markets give one. */
const fraction6 = (v: number): number => Math.round(v * 1e6) / 1e6 || 0;

// ------------------------------------------------------------------------------------------------ spot

/** A registry asset's row, priced through its reference. Blend's test USDC, the registry's unlisted asset, is a test
 *  asset (as the markets badge it). */
function registryRow(a: AssetInfo, balance: string, refs: Record<PriceRef, RefPrice>): SpotHolding {
  const p = a.priceRef ? refs[a.priceRef] : null;
  const priceUsd = p?.usd ?? null;
  return {
    id: a.id,
    kind: "registry",
    contract: a.contract,
    classic: a.classic,
    code: a.code,
    name: a.name,
    decimals: a.decimals,
    balance,
    enabled: true,
    verified: true,
    badges: a.listed === true ? [] : ["testAsset"],
    note: a.note ?? null,
    logo: a.logo ?? null,
    priceUsd,
    valueUsd: priceUsd === null ? null : usd4((Number(balance) / 10 ** a.decimals) * priceUsd),
    change24h: priceUsd === null ? null : p!.change24h,
  };
}

/** A trustline outside the registry: unverified, named as its issuer publishes it (or not at all), unpriced. */
function classicRow(asset: string, balance: string, name: string | null): SpotHolding {
  const info = classicAssetInfo(asset);
  return {
    id: info.id,
    kind: "classic",
    contract: info.contract,
    classic: info.classic,
    code: info.code,
    name,
    decimals: info.decimals,
    balance,
    enabled: true,
    verified: false,
    badges: ["unverified"],
    note: null,
    logo: null,
    priceUsd: null,
    valueUsd: null,
    change24h: null,
  };
}

/** XLM and the registry's other assets the account has enabled, in registry order, then every other trustline. */
async function spotRows(acct: ClassicAccount | null, refs: Record<PriceRef, RefPrice>, net: NetworkConfig): Promise<SpotHolding[]> {
  if (!acct) return [];
  const rows: SpotHolding[] = [];
  for (const a of net.assets) {
    const line = acct.balances.find((b) => b.asset === a.classic);
    if (line) rows.push(registryRow(a, line.balance, refs));
  }
  const others = acct.balances.filter((b) => b.asset !== "native" && !net.assets.some((a) => a.classic === b.asset));
  const names = await directory(others.map((b) => b.asset), net);
  for (const b of others) rows.push(classicRow(b.asset, b.balance, names.get(b.asset)?.name ?? null));
  return rows;
}

// ------------------------------------------------------------------------------------------------ launch tokens

/** `fn` over `items`, at most `limit` at once, in order. */
async function mapLimited<T, R>(items: T[], limit: number, fn: (item: T) => Promise<R>): Promise<R[]> {
  const out: R[] = new Array(items.length);
  let next = 0;
  const worker = async () => {
    while (next < items.length) {
      const i = next++;
      out[i] = await fn(items[i]);
    }
  };
  await Promise.all(Array.from({ length: Math.min(limit, items.length) }, worker));
  return out;
}

/** An account's curve trades and pool swaps in `tokens`, oldest first, by token (as launchpad.ts adds a position up). */
async function fillsOf(address: string, tokens: string[]): Promise<Map<string, Fill[]>> {
  const out = new Map<string, Fill[]>();
  if (tokens.length === 0) return out;
  const rows = await sql()`
    select token, side, quote_amount, token_amount from (
      select token, side, quote_amount, token_amount, ts, event_id from lite.launch_trades where trader = ${address} and token = any(${tokens}::text[])
      union all
      select token, side, quote_amount, token_amount, ts, event_id from lite.pool_swaps where trader = ${address} and token = any(${tokens}::text[])
    ) as f order by ts, event_id`;
  for (const f of rows) {
    const token = String(f.token);
    if (!out.has(token)) out.set(token, []);
    out.get(token)!.push({ side: f.side === "sell" ? "sell" : "buy", quote: big(f.quote_amount), tokens: big(f.token_amount) });
  }
  return out;
}

/** What launchpad.ts's figures need: the reference prices now and, for a launch older than a day with a price then,
 *  a day ago. */
async function priceContext(rows: Row[], refs: Record<PriceRef, RefPrice>, net: NetworkConfig, now: number): Promise<PriceContext> {
  const p: PriceContext = { net, now, refs, dayAgo: null };
  if (rows.some((r) => known(r.price_24h) && now - new Date(r.created_at).getTime() >= DAY)) {
    const found = await sql()`select ref, lite.ref_usd_at(ref, ${new Date(now - DAY)}) as usd from unnest(${REFS}::text[]) as ref`;
    const usd = (ref: PriceRef) => found.find((f) => f.ref === ref)?.usd;
    p.dayAgo = Object.fromEntries(REFS.map((ref) => [ref, known(usd(ref)) ? Number(usd(ref)) : null])) as Record<PriceRef, number | null>;
  }
  return p;
}

/** The launch tokens `address` holds: those indexed as held and, for the owner, those it traded (an index that trails
 *  its last trade still lists them), each with its indexed balance and its price a day ago. */
function heldLaunches(address: string, owner: boolean, now: number): Promise<Row[]> {
  const traded = owner
    ? sql()`union select token from lite.launch_trades where trader = ${address}
            union select token from lite.pool_swaps where trader = ${address}`
    : sql()``;
  return sql()`
    select l.*, coalesce(tb.balance, 0) as indexed_balance, lite.token_price_at(l.token, ${new Date(now - DAY)}) as price_24h
      from lite.launches l
      left join lite.token_balances tb on tb.token = l.token and tb.address = ${address}
     where l.token in (select token from lite.token_balances where address = ${address} and balance > 0 ${traded})
     order by l.created_at desc, l.token
     limit ${LAUNCH_MAX}` as unknown as Promise<Row[]>;
}

async function launchRows(address: string, owner: boolean, refs: Record<PriceRef, RefPrice>, net: NetworkConfig, now: number): Promise<LaunchHolding[]> {
  const rows = await heldLaunches(address, owner, now);
  const tokens = rows.map((r) => String(r.token));
  const [p, balances, fills] = await Promise.all([
    priceContext(rows, refs, net, now),
    owner
      ? mapLimited(rows, LIVE_READS, async (r) => {
        try {
          return { balance: BigInt(await view(String(r.token), "balance", [sv.addr(address)])), stale: false };
        } catch {
          return { balance: big(r.indexed_balance), stale: true };
        }
      })
      : rows.map((r) => ({ balance: big(r.indexed_balance), stale: false })),
    owner ? fillsOf(address, tokens) : null,
  ]);
  const out: LaunchHolding[] = [];
  rows.forEach((r, i) => {
    const { balance, stale } = balances[i];
    if (balance <= 0n) return;
    const launch = launchRowOf(r, p);
    const quote = assetById(net, launch.quote);
    const quoteUsd = quote?.priceRef ? refs[quote.priceRef].usd : null;
    const inUsd = (v: bigint) => (quoteUsd === null ? null : usdAmount(Number(unitsText(v, quote?.decimals)) * quoteUsd));
    const position = fills ? positionOf(fills.get(launch.token) ?? [], balance, scaled(launch.priceQuote)) : null;
    out.push({
      token: launch.token,
      symbol: launch.symbol,
      name: launch.name,
      image: launch.image ?? null,
      balance: balance.toString(),
      priceUsd: launch.priceUsd,
      valueUsd: quoteUsd === null ? null : usdAmount(Number(unitsText(balance)) * Number(launch.priceQuote) * quoteUsd),
      change24h: launch.isNew ? null : launch.change24h,
      phase: launch.phase,
      progress: launch.progress,
      lookAlike: launch.lookAlike,
      ...imitates(launch.symbol, launch.lookAlike, net),
      costBasisUsd: position ? inUsd(position.costBasis) : null,
      pnlUsd: position ? inUsd(position.pnl) : null,
      stale,
    });
  });
  return out;
}

// ------------------------------------------------------------------------------------------------ moments

/** How long a Moment pool's price is kept, for every caller: one pool serves every holder of its coin. */
export const POOL_PRICE_TTL_MS = 30_000;
const poolPrices = new Map<string, { at: number; usdcPerCoin: number | null }>();

/** Drops the pool prices kept (tests). */
export function forgetPoolPrices(): void {
  poolPrices.clear();
}

/** USDC per whole coin in a Soroswap pair of a Moment's coin and USDC, from its reserves (token_0's first): both have 7
 *  decimals, so it is the ratio of the base units. Null for a pair of anything else, or with an empty side. */
export function pairPrice(reserves: readonly [bigint, bigint], token0: string, coin: string, usdc: string): number | null {
  const [coins, quote] = token0 === coin ? reserves : token0 === usdc ? [reserves[1], reserves[0]] : [0n, 0n];
  return coins > 0n && quote > 0n ? Number(quote) / Number(coins) : null;
}

/** A graduated Moment's coin price in USDC, from its pool read live (get_reserves and token_0), kept 30 s per pool;
 *  null when the pool couldn't be read (not kept: the next answer tries again). */
async function poolPrice(pool: string, coin: string, usdc: string, now: number): Promise<number | null> {
  const hit = poolPrices.get(pool);
  if (hit && now - hit.at < POOL_PRICE_TTL_MS && now >= hit.at) return hit.usdcPerCoin;
  try {
    const [reserves, token0] = await Promise.all([view(pool, "get_reserves"), view(pool, "token_0")]);
    const usdcPerCoin = pairPrice([big(reserves[0]), big(reserves[1])], String(token0), coin, usdc);
    if (poolPrices.size >= 1_000) poolPrices.clear();
    poolPrices.set(pool, { at: now, usdcPerCoin });
    return usdcPerCoin;
  } catch (err) {
    console.warn("holdings: a Moment pool couldn't be read", String((err as Error)?.message ?? err).slice(0, 200));
    return null;
  }
}

/** A v2 Moment's edition as `moments.editions` lists it beside v1's: its display number for v1's Moment number, and its
 *  NFT for the contract that minted it. */
function editionV2(m: MomentRowV2, tokenId: number): Edition {
  return { tokenId, momentId: m.number ?? 0, title: m.title ?? m.name, mediaUrl: m.mediaUrl, posterUrl: m.posterUrl, mediaType: m.mediaType, contract: m.nft };
}

/** The coins `address` is owed in a Moment and hasn't claimed: as a collector, and as the creator of its own Moment (its
 *  allocation, a share of the coin's supply). None once it expired: its coin never exists. */
export function owedCoins(m: Pick<MomentRowV2, "state" | "creator" | "creatorAllocBps">, address: string, p: Row | undefined): bigint {
  if (m.state === "expired") return 0n;
  const collector = big(p?.entitlement ?? 0) - big(p?.collector_claimed ?? 0);
  const allocation = m.creator === address ? (SUPPLY * BigInt(m.creatorAllocBps)) / 10_000n : 0n;
  const creator = allocation - big(p?.creator_claimed ?? 0);
  return (collector > 0n ? collector : 0n) + (creator > 0n ? creator : 0n);
}

/** What `address` has in a Moment: the coin in the account, what owedCoins reads (lite.moment_positions' columns), and
 *  the coins of claims the indexed balance holds that the indexed position doesn't yet (0 when both were read live). */
type Stake = { balance: bigint; position: Row | undefined; claimsAhead: bigint; stale: boolean };

/** The coins of `address`'s claims in a Moment whose coins the coin's index holds and the Moments' index doesn't yet: the
 *  coins minted to the account (`minted`, by the coin's index) beyond what its position says it claimed. A vesting claim
 *  is the only mint to an account (moments-v2 is every coin's only minter, and its claims mint to the claimer). Each
 *  indexer run records the claims (main_events) before the coins' moves (watch), which can read later ledgers, so until
 *  the next run a claim's coins can be in the indexed balance and still owed by the indexed position. */
export function claimsAhead(minted: bigint, p: Row | undefined): bigint {
  const claimed = big(p?.collector_claimed ?? 0) + big(p?.creator_claimed ?? 0);
  return minted > claimed ? minted - claimed : 0n;
}

/** The owner's stake in a graduated Moment read live, every part at one ledger, as Monad reads them in one multicall:
 *  the coin in the account, its collector position and, for the Moment's creator, the allocation it claimed. A claim
 *  moves coins from owed to the account, so the two are only ever read together: an index that trails the claim would
 *  count its coins twice. Reads that straddle a ledger are made again, once; null when a read fails or they never meet. */
async function liveStake(contract: string, m: MomentRowV2 & { coin: string }, address: string): Promise<Omit<Stake, "claimsAhead" | "stale"> | null> {
  const account = sv.addr(address);
  try {
    for (let attempt = 0; attempt < 2; attempt++) {
      const [balance, position, ledger] = await Promise.all([
        viewAt(m.coin, "balance", [account]),
        viewAt(contract, "position", [sv.addr(m.nft), account]),
        m.creator === address ? viewAt(contract, "ledger", [sv.addr(m.nft)]) : null,
      ]);
      if (position.ledger !== balance.ledger || (ledger && ledger.ledger !== balance.ledger)) continue;
      return {
        balance: BigInt(balance.value),
        position: { entitlement: position.value.entitlement, collector_claimed: position.value.claimed, creator_claimed: ledger?.value.creator_claimed ?? 0n },
      };
    }
  } catch {
    // The indexed stake stands.
  }
  return null;
}

/** The v2 Moments `address` has a stake in, newest first (§6.5): those it holds editions of, holds the coin of (indexed),
 *  was promised coins in, or published, with DyorHQ's metadata. Each with its editions, the coins in the account and
 *  owed (the owner's read live together once the Moment has a coin, at most 50 reads at once, the indexed ones, stale,
 *  when the reads fail; the public view's indexed only, less the claims the coin's index holds ahead, `claimsAhead`),
 *  valued at its pool's price once graduated, with its coin's 24-hour change once it graduated more than a day ago. A
 *  Moment with none of these left (an expired one of its own, say) isn't listed. */
async function momentHoldingsV2(address: string, owner: boolean, refs: Record<PriceRef, RefPrice>, net: NetworkConfig, now: number): Promise<{ editions: Edition[]; holdings: MomentHolding[] }> {
  const contract = momentsV2Id(net);
  const stack = sql()`m.generation = 2 and m.contract = ${contract}`;
  const [rows, held, positions, coins, mints] = await Promise.all([
    sql()`
      select m.* from lite.moments m
       where ${stack} and m.title is not null and (m.creator = ${address}
          or m.nft in (select e.contract from lite.moment_editions e where e.owner = ${address})
          or m.nft in (select p.nft from lite.moment_positions p where p.account = ${address})
          or m.coin in (select b.coin from lite.moment_coin_balances b where b.address = ${address} and b.balance > 0))
       order by m.created_at desc, m.nft desc
       limit 200`,
    sql()`select e.contract as nft, e.token_id from lite.moment_editions e where e.owner = ${address} order by e.token_id limit 2000`,
    sql()`select p.nft, p.entitlement, p.collector_claimed, p.creator_claimed from lite.moment_positions p where p.account = ${address}`,
    sql()`select b.coin, b.balance from lite.moment_coin_balances b where b.address = ${address} and b.balance > 0`,
    // The coins minted to the account, by coin it holds, as the coins' index recorded them (each mint a SEP-41 event:
    // topics "mint" and the account, its amount the data, alone or in a map).
    sql()`
      select c.contract as coin, sum((case jsonb_typeof(c.data) when 'object' then c.data ->> 'amount' else c.data #>> '{}' end)::numeric) as minted
        from lite.v2_events c
       where c.kind = 'mint' and c.topics ->> 1 = ${address}
         and c.contract in (select b.coin from lite.moment_coin_balances b where b.address = ${address} and b.balance > 0)
       group by c.contract`,
  ]);
  const editionsOf = new Map<string, number[]>();
  for (const e of held) editionsOf.set(String(e.nft), [...(editionsOf.get(String(e.nft)) ?? []), Number(e.token_id)]);
  const positionOf = new Map(positions.map((p) => [String(p.nft), p]));
  const indexed = new Map(coins.map((c) => [String(c.coin), big(c.balance)]));
  const minted = new Map(mints.map((c) => [String(c.coin), big(c.minted)]));
  const moments = rows.map((r) => momentRowV2Of(r, refs, now, net));
  const usdc = assetById(net, "USDC");
  const usdcUsd = usdOf(usdc, refs);
  const [stakes, prices, dayAgo] = await Promise.all([
    // Three reads a Moment at most.
    mapLimited(moments, Math.floor(LIVE_READS / 3), async (m): Promise<Stake> => {
      const position = positionOf.get(m.nft);
      const fromIndex = { balance: m.coin ? indexed.get(m.coin) ?? 0n : 0n, position, claimsAhead: claimsAhead(m.coin ? minted.get(m.coin) ?? 0n : 0n, position), stale: false };
      if (!owner || !m.coin) return fromIndex;
      const live = await liveStake(contract, { ...m, coin: m.coin }, address);
      return live ? { ...live, claimsAhead: 0n, stale: false } : { ...fromIndex, stale: true };
    }),
    Promise.all(moments.map((m) => (m.coin && m.pool && usdc ? poolPrice(m.pool, m.coin, usdc.contract, now) : Promise.resolve(null)))),
    // The coin's price a day ago, once it graduated more than a day ago (before, it is new and has no 24-hour change).
    Promise.all(moments.map((m) => {
      const dayOld = m.pool && m.state === "graduated" && m.graduatedAt && Date.parse(m.graduatedAt) <= now - DAY;
      return dayOld && usdc?.priceRef ? coinPriceAt(m.nft, usdc.priceRef, new Date(now - DAY)) : Promise.resolve(null);
    })),
  ]);
  const editions: Edition[] = [];
  const holdings: MomentHolding[] = [];
  moments.forEach((m, i) => {
    const ids = editionsOf.get(m.nft) ?? [];
    const { balance, position, claimsAhead: ahead, stale } = stakes[i];
    const indexedOwed = owedCoins(m, address, position);
    const owed = indexedOwed > ahead ? indexedOwed - ahead : 0n;
    if (ids.length === 0 && balance <= 0n && owed <= 0n) return;
    for (const id of ids) editions.push(editionV2(m, id));
    const usd = prices[i] === null || usdcUsd === null ? null : prices[i]! * usdcUsd;
    const then = dayAgo[i] === null ? 0 : dayAgo[i]!.usdcPerCoin * dayAgo[i]!.usdcUsd;
    const lookAlike = symbolLooksReserved(m.symbol, net);
    holdings.push({
      nft: m.nft,
      number: m.number,
      title: m.title ?? m.name,
      symbol: m.symbol,
      lookAlike,
      ...imitates(m.symbol, lookAlike, net),
      image: m.posterUrl ?? (m.mediaType === "video" ? null : m.mediaUrl),
      mediaType: m.mediaType,
      state: m.state,
      progress: m.progress,
      editions: ids,
      coin: m.coin,
      pool: m.pool,
      balance: balance.toString(),
      owed: owed.toString(),
      // To 6 significant digits, as a launch's price is.
      priceUsd: usd === null ? null : Number(usd.toPrecision(6)),
      change24h: usd !== null && then > 0 ? fraction6(usd / then - 1) : null,
      valueUsd: usd === null ? null : usdAmount(Number(unitsText(balance + owed)) * usd),
      stale,
    });
  });
  return { editions, holdings };
}

/** The moments part: v2's Moments with their coins and editions where v2 is deployed, then the retired v1 Moments'
 *  editions (moments.ts), which have no coin. */
async function momentsPart(address: string, owner: boolean, refs: Record<PriceRef, RefPrice>, net: NetworkConfig, now: number): Promise<{ editions: Edition[]; holdings: MomentHolding[] }> {
  const [v2, v1] = await Promise.all([
    net.deploymentV2 && net.contracts.momentsV2 ? momentHoldingsV2(address, owner, refs, net, now) : Promise.resolve({ editions: [], holdings: [] }),
    owned(address),
  ]);
  return { editions: [...v2.editions, ...v1], holdings: v2.holdings };
}

// ------------------------------------------------------------------------------------------------ the answer

/** A part read on its own: its value, or `empty` and false when the read failed (logged). */
async function part<T>(name: string, read: () => Promise<T>, empty: T): Promise<{ ok: boolean; value: T }> {
  try {
    return { ok: true, value: await read() };
  } catch (err) {
    console.warn(`holdings: the ${name} part couldn't be read`, String((err as Error)?.message ?? err).slice(0, 200));
    return { ok: false, value: empty };
  }
}

/** Whether `address` exists, from its ledger entry read through RPC (for when Horizon couldn't read it); 502 when RPC
 *  can't tell either. The entry is read as is: the SDK's getAccount says "not found" for any failure. */
async function existsOnRpc(address: string): Promise<boolean> {
  const key = xdr.LedgerKey.account(new xdr.LedgerKeyAccount({ accountId: Keypair.fromPublicKey(address).xdrAccountId() }));
  try {
    return (await rpcServer().getLedgerEntries(key)).entries.length > 0;
  } catch (err) {
    throw new ApiError(502, "rpc_unavailable", "Stellar didn't answer. Try again.", { raw: String((err as Error)?.message ?? err).slice(0, 300) });
  }
}

/** An Earn position's 24-hour change: its asset's reference price's. */
function earnChange(p: EarnPosition, refs: Record<PriceRef, RefPrice>, net: NetworkConfig): number | null {
  const ref = assetById(net, p.asset)?.priceRef;
  return ref ? refs[ref].change24h : null;
}

/** GET /v1/holdings (§6.5): the owner's view, or the public view (`scope` "public") from on-chain and indexed data
 *  only. `exists` is Horizon's answer, or RPC's when the spot part couldn't read the account (then no XLM position). */
export async function holdings(address: string, scope: View, now: number = Date.now(), net: NetworkConfig = env.network): Promise<Holdings> {
  const owner = scope === "owner";
  const [refs, reserve] = await Promise.all([referencePrices(now, net), baseReserve()]);
  const [spot, earn, launch, moments] = await Promise.all([
    part("spot", async () => {
      const acct = await classicBalances(address);
      return { acct, rows: await spotRows(acct, refs, net) };
    }, { acct: null as ClassicAccount | null, rows: [] as SpotHolding[] }),
    part("earn", () => positions(address, scope, net, now), [] as EarnPosition[]),
    part("launch", () => launchRows(address, owner, refs, net, now), [] as LaunchHolding[]),
    part("moments", () => momentsPart(address, owner, refs, net, now), { editions: [] as Edition[], holdings: [] as MomentHolding[] }),
  ]);
  const exists = spot.ok ? spot.value.acct !== null : await existsOnRpc(address);
  const complete = spot.ok && earn.ok && launch.ok && moments.ok;
  const sum = (ok: boolean, values: Usd[]) => (ok ? usd4(values.reduce<number>((a, v) => a + (v ?? 0), 0)) : null);
  const totals = {
    spot: sum(spot.ok, spot.value.rows.map((r) => r.valueUsd)),
    earn: sum(earn.ok, earn.value.map((p) => p.valueUsd ?? null)),
    launch: sum(launch.ok, launch.value.map((l) => l.valueUsd)),
    moments: sum(moments.ok, moments.value.holdings.map((m) => m.valueUsd)),
  };

  // What moved in 24 hours: every holding with a balance, its value and its change.
  const held: { value: Usd; change: number | null }[] = [
    ...spot.value.rows.filter((r) => BigInt(r.balance) > 0n).map((r) => ({ value: r.valueUsd, change: r.change24h })),
    ...earn.value.map((p) => ({ value: p.valueUsd ?? null, change: earnChange(p, refs, net) })),
    ...launch.value.map((l) => ({ value: l.valueUsd, change: l.change24h })),
    // A Moment's coins, held and owed, at its coin's change (none in its first day: then the change isn't complete).
    ...moments.value.holdings.filter((m) => m.valueUsd !== null).map((m) => ({ value: m.valueUsd, change: m.change24h })),
  ];
  let moved = 0;
  let value = 0;
  for (const h of held) {
    if (h.value === null || h.change === null) continue;
    moved += (h.value * h.change) / (1 + h.change);
    value += h.value;
  }
  const dayAgo = value - moved;

  return {
    address,
    exists,
    asOf: new Date(now).toISOString(),
    pricing: pricingOf(net),
    xlm: xlmPositionOf(spot.value.acct, reserve),
    spot: spot.value.rows,
    earn: earn.value,
    launch: launch.value,
    moments: { count: moments.value.editions.length, editions: moments.value.editions, holdings: moments.value.holdings },
    totals: {
      ...totals,
      total: complete ? usd4(totals.spot! + totals.earn! + totals.launch! + totals.moments!) : null,
      complete,
    },
    change24h: complete
      ? { usd: usdAmount(moved), pct: dayAgo > 0 ? fraction4(moved / dayAgo) : null, complete: held.every((h) => h.value !== null && h.change !== null) }
      : { usd: null, pct: null, complete: false },
    parts: { spot: spot.ok ? "ok" : "failed", earn: earn.ok ? "ok" : "failed", launch: launch.ok ? "ok" : "failed", moments: moments.ok ? "ok" : "failed" },
    view: scope,
  };
}

const PUBLIC_TTL_MS = 15_000;
const publicViews = new Map<string, { at: number; holdings: Holdings }>();

/** The public view of `address`, kept 15 s per address (§6.5): the same answer for every caller. */
export async function publicHoldings(address: string, now: number = Date.now()): Promise<Holdings> {
  const hit = publicViews.get(address);
  if (hit && now - hit.at < PUBLIC_TTL_MS && now >= hit.at) return hit.holdings;
  const h = await holdings(address, "public", now);
  if (publicViews.size >= 1_000) publicViews.clear();
  publicViews.set(address, { at: now, holdings: h });
  return h;
}

/** Drops the public views kept (tests). */
export function forgetPublicHoldings(): void {
  publicViews.clear();
}
