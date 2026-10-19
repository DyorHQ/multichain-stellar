// Holdings (_shared/holdings.ts; docs/DESIGN-stellar-parity.md §6.5, §12.5), against figures worked out by hand for an
// account with 100 XLM ($0.20, +5% on the day), USDC enabled and empty, 3 of Blend's test USDC ($1), some EURC from an
// issuer outside the registry (no price), 50 XLM in Blend, 1,000 of a launch token at 0.025 XLM (+25%) and an edition:
// - spot: XLM, then the registry's enabled assets, then other trustlines, unverified and named by their issuer; a
//   launch token only under launch;
// - totals: each part's value, the total only when every part was read; Moments worth 0; a part that fails is
//   "failed", its total null, the total null and complete false;
// - change24h: Σ value × c / (1 + c), over the value a day ago, complete only with every holding priced;
// - launch: the owner's balances read live, at most 50 at once, the indexed one (stale) when a read fails, a token
//   whose live balance is 0 left out; the public view reads the indexed ones only, with no balance() call, and is kept
//   15 s. Its one read over RPC is Earn's: what the account supplies to each Blend pool, an on-chain fact §6.5 keeps;
//   a look-alike (anyone can send a launch token to any account) says so, with the ticker it reads as;
// - exists: Horizon's answer, or RPC's when Horizon can't read the account, and a 502 when neither can tell;
// - moments v2: every Moment the account has a stake in (editions, the coin in the account, coins owed as a collector
//   and as the creator), with DyorHQ's metadata, its editions beside v1's, and its coins worth their pool's price once
//   graduated: the owner's coins in the account and owed read live together, at one ledger (an index that trails a
//   claim never counts its coins twice), the public view's indexed, less the claims whose coins the coin's index holds
//   before the Moments' index does, each pool read once in 30 s for every caller, and the coin's 24-hour change against
//   the price recorded from its pool a day before.
import { Address, Keypair, nativeToScVal, SorobanDataBuilder, StrKey, Transaction, TransactionBuilder, xdr } from "@stellar/stellar-sdk";
import { assert, assertEquals } from "jsr:@std/assert@1";
import { fakeSql, OTHER, type Row, setTestEnv, USER } from "../fixtures/routes/harness.ts";

setTestEnv();
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { TESTNET } = await import("../../supabase/functions/_shared/networks.ts");
const { replacePools } = await import("../../supabase/functions/_shared/earn.ts");
const { forgetReferencePrices } = await import("../../supabase/functions/_shared/refprices.ts");
const { claimsAhead, forgetPoolPrices, forgetPublicHoldings, holdings, LIVE_READS, owedCoins, pairPrice, POOL_PRICE_TTL_MS, publicHoldings } = await import("../../supabase/functions/_shared/holdings.ts");
const { env } = await import("../../supabase/functions/_shared/env.ts");

const PASS = TESTNET.passphrase;
const XLM = TESTNET.assets.find((a) => a.id === "XLM")!;
const USDC = TESTNET.assets.find((a) => a.id === "USDC")!;
const BUSDC = TESTNET.assets.find((a) => a.id === "BUSDC")!;
const POOL = TESTNET.contracts.blendPools[0];
const ME = USER.publicKey();
const EURC_ISSUER = OTHER.publicKey();
const EURC = `EURC:${EURC_ISSUER}`;
const NOW = Date.UTC(2026, 9, 14, 9, 41);
const DAY = 86_400_000;
/** The nth launch token's contract id. */
function token(n: number): string {
  return contract(200, n);
}

/** A contract id of its own for each (kind, n). */
function contract(kind: number, n: number): string {
  const id = new Uint8Array(32);
  id[0] = kind;
  id[1] = n;
  return StrKey.encodeContract(id as any);
}

/** The v2 Moments: the nth Moment's NFT, coin and pool. */
const nft = (n: number) => contract(210, n);
const coin = (n: number) => contract(211, n);
const pool = (n: number) => contract(212, n);
const MOMENTS_V2 = env.network.contracts.momentsV2!;

// ------------------------------------------------------------------------------------------------ the world

const world = {
  horizonDown: false,
  /** RPC answers no account read (the ledger-entry read getAccount makes). */
  rpcDown: false,
  missing: false,
  poolsDown: false,
  launchesDown: false,
  momentsDown: false,
  /** Launch tokens held: their count, and the live reads that fail (every tenth) or answer 0 (the second). */
  launches: 1,
  /** The first launch token held is a look-alike: its ticker, U5DC, reads as USDC. */
  lookAlike: false,
  manyReads: false,
  /** RPC requests: the launch tokens' balance() reads and, when Horizon is down, the account's. */
  rpcCalls: 0,
  inFlight: 0,
  mostInFlight: 0,
  /** Blend's pools read for what the account supplies (each an RPC read in Blend's SDK, which the stand-in replaces). */
  poolReads: 0,
  queries: 0,
  /** The account's v2 Moments (`momentsV2World`), or none. */
  momentsV2: false,
  /** The coin's live balance() read fails. */
  coinReadFails: false,
  /** The index trails a claim of 10M coins the account made as a collector (and, when the Moment is its own, of 2M as
   *  its creator): lite.moment_positions doesn't have it yet. */
  claimLag: false,
  /** The graduated Moment is the account's own (its creator, 2M of its allocation claimed on chain). */
  ownMoment: false,
  /** The graduated Moment's coin is a look-alike: its ticker, U5DC, reads as USDC. */
  lookAlikeMoment: false,
  /** The next balance() reads of the coin answer at a later ledger than the vesting reads beside them. */
  laterBalanceReads: 0,
  /** A Moment published without DyorHQ's metadata, of which the account holds an edition. */
  unlisted: false,
  /** The vesting views read: position and ledger. */
  vestingReads: 0,
  /** The Moment pools' reads: get_reserves and token_0, and whether they fail. */
  pairReads: 0,
  pairDown: false,
};

