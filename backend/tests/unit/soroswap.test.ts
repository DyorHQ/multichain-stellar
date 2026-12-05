// The Soroswap aggregator API client (soroswap.ts): the key goes only in the Authorization header to the pinned API,
// never into an error; an answer that doesn't quote the amount asked, or isn't readable, is refused, so Swap falls
// back to its own venues; a quote is reused for a moment, not longer.
import { assert, assertEquals, assertRejects } from "jsr:@std/assert@1";
import { setTestEnv } from "../fixtures/routes/harness.ts";

setTestEnv();
const { soroswapQuote, soroswapBuild, replaceSoroswapFetch, SoroswapError, soroswapConfigured, SOROSWAP_PROTOCOLS } = await import("../../supabase/functions/_shared/soroswap.ts");

const KEY = "soroswap-unit-test-".repeat(2);
const XLM = "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC";
const USDC = "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA";

function answer(status: number, body: unknown, seen: { url: string; init: RequestInit }[]) {
  replaceSoroswapFetch(((url: string | URL | Request, init?: RequestInit) => {
    seen.push({ url: String(url), init: init ?? {} });
    return Promise.resolve(new Response(typeof body === "string" ? body : JSON.stringify(body), { status }));
  }) as typeof fetch);
}

Deno.test("a quote asks the pinned API with the key as a bearer token, and reads what Swap needs", async () => {
  const seen: { url: string; init: RequestInit }[] = [];
  answer(200, { amountIn: "10000000", amountOut: "2500000", otherAmountThreshold: "2475000", priceImpactPct: "0.12", platform: "router" }, seen);
  const q = await soroswapQuote({ assetIn: XLM, assetOut: USDC, amount: 10_000_000n, slippageBps: 100 }, KEY);
  assertEquals([q.amountIn, q.amountOut, q.minOut, q.priceImpactBps], [10_000_000n, 2_500_000n, 2_475_000n, 12]);
  assertEquals(seen[0].url, "https://api.soroswap.finance/quote?network=testnet");
  assert((seen[0].init.headers as Record<string, string>).authorization === `Bearer ${KEY}`);
  const body = JSON.parse(String(seen[0].init.body));
  assertEquals(body, { assetIn: XLM, assetOut: USDC, amount: "10000000", tradeType: "EXACT_IN", protocols: [...SOROSWAP_PROTOCOLS], slippageBps: 100 });
  // The same pair and amount, a moment later: no second call.
  await soroswapQuote({ assetIn: XLM, assetOut: USDC, amount: 10_000_000n, slippageBps: 100 }, KEY);
  assertEquals(seen.length, 1);
  replaceSoroswapFetch(null);
});

Deno.test("no key, a refusal or an unreadable answer is an error that names no key", async () => {
  const input = { assetIn: XLM, assetOut: USDC, amount: 10_000_000n, slippageBps: 100 };
  assertEquals(soroswapConfigured(undefined), false);
  await assertRejects(() => soroswapQuote(input, undefined), SoroswapError, "no_key");
  for (const [status, body] of [
    [401, { message: `bad key ${KEY}` }],
    [500, "oops"],
    [200, "not json"],
    [200, { amountIn: "9", amountOut: "2500000" }],
    [200, { amountIn: "10000000", amountOut: "0" }],
    [200, { amountIn: "10000000", amountOut: 1.5 }],
  ] as [number, unknown][]) {
    answer(status, body, []);
    const e = await assertRejects(() => soroswapQuote(input, KEY), SoroswapError);
    assert(!e.message.includes(KEY), "an error carried the key");
  }
  replaceSoroswapFetch(null);
});

Deno.test("a build sends the quote back for the user's own account and returns only a transaction", async () => {
  const seen: { url: string; init: RequestInit }[] = [];
  answer(200, { amountIn: "10000000", amountOut: "2500000" }, seen);
  const q = await soroswapQuote({ assetIn: XLM, assetOut: USDC, amount: 10_000_000n, slippageBps: 50 }, KEY);
  const user = "GDRXE2BQUC3AZNPVFSCEZ76NJ3WWL25FYFK6RGZGIEKWE4SOOHSUJUJ6";
  answer(200, { xdr: "AAAAAgAAAADjcmgwoLYMtfUshEz/zU7tZeulwVXomyZBFWJy" }, seen);
  assertEquals(await soroswapBuild(q, user, KEY), "AAAAAgAAAADjcmgwoLYMtfUshEz/zU7tZeulwVXomyZBFWJy");
  assertEquals(seen.at(-1)!.url, "https://api.soroswap.finance/quote/build?network=testnet");
  assertEquals(JSON.parse(String(seen.at(-1)!.init.body)), { quote: q.raw, from: user, to: user });
  answer(200, { xdr: "<script>" }, seen);
  await assertRejects(() => soroswapBuild(q, user, KEY), SoroswapError, "unreadable");
  replaceSoroswapFetch(null);
});
