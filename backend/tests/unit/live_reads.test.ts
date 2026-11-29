// Five reads that may reach the RPC or Horizon for their answer, through the API (lite/routes/assets.ts, holdings.ts,
// account.ts, earn.ts and launches.ts; _shared/ratelimit.ts liveCount; docs/DESIGN-stellar-parity.md §6.18): each
// counts once against a ceiling over every caller, `live` with a session and `live_public` without one, just before its
// first read that reaches the chain, and only then:
// - GET /v1/holdings and GET /v1/account: every owner's view; a public view only when this isolate holds no 15 s copy of
//   it, the copy counting nothing;
// - GET /v1/earn/positions: every request where the network has Blend pools, none where it has none;
// - GET /v1/launchpad/me: a request that reads a created coin's curve (none kept from the last 30 s), never one answered
//   from the kept curves, nor one from a user who created nothing;
// - GET /v1/assets: any read of the chain, the first of them counting for all: the account's trustlines on Horizon
//   (with a session, or a public view's ?address=, an empty q included), an issuer's listing, an exact CODE:G…'s supply
//   and the names the asset directory looks up, and for a contract id the token's own reads when this isolate hasn't
//   kept them, the account's balance of a token contract, or a classic asset's supply; text with no account counts
//   nothing, and neither does a contract the registry, the listed launches or the launch index answer, nor a kept
//   contract with nothing more to read.
// A full ceiling, or one at 0, refuses (429 rate_limited) only the counted requests of its own side, with nothing read on
// the chain; answers from what was kept go on answering. When the counter can't answer, the counted requests are refused
// too, and the rest go through.
//
// The database is the route harness's (fixtures/routes/harness.ts), with lite.take_rates answered by RateCounts; Horizon
// knows no account (each answers exists false) and the RPC answers the few contract reads these routes make. A Deno
// test file is one isolate: each test forgets what the isolate kept before it starts.
import { Address, Asset, nativeToScVal, SorobanDataBuilder, StrKey, Transaction, TransactionBuilder, xdr } from "@stellar/stellar-sdk";
import { assert, assertEquals } from "jsr:@std/assert@1";
import { fakeSql, OTHER, RateCounts, type Row, routeRows, setTestEnv, SPONSOR, USER, userToken, XLM_SAC } from "../fixtures/routes/harness.ts";

setTestEnv();
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { TESTNET } = await import("../../supabase/functions/_shared/networks.ts");
const { handle } = await import("../../supabase/functions/lite/index.ts");
const { forgetLocalCounts } = await import("../../supabase/functions/_shared/ratelimit.ts");
const { forgetPublicHoldings } = await import("../../supabase/functions/_shared/holdings.ts");
const { forgetPublicAccounts } = await import("../../supabase/functions/_shared/account.ts");
const { positions, replacePools } = await import("../../supabase/functions/_shared/earn.ts");
const { forgetLaunchReads } = await import("../../supabase/functions/_shared/launchpad.ts");

const PASS = TESTNET.passphrase;
const PAD = TESTNET.contracts.launchpad!;
const ME = USER.publicKey();
const C = (n: number) => StrKey.encodeContract(new Uint8Array(32).fill(n) as any);
/** Token contracts that are neither in the registry nor launches: each test's own, since what the isolate keeps of one
 *  (its name) isn't forgotten between tests. */
const SEP41 = [C(60), C(61), C(62), C(63), C(64), C(65)];
/** A launch the launchpad lists. */
const LISTED = C(70);
/** A launch the index holds that isn't listed (a deployment's smoke launch). */
const INDEXED = C(71);
/** A coin I created on the v1 launchpad. */
const CREATED = C(72);
/** A classic asset outside the registry, and its contract (SAC), whose name() is "CODE:ISSUER". */
const EURC_ISSUER = OTHER.publicKey();
const EURC = `EURC:${EURC_ISSUER}`;
const EURC_SAC = new Asset("EURC", EURC_ISSUER).contractId(PASS);

// ------------------------------------------------------------------------------------------------ the chain

