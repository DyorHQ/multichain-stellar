// A launch's page is live (WP-46): its price, market cap and progress are what the coin's curve holds now (once
// graduated, its Soroswap pool), read live, so a trade the indexer hasn't read yet already moves them, the viewer's own
// trade the moment it settles; the index's figures stand where the chain holds what it recorded. The public view keeps
// a live read 5 s, and only beside the index's record it was read with, so it never goes back past a trade the indexer
// has recorded. And the page's reads never hang behind the hosted transaction pooler: no read of the page runs beside a
// query without parameters, which is what postgres.js pipelines another query behind when every connection of its pool
// is busy.
import { Address, nativeToScVal, StrKey, Transaction, TransactionBuilder, xdr } from "@stellar/stellar-sdk";
import type postgres from "postgres";
import { assert, assertEquals } from "jsr:@std/assert@1";
import { fakeSql, OTHER, type Row, setTestEnv, USER } from "../fixtures/routes/harness.ts";

setTestEnv();
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { TESTNET } = await import("../../supabase/functions/_shared/networks.ts");
const { env } = await import("../../supabase/functions/_shared/env.ts");
const { forgetReferencePrices } = await import("../../supabase/functions/_shared/refprices.ts");
const lp = await import("../../supabase/functions/_shared/launchpad.ts");

const PAD_V2 = env.network.contracts.launchpadV2!;
const XLM = TESTNET.assets.find((a) => a.id === "XLM")!.contract;
const ME = USER.publicKey();
const C = (n: number) => StrKey.encodeContract(new Uint8Array(32).fill(n) as any);
const COIN = C(41);
const GRADUATED = C(42);
const PAIR = C(43);
const NOW = Date.UTC(2026, 9, 17, 6, 0);
const at = (iso: string) => new Date(iso);

/** The coin as the indexer recorded it after its developer buy: the reserves of testnet's QALNCH after its own. */
const COIN_ROW: Row = {
  token: COIN,
  creator: ME,
  quote: XLM,
  name: "Live Cat",
  symbol: "LIVE",
  uri: "",
  launch_index: null,
  generation: 2,
  nonce: "5",
  phase: "curve",
  supply: "10000000000000000",
  phantom: "20000000000",
  quote_reserve: "20495000000",
  token_reserve: "9758477677482313",
  real_quote: "495000000",
  threshold: "43245553200",
  completed: false,
  graduated: false,
  pair: null,
  last_price: "0.000002100225124999",
  volume_quote: "500000000",
  trades: 1,
  listed: true,
  burned: "0",
  burned_total: "0",
  holders: 1,
  volume_24h: "500000000",
  price_24h: null,
  creator_fees_claimed: "0",
  fee_bps: 100,
  protocol_share_bps: 5000,
  creator_fee_bps: 100,
  created_at: at("2026-10-17T05:00:00.000Z"),
  updated_at: at("2026-10-17T05:00:00.000Z"),
};

/** A coin in its Soroswap pool, as the indexer recorded the pool's last sync. */
const GRADUATED_ROW: Row = {
  ...COIN_ROW,
  token: GRADUATED,
  symbol: "GRAD",
  phase: "graduated",
  completed: true,
  graduated: true,
  pair: PAIR,
  pair_token0_is_launch: false,
  pool_token: "900000000000000",
  pool_quote: "43245553200",
  last_price: "0.000048050614666666",
  burned: "1000000000000000",
  burned_total: "1000000000000000",
};

const QUOTES = [
  {
    ref: "XLM",
    usd: "0.2",
    source: "kraken",
    market: "Kraken XLM/USD",
    change_24h: "0",
    volume_24h_usd: "1",
    quoted_at: new Date(NOW - 60_000),
  },
  {
    ref: "USDC",
    usd: "1",
    source: "kraken",
    market: "Kraken USDC/USD",
    change_24h: "0",
    volume_24h_usd: "1",
    quoted_at: new Date(NOW - 60_000),
  },
];

