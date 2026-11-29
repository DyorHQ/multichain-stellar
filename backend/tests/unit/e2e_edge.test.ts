// The end-to-end phase that checks which IP the hosted API's rate limits count (backend/tests/e2e/phases/edge.ts), with
// no network: on a loopback API it is skipped before it sends anything; against a hosted API it passes only when the
// first sign-in challenges are answered and a later one is refused as rate_limited. It fails when an API keyed on a
// made-up header answers them all, when the very first challenge is already refused (a counter that can't answer
// refuses every sign-in, which proves nothing about the headers), and on any other answer, which it names.
import { assert, assertEquals, assertRejects } from "jsr:@std/assert@1";
import { setTestEnv } from "../fixtures/routes/harness.ts";

setTestEnv();
const { CHALLENGES, default: edge, isLoopback } = await import("../e2e/phases/edge.ts");

const HOSTED = "https://api.example.test/functions/v1/lite";
const RATE_LIMITED = { error: { code: "rate_limited", message: "Too many requests. Wait a moment and try again.", detail: null } };
const HEADER_FAILURE = "a client-set IP header chose the API's rate key";

/** A sign-in endpoint answering each request with `answer(headers, n)` (n counts from 1); every request it is sent. */
function stub(answer: (headers: Headers, n: number) => Response) {
  const seen: { url: string; headers: Headers; address: string }[] = [];
  const fetch = globalThis.fetch;
  globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
    const headers = new Headers(init?.headers);
    seen.push({ url: String(input), headers, address: JSON.parse(String(init?.body)).address });
    return answer(headers, seen.length);
  }) as typeof fetch;
  return { seen, restore: () => void (globalThis.fetch = fetch) };
}

/** A sign-in endpoint that allows 20 challenges a minute per key, the key read by `keyOf`. */
function api(keyOf: (headers: Headers) => string) {
  const counts = new Map<string, number>();
  return stub((headers) => {
    const key = keyOf(headers);
    const n = (counts.get(key) ?? 0) + 1;
    counts.set(key, n);
    if (n > 20) return Response.json(RATE_LIMITED, { status: 429 });
    return Response.json({ nonce: "n", message: "m", expiresAt: "2026-11-21T10:05:00Z" });
  });
}

const stack = (API: string) => ({ API }) as any;

Deno.test("on a loopback API the edge phase is skipped before it sends anything", async () => {
  const { seen, restore } = api(() => "one");
  try {
    for (const local of ["http://127.0.0.1:1/lite", "http://localhost:8000/lite", "http://[::1]:8000/lite", "http://api.localhost:9/lite"]) {
      assert(isLoopback(local), local);
      assertEquals(await edge(stack(local)), null, local);
    }
    assertEquals(seen, []);
    assert(!isLoopback(HOSTED));
  } finally {
    restore();
  }
});

Deno.test("against a hosted API keyed on the connection, the 21st challenge is refused after 20 answered and the phase passes", async () => {
  const { seen, restore } = api(() => "the connection");
  try {
    const detail = await edge(stack(HOSTED));
    assertEquals(detail, `challenge ${CHALLENGES} of ${CHALLENGES} refused (rate_limited) after ${CHALLENGES - 1} answered: made-up IP headers didn't open new counts`);
    assertEquals(seen.length, CHALLENGES);
    assert(seen.every((s) => s.url === `${HOSTED}/v1/auth/challenge`));
    // Every challenge carries made-up values of its own in every header a caller could use, for a new address.
    for (const name of ["cf-connecting-ip", "x-forwarded-for", "x-real-ip", "true-client-ip"]) {
      assertEquals(new Set(seen.map((s) => s.headers.get(name))).size, CHALLENGES, name);
    }
    assertEquals(new Set(seen.map((s) => s.address)).size, CHALLENGES);
  } finally {
    restore();
  }
});

Deno.test("against a hosted API keyed on a header the caller wrote, every challenge is answered and the phase fails", async () => {
  for (const header of ["cf-connecting-ip", "x-forwarded-for", "x-real-ip", "true-client-ip"]) {
    const { seen, restore } = api((h) => h.get(header) ?? "");
    try {
      await assertRejects(() => edge(stack(HOSTED)), Error, HEADER_FAILURE);
      assertEquals(seen.length, CHALLENGES, header);
    } finally {
      restore();
    }
  }
});