/** What reached the chain: "horizon <path>", "rpc <contract> <function>", "pool <id>". */
let asked: string[] = [];

const i128 = (n: bigint) => nativeToScVal(n, { type: "i128" });
/** v1's Curve for CREATED, as get_curve answers it: 0.25 XLM of creator fees booked. */
const CURVE = xdr.ScVal.scvMap(
  Object.entries({
    completed: xdr.ScVal.scvBool(false),
    creator_fees: i128(2_500_000n),
    graduated: xdr.ScVal.scvBool(false),
    quote_reserve: i128(300_000_000_000n),
    real_quote: i128(1_000_000_000n),
    threshold: i128(50_000_000_000n),
    token_reserve: i128(9_000_000_000_000_000n),
  }).map(([k, v]) => new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol(k), val: v })),
);

/** Every SEP-41 token here answers its symbol, name, decimals and the account's balance of it. */
function contractAnswer(contract: string, fn: string): xdr.ScVal | null {
  if (contract === PAD && fn === "get_curve") return CURVE;
  if (contract === EURC_SAC) {
    if (fn === "symbol") return nativeToScVal("EURC", { type: "string" });
    if (fn === "name") return nativeToScVal(EURC, { type: "string" });
    if (fn === "decimals") return nativeToScVal(7, { type: "u32" });
    return null;
  }
  if (!SEP41.includes(contract)) return null;
  if (fn === "symbol") return nativeToScVal("AQUA", { type: "string" });
  if (fn === "name") return nativeToScVal("Aquarius", { type: "string" });
  if (fn === "decimals") return nativeToScVal(7, { type: "u32" });
  if (fn === "balance") return i128(5n);
  return null;
}

function simulate(params: { transaction: string }) {
  const tx = TransactionBuilder.fromXDR(params.transaction, PASS) as Transaction;
  const call = (tx.operations[0] as any).func.invokeContract() as xdr.InvokeContractArgs;
  const contract = Address.fromScAddress(call.contractAddress()).toString();
  const fn = call.functionName().toString();
  asked.push(`rpc ${contract === PAD ? "launchpad" : contract} ${fn}`);
  const answer = contractAnswer(contract, fn);
  if (!answer) return { latestLedger: 1, error: "HostError: Error(WasmVm, MissingValue)" };
  const transactionData = new SorobanDataBuilder().setResources(1_000_000, 1_000, 1_000).setResourceFee(1_000).build().toXDR("base64");
  return { latestLedger: 1, minResourceFee: "1000", transactionData, results: [{ auth: [], xdr: answer.toXDR("base64") }], events: [] };
}

globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
  const req = input instanceof Request ? input : new Request(String(input), init);
  const url = new URL(req.url);
  if (url.host === "horizon-testnet.stellar.org" && url.pathname.startsWith("/accounts/")) {
    asked.push(`horizon ${url.pathname}`);
    return Response.json({ title: "Resource Missing", status: 404 }, { status: 404 });
  }
  // One classic asset's record: EURC is in circulation.
  if (url.host === "horizon-testnet.stellar.org" && url.pathname === "/assets") {
    asked.push("horizon /assets");
    const records = url.searchParams.get("asset_code") === "EURC" && url.searchParams.get("asset_issuer") === EURC_ISSUER
      ? [{ asset_type: "credit_alphanum4", asset_code: "EURC", asset_issuer: EURC_ISSUER, balances: { authorized: "100.0000000" }, claimable_balances_amount: "0.0000000", liquidity_pools_amount: "0.0000000", contracts_amount: "0.0000000" }]
      : [];
    return Response.json({ _embedded: { records }, _links: {} });
  }
  if (url.host === "horizon-testnet.stellar.org" && url.pathname === "/ledgers") {
    return Response.json({ _embedded: { records: [{ base_reserve_in_stroops: 5_000_000, base_fee_in_stroops: 100 }] }, _links: {} });
  }
  if (url.host === "soroban-testnet.stellar.org") {
    const body = await req.json();
    if (body.method === "simulateTransaction") return Response.json({ jsonrpc: "2.0", id: body.id, result: simulate(body.params) });
    asked.push(`rpc ${body.method}`);
    return Response.json({ jsonrpc: "2.0", id: body.id, error: { code: -32000, message: "offline" } });
  }
  return new Response("offline: unit tests make no network calls", { status: 503 });
}) as typeof fetch;

