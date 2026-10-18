// A v2 Moment's coin wherever the app names a token (_shared/moments_v2_feed.ts, _shared/moment_coins.ts;
// docs/DESIGN-stellar-parity.md §6.4, §6.6; docs/DESIGN-stellar-contracts-v2.md §21 "Swap"):
// - GET /v1/markets/:id answers a Moment's coin (it answered 404, so the app's coin page and Swap couldn't name or
//   price it): its row (kind "moment", the Moment's ticker, name and art, badge "moment"), priced from its Soroswap
//   pool in USDC and USD once the Moment graduated and with no market before, and its Moment; it equals the API
//   contract's fixture market.moment.json; any other unknown id is still 404;
// - the pool is read live (either token order), kept 30 s, and a pool that can't be read leaves the coin unpriced;
// - its history: the prices the indexer recorded from its pool (each one, or per bucket past COIN_POINTS_MAX, with the
//   price a later range carries in), else the pool's opening price at graduation when the range reaches it; then its
//   price now; complete once the pool was read from its graduation;
// - a day after graduation its row's 24h change is in USD against the last price the indexer recorded a day before;
// - search finds listed Moments' coins by ticker, name or address, on the main stack only;
// - an account's balances list its Moment coins: the indexed ones in the public view, and in the owner's view the coins
//   of graduated Moments it collected or published too, read live (the indexed balance when that read fails), so a
//   coin just claimed can be sold;
// - resolveAsset names a Moment's coin from the database (kind "moment", verified), with no RPC call;
// - a coin whose ticker reads as a listed asset's (the contract takes any ticker) is not verified anywhere it is named,
//   and its row carries the lookAlike badge, as a launch's does; with USDC's reference price unknown or old, a
//   graduated coin keeps its pool price in USDC and its row is stale.
// A fixture changed on purpose is recorded again, and the diff shows what changed:
//   FIXTURES_RECORD=1 deno test -A --config backend/supabase/functions/deno.json backend/tests/unit/moment_coin_market.test.ts
import { StrKey } from "@stellar/stellar-sdk";
import { assert, assertEquals } from "jsr:@std/assert@1";
import { fakeSql, goOffline, type Row, setTestEnv, USER } from "../fixtures/routes/harness.ts";

setTestEnv();
goOffline();
const STORAGE = "https://example.supabase.co";
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { env } = await import("../../supabase/functions/_shared/env.ts");
const { ApiError } = await import("../../supabase/functions/_shared/http.ts");
const { forgetReferencePrices } = await import("../../supabase/functions/_shared/refprices.ts");
const { resolveAsset } = await import("../../supabase/functions/_shared/assets.ts");
const m = await import("../../supabase/functions/_shared/markets.ts");
const f = await import("../../supabase/functions/_shared/moments_v2_feed.ts");
const mc = await import("../../supabase/functions/_shared/moment_coins.ts");

const api = new URL("../fixtures/api/", import.meta.url);
const RECORD = Deno.env.get("FIXTURES_RECORD") === "1";

const NOW = Date.UTC(2026, 9, 17, 19, 0);
const C = (n: number) => StrKey.encodeContract(new Uint8Array(32).fill(n) as any);
const net = env.network;
const STACK = net.contracts.momentsV2!;
const USDC = net.assets.find((a) => a.id === "USDC")!.contract;
const ME = USER.publicKey();
const MEDIA = `${STORAGE}/storage/v1/object/public/lite-media/`;
const at = (iso: string) => new Date(iso);

const NFT = C(81);
const COIN = C(82);
const POOL = C(83);
const PENDING_NFT = C(84);
const PENDING_COIN = C(85);

/** A v2 Moment as lite.moments holds it (lite-indexer/v2_events.ts). */
function moment(fields: Row): Row {
  return {
    id: null,
    generation: 2,
    contract: STACK,
    quote: USDC,
    max_editions: 0,
    listed: true,
    platform_bps: 500,
    royalty_bps: 500,
    durations: null,
    reserve: "0",
    total_gross: "0",
    entitlements: "0",
    completed_at: null,
    graduated_at: null,
    expired_at: null,
    expiry_creator_share: null,
    expiry_treasury_share: null,
    pool: null,
    usdc_used: null,
    pool_coins: null,
    description: null,
    taken_on: null,
    taken_at: null,
    ...fields,
  };
}