/** COIN after someone's 50 XLM buy, on the chain and once the indexer records it (lite-indexer/v2_events.ts). */
const BOUGHT = { quote: 20990000000n, tokens: 9528346831824678n, real: 990000000n, phase: 0 };
const BOUGHT_ROW: Row = {
  ...COIN_ROW,
  quote_reserve: "20990000000",
  token_reserve: "9528346831824678",
  real_quote: "990000000",
  last_price: "0.0000022029005",
  volume_quote: "1000000000",
  volume_24h: "1000000000",
  trades: 2,
  updated_at: new Date(NOW + 1_000),
};

/** GRADUATED's pool after a buy of 5,269,394.5 GRAD for 25.4688818 XLM, and the indexer's record of its sync. */
const SWAPPED: [bigint, bigint] = [43500242018n, 894730605485113n];
const SWAPPED_ROW: Row = {
  ...GRADUATED_ROW,
  pool_token: "894730605485113",
  pool_quote: "43500242018",
  last_price: "0.000048618256435315",
  updated_at: new Date(NOW + 1_000),
};

/** What the indexer holds of each coin now. */
let indexed: Row[] = [COIN_ROW, GRADUATED_ROW];

/** The rows each of the page's reads answers. */
function answer(q: string, p: unknown[]): Row[] {
  if (q === "select ref, usd, source, market, change_24h, volume_24h_usd, quoted_at from lite.ref_quotes") {
    return QUOTES;
  }
  if (q.startsWith("select l.*, greatest(l.burned, coalesce(b.burned, 0)) as burned_total")) {
    return indexed.filter((r) => p.includes(r.token));
  }
  // My developer buy, and nothing since: the indexer hasn't read the trades after it.
  if (q.startsWith("select token, side, quote_amount, token_amount from (")) {
    return [{ token: COIN, side: "buy", quote_amount: "500000000", token_amount: "241522322517687" }];
  }
  if (q === "select balance from lite.token_balances where token = ? and address = ?") {
    return [{ balance: "241522322517687" }];
  }
  return [];
}

// ------------------------------------------------------------------------------------------------ the chain, now

const i128 = (n: bigint) => nativeToScVal(n, { type: "i128" });
const struct = (fields: Record<string, xdr.ScVal>) =>
  xdr.ScVal.scvMap(
    Object.keys(fields).sort().map((k) => new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol(k), val: fields[k] })),
  );

/** launchpad-v2's curve of COIN as the chain holds it now, and PAIR's reserves (token_0, token_1: XLM, then GRAD). */
let curveNow = { quote: 20495000000n, tokens: 9758477677482313n, real: 495000000n, phase: 0 };
let reservesNow: [bigint, bigint] = [43245553200n, 900000000000000n];
let rpcDown = false;
/** Each contract call the fake RPC was asked: "<contract> <function>". */
let calls: string[] = [];

globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
  const req = input instanceof Request ? input : new Request(String(input), init);
  if (new URL(req.url).host !== "soroban-testnet.stellar.org") return new Response("offline", { status: 503 });
  const body = await req.json();
  const tx = TransactionBuilder.fromXDR(body.params.transaction, TESTNET.passphrase) as Transaction;
  const call = (tx.operations[0] as any).func.invokeContract() as xdr.InvokeContractArgs;
  const contract = Address.fromScAddress(call.contractAddress()).toString();
  const fn = call.functionName().toString();
  calls.push(`${contract === PAD_V2 ? "launchpad-v2" : contract === PAIR ? "pair" : contract} ${fn}`);
  const ok = (v: xdr.ScVal) =>
    Response.json({
      jsonrpc: "2.0",
      id: body.id,
      result: { latestLedger: 1, results: [{ auth: [], xdr: v.toXDR("base64") }], events: [] },
    });
  if (!rpcDown && contract === PAD_V2 && fn === "get_curve") {
    return ok(struct({
      phantom: i128(20000000000n),
      threshold: i128(43245553200n),
      quote_reserve: i128(curveNow.quote),
      token_reserve: i128(curveNow.tokens),
      real_quote: i128(curveNow.real),
      creator_fees: i128(0n),
      phase: nativeToScVal(curveNow.phase, { type: "u32" }),
      pool: xdr.ScVal.scvVoid(),
    }));
  }
  if (!rpcDown && contract === PAIR && fn === "get_reserves") return ok(xdr.ScVal.scvVec(reservesNow.map(i128)));
  if (!rpcDown && fn === "balance") return ok(i128(241522322517687n));
  return Response.json({
    jsonrpc: "2.0",
    id: body.id,
    result: { latestLedger: 1, error: "HostError: Error(WasmVm, InvalidAction)" },
  });
}) as typeof fetch;

