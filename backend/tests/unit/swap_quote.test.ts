// A swap quote offers only routes both verifiers sign (docs/DESIGN-stellar-parity.md §5.2, §6.8): a Soroswap path or an
// Aquarius chain runs the code of every token it goes through, so verify.ts (routeListed) and the phone's TxVerifier
// refuse a route through a token off the allowlist, apart from the one sold and the one bought. quote() drops such a
// route, so the best it offers is one /swap/build can build, and a route that stays on listed tokens stays offered.
// Swap asks the Stellar DEX, Soroswap and Aquarius at once, and the best is the route that brings the most, whichever
// venue it is; a venue that doesn't answer within its wait is left out. Each route's price impact is its rate against
// its own way's spot: a direct Stellar DEX pair's order book and liquidity pool, else a fit through the route's own
// small trades, never another path's or venue's; and every call for the amount, its small trades and the pair's book
// goes out in one round. An Aquarius answer counts only with a whole amount and a
// chain from the token sold to the token bought, its path read from the chain.
import { Address, Asset, Keypair, nativeToScVal, SorobanDataBuilder, Transaction, TransactionBuilder, xdr } from "@stellar/stellar-sdk";
import { assertEquals, assertRejects } from "jsr:@std/assert@1";
import { fakeSql, setTestEnv, USER, XLM_SAC } from "../fixtures/routes/harness.ts";

setTestEnv();
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { quote, buildSwap, swapSteps, starterFallbackStep, swapIntent, impactSeen, isBuy, priceImpact, references, SWAP_VENUES, VENUE_WAIT, IMPACT_BLOCK_BPS, HINT_PROBES } =
  await import("../../supabase/functions/_shared/swap.ts");
const { resolveAsset } = await import("../../supabase/functions/_shared/assets.ts");
const { forgetReferencePrices } = await import("../../supabase/functions/_shared/refprices.ts");
type Venue = import("../../supabase/functions/_shared/swap.ts").Venue;
const { ApiError } = await import("../../supabase/functions/_shared/http.ts");
const { TESTNET } = await import("../../supabase/functions/_shared/networks.ts");

const PASS = TESTNET.passphrase;
const ONE = 10_000_000n;
/** Every venue: what Swap asks. */
const ALL: Venue[] = ["sdex", "soroswap", "aquarius"];
const USDC = TESTNET.assets.find((a) => a.id === "USDC")!;
/** Blend's testnet USDC: listed, so a chain through it is one both verifiers would sign. */
const BUSDC = TESTNET.assets.find((a) => a.id === "BUSDC")!.contract;
/** Tokens off the allowlist that testnet's Aquarius routes XLM → USDC through (AQUA, and its issuer's own USDC and USDT). */
const AQUA_ISSUER = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(21) as any).publicKey();
const AQUA = new Asset("AQUA", AQUA_ISSUER).contractId(PASS);
const OTHER_USDC = new Asset("USDC", AQUA_ISSUER).contractId(PASS);
const USDT = new Asset("USDT", AQUA_ISSUER).contractId(PASS);
const POOL_HASH = Buffer.alloc(32, 5);

/** What each venue brings for 1 XLM, in USDC base units. */
const rates = { sdex: 1_700_000n, soroswap: 1_800_000n, aquarius: 3_000_000n };
/** Set to a depth in XLM base units to give a venue a pool's curve: `amount × rate × depth / (depth + amount)`, so a
 *  bigger trade gets a worse rate. Null: the same rate at any size. */
const depths: { sdex: bigint | null; soroswap: bigint | null; aquarius: bigint | null } = { sdex: null, soroswap: null, aquarius: null };
/** A second Stellar DEX path, through EURC, that Horizon finds besides the direct one: its rate and depth, and the least
 *  it finds it for (in XLM base units; 0: any amount). */
let sdexViaEurc: { rate: bigint; depth: bigint; from?: bigint; book?: [bigint, bigint][] } | null = null;
/** The Stellar DEX's XLM/USDC liquidity pool, when set: its reserves in base units. */
let sdexPool: { xlm: bigint; usdc: bigint } | null = null;
/** The order books Horizon was asked for, and whether it answers with no offer. */
const orderBookAsked: string[] = [];
let sdexBookDown = false;
/** The direct pair's book Horizon shows, when it differs from what its path brings (a path filled at a better rate). */
let sdexShownTop: bigint | null = null;
/** Set to make the Stellar DEX's direct path an order book instead of a curve: levels of (size in XLM base units, rate),
 *  the last one without end. */
let sdexBook: [bigint, bigint][] | null = null;
function alongBook(amount: bigint, book: [bigint, bigint][]): bigint {
  let [left, out] = [amount, 0n];
  for (const [i, [size, rate]] of book.entries()) {
    const take = i === book.length - 1 || left < size ? left : size;
    out += (take * rate) / ONE;
    left -= take;
    if (left === 0n) break;
  }
  return out;
}
const EURC_ISSUER = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(22) as any).publicKey();

function along(amount: bigint, rate: bigint, depth: bigint | null): bigint {
  return depth === null ? (amount * rate) / ONE : (amount * rate * depth) / (ONE * (depth + amount));
}

const asUnits = (out: bigint) => `${out / ONE}.${(out % ONE).toString().padStart(7, "0")}`;
/** The chain Aquarius's find-path answers with, hop by hop: the pool's tokens and the token out. */
let aquariusChain: { tokens: string[]; out: string }[] = [];
/** Set to answer find-path with this chain instead (one the router couldn't read). */
let aquariusChainXdr: string | null = null;
/** Set to answer amounts below `below` with another chain, at another rate, as testnet's find-path answers a small XLM →
 *  USDC trade through AQUA and USDT while a big one goes through the direct pool. */
let aquariusSmall: { below: bigint; chain: { tokens: string[]; out: string }[]; rate: bigint } | null = null;
/** The amounts find-path was asked for. */
const findPathAsked: bigint[] = [];
/** Set to make find-path fail, as an API that is down does. */
let aquariusDown = false;
/** Fields find-path's answer gets instead of its own: another `amount`, other `tokens_addresses`. */
let aquariusAnswer: Record<string, unknown> | null = null;
/** Set to hold the Stellar DEX's path search, or Soroswap's simulations, until the test lets them go, as a Horizon or
 *  an RPC that keeps a request open does. */
const hung = { horizon: false, soroban: false, book: false };
const letGo: (() => void)[] = [];
function hang(): Promise<Response> {
  return new Promise((resolve) => letGo.push(() => resolve(new Response("let go", { status: 503 }))));
}
/** Set to answer each venue call this many ms late, and count how many of each are out at once. */
let late = 0;
const out: Record<string, number> = {};
const peak: Record<string, number> = {};
async function answerLate<T>(call: string, answer: () => T | Promise<T>): Promise<T> {
  out[call] = (out[call] ?? 0) + 1;
  peak[call] = Math.max(peak[call] ?? 0, out[call]);
  try {
    if (late > 0) await new Promise((r) => setTimeout(r, late));
    return await answer();
  } finally {
    out[call]--;
  }
}

const addr = (c: string) => Address.fromString(c).toScVal();

function chainXdr(chain = aquariusChain): string {
  const hops = chain.map((h) => xdr.ScVal.scvVec([xdr.ScVal.scvVec(h.tokens.map(addr)), xdr.ScVal.scvBytes(POOL_HASH), addr(h.out)]));
  return xdr.ScVal.scvVec(hops).toXDR("base64");
}

/** Soroswap's router_get_amounts_out: the direct XLM–USDC pair only. */
/** The amounts Soroswap was asked for. */
const simulated: bigint[] = [];
/** Soroswap's pool fee, taken from the amount in, in basis points. */
const soroswapFeeBps = { bps: 0n };
/** Soroswap's answer for an amount instead of its pool's: an output (0 included), or null for no answer. */
const soroswapForced = new Map<bigint, bigint | null>();
function simulate(params: { transaction: string }) {
  const tx = TransactionBuilder.fromXDR(params.transaction, PASS) as Transaction;
  const call = (tx.operations[0] as any).func.invokeContract() as xdr.InvokeContractArgs;
  const [amount, path] = call.args();
  const hops = (path.vec() ?? []).map((v) => Address.fromScAddress(v.address()).toString());
  const amountIn = BigInt(amount.i128().lo().toString());
  simulated.push(amountIn);
  if (soroswapForced.has(amountIn) && soroswapForced.get(amountIn) === null) return { latestLedger: 1, error: "HostError: timed out" };
  if (call.functionName().toString() !== "router_get_amounts_out" || hops.join() !== [XLM_SAC, USDC.contract].join()) {
    return { latestLedger: 1, error: "HostError: Error(Contract, #2)" };
  }
  const out = soroswapForced.has(amountIn) ? soroswapForced.get(amountIn)! : along((amountIn * (10_000n - soroswapFeeBps.bps)) / 10_000n, rates.soroswap, depths.soroswap);
  const amounts = nativeToScVal([amountIn, out], { type: ["i128", "i128"] });
  const transactionData = new SorobanDataBuilder().setResources(1_000_000, 1_000, 1_000).setResourceFee(1_000).build().toXDR("base64");
  return { latestLedger: 1, minResourceFee: "1000", transactionData, results: [{ auth: [], xdr: amounts.toXDR("base64") }], events: [] };
}