// Blend's pools: a stand-in that supplies nothing and notes each read.
const EMPTY_POOL = { status: 0, reserves: new Map() };
replacePools({
  read: (id) => (asked.push(`pool ${id}`), Promise.resolve(EMPTY_POOL)),
  supplies: (id) => (asked.push(`pool ${id}`), Promise.resolve({ state: EMPTY_POOL, supplied: new Map() })),
});

/** Which reads reached the chain, in a fixed order. */
const chain = () => [...asked].sort();

// ------------------------------------------------------------------------------------------------ the database

/** A launch row as the indexer writes it: v1's, with its launch index. */
function launchRow(token: string, creator: string, listed = true): Row {
  return {
    token, creator, quote: XLM_SAC, name: "First Cat", symbol: "CAT1", uri: "", launch_index: 4, generation: 1, nonce: null, phase: null,
    supply: "10000000000000000", phantom: "20000000000", quote_reserve: "300000000000", token_reserve: "9000000000000000",
    real_quote: "1000000000", threshold: "50000000000", completed: false, graduated: false, pair: null, last_price: "0.0000333",
    volume_quote: "1000000000", trades: 4, listed, burned: "0", burned_total: "0", holders: 2, volume_24h: "0", price_24h: null,
    creator_fees_claimed: "0", look_alike: false, image_url: null,
    created_at: new Date("2026-10-15T07:00:00.000Z"), updated_at: new Date("2026-10-15T07:10:00.000Z"),
  };
}

/** Whether I created CREATED (My Launchpad lists it, and reads its curve). */
let created = true;

/** The harness's rows, and these routes' own reads: My Launchpad's launches, the asset search's listed and indexed
 *  launches; DyorHQ's history and the rest none. */
const database = (q: string, p: unknown[]): Row[] => {
  if (q.startsWith("select l.*, greatest(l.burned, coalesce(b.burned, 0)) as burned_total")) {
    return q.includes("l.creator = ?") && created && p.includes(ME) ? [launchRow(CREATED, ME)] : [];
  }
  if (q.startsWith("select l.token, l.symbol, l.name, l.look_alike, l.image_url")) return p.includes(LISTED) ? [launchRow(LISTED, OTHER.publicKey())] : [];
  if (q === "select token, symbol, name from lite.launches where token = ?") {
    return p[0] === INDEXED ? [{ token: INDEXED, symbol: "SMOKE", name: "Smoke Launch" }] : [];
  }
  try {
    return routeRows(q, p);
  } catch {
    return [];
  }
};

/** `fn` with a shared counter of its own behind the database, in a fresh isolate (nothing kept, no local buckets). */
async function counted(fn: (counts: RateCounts) => Promise<void>): Promise<void> {
  const counts = new RateCounts();
  replaceSql(fakeSql(database, { rates: counts }));
  forgetLocalCounts();
  forgetPublicHoldings();
  forgetPublicAccounts();
  forgetLaunchReads();
  created = true;
  asked = [];
  try {
    await fn(counts);
  } finally {
    replaceSql(fakeSql(database));
    forgetLocalCounts();
  }
}

/** The classes counted since the last call, one list per statement. */
const classesOf = (counts: RateCounts) => counts.calls.splice(0).map((c) => c.classes);

const token = await userToken();

/** GET `path` through the API, with the session's token when given. */
function get(path: string, bearer?: string): Promise<Response> {
  return handle(new Request(`http://127.0.0.1/functions/v1/lite${path}`, { headers: bearer ? { authorization: `Bearer ${bearer}` } : {} }));
}

/** The answer's status, and its error's code when it has one. */
async function outcome(res: Response): Promise<[number, string | null]> {
  const body = await res.json();
  return [res.status, body?.error?.code ?? null];
}