function reset(): void {
  Object.assign(world, { horizonDown: false, rpcDown: false, missing: false, poolsDown: false, launchesDown: false, momentsDown: false, launches: 1, lookAlike: false, manyReads: false, rpcCalls: 0, inFlight: 0, mostInFlight: 0, poolReads: 0, queries: 0, momentsV2: false, coinReadFails: false, claimLag: false, ownMoment: false, lookAlikeMoment: false, laterBalanceReads: 0, unlisted: false, vestingReads: 0, pairReads: 0, pairDown: false });
  forgetReferencePrices();
  forgetPublicHoldings();
  forgetPoolPrices();
}

const trustline = (asset: string, balance: string) => {
  const [code, issuer] = asset.split(":");
  return { balance, limit: "1000.0000000", buying_liabilities: "0.0000000", selling_liabilities: "0.0000000", asset_type: "credit_alphanum4", asset_code: code, asset_issuer: issuer };
};

const answer = (v: xdr.ScVal, latestLedger = 1) => ({
  latestLedger,
  minResourceFee: "1000",
  transactionData: new SorobanDataBuilder().setResources(1_000_000, 1_000, 1_000).setResourceFee(1_000).build().toXDR("base64"),
  results: [{ auth: [], xdr: v.toXDR("base64") }],
  events: [],
});

/** An i128 struct field as a contract answers it: a map of symbols. */
const struct = (fields: Record<string, bigint>) =>
  xdr.ScVal.scvMap(Object.keys(fields).sort().map((k) => new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol(k), val: nativeToScVal(fields[k], { type: "i128" }) })));

/** A launch token's live balance: 1,000 (or, among many, every tenth read failing and the second token at 0); a Moment
 *  coin's (30M of the first Moment's), its vesting on chain (the first Moment: 50M promised to the account as a collector,
 *  30M of it claimed; as its creator, when it is the account's own, 2M of its allocation claimed), and its pool's
 *  reserves and first token. */
function balanceRead(params: { transaction: string }) {
  const tx = TransactionBuilder.fromXDR(params.transaction, PASS) as Transaction;
  const call = (tx.operations[0] as any).func.invokeContract();
  const contract = Address.fromScAddress(call.contractAddress()).toString();
  const fn = call.functionName().toString();
  if (contract === coin(1) && fn === "balance") {
    if (world.coinReadFails) return { latestLedger: 1, error: "HostError: Error(Storage, MissingValue)" };
    const later = world.laterBalanceReads > 0;
    if (later) world.laterBalanceReads--;
    return answer(nativeToScVal(300_000_000_000_000n, { type: "i128" }), later ? 2 : 1);
  }
  if (contract === MOMENTS_V2 && (fn === "position" || fn === "ledger")) {
    world.vestingReads++;
    const moment = Address.fromScVal(call.args()[0]).toString();
    if (fn === "ledger") return answer(struct({ creator_claimed: moment === nft(1) && world.ownMoment ? 20_000_000_000_000n : 0n }));
    // A Moment it never collected: Position's default.
    if (moment !== nft(1)) return answer(struct({ entitlement: 0n, claimed: 0n }));
    return answer(struct({ entitlement: 500_000_000_000_000n, claimed: 300_000_000_000_000n }));
  }
  if (contract === pool(1) && (fn === "get_reserves" || fn === "token_0")) {
    world.pairReads++;
    if (world.pairDown) return { latestLedger: 1, error: "HostError: Error(Storage, MissingValue)" };
    // 10 USDC against 10M coins, USDC first: 0.000001 USDC a coin.
    if (fn === "token_0") return answer(new Address(USDC.contract).toScVal());
    return answer(xdr.ScVal.scvVec([nativeToScVal(100_000_000n, { type: "i128" }), nativeToScVal(100_000_000_000_000n, { type: "i128" })]));
  }
  const n = Array.from({ length: world.launches }, (_, i) => i).find((i) => token(i) === contract);
  if (n === undefined || (world.manyReads && n % 10 === 9)) return { latestLedger: 1, error: "HostError: Error(Storage, MissingValue)" };
  return answer(nativeToScVal(world.manyReads && n === 1 ? 0n : 10_000_000_000n, { type: "i128" }));
}