/** The user's XLM on Horizon: a starter swap's test lowers it below the starter threshold. */
let userXlm = "10000.0000000";

globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
  const req = input instanceof Request ? input : new Request(String(input), init);
  const url = new URL(req.url);
  if (url.host === "horizon-testnet.stellar.org" && url.pathname === `/accounts/${USER.publicKey()}`) {
    return Response.json({
      id: USER.publicKey(),
      account_id: USER.publicKey(),
      sequence: "22096910953218048",
      subentry_count: 1,
      num_sponsoring: 0,
      num_sponsored: 0,
      signers: [],
      balances: [
        { balance: "0.0000000", limit: "922337203685.4775807", selling_liabilities: "0", asset_type: "credit_alphanum4", asset_code: "USDC", asset_issuer: USDC.classic!.split(":")[1] },
        { balance: userXlm, selling_liabilities: "0.0000000", asset_type: "native" },
      ],
    });
  }
  if (url.host === "horizon-testnet.stellar.org" && url.pathname === "/ledgers") {
    return Response.json({ _embedded: { records: [{ base_reserve_in_stroops: 5_000_000, base_fee_in_stroops: 100 }] }, _links: {} });
  }
  if (url.host === "horizon-testnet.stellar.org" && url.pathname === "/liquidity_pools") {
    // The pair's liquidity pool, when set: its reserves (XLM, USDC) and fee.
    if (hung.horizon || hung.book) return hang();
    const records = sdexPool ? [{ fee_bp: 30, reserves: [{ asset: "native", amount: asUnits(sdexPool.xlm) }, { asset: USDC.classic!, amount: asUnits(sdexPool.usdc) }] }] : [];
    return answerLate("liquidity_pools", () => Response.json({ _links: {}, _embedded: { records } }));
  }
  if (url.host === "horizon-testnet.stellar.org" && url.pathname === "/order_book") {
    // The direct pair's book, every level, best first. Asked as USDC (base) for XLM (counter), its asks are the offers
    // selling USDC, priced in XLM a USDC; asked the other way round, they are the offers selling XLM, priced in USDC a
    // XLM, which an XLM → USDC trade never takes. Set sdexBookDown to answer no offer.
    if (hung.horizon || hung.book) return hang();
    orderBookAsked.push(url.search);
    const usdcForXlm = url.searchParams.get("selling_asset_code") === "USDC" && url.searchParams.get("buying_asset_type") === "native";
    const levels: [bigint, bigint][] = sdexShownTop !== null ? [[ONE, sdexShownTop]] : sdexBook ?? [[1_000n * ONE, rates.sdex]];
    const asks = sdexBookDown ? [] : levels.filter(([, rate]) => rate > 0n).map(([size, rate]) =>
      usdcForXlm
        ? { price_r: { n: Number(ONE), d: Number(rate) }, price: String(Number(ONE) / Number(rate)), amount: asUnits((size * rate) / ONE) }
        // The offers selling XLM: the pair's price the other way, a bit above it.
        : { price_r: { n: Number(rate) * 101, d: Number(ONE) * 100 }, price: String((Number(rate) * 1.01) / Number(ONE)), amount: asUnits(size) });
    return answerLate("order_book", () => Response.json({ bids: [], asks, base: {}, counter: {} }));
  }
  if (url.host === "horizon-testnet.stellar.org" && url.pathname === "/paths/strict-send") {
    if (hung.horizon) return hang();
    return answerLate("strict-send", () => strictSend(url));
  }
  if (url.host === "soroban-testnet.stellar.org") {
    const body = await req.json();
    if (body.method !== "simulateTransaction") return Response.json({ jsonrpc: "2.0", id: body.id, result: null });
    if (hung.soroban) return hang();
    return answerLate("simulate", () => Response.json({ jsonrpc: "2.0", id: body.id, result: simulate(body.params) }));
  }
  if (url.host === "amm-api-testnet.aqua.network" && url.pathname.endsWith("/find-path/")) {
    const body = await req.json();
    findPathAsked.push(BigInt(body.amount));
    return answerLate("find-path", () => findPath(BigInt(body.amount)));
  }
  return new Response("offline", { status: 503 });
}) as typeof fetch;

/** Horizon's /paths/strict-send: the direct path, and the one through EURC when set. */
function strictSend(url: URL): Response {
  const amount = BigInt(Math.round(Number(url.searchParams.get("source_amount")) * 1e7));
  const [code, issuer] = USDC.classic!.split(":");
  const record = (out: bigint, path: unknown[]) => ({
    source_asset_type: "native",
    source_amount: url.searchParams.get("source_amount"),
    destination_asset_type: "credit_alphanum4",
    destination_asset_code: code,
    destination_asset_issuer: issuer,
    destination_amount: asUnits(out),
    path,
  });
  const records = [record(sdexBook ? alongBook(amount, sdexBook) : along(amount, rates.sdex, depths.sdex), [])];
  if (sdexViaEurc && amount >= (sdexViaEurc.from ?? 0n)) {
    const eurc = { asset_type: "credit_alphanum4", asset_code: "EURC", asset_issuer: EURC_ISSUER };
    records.push(record(sdexViaEurc.book ? alongBook(amount, sdexViaEurc.book) : along(amount, sdexViaEurc.rate, sdexViaEurc.depth), [eurc]));
  }
  return Response.json({ _links: {}, _embedded: { records } });
}

/** Aquarius's find-path, as its API answers: the amount a JSON number, its digits as a string past the safe range. */
function findPath(asked: bigint): Response {
  if (aquariusDown) return new Response("unavailable", { status: 503 });
  const small = aquariusSmall && asked < aquariusSmall.below ? aquariusSmall : null;
  const chain = small?.chain ?? aquariusChain;
  const amount = small ? (asked * small.rate) / ONE : along(asked, rates.aquarius, depths.aquarius);
  const tokens = [chain[0].tokens[0], ...chain.map((h) => h.out)];
  return Response.json({
    success: true,
    swap_chain_xdr: aquariusChainXdr ?? chainXdr(chain),
    tokens_addresses: tokens,
    amount: amount <= BigInt(Number.MAX_SAFE_INTEGER) ? Number(amount) : amount.toString(),
    amount_with_fee: amount <= BigInt(Number.MAX_SAFE_INTEGER) ? Number(amount) : amount.toString(),
    ...aquariusAnswer,
  });
}

/** What quote() stored, by the route it put first. */
const stored: { request: Record<string, unknown>; best: { venue: string }; alternatives: { venue: string }[] }[] = [];
/** The reference prices the database holds (XLM and USDC in USD); none: unknown. */
let refUsd: { XLM?: number; USDC?: number } = {};
replaceSql(fakeSql((q, ps) => {
  if (q.startsWith("insert into lite.swap_quotes")) {
    stored.push({ request: ps[1] as Record<string, unknown>, best: ps[2] as { venue: string }, alternatives: ps[3] as { venue: string }[] });
    return [{ id: "2a4e1f53-4f7a-4f0c-9d1e-6b0b7d9e7c11", expires_at: new Date(Date.now() + 60_000) }];
  }
  if (q.startsWith("select ref, usd, source")) {
    return Object.entries(refUsd).map(([ref, usd]) => ({ ref, usd: String(usd), source: "kraken", market: "XLMUSD", change_24h: null, volume_24h_usd: null, quoted_at: new Date().toISOString() }));
  }
  if (q.startsWith("select 1 from lite.sponsorships")) return [];
  if (q.startsWith("select request, best, alternatives, expires_at from lite.swap_quotes")) {
    const last = stored.at(-1)!;
    return [{ request: last.request, best: last.best, alternatives: last.alternatives, expires_at: new Date(Date.now() + 60_000) }];
  }
  throw new Error(`unexpected query: ${q}`);
}));

Deno.test("a route through a token off the allowlist is never quoted, however much it brings", async () => {
  // As testnet's Aquarius answers XLM → USDC: XLM → AQUA → its issuer's USDC → USDT → Circle's USDC.
  aquariusChain = [
    { tokens: [XLM_SAC, AQUA], out: AQUA },
    { tokens: [AQUA, OTHER_USDC], out: OTHER_USDC },
    { tokens: [OTHER_USDC, USDT], out: USDT },
    { tokens: [USDT, USDC.contract], out: USDC.contract },
  ];
  const q = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100, ALL);
  assertEquals(q.routes!.map((r) => r.venue), ["soroswap", "sdex"], "Aquarius's route goes through AQUA and USDT");
  assertEquals([q.best.venue, q.routes![0].best, q.best.amountOut], ["soroswap", true, (50n * rates.soroswap).toString()]);
  assertEquals(q.alternatives.map((r) => r.venue), ["sdex"]);
  assertEquals(stored.at(-1)!.best.venue, "soroswap", "the quote /swap/build redeems has no Aquarius route either");
  assertEquals(stored.at(-1)!.alternatives.map((r) => r.venue), ["sdex"]);
});