/** Graduated two hours ago: its pool opened with 10 USDC and 38.57M coins. */
const GRADUATED = moment({
  nft: NFT,
  number: 4,
  creator: ME,
  uri: `${MEDIA}moments/${ME}/d0aa27af-20e5-40bc-94f3-d6eab9570110.json`,
  name: "Stellar Ghana Demo Day",
  symbol: "SGDD",
  title: "Stellar Ghana Demo Day",
  place: "Ghana",
  media_type: "image",
  media_url: `${MEDIA}uploads/${ME}/a4f3ffb2-d26c-4681-adc0-4e749a78815b.jpg`,
  poster_url: `${MEDIA}uploads/${ME}/a4f3ffb2-d26c-4681-adc0-4e749a78815b.jpg`,
  coin: COIN,
  pool: POOL,
  usdc_used: "100000000",
  pool_coins: "385714283142858",
  price: "100000000",
  threshold: "100000000",
  total_gross: "133333334",
  entitlements: "514285716857142",
  minted: 2,
  collects: 2,
  collectors: 1,
  creator_alloc_bps: 1000,
  state: "graduated",
  deadline: at("2026-11-16T13:58:57.000Z"),
  completed_at: at("2026-10-17T16:58:00.000Z"),
  graduated_at: at("2026-10-17T17:00:00.000Z"),
  created_at: at("2026-10-17T13:58:57.000Z"),
});

/** Still collecting: its coin's address is fixed, but the coin doesn't exist yet. */
const COLLECTING = moment({
  nft: PENDING_NFT,
  number: 5,
  creator: ME,
  uri: `${MEDIA}moments/${ME}/ee6fc4d2-6147-49ed-95de-1e99cc424887.json`,
  name: "Accra Sunset",
  symbol: "SUNSET",
  title: "Accra Sunset",
  media_type: "video",
  media_url: `${MEDIA}uploads/${ME}/9d5758e9-bc18-490a-865d-50898d8ef082.mp4`,
  poster_url: `${MEDIA}uploads/${ME}/1b2c3d4e-0000-4000-8000-000000000005.jpg`,
  coin: PENDING_COIN,
  price: "20000000",
  threshold: "100000000",
  reserve: "15000000",
  total_gross: "20000000",
  minted: 1,
  collects: 1,
  collectors: 1,
  creator_alloc_bps: 1000,
  state: "collecting",
  deadline: at("2026-10-24T19:00:00.000Z"),
  created_at: at("2026-10-17T18:00:00.000Z"),
});

/** The pool: 10.5 USDC against 36M coins (token_1 is the coin), and the coins in circulation. */
const RESERVES = { usdc: 105000000n, coins: 360000000000000n };
const SUPPLY = 714285716857142n;

/** Indexed coin balances: mine of the graduated Moment's coin. */
const COIN_BALANCES: Row[] = [{ coin: COIN, address: ME, balance: "308571430114285" }];

/** The prices the indexer recorded from the graduated Moment's pool (lite.moment_pool_prices): the graduation's deposit,
 *  and its sync in the same ledger, a sell three minutes later and a buy a minute after that. */
let POOL_PRICES: Row[] = [];
const RECORDED: Row[] = [
  { event_id: "0001-0", nft: NFT, price: "0.000000259259259259", ts: at("2026-10-17T17:00:00.000Z") },
  { event_id: "0001-1", nft: NFT, price: "0.000000259259259259", ts: at("2026-10-17T17:00:00.000Z") },
  { event_id: "0002-1", nft: NFT, price: "0.000000240000000000", ts: at("2026-10-17T17:03:07.000Z") },
  { event_id: "0003-1", nft: NFT, price: "0.000000291666666666", ts: at("2026-10-17T17:04:22.000Z") },
];

let asked: string[] = [];

