// swap (docs/DESIGN-stellar-parity.md §6.8, §6.11, §12.6; DESIGN-stellar-native.md §3.7): a quote asks the Stellar
// DEX, Soroswap and Aquarius and keeps every venue's route both verifiers sign, the one that brings the most first
// and marked best; it says what needs enabling and that testnet has no starter swap. 50 XLM for USDC through the best
// route, whichever venue it is (the run reports which won), then a little through another venue picked by name, and
// USDC back to XLM forced through Aquarius where it quotes a route, as only a test asks (the app always takes the
// best), so its build path is proven even when it isn't the best. Each is paid by the user and settled with what it
// delivered (result.amountOut, at least the quote's minimum) in the API's answer and its log row.
// LITE_E2E_RECORD_AQUARIUS names a file the Aquarius step is written to (its transaction, intent and user), for
// StellarKit's test of the phone's verifier.
import type { E2E } from "../lite_e2e.ts";
import { expectFeePaidBy, logged, setUp } from "./auth.ts";

export default async function swap(t: E2E): Promise<string> {
  await setUp(t);
  const { api, bal, ONE, runPlan } = t;
  const user = t.user.publicKey();

  async function swapVia(sell: string, buy: string, amount: bigint, venue?: string) {
    const q = await api("POST", "/swap/quote", { sell, buy, amount: amount.toString(), slippageBps: 300 });
    const best = q.routes.filter((r: any) => r.best);
    if (best.length !== 1 || !q.routes[0].best) throw new Error(`routes: ${JSON.stringify(q.routes)}`);
    if (q.routes.some((r: any) => BigInt(r.amountOut) > BigInt(best[0].amountOut))) throw new Error(`the best brings less than another: ${JSON.stringify(q.routes)}`);
    if (q.best.venue !== best[0].venue || q.best.minOut !== best[0].minOut) throw new Error("the legacy best isn't the best route");
    if (JSON.stringify(q.needsEnable) !== "[]" || q.starterSwap?.eligible !== false) {
      throw new Error(`needsEnable ${JSON.stringify(q.needsEnable)}, starterSwap ${JSON.stringify(q.starterSwap)}`);
    }
    const route = venue ? q.routes.find((r: any) => r.venue === venue) : best[0];
    if (!route) return { q, route: null, out: null, step: null };
    const plan = await api("POST", "/swap/build", { quoteId: q.quoteId, ...(venue ? { venue } : {}) });
    const step = plan.steps[plan.steps.length - 1];
    if (step.stepKind !== `swap_${route.venue}` || step.feePayer !== "user" || step.intent.to !== user) throw new Error(`the swap step: ${JSON.stringify(step).slice(0, 300)}`);
    const before = await api("GET", "/account");
    const [status] = await runPlan(plan);
    const after = await api("GET", "/account");
    const out = status.result?.amountOut;
    if (status.feePayer !== "user" || !out || BigInt(out) < BigInt(route.minOut)) throw new Error(`the swap's status: ${JSON.stringify(status)}`);
    // What was bought rose by what the swap delivered; XLM bought also paid the swap's fee.
    const fee = buy === "XLM" ? BigInt(status.feeCharged) : 0n;
    if (bal(after, buy) - bal(before, buy) + fee !== BigInt(out)) throw new Error(`${buy} rose by ${bal(after, buy) - bal(before, buy)}, amountOut says ${out}`);
    await expectFeePaidBy(t, status.hash, user, BigInt(status.feeCharged));
    const row = await logged(t, status.hash);
    if (row.fee_payer !== "user" || row.step_kind !== `swap_${route.venue}` || row.section !== "spot" || row.result?.amountOut !== out) throw new Error(`the swap's log row: ${JSON.stringify(row)}`);
    return { q, route, out, step };
  }

  const units = (n: bigint | string) => (Number(n) / 1e7).toFixed(4);
  const first = await swapVia("XLM", "USDC", 50n * ONE);
  const other = first.q.routes.find((r: any) => !r.best);
  const second = other ? await swapVia("XLM", "USDC", 5n * ONE, other.venue) : null;
  const quotes = first.q.routes.map((r: any) => `${r.venue}:${(Number(r.amountOut) / 1e7).toFixed(2)}`).join(" ");

  // Aquarius, forced. Its find-path answers one path for a pair, its best, and testnet's best often goes through tokens
  // off the allowlist (AQUA, its issuer's USDC and USDT, a Blend share token), which no quote offers. A quote doesn't
  // say why a venue is left out, so an API that is down or slow reads the same here. The run swaps through Aquarius
  // where it quotes a route, and otherwise says which pairs it tried; StellarKit's AquariusTestnetStepTests holds a
  // step it built and settled.
  const tried: string[] = [`XLM → USDC: ${first.q.routes.some((r: any) => r.venue === "aquarius") ? "quoted" : "no Aquarius route quoted"}`];
  const aquarius = await swapVia("USDC", "XLM", ONE, "aquarius");
  tried.push(`USDC → XLM: ${aquarius.route ? "quoted" : "no Aquarius route quoted"}`);
  const record = Deno.env.get("LITE_E2E_RECORD_AQUARIUS");
  if (record && aquarius.step) {
    await Deno.writeTextFile(record, JSON.stringify({ user, xdr: aquarius.step.xdr, intent: aquarius.step.intent, recordedAt: new Date().toISOString() }, null, 2) + "\n");
  }

  return `50 XLM → ${units(first.out!)} USDC via ${first.route!.venue}, the best (quotes ${quotes})` +
    (second?.route ? `; 5 XLM → ${units(second.out!)} USDC via ${second.route.venue}, picked by name` : "; one venue quoted") +
    (aquarius.route ? `; 1 USDC → ${units(aquarius.out!)} XLM via Aquarius, forced (${tried.join("; ")})` : `; Aquarius offered no route to force (${tried.join("; ")})`) +
    "; each paid by the user, amountOut in the status and the log";
}