function fresh(): void {
  forgetReferencePrices();
  lp.forgetLaunchReads();
  replaceSql(fakeSql(answer));
  indexed = [COIN_ROW, GRADUATED_ROW];
  curveNow = { quote: 20495000000n, tokens: 9758477677482313n, real: 495000000n, phase: 0 };
  reservesNow = [43245553200n, 900000000000000n];
  rpcDown = false;
  calls = [];
}

const anyone = { address: null, scope: "public" } as const;
const owner = { address: ME, scope: "owner" } as const;

// ------------------------------------------------------------------------------------------------ the price, live

Deno.test("a trade the indexer hasn't read yet: the page's price, market cap and progress are the curve's now", async () => {
  fresh();
  // Someone buys 50 XLM of LIVE: the curve moves; the index still holds the developer buy.
  curveNow = { quote: 20990000000n, tokens: 9528346831824678n, real: 990000000n, phase: 0 };
  const page = await lp.launchDetail(COIN, anyone, undefined, NOW);
  assertEquals([page.launch.priceQuote, page.launch.lastPrice, page.launch.marketCapQuote], [
    "0.0000022029005",
    "0.0000022029005",
    "2202.9005",
  ]);
  assertEquals([page.launch.quoteReserve, page.launch.tokenReserve, page.launch.realQuote], [
    "20990000000",
    "9528346831824678",
    "990000000",
  ]);
  assertEquals(page.launch.progress, 0.0228, "990000000 of 43245553200 raised");
  assertEquals([page.stats?.priceQuote, page.stats?.marketCapQuote, page.stats?.priceUsd], [
    "0.0000022029005",
    "2202.9005",
    4.4058e-7,
  ]);
  // The trades the chart and the list show stay the indexer's: the new trade joins them once it is read.
  assertEquals(page.launch.trades, 1);
});

Deno.test("the viewer's own trade moves the price the moment it settles: the owner's page reads the curve fresh, and values the position at it", async () => {
  fresh();
  const before = await lp.launchDetail(COIN, owner, undefined, NOW);
  assertEquals(
    before.launch.priceQuote,
    "0.000002100225124999",
    "the chain holds what the index recorded: the index's price",
  );
  curveNow = { quote: 20990000000n, tokens: 9528346831824678n, real: 990000000n, phase: 0 };
  const after = await lp.launchDetail(COIN, owner, undefined, NOW + 5_000);
  assertEquals(after.launch.priceQuote, "0.0000022029005");
  // 24,152,232.25 LIVE bought for 50 XLM, held at 0.0000022029005 XLM: worth 53.2049645 XLM, so 3.2049645 XLM up.
  assertEquals(after.you?.pnlQuote, "32049645");
  assertEquals(calls.filter((c) => c === "launchpad-v2 get_curve").length, 2, "a fresh read each time");
});

Deno.test("the public view keeps the curve it read 5 s while the index stands, then reads the trade", async () => {
  fresh();
  await lp.launchDetail(COIN, anyone, undefined, NOW);
  curveNow = BOUGHT;
  assertEquals(
    (await lp.launchDetail(COIN, anyone, undefined, NOW + 4_999)).launch.priceQuote,
    "0.000002100225124999",
  );
  assertEquals((await lp.launchDetail(COIN, anyone, undefined, NOW + 5_000)).launch.priceQuote, "0.0000022029005");
  assertEquals(calls.filter((c) => c === "launchpad-v2 get_curve").length, 2, "one read kept, then one fresh");
});

Deno.test("a signed-out viewer's next read, 20 s on, has a trade the indexer hasn't read yet", async () => {
  fresh();
  assertEquals((await lp.launchDetail(COIN, anyone, undefined, NOW)).launch.priceQuote, "0.000002100225124999");
  curveNow = BOUGHT;
  const next = await lp.launchDetail(COIN, anyone, undefined, NOW + 20_000);
  assertEquals([next.launch.priceQuote, next.launch.realQuote, next.launch.progress], [
    "0.0000022029005",
    "990000000",
    0.0228,
  ]);
});