function seed(rows: Row[] = [GRADUATED, COLLECTING]): void {
  asked = [];
  const ofStack = (q: string, params: unknown[]) => {
    assert(q.includes("m.generation = 2 and m.contract = ?"), `keeps to v2's main stack: ${q}`);
    assert(params.includes(STACK), q);
    return rows.filter((r) => r.generation === 2 && r.contract === STACK);
  };
  replaceSql(fakeSql((q, params) => {
    asked.push(q);
    if (q === "select ref, usd, source, market, change_24h, volume_24h_usd, quoted_at from lite.ref_quotes") {
      return [{ ref: "USDC", usd: "0.9998", source: "kraken", market: "Kraken USDC/USD", change_24h: "0.0001", volume_24h_usd: "912003.5", quoted_at: new Date(NOW - 60_000) }];
    }
    if (q.startsWith("select m.* from lite.moments m where m.coin = ? and")) return ofStack(q, params).filter((r) => r.coin === params[0]).slice(0, 1);
    // The pool's recorded prices, USDC at 0.9998 throughout (lite.ref_usd_at).
    const prices = (nft: unknown) => POOL_PRICES.filter((p) => p.nft === nft).sort((a, b) => (a.ts as Date).getTime() - (b.ts as Date).getTime());
    if (q.startsWith("select distinct on (p.ts) p.ts, p.price, lite.ref_usd_at(?, p.ts) as quote_usd from lite.moment_pool_prices p")) {
      assert(q.includes("order by p.ts, p.event_id desc"), "a ledger's last event");
      const [, nft, from, to, limit] = params as [string, string, Date, Date, number];
      const within = prices(nft).filter((p) => (p.ts as Date) >= from && (p.ts as Date) <= to);
      const last = within.filter((p, i) => i === within.length - 1 || (within[i + 1].ts as Date).getTime() !== (p.ts as Date).getTime());
      return last.slice(0, limit).map((p) => ({ ts: p.ts, price: p.price, quote_usd: "0.9998" }));
    }
    if (q.startsWith("select ?::timestamptz as ts, p.price, lite.ref_usd_at(?, ?::timestamptz) as quote_usd from lite.moment_pool_prices p")) {
      const [start, , , nft] = params as [Date, string, Date, string];
      return prices(nft).filter((p) => (p.ts as Date) < start).slice(-1).map((p) => ({ ts: start, price: p.price, quote_usd: "0.9998" }));
    }
    if (q === "select min(ts) as first from lite.moment_pool_prices where nft = ?") return [{ first: prices(params[0])[0]?.ts ?? null }];
    if (q.startsWith("select p.price, lite.ref_usd_at(?, ?::timestamptz) as quote_usd from lite.moment_pool_prices p where p.nft = ? and p.ts <= ?")) {
      assert(q.endsWith("order by p.ts desc, p.event_id desc limit 1"), "the last price by then");
      const [, , nft, by] = params as [string, Date, string, Date];
      return prices(nft).filter((p) => (p.ts as Date) <= by).slice(-1).map((p) => ({ price: p.price, quote_usd: "0.9998" }));
    }
    if (q.startsWith("select 1 from lite.launches where token = ?")) return [];
    if (q.startsWith("select token, symbol, name from lite.launches where token = ?")) return [];
    if (q.startsWith("select symbol, name from lite.moments where coin = ? and generation = 2 and contract = ?")) {
      assertEquals(params[1], STACK);
      return rows.filter((r) => r.coin === params[0] && r.contract === params[1]).map((r) => ({ symbol: r.symbol, name: r.name }));
    }
    if (q.startsWith("select m.coin, m.symbol, m.name from lite.moments m where")) {
      const text = String(params.find((p) => typeof p === "string" && !String(p).startsWith("%") && p !== STACK));
      const like = String(params.find((p) => typeof p === "string" && String(p).startsWith("%"))).slice(1, -1).toLowerCase();
      return ofStack(q, params)
        .filter((r) => r.listed && r.coin && (r.coin === text || String(r.symbol).toLowerCase().includes(like) || String(r.name).toLowerCase().includes(like)))
        .map((r) => ({ coin: r.coin, symbol: r.symbol, name: r.name }));
    }
    if (q.startsWith("select m.coin, m.symbol, m.name, coalesce(b.balance, 0) as indexed from lite.moments m left join lite.moment_coin_balances b")) {
      // The owner's: indexed, or graduated Moments the account published or collected.
      return ofStack(q, params)
        .filter((r) => r.coin)
        .map((r) => ({ r, b: COIN_BALANCES.find((b) => b.coin === r.coin && b.address === params[0]) }))
        .filter(({ r, b }) => (b && BigInt(b.balance as string) > 0n) || (r.state === "graduated" && r.creator === params[0]))
        .map(({ r, b }) => ({ coin: r.coin, symbol: r.symbol, name: r.name, indexed: b?.balance ?? "0" }));
    }
    if (q.startsWith("select m.coin, m.symbol, m.name, b.balance as indexed from lite.moment_coin_balances b join lite.moments m")) {
      const coins = ofStack(q, params).map((r) => r.coin);
      return COIN_BALANCES.filter((b) => b.address === params[0] && coins.includes(b.coin))
        .map((b) => {
          const r = rows.find((x) => x.coin === b.coin)!;
          return { coin: b.coin, symbol: r.symbol, name: r.name, indexed: b.balance };
        });
    }
    throw new Error(`unexpected query: ${q}`);
  }));
  forgetReferencePrices();
  f.forgetCoinPools();
}