/** The account's ledger entry, as RPC's getLedgerEntries answers getAccount (none when it doesn't exist). */
function accountRead(params: { keys: string[] }) {
  if (world.missing) return { entries: [], latestLedger: 1 };
  const key = xdr.LedgerKey.fromXDR(params.keys[0], "base64");
  const id = Keypair.fromPublicKey(StrKey.encodeEd25519PublicKey(key.account().accountId().ed25519())).xdrAccountId();
  const val = xdr.LedgerEntryData.account(
    new xdr.AccountEntry({
      accountId: id,
      balance: xdr.Int64.fromString("1000000000"),
      seqNum: xdr.Int64.fromString("1"),
      numSubEntries: 3,
      inflationDest: null,
      flags: 0,
      homeDomain: "",
      thresholds: Buffer.from([1, 0, 0, 0]),
      signers: [],
      ext: new xdr.AccountEntryExt(0),
    }),
  );
  return { entries: [{ key: params.keys[0], xdr: val.toXDR("base64"), lastModifiedLedgerSeq: 1 }], latestLedger: 1 };
}

globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
  const req = input instanceof Request ? input : new Request(String(input), init);
  const url = new URL(req.url);
  if (url.host === "horizon-testnet.stellar.org" && url.pathname === `/accounts/${ME}`) {
    if (world.horizonDown) return new Response("down", { status: 500 });
    if (world.missing) return Response.json({ title: "Resource Missing", status: 404 }, { status: 404 });
    return Response.json({
      id: ME,
      account_id: ME,
      sequence: "1",
      subentry_count: 3,
      num_sponsoring: 0,
      num_sponsored: 0,
      signers: [],
      balances: [
        trustline(EURC, "7.0000000"),
        trustline(BUSDC.classic!, "3.0000000"),
        trustline(USDC.classic!, "0.0000000"),
        { balance: "100.0000000", buying_liabilities: "0.0000000", selling_liabilities: "0.0000000", asset_type: "native" },
      ],
    });
  }
  if (url.host === "horizon-testnet.stellar.org" && url.pathname === "/ledgers") {
    return Response.json({ _embedded: { records: [{ base_reserve_in_stroops: 5_000_000, base_fee_in_stroops: 100 }] }, _links: {} });
  }
  if (url.host === "soroban-testnet.stellar.org") {
    world.rpcCalls++;
    world.inFlight++;
    world.mostInFlight = Math.max(world.mostInFlight, world.inFlight);
    try {
      const body = await req.json();
      await new Promise((r) => setTimeout(r, 2));
      if (body.method === "getLedgerEntries") {
        if (world.rpcDown) return new Response("down", { status: 503 });
        return Response.json({ jsonrpc: "2.0", id: body.id, result: accountRead(body.params) });
      }
      return Response.json({ jsonrpc: "2.0", id: body.id, result: balanceRead(body.params) });
    } finally {
      world.inFlight--;
    }
  }
  return new Response("offline", { status: 503 });
}) as typeof fetch;

const reserves = () => new Map([[XLM.contract, { decimals: 7, supplyApy: 0.031, borrowApy: 0.054, utilization: 0.61, supplied: 10n ** 15n, borrowed: 10n ** 14n }]]);
replacePools({
  read: () => Promise.resolve({ status: 0, reserves: reserves() }),
  supplies: () => {
    world.poolReads++;
    return world.poolsDown ? Promise.reject(new Error("RPC down")) : Promise.resolve({ state: { status: 0, reserves: reserves() }, supplied: new Map([[XLM.contract, { supply: 500_000_000n, collateral: 0n }]]) });
  },
});

/** A launch on its curve at 0.025 XLM, 0.02 a day ago, made two days ago; the account holds 1,000 of it, indexed. */
function launchRow(n: number): Row {
  const lookAlike = world.lookAlike && n === 0;
  return {
    token: token(n),
    creator: OTHER.publicKey(),
    quote: XLM.contract,
    name: `Coin ${n}`,
    symbol: lookAlike ? "U5DC" : `CN${n}`,
    uri: "",
    supply: "10000000000000000",
    burned: "0",
    quote_reserve: "300000000000",
    token_reserve: "9000000000000000",
    real_quote: "10000000000",
    threshold: "50000000000",
    completed: false,
    graduated: false,
    pair: null,
    last_price: "0.025",
    volume_quote: "0",
    trades: 1,
    image_url: null,
    look_alike: lookAlike,
    created_at: new Date(NOW - 2 * DAY),
    indexed_balance: "10000000000",
    price_24h: "0.02",
  };
}

/** A v2 Moment as lite.moments has it (generation 2 of the main stack), published by OTHER unless `creator` says. */
function momentV2Row(n: number, state: string, more: Row = {}): Row {
  const graduated = state === "graduated";
  return {
    generation: 2, contract: MOMENTS_V2, nft: nft(n), number: n + 3, creator: OTHER.publicKey(), uri: "", name: `Moment ${n}`, symbol: `MO${n}`,
    title: `Moment ${n} title`, description: null, place: null, taken_at: null, taken_on: null, media_url: `https://example.org/${n}.jpg`,
    media_type: "image", poster_url: null, price: "100000000", quote: USDC.contract, threshold: "100000000", total_gross: "100000000",
    reserve: "0", minted: 2, collects: 2, collectors: 1, creator_alloc_bps: 1000, platform_bps: 500, royalty_bps: 500,
    deadline: new Date(NOW + 30 * DAY), state, completed_at: graduated ? new Date(NOW - DAY) : null, coin: coin(n),
    pool: graduated ? pool(n) : null, durations: null, created_at: new Date(NOW - 2 * DAY - n), graduated_at: graduated ? new Date(NOW - DAY) : null,
    expired_at: state === "expired" ? new Date(NOW - DAY) : null, expiry_creator_share: null, expiry_treasury_share: null, ...more,
  };
}