Deno.test("the public view never goes back past the index: a trade it recorded since the curve was read is read fresh", async () => {
  for (const later of [1_000, 20_000]) {
    fresh();
    assertEquals((await lp.launchDetail(COIN, anyone, undefined, NOW)).launch.priceQuote, "0.000002100225124999");
    // Someone buys, and the indexer records it, while the public view still keeps the curve it read before.
    curveNow = BOUGHT;
    indexed = [BOUGHT_ROW, GRADUATED_ROW];
    const page = await lp.launchDetail(COIN, anyone, undefined, NOW + later);
    assertEquals([page.launch.priceQuote, page.launch.realQuote, page.launch.progress, page.launch.trades], [
      "0.0000022029005",
      "990000000",
      0.0228,
      2,
    ], `${later} ms on`);
    assertEquals([page.stats?.priceQuote, page.curve?.realQuote, page.curve?.quoteReserve], [
      "0.0000022029005",
      "990000000",
      "20990000000",
    ]);
    assertEquals(calls.filter((c) => c === "launchpad-v2 get_curve").length, 2, "the curve read again");
  }
});

Deno.test("nor past the index's pool: a swap it recorded since the pool was read is read fresh", async () => {
  for (const later of [1_000, 20_000]) {
    fresh();
    assertEquals((await lp.launchDetail(GRADUATED, anyone, undefined, NOW)).launch.priceQuote, "0.000048050614666666");
    reservesNow = SWAPPED;
    indexed = [COIN_ROW, SWAPPED_ROW];
    const page = await lp.launchDetail(GRADUATED, anyone, undefined, NOW + later);
    assertEquals(page.launch.priceQuote, "0.000048618256435315", `${later} ms on`);
    assertEquals(calls.filter((c) => c === "pair get_reserves").length, 2, "the pool read again");
  }
});

Deno.test("a read kept beside the index's latest record answers 5 s, then the chain's newer trade shows", async () => {
  fresh();
  curveNow = BOUGHT;
  indexed = [BOUGHT_ROW, GRADUATED_ROW];
  assertEquals((await lp.launchDetail(COIN, anyone, undefined, NOW)).launch.priceQuote, "0.0000022029005");
  // A second buy the indexer hasn't read: the read kept beside the index's record stands its 5 s, then the chain's.
  curveNow = { quote: 21485000000n, tokens: 9309050488727929n, real: 1485000000n, phase: 0 };
  assertEquals((await lp.launchDetail(COIN, anyone, undefined, NOW + 4_000)).launch.priceQuote, "0.0000022029005");
  assertEquals((await lp.launchDetail(COIN, anyone, undefined, NOW + 6_000)).launch.priceQuote, "0.000002307969005648");
  assertEquals(calls.filter((c) => c === "launchpad-v2 get_curve").length, 2);
});

Deno.test("once graduated, the price is the pool's now: a swap the indexer hasn't read yet moves it", async () => {
  fresh();
  const synced = await lp.launchDetail(GRADUATED, owner, undefined, NOW);
  assertEquals(synced.launch.priceQuote, "0.000048050614666666", "the pool holds what the index recorded");
  // A buy of GRAD in the pool: its token_1 (GRAD) leaves, XLM comes in.
  reservesNow = [43500242018n, 894730605485113n];
  const page = await lp.launchDetail(GRADUATED, owner, undefined, NOW + 5_000);
  assertEquals([page.launch.priceQuote, page.launch.graduated, page.launch.phase], [
    "0.000048618256435315",
    true,
    "graduated",
  ]);
  assertEquals(page.launch.marketCapQuote, "43756.4307917", "the price × the 900M left after the graduation burn");
  assertEquals(calls.filter((c) => c === "pair get_reserves").length, 2);
});