Deno.test("an Aquarius chain on listed tokens only stays quoted, and is the best when it brings the most", async () => {
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  const q = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100, ALL);
  assertEquals(q.routes!.map((r) => r.venue), ["aquarius", "soroswap", "sdex"]);
  assertEquals([q.best.venue, q.best.amountOut], ["aquarius", (50n * rates.aquarius).toString()]);
});

Deno.test("an Aquarius chain that can't be read is never quoted", async () => {
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  // A hop that is not (tokens, pool, token out).
  aquariusChainXdr = xdr.ScVal.scvVec([xdr.ScVal.scvVec([addr(USDC.contract)])]).toXDR("base64");
  try {
    const q = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100, ALL);
    assertEquals(q.routes!.map((r) => r.venue), ["soroswap", "sdex"]);
  } finally {
    aquariusChainXdr = null;
  }
});

Deno.test("with no route left to sign, the quote says there is none", async () => {
  aquariusChain = [{ tokens: [XLM_SAC, AQUA], out: AQUA }, { tokens: [AQUA, USDC.contract], out: USDC.contract }];
  const before = { ...rates };
  rates.sdex = 0n;
  rates.soroswap = 0n;
  try {
    const e = await assertRejects(() => quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100, ALL), ApiError);
    assertEquals([e.status, e.code], [404, "no_route"]);
  } finally {
    Object.assign(rates, before);
  }
});

/** Monad's price impact (V3Router): 10,000 less the rate for `amountIn` against a small trade's rate (`smallOut` for
 *  `small`, a thousandth of the amount unless given), in basis points. */
function impactOf(out: bigint, smallOut: bigint, amountIn: bigint, small = amountIn / 1_000n): number {
  return Math.max(0, 10_000 - Number((out * small * 10_000n) / (smallOut * amountIn)));
}

/** A constant-product pool's true price impact for `amountIn` at `depth`: x / (depth + x), in basis points. */
function trueImpact(amountIn: bigint, depth: bigint): number {
  return (Number(amountIn) / Number(depth + amountIn)) * 10_000;
}

/** `actual` is within `bps` of `truth`. */
function near(actual: number | null | undefined, truth: number, bps: number, what = ""): void {
  assertEquals(actual !== null && actual !== undefined && Math.abs(actual - truth) <= bps, true, `${what} read ${actual}, truth ${truth.toFixed(1)}`);
}

Deno.test("each route's price impact is its rate for the amount against its own path's rate for a small trade", async () => {
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  const amountIn = 50n * ONE;
  // The Stellar DEX's book and Soroswap's pool as 1,000 and 500 XLM deep curves; Aquarius at one rate for any size.
  depths.sdex = 1_000n * ONE;
  depths.soroswap = 500n * ONE;
  try {
    const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100, ALL);
    const impact = Object.fromEntries(q.routes!.map((r) => [r.venue, r.priceImpactBps]));
    near(impact.sdex, trueImpact(amountIn, depths.sdex), 3, "the Stellar DEX");
    near(impact.soroswap, trueImpact(amountIn, depths.soroswap), 3, "Soroswap");
    assertEquals(impact.aquarius, 0, "the same rate at any size moves no price");
    // 50 XLM against 1,000 XLM of depth costs about 4.8%, against 500 XLM about 9.1%: what the rows show, never the gap
    // to Aquarius's better rate.
    assertEquals([impact.sdex! > 470 && impact.sdex! < 480, impact.soroswap! > 900 && impact.soroswap! < 915], [true, true]);
  } finally {
    depths.sdex = null;
    depths.soroswap = null;
  }
});

Deno.test("a deep route beside a thin pool priced better elsewhere is never blocked", async () => {
  // Soroswap 1,000,000 XLM deep at 1.8; the Stellar DEX a 20 XLM book at 47% more. Measured against the best small
  // trade anywhere, 20, 50 and 200 XLM through Soroswap would read about 32% and be refused.
  aquariusDown = true;
  depths.soroswap = 1_000_000n * ONE;
  depths.sdex = 20n * ONE;
  const before = { ...rates };
  rates.sdex = (rates.soroswap * 147n) / 100n;
  try {
    for (const xlm of [20n, 50n, 200n]) {
      const amountIn = xlm * ONE;
      const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100);
      const soroswap = q.routes!.find((r) => r.venue === "soroswap")!;
      assertEquals(q.routes![0].venue, "soroswap", `${xlm} XLM: the deep pool brings the most`);
      assertEquals(soroswap.priceImpactBps! < 100, true, `${xlm} XLM reads ${soroswap.priceImpactBps}`);
      const steps = await swapSteps(USER.publicKey(), q.quoteId);
      assertEquals(steps.at(-1)!.spec.kind, "swap_soroswap", `${xlm} XLM: never refused`);
    }
  } finally {
    aquariusDown = false;
    Object.assign(rates, before);
    depths.soroswap = null;
    depths.sdex = null;
  }
});

Deno.test("a Stellar DEX route is measured along its own path, not a better one for the small trade", async () => {
  aquariusChain = [{ tokens: [XLM_SAC, AQUA], out: AQUA }, { tokens: [AQUA, USDC.contract], out: USDC.contract }];
  const amountIn = 50n * ONE;
  // Direct: 1.7 at 1,000 XLM of depth. Through EURC: a better rate on a book so thin that 50 XLM gets less.
  depths.sdex = 1_000n * ONE;
  sdexViaEurc = { rate: 2_500_000n, depth: 20n * ONE };
  try {
    const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100, ["sdex"]);
    const sdex = q.routes!.find((r) => r.venue === "sdex")!;
    assertEquals(sdex.path, ["native", USDC.classic!], "50 XLM brings the most directly");
    near(sdex.priceImpactBps, trueImpact(amountIn, depths.sdex), 3, "its own path's 4.8%, not the 35% to the EURC book's small trade");
  } finally {
    depths.sdex = null;
    sdexViaEurc = null;
  }
});

Deno.test("a route whose own small trades are unknown has an unknown impact, never another pool's: never refused", async () => {
  // Aquarius's direct pool at 3.0 for the amount, while find-path answers every small trade through another listed
  // pool at 3.3: that pool's rate would read about 9.1%; it is unknown instead, held on the phone, never refused.
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  const amountIn = 50n * ONE;
  aquariusSmall = {
    below: amountIn,
    chain: [{ tokens: [XLM_SAC, BUSDC], out: BUSDC }, { tokens: [BUSDC, USDC.contract], out: USDC.contract }],
    rate: (rates.aquarius * 11n) / 10n,
  };
  try {
    const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100, ALL);
    const aquarius = q.routes!.find((r) => r.venue === "aquarius")!;
    assertEquals(aquarius.priceImpactBps, null);
    const swap = (await swapSteps(USER.publicKey(), q.quoteId, "aquarius")).at(-1)!.spec;
    assertEquals([swap.kind, "acceptedImpactBps" in swap], ["swap_aquarius", false], "an unknown buy is built without the override");
  } finally {
    aquariusSmall = null;
  }
});

Deno.test("an amount too small to read has an unknown impact on every venue, its book's included", async () => {
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  // 9 stroops: its small trades are all 0, and the trade itself brings under 100 base units.
  const q = await quote(USER.publicKey(), "XLM", "USDC", 9n, 100, ALL);
  assertEquals(q.routes!.map((r) => r.priceImpactBps), q.routes!.map(() => null));
});

Deno.test("Swap asks the Stellar DEX, Soroswap and Aquarius at once, and the best wins whichever venue it is", async () => {
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  assertEquals([...SWAP_VENUES], ["sdex", "soroswap", "aquarius"]);
  const before = { ...rates };
  try {
    for (const [winner, set] of [["aquarius", { sdex: 1_700_000n, soroswap: 1_800_000n, aquarius: 3_000_000n }],
      ["soroswap", { sdex: 1_700_000n, soroswap: 3_100_000n, aquarius: 3_000_000n }],
      ["sdex", { sdex: 3_200_000n, soroswap: 3_100_000n, aquarius: 3_000_000n }]] as const) {
      Object.assign(rates, set);
      findPathAsked.length = 0;
      const q = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100);
      assertEquals(q.best.venue, winner, `${winner} brings the most`);
      assertEquals(q.routes![0].venue, winner, "sent first");
      assertEquals(q.routes!.map((r) => r.best), [true, false, false]);
      assertEquals(new Set(q.routes!.map((r) => r.venue)), new Set(ALL), "every venue's route is kept");
      assertEquals(stored.at(-1)!.best.venue, winner, "the quote /swap/build redeems puts it first too");
      assertEquals(findPathAsked.length > 0, true, "find-path was asked");
    }
  } finally {
    Object.assign(rates, before);
  }
});