/** console.warn's lines while `fn` runs, kept out of the test's output. */
async function quietly(fn: () => Promise<void>): Promise<string[]> {
  const warn = console.warn;
  const lines: string[] = [];
  console.warn = (...args: unknown[]) => void lines.push(args.map(String).join(" "));
  try {
    await fn();
  } finally {
    console.warn = warn;
  }
  return lines;
}

const POOL = `pool ${TESTNET.contracts.blendPools[0].id}`;

// ------------------------------------------------------------------------------------------------ what counts

Deno.test("GET /v1/holdings and GET /v1/account: every owner's view counts against live, before the chain is read; a public view counts against live_public only when this isolate holds no 15 s copy of it, and the copy counts nothing", async () => {
  await counted(async (counts) => {
    for (const route of ["holdings", "account"]) {
      // The owner's view reads the account on Horizon (and each launch token's balance) every time: counted every time.
      for (let i = 0; i < 2; i++) {
        asked = [];
        assertEquals([await outcome(await get(`/v1/${route}`, token)), classesOf(counts)], [[200, null], [["session"], ["live"]]], `${route}: owner ${i + 1}`);
        assert(asked.includes(`horizon /accounts/${ME}`), `${route}: the owner's view read the chain: ${asked}`);
      }
      // A public view read anew: counted against live_public, then read.
      const someone = route === "holdings" ? OTHER.publicKey() : SPONSOR.publicKey();
      asked = [];
      assertEquals([await outcome(await get(`/v1/${route}?address=${someone}`)), classesOf(counts)], [[200, null], [["view"], ["live_public"]]], `${route}: public`);
      assert(asked.includes(`horizon /accounts/${someone}`), `${route}: the public view read the chain: ${asked}`);
      // The same view within 15 s: the copy, nothing read, nothing counted beyond its base class.
      asked = [];
      assertEquals([await outcome(await get(`/v1/${route}?address=${someone}`)), classesOf(counts), asked], [[200, null], [["view"]], []], `${route}: the copy`);
    }
    assertEquals([counts.count("live", "*"), counts.count("live_public", "*")], [4, 2]);
  });
});

Deno.test("GET /v1/earn/positions counts every request against live or live_public where the network has Blend pools, before a pool is read, and nothing where it has none", async () => {
  await counted(async (counts) => {
    for (const [bearer, path, cls] of [[token, "/v1/earn/positions", "session"], [undefined, `/v1/earn/positions?address=${OTHER.publicKey()}`, "view"]] as const) {
      for (let i = 0; i < 2; i++) {
        asked = [];
        assertEquals([await outcome(await get(path, bearer)), classesOf(counts), asked], [[200, null], [[cls], [cls === "session" ? "live" : "live_public"]], [POOL]], `${path} ${i + 1}`);
      }
    }
  });
  // A network without Blend pools reads nothing on chain for positions, and counts nothing.
  const noPools = { ...TESTNET, contracts: { ...TESTNET.contracts, blendPools: [] } };
  let calls = 0;
  const count = () => (calls++, Promise.resolve());
  asked = [];
  for (const scope of ["owner", "public"] as const) assertEquals(await positions(ME, scope, noPools, Date.now(), { count }), []);
  assertEquals([calls, asked], [0, []]);
  // With the network's pool, the count is called once, before the pool is read.
  const order: string[] = [];
  asked = [];
  await positions(ME, "owner", TESTNET, Date.now(), { count: () => (order.push(`count, after ${asked.length} reads`), count()) });
  assertEquals([calls, order, asked], [1, ["count, after 0 reads"], [POOL]]);
});