/** The account's v2 Moments, newest first:
 *  1. graduated, OTHER's (or, `ownMoment`, its own), its coin MO1 (or, `lookAlikeMoment`, U5DC): it holds editions 1
 *     and 2 and 25M coins (indexed; 30M live), was promised 50M as a collector and claimed 30M (indexed: 20M while the
 *     index trails the last claim);
 *  2. collecting, its own: no edition, its 10M coins as the creator (10% of the supply) owed, not trading yet;
 *  3. expired, OTHER's: it holds edition 7, and is owed nothing (the coin never existed);
 *  4. expired, its own, with nothing left: not listed;
 *  5. (`unlisted`) published by OTHER without DyorHQ's metadata: it holds edition 9. The query leaves it out. */
function momentsV2World(q: string): Row[] | null {
  if (q.startsWith("select m.* from lite.moments m where m.generation = 2 and m.contract = ? and ") && q.includes("(m.creator = ?")) {
    if (!world.momentsV2) return [];
    const rows = [
      momentV2Row(1, "graduated", { ...(world.ownMoment ? { creator: ME } : {}), ...(world.lookAlikeMoment ? { symbol: "U5DC" } : {}) }),
      momentV2Row(2, "collecting", { creator: ME, pool: null }),
      momentV2Row(3, "expired"),
      momentV2Row(4, "expired", { creator: ME }),
      ...(world.unlisted ? [momentV2Row(5, "collecting", { title: null, name: "Free Airdrop", coin: null, pool: null })] : []),
    ];
    return q.includes("and m.title is not null and") ? rows.filter((r) => r.title !== null) : rows;
  }
  if (q.startsWith("select e.contract as nft, e.token_id from lite.moment_editions e where e.owner = ?")) {
    return world.momentsV2 ? [{ nft: nft(1), token_id: 1 }, { nft: nft(1), token_id: 2 }, { nft: nft(3), token_id: 7 }, ...(world.unlisted ? [{ nft: nft(5), token_id: 9 }] : [])] : [];
  }
  if (q.startsWith("select p.nft, p.entitlement, p.collector_claimed, p.creator_claimed from lite.moment_positions p where p.account = ?")) {
    if (!world.momentsV2) return [];
    const creatorClaimed = world.ownMoment && !world.claimLag ? "20000000000000" : "0";
    return [{ nft: nft(1), entitlement: "500000000000000", collector_claimed: world.claimLag ? "200000000000000" : "300000000000000", creator_claimed: creatorClaimed }];
  }
  if (q.startsWith("select b.coin, b.balance from lite.moment_coin_balances b where b.address = ?")) {
    return world.momentsV2 ? [{ coin: coin(1), balance: "250000000000000" }] : [];
  }
  // The coins' index holds every claim's mint: the 30M claimed as a collector and, of its own Moment, the 2M as creator.
  if (q.startsWith("select c.contract as coin, sum((case jsonb_typeof(c.data) when 'object' then c.data ->> 'amount' else c.data #>> '{}' end)::numeric) as minted from lite.v2_events c where c.kind = 'mint' and c.topics ->> 1 = ?")) {
    return world.momentsV2 ? [{ coin: coin(1), minted: world.ownMoment ? "320000000000000" : "300000000000000" }] : [];
  }
  // The first Moment's pool a day ago, as the indexer recorded it: 0.0000008 USDC a coin, USDC at $1.
  if (q.startsWith("select p.price, lite.ref_usd_at(?, ?::timestamptz) as quote_usd from lite.moment_pool_prices p where p.nft = ? and p.ts <= ?")) {
    return world.momentsV2 ? [{ price: "0.0000008", quote_usd: "1" }] : [];
  }
  return null;
}

replaceSql(fakeSql((q) => {
  world.queries++;
  const v2 = momentsV2World(q);
  if (v2) return v2;
  if (q === "select ref, usd, source, market, change_24h, volume_24h_usd, quoted_at from lite.ref_quotes") {
    return [
      { ref: "XLM", usd: "0.2", source: "kraken", market: "Kraken XLM/USD", change_24h: "0.05", volume_24h_usd: "1", quoted_at: new Date(NOW) },
      { ref: "USDC", usd: "1", source: "kraken", market: "Kraken USDC/USD", change_24h: "0", volume_24h_usd: "1", quoted_at: new Date(NOW) },
    ];
  }
  if (q.startsWith("select ref, lite.ref_usd_at(ref, ?) as usd from unnest(")) return [{ ref: "XLM", usd: "0.2" }, { ref: "USDC", usd: "1" }];
  if (q.startsWith("select asset, home_domain, name, image from lite.asset_directory")) return [{ asset: EURC, home_domain: "euro.example.org", name: "Euro Coin", image: null }];
  if (q.startsWith("select kind, intent, result from lite.tx_log")) {
    return [{ kind: "earn_deposit", intent: { kind: "earn_deposit", summary: "", spend: { [XLM.contract]: "490000000" }, calls: [{ contract: POOL.id, fn: "submit" }] } }];
  }
  if (q.startsWith("select l.*, coalesce(tb.balance, 0) as indexed_balance")) {
    if (world.launchesDown) throw new Error("the launch read failed");
    return Array.from({ length: world.launches }, (_, i) => launchRow(i));
  }
  if (q.startsWith("select token, side, quote_amount, token_amount from (")) return [];
  if (q.includes("from lite.moment_editions e join lite.moments m")) {
    if (world.momentsDown) throw new Error("the editions read failed");
    return [{ token_id: 4, moment_id: 2, contract: "CCWP4LEV74P26RQ44EG4BBC2BD66YMDTFTR4UNCEINOSXEMG2GQA2YIR", title: "Dusk", media_url: null, poster_url: null, media_type: "image" }];
  }
  throw new Error(`unexpected query: ${q}`);
}));