Deno.test("a venue that doesn't answer is left out, and the others still quote", async () => {
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  aquariusDown = true;
  try {
    const q = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100);
    assertEquals(q.routes!.map((r) => r.venue), ["soroswap", "sdex"], "Aquarius's API is down");
    assertEquals(q.best.venue, "soroswap");
  } finally {
    aquariusDown = false;
  }
  const before = { ...rates };
  rates.soroswap = 0n;
  try {
    const q = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100);
    assertEquals(q.routes!.map((r) => r.venue), ["aquarius", "sdex"], "Soroswap brings nothing");
  } finally {
    Object.assign(rates, before);
  }
});

Deno.test("a small trade along a way nobody can sign never sets the market rate", async () => {
  // As testnet answered it: 5,000 XLM goes through the direct XLM/USDC pool, while find-path answers 5 XLM
  // through AQUA and USDT at a far better rate for that size, and that other chain read as an impact of 64%.
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  const amountIn = 5_000n * ONE;
  aquariusSmall = {
    below: amountIn,
    chain: [{ tokens: [XLM_SAC, AQUA], out: AQUA }, { tokens: [AQUA, USDT], out: USDT }, { tokens: [USDT, USDC.contract], out: USDC.contract }],
    rate: rates.aquarius * 3n,
  };
  try {
    const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100, ALL);
    const aquarius = q.routes!.find((r) => r.venue === "aquarius")!;
    assertEquals(aquarius.path, [XLM_SAC, USDC.contract], "the route is the direct pool's");
    assertEquals(aquarius.priceImpactBps, null, "its own small trade went another way: better than the market read, so unknown, never 0");
    // Aquarius alone: the only small trade goes through AQUA and USDT, so there is no market rate at all.
    const alone = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100, ["aquarius"]);
    assertEquals(alone.routes!.map((r) => r.priceImpactBps), [null], "no impact from another chain's rate");
    // The same chain for the small trade: its impact, which a pool at one rate for any size puts at nothing.
    aquariusSmall = null;
    const same = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100, ALL);
    assertEquals(same.routes!.find((r) => r.venue === "aquarius")!.priceImpactBps, 0);
  } finally {
    aquariusSmall = null;
  }
});

Deno.test("an order-book path through another asset, known only at its tenth, has an unknown impact", async () => {
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  const amountIn = 50n * ONE;
  // Through EURC at a better rate than direct, on a deep book, but Horizon lists it only from 1 XLM: the thousandth
  // (0.05 XLM) and the hundredth find only the direct path; the tenth (5 XLM) the EURC one too. A book's tenth and the
  // trade say little of its top, and the pair's own book isn't this path's.
  sdexViaEurc = { rate: 2_500_000n, depth: 1_000_000n * ONE, from: ONE };
  try {
    const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100, ["sdex"]);
    const sdex = q.routes!.find((r) => r.venue === "sdex")!;
    assertEquals(sdex.path.length, 3, "50 XLM brings the most through EURC");
    assertEquals(sdex.priceImpactBps, null);
  } finally {
    sdexViaEurc = null;
  }
});

/** `call`'s answer, or an error once `ms` have passed without one. */
async function answersWithin<T>(ms: number, call: Promise<T>): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const never = new Promise<T>((_, no) => (timer = setTimeout(() => no(new Error(`no answer in ${ms} ms`)), ms)));
  try {
    return await Promise.race([call, never]);
  } finally {
    clearTimeout(timer);
  }
}

Deno.test("a venue that keeps its request open is left out after its wait, and the others still quote", async () => {
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  const wait = VENUE_WAIT.ms;
  VENUE_WAIT.ms = 400;
  try {
    for (const [stuck, left] of [["horizon", ["aquarius", "soroswap"]], ["soroban", ["aquarius", "sdex"]]] as const) {
      hung[stuck] = true;
      const started = Date.now();
      const q = await answersWithin(3_000, quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100));
      const took = Date.now() - started;
      hung[stuck] = false;
      assertEquals(q.routes!.map((r) => r.venue), [...left], `${stuck} never answers`);
      // The quote waits for the venue that doesn't answer once, VENUE_WAIT, then answers with the others.
      assertEquals(took >= 400 && took < 750, true, `the quote took ${took} ms`);
    }
  } finally {
    VENUE_WAIT.ms = wait;
    hung.horizon = hung.soroban = false;
    for (const go of letGo.splice(0)) go();
    await new Promise((r) => setTimeout(r, 50));
  }
});

Deno.test("every call a quote makes goes out in one round: each venue's amount and its small trades at once", async () => {
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  depths.sdex = 1_000n * ONE;
  late = 100;
  for (const k of Object.keys(peak)) delete peak[k];
  findPathAsked.length = 0;
  try {
    const q = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100);
    assertEquals(findPathAsked.slice(0, 4), [50n * ONE, 50n * ONE / 1_000n, 50n * ONE / 100n, 50n * ONE / 10n], "the amount and its small trades");
    assertEquals(peak, { "strict-send": 4, simulate: 4, "find-path": 4, order_book: 1, liquidity_pools: 1 }, "every call of each venue out together");
    assertEquals(q.routes!.every((r) => r.priceImpactBps !== null), true, "each route still has its impact");
  } finally {
    late = 0;
    depths.sdex = null;
  }
});

Deno.test("an Aquarius answer whose amount isn't a whole number leaves Aquarius out, and the quote still answers", async () => {
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  try {
    for (const amount of [undefined, 1.5, -3, 2 ** 60, "1e+21", "150000000.0", " 150000000", null, {}]) {
      aquariusAnswer = { amount };
      const q = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100);
      assertEquals(q.routes!.map((r) => r.venue), ["soroswap", "sdex"], `amount ${JSON.stringify(amount)}`);
    }
    // Digits as a string count, as a safe JSON number does.
    aquariusAnswer = { amount: (50n * rates.aquarius).toString() };
    const q = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100);
    assertEquals([q.best.venue, q.best.amountOut], ["aquarius", (50n * rates.aquarius).toString()]);
  } finally {
    aquariusAnswer = null;
  }
});

Deno.test("an Aquarius chain counts only from the token sold to the token bought, and its path is read from the chain", async () => {
  try {
    // Every token listed, so only the way the chain goes leaves it out: ending on another token, starting from one.
    for (const chain of [
      [{ tokens: [XLM_SAC, BUSDC], out: BUSDC }],
      [{ tokens: [BUSDC, USDC.contract], out: USDC.contract }],
      [{ tokens: [XLM_SAC, BUSDC], out: BUSDC }, { tokens: [XLM_SAC, USDC.contract], out: USDC.contract }],
      [{ tokens: [XLM_SAC, BUSDC], out: USDC.contract }],
    ]) {
      aquariusChain = chain;
      const q = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100, ALL);
      assertEquals(q.routes!.map((r) => r.venue), ["soroswap", "sdex"], JSON.stringify(chain));
    }
    // Through BUSDC to USDC: kept, its path the chain's whatever tokens_addresses says.
    aquariusChain = [{ tokens: [XLM_SAC, BUSDC], out: BUSDC }, { tokens: [BUSDC, USDC.contract], out: USDC.contract }];
    aquariusAnswer = { tokens_addresses: [XLM_SAC, AQUA, USDC.contract] };
    const q = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100, ALL);
    assertEquals(q.routes![0].venue, "aquarius");
    assertEquals(q.routes![0].path, [XLM_SAC, BUSDC, USDC.contract]);
  } finally {
    aquariusAnswer = null;
  }
});

Deno.test("each route says what it sells and brings in dollars, and its total loss; an unknown price leaves them null", async () => {
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  refUsd = { XLM: 0.12, USDC: 1 };
  forgetReferencePrices();
  try {
    const q = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100);
    for (const r of q.routes!) {
      assertEquals(r.valueInUsd, 6, `${r.venue}: 50 XLM at $0.12`);
      const out = Math.round((Number(r.amountOut) / 1e7) * 100) / 100;
      assertEquals(r.valueOutUsd, out, `${r.venue}: what it brings, at $1 a USDC`);
      assertEquals(r.totalLossBps, Math.round((1 - (Number(r.amountOut) / 1e7) / 6) * 10_000), `${r.venue}: from the values before rounding`);
    }
    // 50 XLM → 15 USDC through Aquarius at mainnet prices is a gain: a negative loss.
    assertEquals(q.routes![0].totalLossBps! < 0, true);
    refUsd = {};
    forgetReferencePrices();
    const unknown = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100);
    assertEquals(unknown.routes!.map((r) => [r.valueInUsd, r.valueOutUsd, r.totalLossBps]), unknown.routes!.map(() => [null, null, null]));
  } finally {
    refUsd = {};
    forgetReferencePrices();
  }
});