/** Cloudflare in front of a sign-in endpoint: a request that sets cf-connecting-ip itself is refused at the edge (403
 *  "error code: 1000") and never reaches the API; the others go to an API that allows 20 a minute per `keyOf`. */
function behindCloudflare(keyOf: (headers: Headers) => string) {
  const counts = new Map<string, number>();
  return stub((headers) => {
    if (headers.has("cf-connecting-ip")) return new Response("error code: 1000", { status: 403 });
    const key = keyOf(headers);
    const n = (counts.get(key) ?? 0) + 1;
    counts.set(key, n);
    if (n > 20) return Response.json(RATE_LIMITED, { status: 429 });
    return Response.json({ nonce: "n", message: "m", expiresAt: "2026-11-21T10:05:00Z" });
  });
}

Deno.test("behind Cloudflare, which refuses a client-set cf-connecting-ip, the phase asks again without it and passes on the connection's count", async () => {
  const { seen, restore } = behindCloudflare(() => "the connection");
  try {
    const detail = await edge(stack(HOSTED));
    assertEquals(
      detail,
      `challenge ${CHALLENGES} of ${CHALLENGES} refused (rate_limited) after ${CHALLENGES - 1} answered: made-up IP headers didn't open new counts; ` +
        "the edge refused a client-set cf-connecting-ip (403 error 1000)",
    );
    assertEquals(seen.length, CHALLENGES + 1, "the refused first try, then every challenge");
    assert(seen[0].headers.has("cf-connecting-ip"));
    assert(seen.slice(1).every((s) => !s.headers.has("cf-connecting-ip")), "no cf-connecting-ip once the edge refused it");
    for (const name of ["x-forwarded-for", "x-real-ip", "true-client-ip"]) {
      assertEquals(new Set(seen.slice(1).map((s) => s.headers.get(name))).size, CHALLENGES, name);
    }
  } finally {
    restore();
  }
});

Deno.test("behind Cloudflare, an API keyed on a header the caller wrote still fails the phase", async () => {
  for (const header of ["x-forwarded-for", "x-real-ip", "true-client-ip"]) {
    const { seen, restore } = behindCloudflare((h) => h.get(header) ?? "");
    try {
      await assertRejects(() => edge(stack(HOSTED)), Error, HEADER_FAILURE);
      assertEquals(seen.length, CHALLENGES + 1, header);
    } finally {
      restore();
    }
  }
});

Deno.test("an API that refuses every challenge doesn't pass the phase: the first refusal proves nothing about the headers", async () => {
  const { seen, restore } = stub(() => Response.json(RATE_LIMITED, { status: 429 }));
  try {
    const err = await assertRejects(() => edge(stack(HOSTED)), Error, "the first sign-in challenge was already refused (rate_limited)");
    assert(!err.message.includes(HEADER_FAILURE), err.message);
    assertEquals(seen.length, 1, "it stops at the first refusal");
  } finally {
    restore();
  }
});

Deno.test("an API that answers something other than 200 or 429 rate_limited doesn't pass the phase, and the failure names the answer", async () => {
  const answers: [string, (n: number) => Response, number, string][] = [
    ["a 403 from the edge on the first challenge", () => new Response("forbidden", { status: 403 }), 1, "answered 403 after 0 answered"],
    ["a 429 with another code", () => Response.json({ error: { code: "upload_budget", message: "m", detail: null } }, { status: 429 }), 1, "answered 429 upload_budget"],
    ["a 502 after five answered", (n) => n <= 5 ? Response.json({ nonce: "n", message: "m", expiresAt: "2026-11-21T10:05:00Z" }) : new Response("bad gateway", { status: 502 }), 6, "challenge 6 of 21 was answered 502 after 5 answered"],
  ];
  for (const [name, answer, sent, says] of answers) {
    const { seen, restore } = stub((_, n) => answer(n));
    try {
      const err = await assertRejects(() => edge(stack(HOSTED)), Error, says);
      assert(err.message.includes("neither 200 nor 429 rate_limited"), `${name}: ${err.message}`);
      assert(!err.message.includes(HEADER_FAILURE), `${name}: ${err.message}`);
      assertEquals(seen.length, sent, name);
    } finally {
      restore();
    }
  }
});