Deno.test("GET /v1/launchpad/me counts against live only when it reads a created coin's curve: once, before the read; the curves kept 30 s, and a user who created nothing, count nothing", async () => {
  await counted(async (counts) => {
    assertEquals([await outcome(await get("/v1/launchpad/me", token)), classesOf(counts), asked], [[200, null], [["session"], ["live"]], ["rpc launchpad get_curve"]]);
    asked = [];
    const kept = await get("/v1/launchpad/me", token);
    assertEquals([kept.status, (await kept.json()).created[0].creatorFees.unclaimed, classesOf(counts), asked], [200, "2500000", [["session"]], []]);
    // Once the isolate has no curve kept, the next request reads and counts again.
    forgetLaunchReads();
    assertEquals([await outcome(await get("/v1/launchpad/me", token)), classesOf(counts), asked], [[200, null], [["session"], ["live"]], ["rpc launchpad get_curve"]]);
    created = false;
    forgetLaunchReads();
    asked = [];
    assertEquals([await outcome(await get("/v1/launchpad/me", token)), classesOf(counts), asked], [[200, null], [["session"]], []], "nothing created");
  });
});

Deno.test("GET /v1/assets?q=<contract id> counts once, before its first read on the chain: the token's own reads unless this isolate kept them, and the account's balance of it; the registry, a listed launch, the launch index, text and a kept contract with nothing more to read count nothing", async () => {
  await counted(async (counts) => {
    const search = async (q: string, bearer?: string) => {
      asked = [];
      const res = await get(`/v1/assets?q=${q}`, bearer);
      const body = await res.json();
      return { status: res.status, ids: (body.results ?? []).map((r: { id: string }) => r.id), classes: classesOf(counts), chain: chain() };
    };
    const own = (contract: string) => [`rpc ${contract} decimals`, `rpc ${contract} name`, `rpc ${contract} symbol`];
    const [publicOne, signedInOne] = SEP41;

    // The public view: the three reads, counted against live_public; then kept, counted no more.
    assertEquals(await search(publicOne), { status: 200, ids: [publicOne], classes: [["view"], ["live_public"]], chain: own(publicOne) });
    assertEquals(await search(publicOne), { status: 200, ids: [publicOne], classes: [["view"]], chain: [] });

    // With a session: the account's trustlines on Horizon, the three reads and the account's balance, counted once
    // against live; once kept, the trustlines and the balance are still read, and counted, every time.
    const balance = `rpc ${signedInOne} balance`;
    const horizon = `horizon /accounts/${ME}`;
    assertEquals(await search(signedInOne, token), { status: 200, ids: [signedInOne], classes: [["session"], ["live"]], chain: [horizon, balance, ...own(signedInOne)].sort() });
    assertEquals(await search(signedInOne, token), { status: 200, ids: [signedInOne], classes: [["session"], ["live"]], chain: [horizon, balance].sort() });

    // A classic asset's contract: its own three reads and its supply on Horizon, counted once; once its name is kept,
    // the supply is still read (it isn't one of the account's trustlines), and counted.
    const eurc = await search(EURC_SAC);
    assertEquals([eurc.ids, eurc.classes, eurc.chain.includes("horizon /assets"), eurc.chain.filter((c) => c.startsWith("rpc ")).length], [[EURC], [["view"], ["live_public"]], true, 3]);
    const eurcKept = await search(EURC_SAC);
    assertEquals([eurcKept.ids, eurcKept.classes, eurcKept.chain.includes("horizon /assets"), eurcKept.chain.filter((c) => c.startsWith("rpc ")).length], [[EURC], [["view"], ["live_public"]], true, 0]);

    // Answered without the chain: nothing counted beyond the base class.
    assertEquals(await search(LISTED), { status: 200, ids: [LISTED], classes: [["view"]], chain: [] }, "a listed launch");
    assertEquals(await search(INDEXED), { status: 200, ids: [], classes: [["view"]], chain: [] }, "a launch the index holds, not listed");
    assertEquals(await search(XLM_SAC), { status: 200, ids: ["XLM"], classes: [["view"]], chain: [] }, "the registry's");
    assertEquals(await search("CAT"), { status: 200, ids: [], classes: [["view"]], chain: [] }, "text");
    // With a session, the index answers the contract, but the search has read the account's trustlines: counted.
    assertEquals(await search(INDEXED, token), { status: 200, ids: [], classes: [["session"], ["live"]], chain: [`horizon /accounts/${ME}`] }, "the index, with a session");
  });
});