/** Runs `fn` with warnings held back: a part that fails logs one. */
async function quietly<T>(fn: () => Promise<T>): Promise<T> {
  const warn = console.warn;
  console.warn = () => {};
  try {
    return await fn();
  } finally {
    console.warn = warn;
  }
}

// ------------------------------------------------------------------------------------------------ the parts

Deno.test("spot: XLM, the registry's enabled assets (one empty, the test USDC badged), then other trustlines, unverified", async () => {
  reset();
  const h = await holdings(ME, "owner", NOW);
  assertEquals(h.spot.map((r) => [r.id, r.kind, r.balance, r.verified, r.badges, r.name, r.priceUsd, r.valueUsd, r.change24h]), [
    ["XLM", "registry", "1000000000", true, [], "Stellar Lumens", 0.2, 20, 0.05],
    ["USDC", "registry", "0", true, [], "USD Coin", 1, 0, 0],
    ["BUSDC", "registry", "30000000", true, ["testAsset"], "Blend test USDC", 1, 3, 0],
    [EURC, "classic", "70000000", false, ["unverified"], "Euro Coin", null, null, null],
  ]);
  // A launch token is counted under launch only.
  assertEquals([h.launch.map((l) => l.symbol), h.spot.some((r) => r.contract === h.launch[0].token)], [["CN0"], false]);
  assertEquals([h.exists, h.xlm?.minBalance, h.moments.count], [true, "25000000", 1]);
});

Deno.test("totals and the 24-hour change, worked out by hand", async () => {
  reset();
  const h = await holdings(ME, "owner", NOW);
  // Spot $20 + $0 + $3 (EURC unpriced), Earn 50 XLM $10, the launch 1,000 × 0.025 XLM × $0.20 = $5, Moments 0.
  assertEquals(h.totals, { spot: 23, earn: 10, launch: 5, moments: 0, total: 38, complete: true });
  // Moved: 20 × 0.05/1.05 + 3 × 0 + 10 × 0.05/1.05 + 5 × 0.25/1.25 = 2.428571; a day ago 38 − 2.428571. EURC has no
  // price, so the change isn't complete.
  const moved = (20 * 0.05) / 1.05 + (10 * 0.05) / 1.05 + (5 * 0.25) / 1.25;
  assertEquals(h.change24h, { usd: 2.43, pct: Math.round((moved / (38 - moved)) * 1e4) / 1e4, complete: false });
  assertEquals(h.change24h.pct, 0.0683);
  assertEquals(h.parts, { spot: "ok", earn: "ok", launch: "ok", moments: "ok" });
});

Deno.test("totals.total is null and complete false when any part fails; the others still answer", async () => {
  for (const [part, fail] of [["spot", "horizonDown"], ["earn", "poolsDown"], ["launch", "launchesDown"], ["moments", "momentsDown"]] as const) {
    reset();
    world[fail] = true;
    const h = await quietly(() => holdings(ME, "owner", NOW));
    assertEquals([h.parts[part], h.totals[part], h.totals.total, h.totals.complete], ["failed", null, null, false], part);
    assertEquals(h.change24h, { usd: null, pct: null, complete: false }, part);
    const read = { spot: h.spot.length > 0, earn: h.earn.length > 0, launch: h.launch.length > 0, moments: h.moments.count > 0 };
    assertEquals(read, { spot: part !== "spot", earn: part !== "earn", launch: part !== "launch", moments: part !== "moments" }, part);
    for (const other of ["spot", "earn", "launch", "moments"] as const) if (other !== part) assertEquals(h.parts[other], "ok", `${part}: ${other}`);
  }
});

Deno.test("exists: when Horizon can't read the account, RPC says whether it does; when neither can, 502, never false", async () => {
  reset();
  world.horizonDown = true;
  const read = await quietly(() => holdings(ME, "owner", NOW));
  // One RPC read for the account, one for the launch token's balance.
  assertEquals([read.exists, read.xlm, read.parts.spot, world.rpcCalls], [true, null, "failed", 2]);
  reset();
  world.horizonDown = true;
  world.missing = true;
  const missing = await quietly(() => holdings(ME, "owner", NOW));
  assertEquals([missing.exists, missing.parts.spot], [false, "failed"]);
  reset();
  world.horizonDown = true;
  world.rpcDown = true;
  const err = await quietly(() => holdings(ME, "owner", NOW)).then(() => null, (e) => e);
  assertEquals([err?.status, err?.code], [502, "rpc_unavailable"]);
  // Horizon answers: RPC isn't asked.
  reset();
  world.rpcDown = true;
  assertEquals((await holdings(ME, "owner", NOW)).exists, true);
});