/** The pool and the coin, as RPC answers their views; counts the reads. */
function chain(opts: { coinFirst?: boolean; fails?: boolean; balances?: Record<string, bigint | Error> } = {}) {
  let reads = 0;
  const read = (contract: string, fn: string): Promise<any> => {
    reads++;
    if (opts.fails) return Promise.reject(new ApiError(422, "simulation_failed", "pool unreadable"));
    if (contract === POOL && fn === "get_reserves") return Promise.resolve(opts.coinFirst ? [RESERVES.coins, RESERVES.usdc] : [RESERVES.usdc, RESERVES.coins]);
    if (contract === POOL && fn === "token_0") return Promise.resolve(opts.coinFirst ? COIN : USDC);
    if (contract === COIN && fn === "total_supply") return Promise.resolve(SUPPLY);
    if (fn === "balance") {
      const b = opts.balances?.[contract];
      return b instanceof Error ? Promise.reject(b) : Promise.resolve(b ?? 0n);
    }
    return Promise.reject(new Error(`unexpected view ${contract}.${fn}`));
  };
  return { read: read as any, reads: () => reads };
}

/** `got` equals the fixture `name`; FIXTURES_RECORD=1 writes it instead. */
async function matches(name: string, got: unknown): Promise<void> {
  const file = new URL(`${name}.json`, api);
  const text = JSON.stringify(got, null, 2) + "\n";
  if (RECORD) return await Deno.writeTextFile(file, text);
  assertEquals(JSON.parse(text), JSON.parse(await Deno.readTextFile(file)), name);
}

const PRICES = { XLM: { usd: 0.19 }, USDC: { usd: 0.9998 } } as any;

// ------------------------------------------------------------------------------------------------ the row

Deno.test("a graduated Moment's coin: its ticker, name and art, a DyorHQ Moment's coin, priced from its pool in USDC and USD", () => {
  const row = f.momentCoinRowOf(GRADUATED, { usdcPerCoin: f.ratioText(RESERVES.usdc, RESERVES.coins), supply: SUPPLY }, PRICES, NOW, net);
  assertEquals(row.kind, "moment");
  assertEquals([row.id, row.contract, row.code, row.name, row.decimals], [COIN, COIN, "SGDD", "Stellar Ghana Demo Day", 7]);
  assertEquals(row.image, GRADUATED.poster_url);
  assertEquals([row.verified, row.badges, row.classic, row.logo, row.launch], [true, ["moment"], null, null, null]);
  // 10.5 USDC / 36M coins = 0.000000291666… USDC a coin, at 0.9998 USD.
  assertEquals(row.priceSource, { kind: "pool", quote: "USDC", quotePrice: "0.000000291666666666", at: new Date(NOW).toISOString() });
  assertEquals(row.priceUsd, Number((0.000000291666666666 * 0.9998).toPrecision(6)));
  assertEquals(row.marketCapUsd, Math.round((Number(SUPPLY) / 1e7) * row.priceUsd! * 100) / 100);
  // Graduated two hours ago: new, so no 24h change.
  assertEquals([row.isNew, row.change24h, row.volume24hUsd, row.stale], [true, null, null, false]);
});

Deno.test("a graduated Moment's coin with USDC's price unknown or old: priced in USDC, its USD price unknown, stale", () => {
  const pool = { usdcPerCoin: f.ratioText(RESERVES.usdc, RESERVES.coins), supply: SUPPLY };
  // No quote younger than a day: the pool still trades, and the row says so in USDC.
  const unknown = f.momentCoinRowOf(GRADUATED, pool, { USDC: { usd: null, stale: true } } as any, NOW, net);
  assertEquals([unknown.priceUsd, unknown.marketCapUsd, unknown.stale], [null, null, true]);
  assertEquals(unknown.priceSource, { kind: "pool", quote: "USDC", quotePrice: "0.000000291666666666", at: new Date(NOW).toISOString() });
  // A quote older than ten minutes: priced, and stale.
  const old = f.momentCoinRowOf(GRADUATED, pool, { USDC: { usd: 0.9998, stale: true } } as any, NOW, net);
  assertEquals([old.priceUsd !== null, old.stale], [true, true]);
  // Before graduation there is nothing to be stale.
  assertEquals(f.momentCoinRowOf(COLLECTING, null, { USDC: { usd: null, stale: true } } as any, NOW, net).stale, false);
});