Deno.test("GET /v1/assets counts once for whatever else it reads of the chain, before the first read: the account's trustlines (with a session, or a public view's ?address=, an empty q included), an issuer's listing, an exact CODE:G…'s supply and the names the directory looks up; text with no account counts nothing", async () => {
  await counted(async (counts) => {
    // Where each request's count came, among its reads of the chain: before the first, every time.
    const readsBeforeCount: number[] = [];
    const take = counts.take.bind(counts);
    counts.take = (params: unknown[]) => {
      if ((params[0] as string[]).some((c) => c.startsWith("live"))) readsBeforeCount.push(asked.length);
      return take(params);
    };
    const search = async (query: string, bearer?: string) => {
      asked = [];
      const res = await get(`/v1/assets?${query}`, bearer);
      return { status: res.status, classes: classesOf(counts), chain: chain() };
    };
    const someone = SPONSOR.publicKey();

    // A session's account: its trustlines on Horizon, for every search, text and an empty q alike.
    for (const q of ["CAT", ""]) {
      assertEquals(await search(`q=${q}`, token), { status: 200, classes: [["session"], ["live"]], chain: [`horizon /accounts/${ME}`] }, `"${q}", signed in`);
    }
    // A public view's ?address=: the same read, against live_public.
    for (const q of ["CAT", ""]) {
      assertEquals(await search(`q=${q}&address=${someone}`), { status: 200, classes: [["view"], ["live_public"]], chain: [`horizon /accounts/${someone}`] }, `"${q}", ?address=`);
    }
    // An issuer: its listing on Horizon.
    assertEquals(await search(`q=${EURC_ISSUER}`), { status: 200, classes: [["view"], ["live_public"]], chain: ["horizon /assets"] }, "an issuer");
    // An exact CODE:G…: its supply, then its name looked up in the directory (Horizon's record of it): one count.
    assertEquals(await search(`q=${EURC}`), { status: 200, classes: [["view"], ["live_public"]], chain: ["horizon /assets", "horizon /assets"] }, "an exact CODE:G…");
    // Text with no account reads nothing of the chain, and counts nothing beyond its base class.
    for (const q of ["CAT", ""]) assertEquals(await search(`q=${q}`), { status: 200, classes: [["view"]], chain: [] }, `"${q}", no account`);

    assertEquals(readsBeforeCount, [0, 0, 0, 0, 0, 0], "each count came before its request's first read of the chain");
  });
});

// ------------------------------------------------------------------------------------------------ when it refuses