Deno.test("past 5% impact the best route says the most it sells within it; within 5% it says nothing", async () => {
  // Aquarius out of the way, so Soroswap's 100 XLM-deep pool is the best: 50 XLM moves its price about 33%.
  aquariusDown = true;
  const before = { ...rates };
  rates.soroswap = 3_000_000n;
  depths.soroswap = 100n * ONE;
  try {
    const q = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100);
    const best = q.routes![0];
    assertEquals(best.venue, "soroswap");
    assertEquals(best.priceImpactBps! > 500, true, `impact ${best.priceImpactBps}`);
    const max = BigInt(best.maxAmountAtImpact!);
    // Its impact at that amount (against the quote's small-trade rate) is at most 4.9%, so it reads under 5% quoted
    // again; at twice that, it isn't.
    const rateSmall = along(50n * ONE / 1_000n, rates.soroswap, depths.soroswap);
    const at = (x: bigint) => Math.max(0, 10_000 - Number((along(x, rates.soroswap, depths.soroswap) * (50n * ONE / 1_000n) * 10_000n) / (rateSmall * x)));
    assertEquals(at(max) <= 490, true, `${max}: ${at(max)}`);
    const again = await quote(USER.publicKey(), "XLM", "USDC", max, 100);
    assertEquals(again.routes![0].priceImpactBps! < 500, true, `quoted again at ${max}: ${again.routes![0].priceImpactBps}, out of the warning`);
    assertEquals(at(max * 2n) > 500, true, `${max * 2n}: ${at(max * 2n)}`);
    assertEquals(q.routes!.slice(1).every((r) => r.maxAmountAtImpact === null), true, "the best route's only");
    depths.soroswap = 1_000_000n * ONE;
    const deep = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100);
    assertEquals(deep.routes![0].maxAmountAtImpact, null, "within 5% already");
  } finally {
    aquariusDown = false;
    Object.assign(rates, before);
    depths.soroswap = null;
  }
});

Deno.test("a buy above 15% impact is refused unless the user's override is on; a sell never is", async () => {
  assertEquals(IMPACT_BLOCK_BPS, 1_500);
  assertEquals([isBuy("XLM"), isBuy("USDC"), isBuy("BUSDC"), isBuy(AQUA)], [true, true, false, false], "a buy spends XLM or USDC");
  aquariusDown = true;
  const before = { ...rates };
  rates.soroswap = 3_000_000n;
  depths.soroswap = 100n * ONE;
  try {
    const q = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100);
    assertEquals(q.routes![0].priceImpactBps! > IMPACT_BLOCK_BPS, true);
    const e = await assertRejects(() => buildSwap(USER.publicKey(), q.quoteId), ApiError);
    assertEquals([e.status, e.code, (e.detail as any).maxBps], [422, "price_impact_too_high", 1_500]);
    // With the override, the block doesn't stop it (the build may fail later on this stub, never for its impact).
    const overridden = await buildSwap(USER.publicKey(), q.quoteId, undefined, null, true).then(() => null, (err) => err);
    assertEquals(overridden?.code === "price_impact_too_high", false, "overridden");
    // A sell at the same impact: never refused.
    stored.at(-1)!.request.sell = "BUSDC";
    const sold = await buildSwap(USER.publicKey(), q.quoteId).then(() => null, (err) => err);
    assertEquals(sold?.code === "price_impact_too_high", false, "a sell");
    // A route stored without an impact: allowed.
    stored.at(-1)!.request.sell = "XLM";
    (stored.at(-1)!.best as any).priceImpactBps = null;
    const unknown = await buildSwap(USER.publicKey(), q.quoteId).then(() => null, (err) => err);
    assertEquals(unknown?.code === "price_impact_too_high", false, "unknown impact");
  } finally {
    aquariusDown = false;
    Object.assign(rates, before);
    depths.soroswap = null;
  }
});

/** Soroswap's pool alone, `rate` base units of USDC a XLM and `depth` deep: the Stellar DEX gives nothing, Aquarius is
 *  down. */
async function soroswapAlone<T>(rate: bigint, depth: bigint, run: () => Promise<T>): Promise<T> {
  aquariusDown = true;
  const before = { ...rates };
  rates.sdex = 0n;
  rates.soroswap = rate;
  depths.soroswap = depth;
  try {
    return await run();
  } finally {
    aquariusDown = false;
    Object.assign(rates, before);
    depths.soroswap = null;
  }
}

Deno.test("a token of few base units still reads its impact: a larger small trade when a thousandth brings too few", async () => {
  // 20 XLM into a 108 XLM pool that gives 5,500 base units a XLM: a thousandth brings 109 units, which rounding reads
  // about 0.9% low, and the impact with it, 14.86%, under the block. Its truth is 15.63%.
  await soroswapAlone(5_500n, 108n * ONE, async () => {
    const amountIn = 20n * ONE;
    const out = along(amountIn, 5_500n, 108n * ONE);
    const thousandth = impactOf(out, along(amountIn / 1_000n, 5_500n, 108n * ONE), amountIn);
    assertEquals(thousandth < IMPACT_BLOCK_BPS, true, `a thousandth alone reads ${thousandth}`);
    const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100);
    near(q.routes![0].priceImpactBps, trueImpact(amountIn, 108n * ONE), 100, "read from the thousandth and the hundredth");
    assertEquals(q.routes![0].priceImpactBps! > IMPACT_BLOCK_BPS, true);
    const e = await assertRejects(() => buildSwap(USER.publicKey(), q.quoteId), ApiError);
    assertEquals(e.code, "price_impact_too_high");
  });
  // 300 base units a XLM: even a tenth brings few units, so the rate reads a little low, and the impact with it. That
  // floor is a lower bound on the true impact, no worse than unknown: past the block, it is refused. 400 XLM into the
  // 108 XLM pool moves it about 79%; its small trades bring 119, 1,157 and 8,756 units.
  await soroswapAlone(300n, 108n * ONE, async () => {
    const amountIn = 400n * ONE;
    const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100);
    near(q.routes![0].priceImpactBps, trueImpact(amountIn, 108n * ONE), 150, "the thousandth's 119 units and the hundredth's");
    const e = await assertRejects(() => buildSwap(USER.publicKey(), q.quoteId), ApiError);
    assertEquals(e.code, "price_impact_too_high", "the floor is past the block, so the buy is refused");
  });
});

Deno.test("the hint asks at most four amounts, one after another, and gives up when its wait is over", async () => {
  await soroswapAlone(3_000_000n, 100n * ONE, async () => {
    const amountIn = 50n * ONE;
    simulated.length = 0;
    const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100);
    const shares = new Set([amountIn, amountIn / 1_000n, amountIn / 100n, amountIn / 10n]);
    const probes = simulated.filter((a) => !shares.has(a));
    assertEquals(probes.length > 0 && probes.length <= HINT_PROBES, true, `${probes.length} probes`);
    assertEquals(q.routes![0].maxAmountAtImpact !== null, true);
    // Each call 150 ms late, a 400 ms wait: the venues' round, then the hint's probes until 400 ms are up.
    const wait = VENUE_WAIT.ms;
    VENUE_WAIT.ms = 400;
    late = 150;
    simulated.length = 0;
    try {
      const started = Date.now();
      const slow = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100);
      const took = Date.now() - started;
      assertEquals(took < 150 + 400 + 200, true, `the quote took ${took} ms`);
      assertEquals(simulated.filter((a) => !shares.has(a)).length <= 3, true, "no probe starts after the wait");
      assertEquals(slow.routes![0].priceImpactBps! > 500, true);
    } finally {
      VENUE_WAIT.ms = wait;
      late = 0;
      await new Promise((r) => setTimeout(r, 200));
    }
  });
});

Deno.test("a starter's SDEX fallback is held to the block too: dropped without the override, its impact recorded with it", () => {
  const req = { sell: "USDC", buy: "XLM", amountIn: (10n * ONE).toString() };
  const picked = { venue: "soroswap" as Venue, amountOut: "1", path: [USDC.contract, XLM_SAC], minOut: "1", priceImpactBps: 200 };
  const sdex = { venue: "sdex" as Venue, amountOut: "1", path: [USDC.classic!, "native"], minOut: "1", priceImpactBps: 2_000 };
  assertEquals(starterFallbackStep(req, USDC.contract, picked, [picked, sdex], false), null, "the picked route at 2%, SDEX at 20%");
  const accepted = starterFallbackStep(req, USDC.contract, picked, [picked, sdex], true);
  assertEquals([accepted?.spec.kind, accepted?.spec.acceptedImpactBps], ["swap_sdex", 2_000], "with the override, recorded");
  const within = starterFallbackStep(req, USDC.contract, picked, [picked, { ...sdex, priceImpactBps: 1_000 }], false);
  assertEquals([within?.spec.kind, "acceptedImpactBps" in within!.spec], ["swap_sdex", false], "within the block");
  const unknown = starterFallbackStep(req, USDC.contract, picked, [picked, { ...sdex, priceImpactBps: null }], false);
  assertEquals(unknown?.spec.kind, "swap_sdex", "an unknown impact is never refused");
});

