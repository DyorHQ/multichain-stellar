// edge (docs/DESIGN-stellar-parity.md §6.18): on a hosted API, a rate limit counts the address that connected to
// Cloudflare, never an IP header the caller wrote. The phase asks for up to 21 sign-in challenges, each for a new address
// and each with different made-up cf-connecting-ip, X-Forwarded-For, X-Real-IP and True-Client-IP values (TEST-NET-3,
// RFC 5737). Sign-in allows 20 a minute per IP, so the API must answer the first ones and then refuse one with 429
// rate_limited. It passes only that way:
// - the first challenge already refused fails the phase: sign-in is refused when the counter can't answer (the
//   functions deployed before their migration, the database down, LITE_RATE_AUTH_GLOBAL at 0) and when this IP's
//   sign-ins for the minute are used up, so that refusal proves nothing about the headers;
// - any other answer (a 403 or 400 from the edge, a 5xx, a 429 with another code) fails the phase and names it;
// - every challenge answered fails the phase: a header the caller chose picked the API's rate key.
// Cloudflare refuses a request that sets cf-connecting-ip itself (403 "error code: 1000") before it reaches the API.
// When the first challenge meets that, the phase records it (the caller can't set that header at all) and asks the
// challenges again with the other three made-up headers only.
//
// On a loopback API (the local stack) it is skipped: nothing stands in front of the local functions, so they take
// cf-connecting-ip as it is sent, by design (starter.ts relies on that). Run it last or alone: from one machine it uses
// up that minute's sign-ins for the machine's IP.
import { Keypair } from "@stellar/stellar-sdk";
import type { E2E } from "../lite_e2e.ts";

/** Challenges asked: one more than sign-in's limit a minute per IP (_shared/ratelimit.ts RATE_CLASSES auth). */
export const CHALLENGES = 21;

/** Whether `api` is served from this machine. */
export function isLoopback(api: string): boolean {
  const host = new URL(api).hostname.toLowerCase();
  return host === "localhost" || host.endsWith(".localhost") || host === "[::1]" || /^127\.\d+\.\d+\.\d+$/.test(host);
}

export default async function edge(t: E2E): Promise<string | null> {
  if (isLoopback(t.API)) return null;
  let answered = 0;
  let cfRefused = false;
  for (let i = 1; i <= CHALLENGES; i++) {
    const made = `203.0.113.${i}`;
    const headers: Record<string, string> = {
      "content-type": "application/json",
      "x-forwarded-for": made,
      "x-real-ip": made,
      "true-client-ip": made,
    };
    if (!cfRefused) headers["cf-connecting-ip"] = made;
    const res = await fetch(`${t.API}/v1/auth/challenge`, {
      method: "POST",
      headers,
      body: JSON.stringify({ address: Keypair.random().publicKey() }),
    });
    const text = await res.text();
    if (res.status === 403 && answered === 0 && !cfRefused && /error code: 1000/.test(text)) {
      cfRefused = true;
      i--;
      continue;
    }
    const code = (() => {
      try {
        return JSON.parse(text)?.error?.code;
      } catch {
        return undefined;
      }
    })();
    if (res.status === 200) {
      answered++;
      continue;
    }
    if (res.status === 429 && code === "rate_limited") {
      if (answered === 0) {
        throw new Error(
          "the first sign-in challenge was already refused (rate_limited): the counter can't answer, sign-in is closed, " +
            "or this minute's sign-ins from this IP are used up; run edge alone a minute later",
        );
      }
      const cf = cfRefused ? "; the edge refused a client-set cf-connecting-ip (403 error 1000)" : "";
      return `challenge ${i} of ${CHALLENGES} refused (rate_limited) after ${answered} answered: made-up IP headers didn't open new counts${cf}`;
    }
    throw new Error(
      `sign-in challenge ${i} of ${CHALLENGES} was answered ${res.status}${typeof code === "string" ? ` ${code}` : ""} after ` +
        `${answered} answered, neither 200 nor 429 rate_limited: the phase can't tell which IP the API counted`,
    );
  }
  throw new Error(`a client-set IP header chose the API's rate key: all ${CHALLENGES} sign-in challenges with different made-up IP headers were answered`);
}