Deno.test("a live ceiling full or at 0 refuses only the counted requests of its own side, 429 rate_limited with nothing read on the chain; answers from what was kept, and the other side, go on answering", async () => {
  const [kept, fresh, another] = SEP41.slice(2);
  try {
    await counted(async (counts) => {
      // Kept beforehand: a public holdings copy, a contract's name, My Launchpad's curve.
      for (const path of [`/v1/holdings?address=${OTHER.publicKey()}`, `/v1/assets?q=${kept}`]) assertEquals((await get(path)).status, 200, path);
      assertEquals((await get("/v1/launchpad/me", token)).status, 200);

      // LITE_RATE_LIVE_PUBLIC_GLOBAL=0: every public read that would reach the chain is refused before it does; the
      // copies answer, and signed-in requests read and answer.
      Deno.env.set("LITE_RATE_LIVE_PUBLIC_GLOBAL", "0");
      asked = [];
      for (
        const path of [
          `/v1/holdings?address=${SPONSOR.publicKey()}`,
          `/v1/account?address=${SPONSOR.publicKey()}`,
          `/v1/earn/positions?address=${OTHER.publicKey()}`,
          `/v1/assets?q=${fresh}`,
          `/v1/assets?q=CAT&address=${SPONSOR.publicKey()}`,
          `/v1/assets?q=${EURC_ISSUER}`,
          `/v1/assets?q=${EURC}`,
        ]
      ) {
        assertEquals(await outcome(await get(path)), [429, "rate_limited"], path);
      }
      assertEquals(asked, [], "nothing reached the chain");
      for (const path of [`/v1/holdings?address=${OTHER.publicKey()}`, `/v1/assets?q=${kept}`, "/v1/assets?q=CAT"]) assertEquals((await get(path)).status, 200, `${path}, kept`);
      for (const path of ["/v1/holdings", "/v1/account", "/v1/earn/positions"]) assertEquals((await get(path, token)).status, 200, `${path}, signed in`);

      // LITE_RATE_LIVE_GLOBAL=0: the signed-in side alike, My Launchpad's kept curves still answering; public reads read.
      Deno.env.delete("LITE_RATE_LIVE_PUBLIC_GLOBAL");
      Deno.env.set("LITE_RATE_LIVE_GLOBAL", "0");
      asked = [];
      for (const path of ["/v1/holdings", "/v1/account", "/v1/earn/positions", `/v1/assets?q=${fresh}`, "/v1/assets?q=CAT"]) {
        assertEquals(await outcome(await get(path, token)), [429, "rate_limited"], `${path}, signed in`);
      }
      assertEquals(asked, [], "nothing reached the chain, the search's trustline read included");
      assertEquals((await get("/v1/launchpad/me", token)).status, 200, "My Launchpad, its curves kept");
      forgetLaunchReads();
      asked = [];
      assertEquals([await outcome(await get("/v1/launchpad/me", token)), asked], [[429, "rate_limited"], []], "My Launchpad, a curve to read");
      assertEquals((await get(`/v1/holdings?address=${SPONSOR.publicKey()}`)).status, 200, "a public view");

      // Over a ceiling of 1: the second counted signed-in request this minute is refused, an answer from a kept curve
      // still answers, and the public side is untouched.
      Deno.env.set("LITE_RATE_LIVE_GLOBAL", "1");
      counts.hits.clear();
      assertEquals((await get("/v1/holdings", token)).status, 200);
      assertEquals(await outcome(await get("/v1/account", token)), [429, "rate_limited"]);
      assertEquals(counts.refusals.at(-1), "live:global");
      assertEquals((await get(`/v1/assets?q=${another}`)).status, 200, "a public read");
    });
  } finally {
    Deno.env.delete("LITE_RATE_LIVE_GLOBAL");
    Deno.env.delete("LITE_RATE_LIVE_PUBLIC_GLOBAL");
  }
});

Deno.test("when the counter can't answer, a read that would reach the chain is refused, signed in or not, with nothing read, while answers from what was kept go through; one warning a minute says so", async () => {
  await counted(async (counts) => {
    assertEquals((await get(`/v1/holdings?address=${OTHER.publicKey()}`)).status, 200);
    assertEquals((await get("/v1/launchpad/me", token)).status, 200);
    counts.down = true;
    forgetLocalCounts();
    const lines = await quietly(async () => {
      asked = [];
      assertEquals(await outcome(await get(`/v1/holdings?address=${SPONSOR.publicKey()}`)), [429, "rate_limited"], "public, read anew");
      assertEquals(await outcome(await get("/v1/holdings", token)), [429, "rate_limited"], "signed in");
      assertEquals(await outcome(await get(`/v1/assets?q=${SEP41[5]}`)), [429, "rate_limited"], "a contract to read");
      assertEquals(await outcome(await get(`/v1/assets?q=${EURC_ISSUER}`)), [429, "rate_limited"], "an issuer to read");
      assertEquals(await outcome(await get(`/v1/assets?q=CAT`, token)), [429, "rate_limited"], "a session's trustlines to read");
      assertEquals(asked, [], "nothing reached the chain");
      assertEquals((await get("/v1/assets?q=CAT")).status, 200, "text with no account");
      assertEquals((await get(`/v1/holdings?address=${OTHER.publicKey()}`)).status, 200, "the public copy");
      assertEquals((await get("/v1/launchpad/me", token)).status, 200, "My Launchpad, its curves kept");
    });
    assertEquals(lines.length, 1, lines.join("\n"));
    assert(lines[0].includes("asset search, holdings, account, Earn positions and My Launchpad reads that would reach the chain"), lines[0]);
  });
});