Deno.test("a Moment's coin before graduation, or with its pool unread: no market, no price", () => {
  const pending = f.momentCoinRowOf(COLLECTING, null, PRICES, NOW, net);
  assertEquals([pending.id, pending.code, pending.priceUsd, pending.marketCapUsd, pending.isNew], [PENDING_COIN, "SUNSET", null, null, false]);
  assertEquals(pending.priceSource, { kind: "none", at: null });
  // A video's poster is its art.
  assertEquals(pending.image, COLLECTING.poster_url);
  const unread = f.momentCoinRowOf(GRADUATED, null, PRICES, NOW, net);
  assertEquals([unread.priceUsd, unread.priceSource.kind], [null, "none"]);
});

Deno.test("the pool: read live whichever token comes first, kept 30 s; an unreadable pool is kept as unread", async () => {
  f.forgetCoinPools();
  const first = chain({ coinFirst: true });
  assertEquals(await f.coinPool(POOL, COIN, NOW, first.read), { usdcPerCoin: "0.000000291666666666", supply: SUPPLY });
  assertEquals(first.reads(), 3);
  assertEquals(await f.coinPool(POOL, COIN, NOW + 29_000, first.read), { usdcPerCoin: "0.000000291666666666", supply: SUPPLY });
  assertEquals(first.reads(), 3, "kept 30 s");
  const second = chain({ coinFirst: false });
  assertEquals((await f.coinPool(POOL, COIN, NOW + 30_000, second.read))?.usdcPerCoin, "0.000000291666666666");
  assertEquals(second.reads(), 3, "read again after 30 s");
  f.forgetCoinPools();
  assertEquals(await f.coinPool(POOL, COIN, NOW, chain({ fails: true }).read), null);
});

// ------------------------------------------------------------------------------------------------ markets

Deno.test("GET /v1/markets/:id for a Moment's coin equals market.moment.json: the row, its About and its Moment", async () => {
  seed();
  // Offline, the pool can't be read: the fixture's coin is priced by a pool read seeded first.
  await f.coinPool(POOL, COIN, NOW, chain({ coinFirst: false }).read);
  const detail = await m.market(COIN, net, NOW);
  await matches("market.moment", detail);
  assertEquals(detail.moment?.nft, NFT);
  assertEquals(detail.about, { contract: COIN, classic: null, issuer: null, decimals: 7, homeDomain: null });
});

Deno.test("GET /v1/markets/:id: a coin still to graduate answers with no market; an id that is no coin is still 404", async () => {
  seed();
  const pending = await m.market(PENDING_COIN, net, NOW);
  assertEquals([pending.row.kind, pending.row.priceUsd, pending.row.priceSource.kind, pending.moment?.state], ["moment", null, "none", "collecting"]);
  const err = await m.market(C(99), net, NOW).then(() => null, (e) => e);
  assert(err instanceof ApiError && err.status === 404, `expected 404, got ${err}`);
  // A Moment's NFT is no coin.
  const nft = await m.market(NFT, net, NOW).then(() => null, (e) => e);
  assert(nft instanceof ApiError && nft.status === 404);
});

Deno.test("GET /v1/markets/:id/history for a Moment's coin with no recorded prices: the opening price in range, then now; not complete", async () => {
  POOL_PRICES = [];
  const pool = { usdcPerCoin: f.ratioText(RESERVES.usdc, RESERVES.coins), supply: SUPPLY };
  const opening = Number((Number(f.ratioText(100000000n, 385714283142858n)) * 0.9998).toPrecision(6));
  const now = Number((0.000000291666666666 * 0.9998).toPrecision(6));
  assertEquals(f.momentCoinPoints(GRADUATED, pool, 0.9998, "day", NOW), [
    { t: "2026-10-17T17:00:00.000Z", usd: opening },
    { t: new Date(NOW).toISOString(), usd: now },
  ]);
  // A day later the graduation is out of the day's range.
  assertEquals(f.momentCoinPoints(GRADUATED, pool, 0.9998, "day", NOW + 86_400_000), [{ t: new Date(NOW + 86_400_000).toISOString(), usd: now }]);
  assertEquals(f.momentCoinPoints(GRADUATED, pool, 0.9998, "all", NOW + 86_400_000).length, 2);
  assertEquals(f.momentCoinPoints(COLLECTING, null, 0.9998, "all", NOW), []);
  assertEquals(f.momentCoinPoints(GRADUATED, pool, null, "all", NOW), []);

  seed();
  await f.coinPool(POOL, COIN, NOW, chain().read);
  const history = await m.marketHistory(COIN, "week", net, NOW);
  assertEquals({ ...history, points: history.points.length }, { id: COIN, range: "week", intervalS: 3600, source: "pool", complete: false, points: 2 });
  const err = await m.marketHistory(C(99), "day", net, NOW).then(() => null, (e) => e);
  assert(err instanceof ApiError && err.status === 404);
});