Deno.test("the override is recorded on the swap step and in its intent, which the log row keeps", async () => {
  await soroswapAlone(3_000_000n, 100n * ONE, async () => {
    const q = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100);
    const impact = q.routes![0].priceImpactBps!;
    assertEquals(impact > IMPACT_BLOCK_BPS, true);
    const steps = await swapSteps(USER.publicKey(), q.quoteId, undefined, true);
    const swap = steps.at(-1)!.spec;
    assertEquals([swap.kind, swap.acceptedImpactBps], ["swap_soroswap", impact]);
    const [sell, buy] = [await resolveAsset("XLM"), await resolveAsset("USDC")];
    assertEquals(swapIntent(USER.publicKey(), sell, buy, swap, "Soroswap").display?.acceptedImpactBps, impact);
    // Within the block, nothing is recorded.
    const intent = swapIntent(USER.publicKey(), sell, buy, { ...swap, acceptedImpactBps: undefined }, "Soroswap");
    assertEquals(Object.hasOwn(intent.display!, "acceptedImpactBps"), false);
  });
});

Deno.test("a quote stored before impacts were kept builds as it did: no impact, never refused", async () => {
  await soroswapAlone(3_000_000n, 100n * ONE, async () => {
    const q = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100);
    for (const r of [stored.at(-1)!.best, ...stored.at(-1)!.alternatives]) delete (r as any).priceImpactBps;
    const steps = await swapSteps(USER.publicKey(), q.quoteId);
    assertEquals([steps.at(-1)!.spec.kind, "acceptedImpactBps" in steps.at(-1)!.spec], ["swap_soroswap", false]);
  });
});

Deno.test("a venue other than the best is held to the block by its own impact", async () => {
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  // Aquarius at 3.0 for any size is the best and the market; the Stellar DEX gives 1.7 on a thin book, far below it.
  depths.sdex = 100n * ONE;
  try {
    const q = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100, ALL);
    const by = Object.fromEntries(q.routes!.map((r) => [r.venue, r.priceImpactBps]));
    assertEquals([q.routes![0].venue, by.aquarius, by.sdex! > IMPACT_BLOCK_BPS], ["aquarius", 0, true]);
    const e = await assertRejects(() => swapSteps(USER.publicKey(), q.quoteId, "sdex"), ApiError);
    assertEquals([e.code, (e.detail as any).impactBps], ["price_impact_too_high", by.sdex]);
    const best = await swapSteps(USER.publicKey(), q.quoteId);
    assertEquals(best.at(-1)!.spec.kind, "swap_aquarius");
  } finally {
    depths.sdex = null;
  }
});

Deno.test("each quote whose best route's impact is unknown is counted", async () => {
  // Aquarius alone, its small trades only through AQUA and USDT: no market rate.
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  aquariusSmall = { below: 50n * ONE, chain: [{ tokens: [XLM_SAC, AQUA], out: AQUA }, { tokens: [AQUA, USDC.contract], out: USDC.contract }], rate: rates.aquarius };
  try {
    const before = { ...impactSeen };
    const q = await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100, ["aquarius"]);
    assertEquals(q.routes![0].priceImpactBps, null);
    assertEquals([impactSeen.quotes - before.quotes, impactSeen.unknown - before.unknown], [1, 1]);
    await quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100, ["soroswap"]);
    assertEquals([impactSeen.quotes - before.quotes, impactSeen.unknown - before.unknown], [2, 1], "a known one isn't");
  } finally {
    aquariusSmall = null;
  }
});

Deno.test("a starter swap's build holds its SDEX fallback to the block: dropped without the override, recorded with it", async () => {
  // A starter where a local stack rehearses one: the user's USDC into XLM, with nothing spendable.
  Deno.env.set("LITE_STARTER_SWAP", "1");
  userXlm = "1.5000000";
  const usdcIn = (5n * ONE).toString();
  stored.push({
    request: { sell: "USDC", buy: "XLM", amountIn: usdcIn, slippageBps: 100 },
    best: { venue: "soroswap", amountOut: (25n * ONE).toString(), path: [USDC.contract, XLM_SAC], minOut: (24n * ONE).toString(), priceImpactBps: 200 } as any,
    alternatives: [{ venue: "sdex", amountOut: (20n * ONE).toString(), path: [USDC.classic!, "native"], minOut: (19n * ONE).toString(), priceImpactBps: 2_000 } as any],
  });
  const id = "2a4e1f53-4f7a-4f0c-9d1e-6b0b7d9e7c11";
  try {
    const plain = (await swapSteps(USER.publicKey(), id)).at(-1)!.spec;
    assertEquals([plain.kind, plain.starter, plain.fallback], ["swap_soroswap", true, null], "the picked route at 2%, SDEX at 20%: no fallback");
    const accepted = (await swapSteps(USER.publicKey(), id, undefined, true)).at(-1)!.spec;
    assertEquals([accepted.fallback?.spec.kind, accepted.fallback?.spec.acceptedImpactBps], ["swap_sdex", 2_000], "with the override, recorded on it");
    assertEquals("acceptedImpactBps" in accepted, false, "the picked route itself is within the block");
    (stored.at(-1)!.alternatives[0] as any).priceImpactBps = 900;
    const within = (await swapSteps(USER.publicKey(), id)).at(-1)!.spec;
    assertEquals([within.fallback?.spec.kind, "acceptedImpactBps" in within.fallback!.spec], ["swap_sdex", false]);
  } finally {
    Deno.env.delete("LITE_STARTER_SWAP");
    userXlm = "10000.0000000";
  }
});

Deno.test("a mispriced offer on another venue never sets a route's spot, at any size", async () => {
  // Aquarius at 1.75 for any size, its small trades only through AQUA (unlisted): unknown. A dust offer through EURC on
  // the Stellar DEX at 5 USDC a XLM, 0.1 XLM deep, fills the small trades of 2 to 50 XLM: never Aquarius's spot.
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  sdexViaEurc = { rate: 5_000_000n, depth: ONE / 10n };
  const before = { ...rates };
  rates.aquarius = 1_750_000n;
  try {
    for (const xlm of [2n, 5n, 10n, 50n]) {
      const amountIn = xlm * ONE;
      aquariusSmall = { below: amountIn, chain: [{ tokens: [XLM_SAC, AQUA], out: AQUA }, { tokens: [AQUA, USDC.contract], out: USDC.contract }], rate: rates.aquarius };
      const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100, ALL);
      assertEquals(q.routes!.find((r) => r.venue === "aquarius")!.priceImpactBps, null, `${xlm} XLM`);
      assertEquals((await swapSteps(USER.publicKey(), q.quoteId, "aquarius")).at(-1)!.spec.kind, "swap_aquarius", `${xlm} XLM: never refused`);
    }
  } finally {
    Object.assign(rates, before);
    aquariusSmall = null;
    sdexViaEurc = null;
  }
});

Deno.test("a pool route known only at its own tenth is read from its tenth and its trade: blocked at 16%", async () => {
  // Aquarius's direct pool at 3.0, 262.5 XLM deep: 50 XLM moves it 16%. find-path answers the thousandth and the
  // hundredth through BUSDC (listed) at the pool's own price, and the tenth (5 XLM) through the direct pool: measured
  // against that tenth alone, which carries its own impact, it would read about 14.4% and pass the block.
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  const amountIn = 50n * ONE;
  depths.aquarius = 2_625n * ONE / 10n;
  aquariusSmall = {
    below: amountIn / 10n,
    chain: [{ tokens: [XLM_SAC, BUSDC], out: BUSDC }, { tokens: [BUSDC, USDC.contract], out: USDC.contract }],
    rate: rates.aquarius,
  };
  try {
    const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100, ALL);
    const aquarius = q.routes!.find((r) => r.venue === "aquarius")!;
    near(aquarius.priceImpactBps, trueImpact(amountIn, depths.aquarius), 3, "against its venue's other chain at the pool's price");
    assertEquals(aquarius.priceImpactBps! > IMPACT_BLOCK_BPS, true, `${aquarius.priceImpactBps}`);
    const e = await assertRejects(() => swapSteps(USER.publicKey(), q.quoteId, "aquarius"), ApiError);
    assertEquals(e.code, "price_impact_too_high");
  } finally {
    depths.aquarius = null;
    aquariusSmall = null;
  }
});

Deno.test("a deep Aquarius route whose own thousandth and hundredth are unknown, beside a thin better pool, is never blocked", async () => {
  // Aquarius's direct pool at 3.0, 1,000,000 XLM deep; find-path answers the thousandth and the hundredth through AQUA
  // (unlisted) and the tenth through the pool itself. The Stellar DEX: a 20 XLM book at 47% more.
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  depths.aquarius = 1_000_000n * ONE;
  depths.sdex = 20n * ONE;
  const before = { ...rates };
  rates.sdex = (rates.aquarius * 147n) / 100n;
  rates.soroswap = 0n;
  try {
    for (const xlm of [20n, 50n, 200n]) {
      const amountIn = xlm * ONE;
      aquariusSmall = { below: amountIn / 10n, chain: [{ tokens: [XLM_SAC, AQUA], out: AQUA }, { tokens: [AQUA, USDC.contract], out: USDC.contract }], rate: rates.aquarius };
      const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100, ALL);
      const aquarius = q.routes!.find((r) => r.venue === "aquarius")!;
      near(aquarius.priceImpactBps, trueImpact(amountIn, depths.aquarius), 5, `${xlm} XLM`);
      assertEquals((await swapSteps(USER.publicKey(), q.quoteId, "aquarius")).at(-1)!.spec.kind, "swap_aquarius", `${xlm} XLM: never refused`);
    }
  } finally {
    Object.assign(rates, before);
    depths.aquarius = null;
    depths.sdex = null;
    aquariusSmall = null;
  }
});