Deno.test("the index's price stands where the chain can't say: a read that failed, a rescued launch, a pool of unknown side", async () => {
  fresh();
  rpcDown = true;
  assertEquals((await lp.launchDetail(COIN, anyone, undefined, NOW)).launch.priceQuote, "0.000002100225124999");
  assertEquals((await lp.launchDetail(GRADUATED, anyone, undefined, NOW)).launch.priceQuote, "0.000048050614666666");
  const moved = { quote_reserve: 20990000000n, token_reserve: 9528346831824678n, real_quote: 990000000n };
  assertEquals(
    lp.withLiveReserves({ ...COIN_ROW, phase: "rescued" }, { ...moved, phase: 0 }, null).last_price,
    COIN_ROW.last_price,
    "refunds pay a fixed rate",
  );
  assertEquals(
    lp.withLiveReserves(COIN_ROW, { ...moved, phase: 3 }, null).last_price,
    COIN_ROW.last_price,
    "rescued since",
  );
  assertEquals(
    lp.withLiveReserves(COIN_ROW, { ...moved, phase: 2, graduated: true }, null).last_price,
    COIN_ROW.last_price,
    "graduated since: the pool's price comes with the indexer's record",
  );
  fresh();
  replaceSql(
    fakeSql((q, p) => answer(q, p).map((r) => (r.token === GRADUATED ? { ...r, pair_token0_is_launch: null } : r))),
  );
  await lp.launchDetail(GRADUATED, anyone, undefined, NOW);
  assertEquals(calls, ["launchpad-v2 get_curve"], "no side, no pool read");
});

// ------------------------------------------------------------------------------------------------ never pipelined

/** A query the tracing stand-in ran: its text, how many parameters it has, and the queries running when it started. */
interface Traced {
  text: string;
  params: number;
  beside: { text: string; params: number }[];
}

class TracedQuery implements PromiseLike<Row[]> {
  constructor(
    readonly text: string,
    readonly params: unknown[],
    private readonly run: (q: TracedQuery) => Promise<Row[]>,
  ) {}

  then<A = Row[], B = never>(
    ok?: ((rows: Row[]) => A | PromiseLike<A>) | null,
    fail?: ((err: unknown) => B | PromiseLike<B>) | null,
  ): Promise<A | B> {
    return this.run(this).then(ok, fail);
  }
}

/** fakeSql's stand-in for postgres.js, whose queries each take 3 ms: what each query ran beside is recorded. */
function tracingSql(respond: (q: string, p: unknown[]) => Row[]): { sql: postgres.Sql; traced: Traced[] } {
  const traced: Traced[] = [];
  const running: TracedQuery[] = [];
  const run = async (q: TracedQuery) => {
    traced.push({
      text: q.text,
      params: q.params.length,
      beside: running.map((r) => ({ text: r.text, params: r.params.length })),
    });
    running.push(q);
    await new Promise((r) => setTimeout(r, 3));
    running.splice(running.indexOf(q), 1);
    return respond(q.text, q.params);
  };
  const tag = (strings: TemplateStringsArray, ...values: unknown[]) => {
    let text = strings[0];
    const params: unknown[] = [];
    values.forEach((v, i) => {
      if (v instanceof TracedQuery) {
        text += v.text;
        params.push(...v.params);
      } else {
        text += "?";
        params.push(v);
      }
      text += strings[i + 1];
    });
    return new TracedQuery(text.replace(/\s+/g, " ").trim(), params, run);
  };
  const sql: any = Object.assign(tag, {
    json: (v: unknown) => v,
    begin: async (fn: (tx: unknown) => unknown) => await fn(sql),
    end: async () => {},
  });
  return { sql: sql as postgres.Sql, traced };
}

Deno.test("no read of a launch's page runs beside a query without parameters, which postgres.js pipelines the hosted pooler's unanswered reads behind", async () => {
  for (const viewer of [anyone, { address: ME, scope: "public" } as const, owner]) {
    for (const candles of [undefined, "5m"]) {
      fresh();
      const { sql, traced } = tracingSql(answer);
      replaceSql(sql);
      await lp.launchDetail(COIN, viewer, candles, NOW);
      const view = `${viewer.scope}, ${viewer.address ? "a viewer" : "nobody"}, ${candles ?? "no candles"}`;
      assert(
        traced.some((t) => t.params === 0 && t.text.includes("from lite.ref_quotes")),
        `the reference prices are read (${view})`,
      );
      for (const t of traced) {
        const lone = t.params === 0 ? t.beside : t.beside.filter((b) => b.params === 0);
        assertEquals(lone, [], `${t.text.slice(0, 70)} (${view})`);
      }
      assert(traced.some((t) => t.beside.length > 0), `the page's other reads still run together (${view})`);
    }
  }
});