Deno.test("an account that doesn't exist: nothing in spot, no XLM position, but the parts are read", async () => {
  reset();
  world.missing = true;
  const h = await holdings(ME, "owner", NOW);
  assertEquals([h.exists, h.xlm, h.spot, h.totals.spot, h.totals.complete], [false, null, [], 0, true]);
});

Deno.test("launch: the owner's balances are read live, at most 50 at once; a failed read keeps the indexed balance, stale", async () => {
  reset();
  world.launches = 60;
  world.manyReads = true;
  const h = await holdings(ME, "owner", NOW);
  assertEquals(world.rpcCalls, 60);
  assert(world.mostInFlight <= LIVE_READS && world.mostInFlight > 1, `${world.mostInFlight} reads at once`);
  // The second token's live balance is 0: it is left out. Every tenth read failed: the indexed balance, stale.
  assertEquals(h.launch.length, 59);
  assertEquals(h.launch.filter((l) => l.stale).map((l) => l.symbol), Array.from({ length: 6 }, (_, i) => `CN${i * 10 + 9}`));
  assert(h.launch.every((l) => l.balance === "10000000000"));
});

Deno.test("launch: a look-alike someone sent the account says so, with the ticker it reads as, in both views; any other coin says it isn't one", async () => {
  reset();
  world.launches = 2;
  world.lookAlike = true;
  const views = [await holdings(ME, "owner", NOW), await publicHoldings(ME, NOW)];
  for (const h of views) {
    assertEquals(h.launch.map((l) => [l.symbol, l.lookAlike, l.imitates]), [["U5DC", true, "USDC"], ["CN1", false, undefined]], h.view);
    assert(!("imitates" in h.launch[1]), `${h.view}: only a look-alike names what it imitates`);
  }
});

Deno.test("the public view reads indexed balances only, with no balance() call, leaves DyorHQ's history out, and is kept 15 s", async () => {
  reset();
  const h = await publicHoldings(ME, NOW);
  // No launch balance() fan-out: RPC's only part is Earn's read of each Blend pool (what the account supplies).
  assertEquals([world.rpcCalls, world.poolReads], [0, TESTNET.contracts.blendPools.length]);
  assertEquals([h.view, h.launch[0].stale, h.launch[0].costBasisUsd, h.launch[0].pnlUsd], ["public", false, null, null]);
  assertEquals([h.earn[0].supplied, h.earn[0].deposited, h.earn[0].withdrawn, h.earn[0].earned, h.earn[0].earnedComplete], ["500000000", null, null, null, false]);
  // The owner's view of the same account: the record, and the live read.
  const owner = await holdings(ME, "owner", NOW);
  assertEquals([owner.earn[0].deposited, owner.earn[0].earned, owner.earn[0].earnedComplete, world.rpcCalls], ["490000000", "10000000", true, 1]);
  // Within 15 s: the same answer, read from nothing.
  const [queries, rpcCalls, poolReads] = [world.queries, world.rpcCalls, world.poolReads];
  assertEquals(await publicHoldings(ME, NOW + 14_999), h);
  assertEquals([world.queries, world.rpcCalls, world.poolReads], [queries, rpcCalls, poolReads]);
  // After: read again.
  await publicHoldings(ME, NOW + 15_000);
  assert(world.queries > queries);
});

// ------------------------------------------------------------------------------------------------ moments v2

Deno.test("moments: every v2 Moment with a stake, its editions beside v1's, and its coins valued at its pool's price", async () => {
  reset();
  world.momentsV2 = true;
  const h = await holdings(ME, "owner", NOW);
  // The graduated Moment: 30M coins in the account (read live) and 20M owed (50M promised, 30M claimed), at 0.000001
  // USDC a coin ($1): $50. The collecting one: its creator's 10M owed, no price yet. The expired one: its edition only.
  assertEquals(h.moments.holdings!.map((m) => [m.nft, m.title, m.symbol, m.state, m.editions, m.coin, m.pool, m.balance, m.owed, m.priceUsd, m.valueUsd, m.stale]), [
    [nft(1), "Moment 1 title", "MO1", "graduated", [1, 2], coin(1), pool(1), "300000000000000", "200000000000000", 0.000001, 50, false],
    [nft(2), "Moment 2 title", "MO2", "collecting", [], null, null, "0", "100000000000000", null, null, false],
    [nft(3), "Moment 3 title", "MO3", "expired", [7], null, null, "0", "0", null, null, false],
  ]);
  assertEquals([h.moments.holdings![0].number, h.moments.holdings![0].image, h.moments.holdings![0].progress], [4, "https://example.org/1.jpg", 1]);
  // Its editions are listed with the retired v1 Moment's, by their NFT and display number.
  assertEquals(h.moments.editions.map((e) => [e.contract, e.momentId, e.tokenId, e.title]), [
    [nft(1), 4, 1, "Moment 1 title"],
    [nft(1), 4, 2, "Moment 1 title"],
    [nft(3), 6, 7, "Moment 3 title"],
    ["CCWP4LEV74P26RQ44EG4BBC2BD66YMDTFTR4UNCEINOSXEMG2GQA2YIR", 2, 4, "Dusk"],
  ]);
  assertEquals(h.moments.count, 4);
  // Moments count their coins' value toward the total, and move it by the coin's 24-hour change: $0.000001 a coin
  // against the $0.0000008 its pool had a day before, +25%. Not trading yet, or expired: no price, no change.
  assertEquals(h.moments.holdings!.map((m) => m.change24h), [0.25, null, null]);
  assertEquals(h.totals, { spot: 23, earn: 10, launch: 5, moments: 50, total: 88, complete: true });
  const moved = (20 * 0.05) / 1.05 + (10 * 0.05) / 1.05 + (5 * 0.25) / 1.25 + (50 * 0.25) / 1.25;
  assertEquals(h.change24h, { usd: 12.43, pct: Math.round((moved / (88 - moved)) * 1e4) / 1e4, complete: false });
  // For the graduated Moment, its coin's balance() and its position read live together, and one read of its pool
  // (get_reserves and token_0), besides the launch's balance(). No vesting read for a Moment with no coin yet.
  assertEquals([world.vestingReads, world.pairReads, world.rpcCalls], [1, 2, 5]);
});