Deno.test("a Moment's coin a day after graduation: its 24h change in USD against the price the indexer recorded a day before", async () => {
  // 25 hours after graduation (USDC's quote 23 hours old): 12 USDC against 36M coins now; a day before, the buy at
  // 17:04:22 had left 0.000000291666… USDC a coin.
  const later = NOW + 23 * 3_600_000;
  const moved = ((contract: string, fn: string) =>
    Promise.resolve(contract === POOL && fn === "get_reserves" ? [120000000n, RESERVES.coins] : fn === "token_0" ? USDC : SUPPLY)) as any;
  seed();
  POOL_PRICES = RECORDED;
  await f.coinPool(POOL, COIN, later, moved);
  const page = await m.market(COIN, net, later);
  assertEquals([page.row.isNew, page.row.change24h], [false, 0.142857], "0.000000333… / 0.000000291666… − 1");
  assert(asked.some((q) => q.startsWith("select p.price, lite.ref_usd_at(?, ?::timestamptz) as quote_usd from lite.moment_pool_prices p")));
  // Nothing recorded by then: no change.
  seed();
  POOL_PRICES = RECORDED.map((p) => ({ ...p, ts: new Date(later - 3_600_000) }));
  await f.coinPool(POOL, COIN, later, moved);
  assertEquals((await m.market(COIN, net, later)).row.change24h, null);
  // In its first day it is new, with no change, and the price a day before isn't read.
  seed();
  POOL_PRICES = RECORDED;
  await f.coinPool(POOL, COIN, NOW, moved);
  assertEquals([(await m.market(COIN, net, NOW)).row.isNew, (await m.market(COIN, net, NOW)).row.change24h], [true, null]);
  assert(!asked.some((q) => q.startsWith("select p.price, lite.ref_usd_at(")));
  POOL_PRICES = [];
  // The row: with no price a day before, or no USD price now, no change.
  const pool = { usdcPerCoin: f.ratioText(120000000n, RESERVES.coins), supply: SUPPLY };
  assertEquals(f.momentCoinRowOf(GRADUATED, pool, PRICES, later, net, { usdcPerCoin: 0.000000291666666666, usdcUsd: 0.9998 }).change24h, 0.142857);
  assertEquals(f.momentCoinRowOf(GRADUATED, pool, PRICES, later, net, null).change24h, null);
  assertEquals(f.momentCoinRowOf(GRADUATED, pool, { USDC: { usd: null, stale: true } } as any, later, net, { usdcPerCoin: 0.0000003, usdcUsd: 1 }).change24h, null);
  // Before the migration the price a day before can't be read: none.
  replaceSql(fakeSql(() => {
    throw new Error('relation "lite.moment_pool_prices" does not exist');
  }));
  assertEquals(await f.coinPriceAt(NFT, "USDC", new Date(NOW)), null);
});

// ------------------------------------------------------------------------------------------------ search and balances

Deno.test("search: listed Moments' coins by ticker, name or address, on the main stack", async () => {
  seed([GRADUATED, COLLECTING, { ...GRADUATED, nft: C(91), coin: C(92), contract: C(93), symbol: "SGDD2" }, { ...COLLECTING, nft: C(94), coin: C(95), listed: false, symbol: "SUNSET2" }]);
  assertEquals((await mc.momentCoinSearch("sgdd", net)).map((r) => r.id), [COIN]);
  assertEquals(await mc.momentCoinSearch("sunset", net), [{ id: PENDING_COIN, kind: "moment", code: "SUNSET", name: "Accra Sunset", contract: PENDING_COIN, classic: null, verified: true }]);
  assertEquals((await mc.momentCoinSearch(COIN, net)).map((r) => r.code), ["SGDD"]);
  assertEquals(await mc.momentCoinSearch("  ", net), []);
});

