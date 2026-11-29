// email-account-check's input checks and replies: only a 64-hex e gets through; the database's answer becomes
// 200 { older }, a refusal a 429 that names its limit (the gate's "subject" is the email's budget), anything else a 503.
//
//   deno test -A --no-config --node-modules-dir=none supabase/functions/email-account-check/
import { assertEquals } from "jsr:@std/assert@1";
import { MAX_BODY, parseE, reply } from "./check.ts";

const E = "a".repeat(64);

Deno.test("parseE: only { e: 64 lowercase hex }", () => {
  assertEquals(parseE(JSON.stringify({ e: E })), E);
  assertEquals(parseE(JSON.stringify({ e: E, other: 1 })), E);
  for (const bad of [
    "", "not json", "null", "[]", JSON.stringify([E]), JSON.stringify({}), JSON.stringify({ e: 1 }),
    JSON.stringify({ e: E.toUpperCase() }), JSON.stringify({ e: E.slice(1) }), JSON.stringify({ e: E + "a" }),
    JSON.stringify({ e: "ada@example.com" }), JSON.stringify({ email: E }),
  ]) {
    assertEquals(parseE(bad), null, bad);
  }
  assertEquals(parseE(JSON.stringify({ e: E, pad: "x".repeat(MAX_BODY) })), null, "too long");
});

Deno.test("reply: the database's answer as the app reads it", async () => {
  for (const older of [true, false]) {
    const ok = reply({ older }, false);
    assertEquals(ok.status, 200);
    assertEquals(await ok.json(), { older });
    assertEquals(ok.headers.get("cache-control"), "no-store");
  }
  const refusals: [unknown, string | undefined][] = [["subject", "email"], ["network", "network"], ["global", "global"], ["other", undefined]];
  for (const [limit, named] of refusals) {
    const refused = reply({ retryAfter: 899.2, limit }, false);
    assertEquals(refused.status, 429);
    assertEquals(refused.headers.get("retry-after"), "900");
    const body = await refused.json();
    assertEquals(body.retryAfter, 900);
    assertEquals(body.limit, named);
  }
  assertEquals((await reply({ retryAfter: 1e9, limit: "global" }, false).json()).retryAfter, 86_400);
  for (const [data, failed] of [[null, false], [{ older: true }, true], [{}, false], [{ older: "yes" }, false], [{ ok: true }, false], ["x", false]] as [unknown, boolean][]) {
    assertEquals(reply(data, failed).status, 503, JSON.stringify(data));
  }
});