Deno.test("moments: a Moment whose coin's ticker reads as a reserved one says so, with the ticker it reads as, in both views; any other says it isn't one", async () => {
  reset();
  world.momentsV2 = true;
  world.lookAlikeMoment = true;
  const views = [await holdings(ME, "owner", NOW), await publicHoldings(ME, NOW)];
  for (const h of views) {
    assertEquals(h.moments.holdings!.map((m) => [m.symbol, m.lookAlike, m.imitates]), [["U5DC", true, "USDC"], ["MO2", false, undefined], ["MO3", false, undefined]], h.view);
    assert(!("imitates" in h.moments.holdings![1]), `${h.view}: only a look-alike names what it imitates`);
  }
});

Deno.test("moments: right after a claim the index trails, the owner's coins in the account and owed are read live together, never counted twice", async () => {
  reset();
  world.momentsV2 = true;
  world.claimLag = true;
  // On chain: 30M in the account, 30M of the 50M promised claimed, so 20M owed: $50. The index still says 20M claimed:
  // read beside the live balance, the 10M claimed would count twice (owed 30M, $60).
  const h = await holdings(ME, "owner", NOW);
  const m = h.moments.holdings![0];
  assertEquals([m.balance, m.owed, m.valueUsd, m.stale, h.totals.moments], ["300000000000000", "200000000000000", 50, false, 50]);
  // The public view reads both from the index, never one of each. The coins' index already holds the 10M claim's mint,
  // which the Moments' index doesn't yet: taken off the owed coins (30M on the indexed position), it counts once.
  reset();
  world.momentsV2 = true;
  world.claimLag = true;
  const pub = await publicHoldings(ME, NOW);
  assertEquals([pub.moments.holdings![0].balance, pub.moments.holdings![0].owed, pub.moments.holdings![0].valueUsd, world.vestingReads], ["250000000000000", "200000000000000", 45, 0]);
  // So does the owner's view when its live reads fail: the indexed stake, stale, with the claim counted once.
  reset();
  world.momentsV2 = true;
  world.claimLag = true;
  world.coinReadFails = true;
  const stale = await holdings(ME, "owner", NOW);
  assertEquals([stale.moments.holdings![0].balance, stale.moments.holdings![0].owed, stale.moments.holdings![0].stale], ["250000000000000", "200000000000000", true]);
});

Deno.test("moments: the creator of a graduated Moment has its allocation's claims read live too, from the Moment's ledger", async () => {
  reset();
  world.momentsV2 = true;
  world.ownMoment = true;
  world.claimLag = true;
  // Owed: 50M − 30M as a collector, and 10M − 2M of its allocation (both claims on chain, neither indexed yet): 28M.
  // With the 30M in the account: 58M coins, $58.
  const h = await holdings(ME, "owner", NOW);
  const m = h.moments.holdings![0];
  assertEquals([m.balance, m.owed, m.valueUsd, m.stale], ["300000000000000", "280000000000000", 58, false]);
  // position and ledger, beside the coin's balance().
  assertEquals(world.vestingReads, 2);
  // The public view: the indexed position owes 40M (30M + 10M), less both claims the coins' index holds ahead (12M).
  const pub = await publicHoldings(ME, NOW);
  assertEquals(pub.moments.holdings![0].owed, "280000000000000");
});

Deno.test("moments: reads that straddle a ledger are made again, once; when they never meet, the indexed stake stands, stale", async () => {
  reset();
  world.momentsV2 = true;
  world.laterBalanceReads = 1;
  const again = await holdings(ME, "owner", NOW);
  // The first balance() answered a ledger later than the position beside it: both read again, at one ledger.
  assertEquals([again.moments.holdings![0].balance, again.moments.holdings![0].owed, again.moments.holdings![0].stale, world.vestingReads], ["300000000000000", "200000000000000", false, 2]);
  reset();
  world.momentsV2 = true;
  world.laterBalanceReads = 2;
  const stale = await holdings(ME, "owner", NOW);
  // Both tries straddled: the index's balance (25M) and position (20M owed), $45, stale.
  assertEquals([stale.moments.holdings![0].balance, stale.moments.holdings![0].owed, stale.moments.holdings![0].valueUsd, stale.moments.holdings![0].stale], ["250000000000000", "200000000000000", 45, true]);
});