Deno.test("balances: the public view's indexed coins; the owner's read live, with the coins of graduated Moments it published", async () => {
  seed();
  const row = (balance: string) => ({ asset: COIN, code: "SGDD", name: "Stellar Ghana Demo Day", contract: COIN, classic: null, decimals: 7, balance, enabled: true, kind: "moment" as const, verified: true, logo: null });
  const offline = chain({ fails: true });
  assertEquals(await mc.momentCoinBalances(ME, false, net, offline.read), [row("308571430114285")]);
  assertEquals(offline.reads(), 0, "the public view makes no RPC call");
  // Claimed and bought since the indexer last read: the live balance.
  assertEquals(await mc.momentCoinBalances(ME, true, net, chain({ balances: { [COIN]: 400000000000000n } }).read), [row("400000000000000")]);
  // A live read that fails keeps the indexed balance; a coin sold to nothing is dropped.
  assertEquals(await mc.momentCoinBalances(ME, true, net, chain({ balances: { [COIN]: new Error("rpc down") } }).read), [row("308571430114285")]);
  assertEquals(await mc.momentCoinBalances(ME, true, net, chain({ balances: { [COIN]: 0n } }).read), []);
  // Nobody else holds any.
  assertEquals(await mc.momentCoinBalances("GDTCJIP2SGHCVPX6ZMO66KR4E4QIJT7DIGDW7IMCYBY2W3B53B5K3NPN", false, net, offline.read), []);
});

Deno.test("resolveAsset: a Moment's coin is a verified DyorHQ coin, named from the database, with no RPC call", async () => {
  seed();
  assertEquals(await resolveAsset(COIN), { id: COIN, code: "SGDD", name: "Stellar Ghana Demo Day", decimals: 7, contract: COIN, classic: null, kind: "moment", verified: true, logo: null });
  assertEquals((await resolveAsset(PENDING_COIN)).code, "SUNSET");
  assert(asked.some((q) => q.startsWith("select symbol, name from lite.moments where coin = ?")));
});

// ------------------------------------------------------------------------------------------------ look-alikes

/** Published on the contract itself, which takes any ticker of 2 to 10 letters or digits: a coin called USDC, graduated,
 *  and one whose ticker reads as USDC, still collecting. DyorHQ's own publish refuses both (launch_metadata.ts). */
const IMPOSTOR = { ...GRADUATED, nft: C(86), coin: C(87), pool: C(88), symbol: "USDC", name: "USD Coin" };
const LOOKALIKE = { ...COLLECTING, nft: C(89), coin: C(90), symbol: "U5DC", name: "Accra Dollars" };

Deno.test("a Moment's coin whose ticker reads as a listed asset's is not verified and is badged lookAlike, wherever it is named", async () => {
  const pool = { usdcPerCoin: f.ratioText(RESERVES.usdc, RESERVES.coins), supply: SUPPLY };
  const row = f.momentCoinRowOf(IMPOSTOR, pool, PRICES, NOW, net);
  assertEquals([row.code, row.kind, row.verified, row.badges], ["USDC", "moment", false, ["moment", "lookAlike"]]);
  assertEquals([f.momentCoinRowOf(LOOKALIKE, null, PRICES, NOW, net).verified, f.momentCoinRowOf(LOOKALIKE, null, PRICES, NOW, net).badges], [false, ["moment", "lookAlike"]]);

  seed([GRADUATED, COLLECTING, IMPOSTOR, LOOKALIKE]);
  // Its page.
  const page = await m.market(IMPOSTOR.coin, net, NOW);
  assertEquals([page.row.code, page.row.verified, page.row.badges], ["USDC", false, ["moment", "lookAlike"]]);
  // Search: beside the real USDC, never as a verified coin.
  assertEquals((await mc.momentCoinSearch("USDC", net)).map((r) => [r.code, r.verified]), [["USDC", false]]);
  assertEquals((await mc.momentCoinSearch("u5dc", net)).map((r) => [r.code, r.verified]), [["U5DC", false]]);
  assertEquals((await mc.momentCoinSearch("sgdd", net)).map((r) => [r.code, r.verified]), [["SGDD", true]]);
  // The account's balances: its creator holds some.
  const held = await mc.momentCoinBalances(ME, true, net, chain({ balances: { [IMPOSTOR.coin]: 5_0000000n } }).read);
  assertEquals(held.map((b) => [b.code, b.kind, b.verified]), [["USDC", "moment", false]]);
  // The asset lookup Swap and the plans name it by.
  const resolved = await resolveAsset(IMPOSTOR.coin);
  assertEquals([resolved.code, resolved.kind, resolved.verified], ["USDC", "moment", false]);
  assertEquals((await resolveAsset(COIN)).verified, true);
});

// ------------------------------------------------------------------------------------------------ the pool's recorded prices