Deno.test("a direct pair's thin top of book is its spot; without its book, unknown", async () => {
  // The direct book: 0.1 XLM at 1.70, then 1.36 without end. 50 XLM gets about 1.36: 19.9% under its top.
  sdexBook = [[ONE / 10n, 1_700_000n], [ONE, 1_360_000n]];
  try {
    const amountIn = 50n * ONE;
    const truth = (1 - Number(alongBook(amountIn, sdexBook)) / Number(amountIn * 1_700_000n / ONE)) * 10_000;
    orderBookAsked.length = 0;
    const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100, ["sdex"]);
    near(q.routes![0].priceImpactBps, truth, 5, "the book's top");
    const asked = new URLSearchParams(orderBookAsked[0]);
    assertEquals([asked.get("selling_asset_code"), asked.get("buying_asset_type")], ["USDC", "native"], "the offers selling what is bought");
    assertEquals((await assertRejects(() => buildSwap(USER.publicKey(), q.quoteId), ApiError)).code, "price_impact_too_high");
    // No book (Horizon doesn't answer it): unknown, never a curve through two of the book's trades (21.7% here).
    sdexBookDown = true;
    const without = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100, ["sdex"]);
    assertEquals(without.routes![0].priceImpactBps, null);
    assertEquals((await swapSteps(USER.publicKey(), without.quoteId)).at(-1)!.spec.kind, "swap_sdex", "unknown: never refused");
  } finally {
    sdexBook = null;
    sdexBookDown = false;
  }
});

Deno.test("a route known only at its own tenth, its venue's other small trades unlisted, is read from its own curve and blocked at 16%", async () => {
  aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
  const amountIn = 50n * ONE;
  depths.aquarius = 2_625n * ONE / 10n;
  aquariusSmall = { below: amountIn / 10n, chain: [{ tokens: [XLM_SAC, AQUA], out: AQUA }, { tokens: [AQUA, USDC.contract], out: USDC.contract }], rate: rates.aquarius };
  try {
    const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100, ALL);
    const aquarius = q.routes!.find((r) => r.venue === "aquarius")!;
    near(aquarius.priceImpactBps, trueImpact(amountIn, depths.aquarius), 5, "its tenth and its trade, never the tenth alone (14.4%)");
    assertEquals((await assertRejects(() => swapSteps(USER.publicKey(), q.quoteId, "aquarius"), ApiError)).code, "price_impact_too_high");
  } finally {
    depths.aquarius = null;
    aquariusSmall = null;
  }
});

Deno.test("a coarse token at a true 16% is blocked", async () => {
  // 5,500 base units a XLM, 105 XLM deep, 20 XLM: the thousandth brings 109 units, the hundredth 1,097.
  await soroswapAlone(5_500n, 105n * ONE, async () => {
    const amountIn = 20n * ONE;
    const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100);
    near(q.routes![0].priceImpactBps, trueImpact(amountIn, 105n * ONE), 75, "the thousandth (109 units) and the hundredth");
    assertEquals((await assertRejects(() => buildSwap(USER.publicKey(), q.quoteId), ApiError)).code, "price_impact_too_high");
  });
});

Deno.test("a thousandth that brings 0 and a hundredth that times out are unknown: blocked at a true 16%", async () => {
  await soroswapAlone(3_000_000n, 2_625n * ONE / 10n, async () => {
    const amountIn = 50n * ONE;
    soroswapForced.set(amountIn / 1_000n, 0n);
    soroswapForced.set(amountIn / 100n, null);
    try {
      const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100);
      near(q.routes![0].priceImpactBps, trueImpact(amountIn, 2_625n * ONE / 10n), 5, "its tenth and its trade");
      assertEquals((await assertRejects(() => buildSwap(USER.publicKey(), q.quoteId), ApiError)).code, "price_impact_too_high");
    } finally {
      soroswapForced.clear();
    }
  });
});

Deno.test("over random pools and books the reading is within 1.5 points of the truth, blocks only past it, and is unknown only for want of its own trades", async () => {
  // Seeded. Each case: a Soroswap pool (fee 0 to 1%, its small trades at random unanswered or 0), a Stellar DEX direct
  // book (random levels, thin tops included), both at once, or an Aquarius pool whose small trades find-path answers
  // through a second pool below a random size. Depth 10 to 1,000,000 XLM, 0 to 18 decimals, a true impact of 0.2% to
  // 60%. Every known reading is within 1.5 points of its own way's truth; never blocked under 13.5% nor let through
  // over 16.5%. An unknown has fewer than two usable small trades of its own and no book, or brings too few units
  // (under 100) to read its own rate.
  let seed = 0x5eed;
  const random = () => {
    seed = (seed + 0x6d2b79f5) | 0;
    let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4_294_967_296;
  };
  const between = (lo: number, hi: number) => Math.exp(Math.log(lo) + random() * (Math.log(hi) - Math.log(lo)));
  const pick = <T,>(xs: T[]) => xs[Math.floor(random() * xs.length)];
  const units = (dec: number) => BigInt(Math.max(1, Math.round(between(0.01, 1_000) * 10 ** Math.min(dec, 15)))) * 10n ** BigInt(Math.max(0, dec - 15));
  const before = { ...rates };
  let [read, unknown, skipped] = [0, 0, 0];
  try {
    for (let i = 0; i < 400; i++) {
      const kind = pick(["pool", "book", "both", "aquarius"] as const);
      const depth = BigInt(Math.round(between(10, 1_000_000) * 1e7));
      const rate = units(Math.floor(random() * 19));
      const impact = between(0.002, 0.6);
      const amountIn = BigInt(Math.max(1, Math.round((impact * Number(depth)) / (1 - impact))));
      const smalls = [amountIn / 1_000n, amountIn / 100n, amountIn / 10n];
      const what = `case ${i} (${kind}): ${depth} deep, ${rate} a XLM, ${amountIn} in`;
      // The venues for this case.
      Object.assign(rates, { sdex: 0n, soroswap: 0n, aquarius: 0n });
      aquariusDown = kind !== "aquarius";
      soroswapForced.clear();
      soroswapFeeBps.bps = 0n;
      let below = 0n;
      if (kind === "pool" || kind === "both") {
        rates.soroswap = rate;
        depths.soroswap = depth;
        soroswapFeeBps.bps = pick([0n, 5n, 30n, 100n]);
        for (const x of smalls) {
          const r = random();
          if (r < 0.15) soroswapForced.set(x, null);
          else if (r < 0.25) soroswapForced.set(x, 0n);
        }
      }
      if (kind === "book" || kind === "both") {
        const top = kind === "both" ? (rate * BigInt(Math.round(between(0.5, 1.5) * 1000))) / 1000n : rate;
        const levels: [bigint, bigint][] = [];
        let price = top;
        for (let k = 0, n = 1 + Math.floor(random() * 6); k < n; k++) {
          levels.push([BigInt(Math.max(1, Math.round(between(0.001, 1_000) * 1e7))), price]);
          price = (price * BigInt(Math.round(between(0.9, 0.999) * 1e6))) / 1_000_000n;
        }
        sdexBook = levels;
        rates.sdex = top;
      } else sdexBook = null;
      if (kind === "aquarius") {
        aquariusChain = [{ tokens: [XLM_SAC, USDC.contract], out: USDC.contract }];
        rates.aquarius = rate;
        depths.aquarius = depth;
        // The second pool answers the small trades below `below`; the trade itself always goes through the first.
        below = pick([0n, amountIn / 100n + 1n, amountIn / 10n + 1n, amountIn]);
        aquariusSmall = below > 0n ? { below, chain: [{ tokens: [XLM_SAC, BUSDC], out: BUSDC }, { tokens: [BUSDC, USDC.contract], out: USDC.contract }], rate: (rate * 13n) / 10n } : null;
      }
      // No venue with a route (a pool whose output rounds to nothing): counted, and anything else fails the test.
      const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100).catch((e) => {
        if (e instanceof ApiError && e.code === "no_route") return null;
        throw e;
      });
      if (!q) {
        skipped++;
        continue;
      }
      for (const r of q.routes!) {
        let truth: number;
        let usable = 0;
        let book = false;
        if (r.venue === "soroswap") {
          const fee = soroswapFeeBps.bps;
          const net = (amountIn * (10_000n - fee)) / 10_000n;
          truth = (Number(net) / Number(depth + net)) * 10_000;
          usable = smalls.filter((x) => x > 0n && soroswapForced.get(x) !== null && soroswapForced.get(x) !== 0n &&
            (soroswapForced.has(x) ? soroswapForced.get(x)! : along((x * (10_000n - fee)) / 10_000n, rate, depth)) >= 100n).length;
        } else if (r.venue === "sdex") {
          truth = (1 - Number(BigInt(r.amountOut)) / (Number(amountIn) * Number(sdexBook![0][1]) / 1e7)) * 10_000;
          book = true;
        } else {
          truth = (Number(amountIn) / Number(depth + amountIn)) * 10_000;
          usable = smalls.filter((x) => x > 0n && x >= below && along(x, rate, depth) >= 100n).length;
        }
        const got = r.priceImpactBps;
        if (got === null) {
          unknown++;
          const tooFew = BigInt(r.amountOut) < 100n;
          // A pool with one usable small trade is read through its trade; a direct pair always has its book here.
          assertEquals(tooFew || (!book && usable === 0), true, `${what}, ${r.venue}: unknown with ${usable} usable small trades${book ? " and a book" : ""}`);
          continue;
        }
        read++;
        near(got, truth, 150, `${what}, ${r.venue}`);
        if (truth < 1_350) assertEquals(got <= IMPACT_BLOCK_BPS, true, `${what}, ${r.venue}: blocked at ${got}, truth ${truth}`);
        if (truth > 1_650) assertEquals(got > IMPACT_BLOCK_BPS, true, `${what}, ${r.venue}: let through at ${got}, truth ${truth}`);
      }
    }
  } finally {
    Object.assign(rates, before);
    Object.assign(depths, { sdex: null, soroswap: null, aquarius: null });
    aquariusDown = false;
    aquariusSmall = null;
    sdexBook = null;
    soroswapForced.clear();
    soroswapFeeBps.bps = 0n;
  }
  console.log(`property: ${read} read, ${unknown} unknown, ${skipped} without a route`);
  assertEquals(read > 300, true, `${read} read`);
  assertEquals(unknown <= UNKNOWN_CAP, true, `${unknown} unknown, more than the ${UNKNOWN_CAP} today: a reading lost`);
  assertEquals(skipped <= SKIPPED_CAP, true, `${skipped} cases without a route, more than the ${SKIPPED_CAP} today`);
});