Deno.test("moments: a Moment published without DyorHQ's metadata has no page, so neither its edition nor its coin is listed", async () => {
  reset();
  world.momentsV2 = true;
  world.unlisted = true;
  for (const h of [await holdings(ME, "owner", NOW), await publicHoldings(ME, NOW)]) {
    assertEquals(h.moments.holdings!.map((m) => m.nft), [nft(1), nft(2), nft(3)], h.view);
    assertEquals([h.moments.count, h.moments.editions.some((e) => e.contract === nft(5))], [4, false], h.view);
  }
});

Deno.test("moments: a coin whose live read fails keeps its indexed balance, stale; a pool that can't be read leaves it unpriced", async () => {
  reset();
  world.momentsV2 = true;
  world.coinReadFails = true;
  const stale = await holdings(ME, "owner", NOW);
  assertEquals([stale.moments.holdings![0].balance, stale.moments.holdings![0].stale, stale.moments.holdings![0].valueUsd], ["250000000000000", true, 45]);
  reset();
  world.momentsV2 = true;
  world.pairDown = true;
  const unpriced = await quietly(() => holdings(ME, "owner", NOW));
  assertEquals([unpriced.moments.holdings![0].priceUsd, unpriced.moments.holdings![0].valueUsd, unpriced.totals.moments, unpriced.parts.moments], [null, null, 0, "ok"]);
  // Not kept: the next answer reads the pool again, and prices it.
  world.pairDown = false;
  assertEquals((await holdings(ME, "owner", NOW + 1)).moments.holdings![0].valueUsd, 50);
});

Deno.test("moments: the public view reads indexed coin balances, no balance() call; each pool is read once in 30 s for every caller", async () => {
  reset();
  world.momentsV2 = true;
  const h = await publicHoldings(ME, NOW);
  // 25M indexed and 20M owed at $0.000001: $45. No balance() call: RPC's only reads are the pool's two.
  assertEquals([h.moments.holdings![0].balance, h.moments.holdings![0].stale, h.moments.holdings![0].valueUsd, h.totals.moments], ["250000000000000", false, 45, 45]);
  assertEquals([world.rpcCalls, world.pairReads], [2, 2]);
  // Another answer within 30 s (the owner's, or another account's public view) reads the pool's price kept.
  await holdings(ME, "owner", NOW + POOL_PRICE_TTL_MS - 1);
  assertEquals(world.pairReads, 2);
  await holdings(ME, "owner", NOW + POOL_PRICE_TTL_MS);
  assertEquals(world.pairReads, 4);
});

Deno.test("moments: a network with no v2 deployment lists v1's editions only", async () => {
  reset();
  world.momentsV2 = true;
  const net = { ...env.network, deploymentV2: null, contracts: { ...env.network.contracts, momentsV2: null } } as typeof env.network;
  const h = await holdings(ME, "owner", NOW, net);
  assertEquals([h.moments.holdings, h.moments.editions.map((e) => e.tokenId), h.totals.moments], [[], [4], 0]);
});

Deno.test("pairPrice: USDC a coin from either side's order, null for another pair or an empty side", () => {
  const usdc = USDC.contract;
  assertEquals(pairPrice([100_000_000n, 100_000_000_000_000n], usdc, coin(1), usdc), 0.000001);
  assertEquals(pairPrice([100_000_000_000_000n, 100_000_000n], coin(1), coin(1), usdc), 0.000001);
  assertEquals(pairPrice([1n, 1n], XLM.contract, coin(1), usdc), null);
  assertEquals(pairPrice([0n, 100_000_000n], coin(1), coin(1), usdc), null);
});

Deno.test("claimsAhead: the coins minted to the account beyond what its indexed position claimed, as a collector and as the creator", () => {
  const p = { entitlement: "500000000000000", collector_claimed: "200000000000000", creator_claimed: "10000000000000" };
  assertEquals(claimsAhead(320_000_000_000_000n, p), 110_000_000_000_000n);
  assertEquals(claimsAhead(210_000_000_000_000n, p), 0n, "both indexes agree");
  // The coins' index trails (or never saw the first claims): nothing is taken off.
  assertEquals(claimsAhead(100_000_000_000_000n, p), 0n);
  assertEquals(claimsAhead(50_000_000_000_000n, undefined), 50_000_000_000_000n, "no position indexed yet");
  assertEquals(claimsAhead(0n, undefined), 0n);
});

Deno.test("owedCoins: a collector's unclaimed entitlement plus, for its creator, its unclaimed allocation; nothing once expired", () => {
  const m = { state: "graduated" as const, creator: ME, creatorAllocBps: 1000 };
  const p = { entitlement: "514285716857142", collector_claimed: "308571430114285", creator_claimed: "20000000000000" };
  // 51,428,571.69 − 30,857,143.01 as a collector, and 10M − 2M of its allocation as the creator.
  assertEquals(owedCoins(m, ME, p), 205_714_286_742_857n + 80_000_000_000_000n);
  assertEquals(owedCoins(m, EURC_ISSUER, p), 205_714_286_742_857n);
  assertEquals(owedCoins(m, ME, undefined), 100_000_000_000_000n);
  assertEquals(owedCoins({ ...m, state: "expired" }, ME, p), 0n);
});