Deno.test("GET /v1/markets/:id/history charts every price the indexer recorded from the pool, then the price now; complete from graduation", async () => {
  seed();
  POOL_PRICES = RECORDED;
  await f.coinPool(POOL, COIN, NOW, chain().read);
  const usd = (price: string) => Number((Number(price) * 0.9998).toPrecision(6));
  // The reviewer's case: a sell and a buy minutes after graduation, each a point of its own.
  const day = await m.marketHistory(COIN, "day", net, NOW);
  assertEquals(day.points, [
    { t: "2026-10-17T17:00:00.000Z", usd: usd("0.000000259259259259") },
    { t: "2026-10-17T17:03:07.000Z", usd: usd("0.000000240000000000") },
    { t: "2026-10-17T17:04:22.000Z", usd: usd("0.000000291666666666") },
    { t: new Date(NOW).toISOString(), usd: usd("0.000000291666666666") },
  ]);
  assertEquals([day.source, day.complete, day.intervalS], ["pool", true, 900]);
  // A range that starts after the graduation starts with the price it carries in (USDC's quote still under a day old).
  const later = NOW + 23 * 3_600_000;
  POOL_PRICES = [...RECORDED, { event_id: "0004-1", nft: NFT, price: "0.000000300000000000", ts: new Date(later - 3_600_000) }];
  await f.coinPool(POOL, COIN, later, chain().read);
  const next = await m.marketHistory(COIN, "day", net, later);
  assertEquals(next.points.map((p) => p.t), [new Date(later - 86_400_000).toISOString(), new Date(later - 3_600_000).toISOString(), new Date(later).toISOString()]);
  assertEquals(next.points[0].usd, usd("0.000000291666666666"), "the price the day starts at");
  // Read from a later ledger than the graduation's (a gap): not complete.
  POOL_PRICES = RECORDED.slice(2);
  assertEquals((await m.marketHistory(COIN, "day", net, NOW)).complete, false);
  POOL_PRICES = [];
});

Deno.test("the pool's recorded prices: one a bucket past COIN_POINTS_MAX; none, and the Moment's own row, when they can't be read", async () => {
  const buckets: unknown[][] = [];
  replaceSql(fakeSql((q, params) => {
    if (q.startsWith("select distinct on (p.ts) p.ts, p.price, lite.ref_usd_at")) return Array.from({ length: f.COIN_POINTS_MAX + 1 }, (_, i) => ({ ts: new Date(NOW - i), price: "0.0000003", quote_usd: "1" }));
    if (q.startsWith("select min(ts) as first from lite.moment_pool_prices")) return [{ first: GRADUATED.graduated_at }];
    if (q.startsWith("select b.bucket, (select p.price from lite.moment_pool_prices p")) {
      buckets.push(params);
      return [{ bucket: new Date(NOW - 900_000), price: "0.0000003", quote_usd: "1" }, { bucket: new Date(NOW), price: null, quote_usd: "1" }];
    }
    throw new Error(`unexpected query: ${q}`);
  }));
  const many = await f.indexedCoinPoints(GRADUATED, "day", 900, NOW, net);
  assertEquals(many, { points: [{ t: new Date(NOW - 900_000).toISOString(), usd: 3e-7 }], complete: true });
  assertEquals(buckets.length, 1);
  assert(buckets[0].includes("900 seconds"));
  // Before the migration: the table isn't there.
  replaceSql(fakeSql(() => {
    throw new Error('relation "lite.moment_pool_prices" does not exist');
  }));
  assertEquals(await f.indexedCoinPoints(GRADUATED, "day", 900, NOW, net), null);
  // Before graduation there is nothing to read.
  assertEquals(await f.indexedCoinPoints(COLLECTING, "day", 900, NOW, net), { points: [], complete: false });
});

Deno.test("a graduated Moment's row gives its coin's FDV at the pool's latest recorded price; none before the indexer read it", () => {
  // 0.0000003 USDC a coin × 100M coins × 0.9998.
  assertEquals(f.momentRowV2Of({ ...GRADUATED, pool_price: "0.0000003" }, PRICES, NOW, net).fdvUsd, 29.99);
  assertEquals(f.momentRowV2Of({ ...GRADUATED, pool_price: "0.0000003" }, { USDC: { usd: null, stale: true } } as any, NOW, net).fdvUsd, null);
  assert(!("fdvUsd" in f.momentRowV2Of(GRADUATED, PRICES, NOW, net)), "the pool not read yet");
  assert(!("fdvUsd" in f.momentRowV2Of({ ...COLLECTING, pool_price: "0.0000003" }, PRICES, NOW, net)), "before graduation");
});