/** How many of the property test's routes read unknown today: a change that makes more of them unknown fails it. */
const UNKNOWN_CAP = 64;
/** How many of its cases have no route at all today: tokens of 1 to 8 units a XLM whose output rounds to nothing. */
const SKIPPED_CAP = 7;

Deno.test("a route's own order book is read from its top: levels it takes itself are never dropped as a mispriced offer", async () => {
  // The Stellar DEX's direct book, as multiples of 1.70: 1 XLM at 1.00, 1.5 at 0.92, 7.5 at 0.85, then 0.80 without end.
  // 50 XLM brings 69.28, 18.5% below its top; read from the tenth and the trade instead, it would say 10.6% and pass.
  sdexBook = [[ONE, 1_700_000n], [15n * ONE / 10n, 1_564_000n], [75n * ONE / 10n, 1_445_000n], [ONE, 1_360_000n]];
  try {
    const amountIn = 50n * ONE;
    const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100, ["sdex"]);
    const truth = (1 - Number(alongBook(amountIn, sdexBook)) / Number(amountIn * 1_700_000n / ONE)) * 10_000;
    near(q.routes![0].priceImpactBps, truth, 30, "against the top of its own book");
    assertEquals((await assertRejects(() => buildSwap(USER.publicKey(), q.quoteId), ApiError)).code, "price_impact_too_high");
  } finally {
    sdexBook = null;
  }
});

Deno.test("a direct pair whose liquidity pool beats its book is read from the pool", async () => {
  // The book's top at 0.17; the pair's pool 2,000 XLM to 360 USDC (0.18, 0.17946 after its 0.3% fee). A path payment
  // takes the pool's better rate: measured against the book's top it would beat it, and be unknown.
  sdexPool = { xlm: 2_000n * ONE, usdc: 360n * ONE };
  const before = { ...rates };
  try {
    const amountIn = 10n * ONE;
    const spot = 0.18 * 0.997;
    // The direct path brings what the pool's spot gives, less 2% (the test's book stands in for the path's answer).
    rates.sdex = BigInt(Math.round(spot * 0.98 * 1e7));
    const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100, ["sdex"]);
    near(q.routes![0].priceImpactBps, 200, 3, "against the pool's spot");
  } finally {
    Object.assign(rates, before);
    sdexPool = null;
  }
});

Deno.test("a route that beats its own spot is unknown, never 0, and never refused", async () => {
  // The direct pair's book shows 0.17 at its top, its pool doesn't answer, and the path brings 0.175: filled somewhere
  // the spot didn't see. Read against the book it would be under 0, so 0%: unknown instead.
  const before = { ...rates };
  sdexShownTop = 1_700_000n;
  rates.sdex = 1_750_000n;
  try {
    const q = await quote(USER.publicKey(), "XLM", "USDC", 10n * ONE, 100, ["sdex"]);
    assertEquals(q.routes![0].priceImpactBps, null);
    assertEquals((await swapSteps(USER.publicKey(), q.quoteId)).at(-1)!.spec.kind, "swap_sdex", "unknown: never refused");
    assertEquals(priceImpact(1_750_000n, ONE, { rate: 0.17, high: 0.17 }), null, "beats its spot: unknown");
    assertEquals(priceImpact(1_700_000n, ONE, { rate: 0.17, high: 0.17 }), 0, "at its spot, after rounding: 0");
  } finally {
    Object.assign(rates, before);
    sdexShownTop = null;
  }
});

Deno.test("a Stellar DEX path through another asset is read from its two smallest small trades", async () => {
  // Through EURC, a book: 0.1 XLM at 0.30, then 0.20 without end; the direct pair pays 0.10, so the EURC path is the
  // route. 50 XLM brings 10.01 USDC, 33.3% under its top. The thousandth and the hundredth read about 36% (a book's
  // second level is a straight line, which the fit takes for a curve, so it reads high); the hundredth and the tenth
  // would read about 10% and pass.
  const before = { ...rates };
  rates.sdex = 1_000_000n;
  sdexViaEurc = { rate: 0n, depth: 0n, book: [[ONE / 10n, 3_000_000n], [1_000n * ONE, 2_000_000n]] };
  try {
    const amountIn = 50n * ONE;
    const q = await quote(USER.publicKey(), "XLM", "USDC", amountIn, 100, ["sdex"]);
    assertEquals(q.best.path.length, 3, "through EURC");
    const truth = (1 - Number(alongBook(amountIn, sdexViaEurc.book!)) / (50 * 0.3 * 1e7)) * 10_000;
    const got = q.routes![0].priceImpactBps!;
    assertEquals(got >= truth && got < truth + 400, true, `${got} against a truth of ${truth}`);
    assertEquals((await assertRejects(() => buildSwap(USER.publicKey(), q.quoteId), ApiError)).code, "price_impact_too_high");
  } finally {
    Object.assign(rates, before);
    sdexViaEurc = null;
  }
});

Deno.test("a Stellar DEX path through another asset without a usable thousandth is unknown, never read low", () => {
  // XLM -> M -> B, hop 2 a book: 0.5% of the amount at 1.00, then 0.80 without end. 1,000 XLM brings 801: 19.9% under
  // the top. Through the hundredth and the tenth alone the fit reads about 12% and would let the buy through.
  const A = 1_000n * ONE;
  const along = (x: bigint) => (x <= A / 200n ? x : A / 200n + ((x - A / 200n) * 8n) / 10n);
  const route = { venue: "sdex" as const, amountOut: along(A).toString(), path: ["native", "M:G", "B:G"] } as never;
  const read = (own: (bigint | null)[]) => {
    const spot = references(A, [{ route, own, book: null } as never]).get(route) ?? null;
    return spot ? priceImpact(along(A), A, spot) : null;
  };
  for (const own of [[null, along(A / 100n), along(A / 10n)], [0n, along(A / 100n), along(A / 10n)], [99n, along(A / 100n), along(A / 10n)]]) {
    assertEquals(read(own), null, `own ${own.map(String)}: unknown`);
  }
  const known = read([along(A / 1000n), along(A / 100n), along(A / 10n)])!;
  assertEquals(known > IMPACT_BLOCK_BPS, true, `with its thousandth it reads ${known} and is blocked`);
});

Deno.test("a direct pair's book and pool that keep their requests open leave its impact unknown after one wait", async () => {
  const wait = VENUE_WAIT.ms;
  VENUE_WAIT.ms = 400;
  hung.book = true;
  try {
    const started = Date.now();
    const q = await answersWithin(3_000, quote(USER.publicKey(), "XLM", "USDC", 50n * ONE, 100, ["sdex"]));
    const took = Date.now() - started;
    assertEquals(q.routes!.map((r) => [r.venue, r.priceImpactBps]), [["sdex", null]], "the route offered, its impact unknown");
    assertEquals(took >= 400 && took < 750, true, `the quote took ${took} ms`);
  } finally {
    VENUE_WAIT.ms = wait;
    hung.book = false;
    for (const go of letGo.splice(0)) go();
    await new Promise((r) => setTimeout(r, 50));
  }
});
