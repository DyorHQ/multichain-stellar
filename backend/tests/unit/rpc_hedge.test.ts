// A simulation Stellar's RPC is slow to answer is sent again (stellar.ts `hedged`, `simulate`): the public RPC answers a
// call in about 0.3 s, but now and then holds one for 10 s or more, and a launch's ticket waits on a dozen of them (its
// state, its quote, its trade's build). The first answer wins; an error counts only once no read is left to answer.
import { nativeToScVal, StrKey, Transaction, TransactionBuilder } from "@stellar/stellar-sdk";
import { assert, assertEquals, assertRejects } from "jsr:@std/assert@1";
import { setTestEnv } from "../fixtures/routes/harness.ts";

setTestEnv();
const { TESTNET } = await import("../../supabase/functions/_shared/networks.ts");
const { hedged, RPC_HEDGE_MS, view } = await import("../../supabase/functions/_shared/stellar.ts");

const COIN = StrKey.encodeContract(new Uint8Array(32).fill(41) as any);

/** A read that answers `value` (or fails with it) once `open` is called, counted in `started`. */
function held<T>() {
  const waiting: Array<() => void> = [];
  return {
    started: 0,
    read(answer: () => T) {
      this.started++;
      return new Promise<T>((resolve, reject) => {
        waiting.push(() => {
          try {
            resolve(answer());
          } catch (err) {
            reject(err);
          }
        });
      });
    },
    open() {
      waiting.splice(0).forEach((go) => go());
    },
  };
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

Deno.test("a read that answers in time is sent once", async () => {
  let started = 0;
  const value = await hedged(async () => {
    started++;
    await sleep(10);
    return "answer";
  }, 200);
  assertEquals([value, started], ["answer", 1]);
  await sleep(250);
  assertEquals(started, 1, "no second read once answered");
});

Deno.test("a read held past the hedge is sent again, and the first answer wins", async () => {
  const slow = held<string>();
  let started = 0;
  const at = Date.now();
  const value = await hedged(() => (++started === 1 ? slow.read(() => "late") : Promise.resolve("second")), 100);
  assertEquals([value, started], ["second", 2]);
  assert(Date.now() - at < 1_000, `answered in ${Date.now() - at} ms`);
  slow.open();
});

Deno.test("an error before the hedge fails at once, with no second read", async () => {
  let started = 0;
  const at = Date.now();
  await assertRejects(() => hedged(() => (started++, Promise.reject(new Error("refused"))), 200), Error, "refused");
  assert(Date.now() - at < 150);
  await sleep(250);
  assertEquals(started, 1);
});

Deno.test("an error of one read waits for the other, and both failing fails with the first error", async () => {
  // The first read is held, fails after the second started; the second answers.
  const first = held<string>();
  let started = 0;
  const answered = hedged(() => (++started === 1 ? first.read(() => { throw new Error("first"); }) : sleep(50).then(() => "second")), 50);
  await sleep(70);
  first.open();
  assertEquals(await answered, "second");

  // Both fail: the first error is the one said.
  const a = held<string>();
  const b = held<string>();
  let n = 0;
  const failing = hedged(() => (++n === 1 ? a.read(() => { throw new Error("a"); }) : b.read(() => { throw new Error("b"); })), 50);
  await sleep(70);
  b.open();
  await sleep(10);
  a.open();
  await assertRejects(() => failing, Error, "b");
});

// view() against a fake RPC that holds the first simulation and answers the second at once: the read answers in about
// RPC_HEDGE_MS, never in the time the RPC held the first.
let simulations = 0;
const firstHeld = held<Response>();
const realFetch = globalThis.fetch;

Deno.test({
  name: "a contract read the RPC holds is answered by the same simulation sent again",
  sanitizeOps: false,
  sanitizeResources: false,
  async fn() {
    globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
      const req = input instanceof Request ? input : new Request(String(input), init);
      if (new URL(req.url).host !== "soroban-testnet.stellar.org") return new Response("offline", { status: 503 });
      const body = await req.json();
      TransactionBuilder.fromXDR(body.params.transaction, TESTNET.passphrase) as Transaction;
      const answer = () =>
        Response.json({
          jsonrpc: "2.0",
          id: body.id,
          result: { latestLedger: 1, results: [{ auth: [], xdr: nativeToScVal(7n, { type: "i128" }).toXDR("base64") }], events: [] },
        });
      simulations++;
      return simulations === 1 ? firstHeld.read(answer) : answer();
    }) as typeof fetch;
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      const at = Date.now();
      // Given up 5 s past the hedge: without it, the read waits as long as the RPC holds the first simulation.
      const late = new Promise<string>((resolve) => timer = setTimeout(() => resolve("still waiting"), RPC_HEDGE_MS + 5_000));
      const value = await Promise.race([view(COIN, "balance"), late]);
      const ms = Date.now() - at;
      assertEquals([value, simulations], [7n, 2]);
      assert(ms >= RPC_HEDGE_MS && ms < RPC_HEDGE_MS + 1_000, `answered in ${ms} ms`);
    } finally {
      clearTimeout(timer);
      firstHeld.open();
      await sleep(50);
      globalThis.fetch = realFetch;
    }
  },
});
