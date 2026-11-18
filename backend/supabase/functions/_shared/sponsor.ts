// What DyorHQ pays for (docs/DESIGN-stellar-native.md §2.3, §2.4): an account's setup ("activate") and every step's
// network fee, with a trustline's base reserve ("fee"). Each is reserved in lite.sponsorships before anything is sent,
// against limits kept in Postgres (lite.reserve_sponsorship, migrations 05 and 15), never in memory. A setup: once per
// address, at most LITE_SPONSOR_MAX_ATTEMPTS attempts, a daily count and fee cap, and a daily cap per IP. A fee: a
// daily count and a daily sum per address, and a daily cap per IP. Both: one daily ceiling for everything the sponsor
// account pays. An IP is stored only as an HMAC under LITE_JWT_SECRET. A reservation is then sent, released (nothing
// reached the network) or settled from its transaction's outcome.
import { sql } from "./db.ts";
import { env } from "./env.ts";
import { ApiError } from "./http.ts";

export type SponsorKind = "activate" | "fee";

/** Why lite.sponsorship_refusal refused. */
export type Refusal = "once" | "attempts" | "address_count" | "address_fee" | "daily_count" | "daily_fee" | "ip" | "ceiling";

/** Today, UTC, as the database counts the daily caps: "2026-10-14". */
export function utcDay(at: Date = new Date()): string {
  return at.toISOString().slice(0, 10);
}

/** HMAC-SHA256(LITE_JWT_SECRET, ip + "|" + day) in hex: the IP's daily count without the IP. */
export async function ipHash(ip: string, day = utcDay()): Promise<string> {
  const enc = new TextEncoder();
  const key = await crypto.subtle.importKey("raw", enc.encode(env.jwtSecret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const mac = new Uint8Array(await crypto.subtle.sign("HMAC", key, enc.encode(`${ip}|${day}`)));
  return Array.from(mac, (b) => b.toString(16).padStart(2, "0")).join("");
}

/** The limits a sponsorship of `kind` is checked against (§6.14), as lite.sponsorship_refusal takes them; null: not
 *  one of this kind's. */
export interface SponsorLimits {
  attempts: number | null;
  perDay: number | null;
  feeCap: bigint | null;
  perIp: number;
  addressPerDay: number | null;
  addressCap: bigint | null;
  ceiling: bigint;
}

export function sponsorLimits(kind: SponsorKind): SponsorLimits {
  if (kind === "fee") {
    return {
      attempts: null,
      perDay: null,
      feeCap: null,
      perIp: env.sponsorFeePerIpPerDay,
      addressPerDay: env.sponsorFeeTxPerDay,
      addressCap: env.sponsorFeeStroopsPerDay,
      ceiling: env.sponsorDailyCeiling,
    };
  }
  return {
    attempts: env.sponsorMaxAttempts,
    perDay: env.sponsorActivationsPerDay,
    feeCap: env.sponsorDailyFeeCap,
    perIp: env.sponsorPerIpPerDay,
    addressPerDay: null,
    addressCap: null,
    ceiling: env.sponsorDailyCeiling,
  };
}

/** The answer to a refusal (§6.13): a setup already used is 409 already_set_up; a cap is 429 sponsor_limit, with a
 *  message the app shows as it is and, in `limit`, which cap it was. */
export function refusalError(kind: SponsorKind, refusal: Refusal): ApiError {
  if (refusal === "once") return new ApiError(409, "already_set_up", "Your account is already set up.");
  if (kind === "fee") {
    const own = refusal === "address_count" || refusal === "address_fee";
    return new ApiError(
      429,
      "sponsor_limit",
      own
        ? "You've used today's free transactions. DyorHQ pays your network fees again tomorrow."
        : "DyorHQ has paused free transactions for today. Nothing was sent. Try again tomorrow.",
      { limit: refusal, kind },
    );
  }
  return new ApiError(429, "sponsor_limit", "DyorHQ's free setup is busy today. Try again tomorrow.", { limit: refusal, kind });
}

const text = (n: bigint | number | null) => (n === null ? null : n.toString());

/** Throws when DyorHQ wouldn't sponsor `kind` for this address now, reserving nothing: a plan the sponsor pays for is
 *  offered only when it could be sent. `ip` null (a step being built, before the request that sends it): every limit
 *  but the IP's. `reserves`: the base reserves the sponsor would hold for it, in stroops. */
export async function assertSponsorAvailable(address: string, kind: SponsorKind, ip: string | null, fee: bigint, reserves = 0n): Promise<void> {
  const l = sponsorLimits(kind);
  const rows = await sql()`
    select lite.sponsorship_refusal(${address}, ${kind}, ${ip === null ? null : await ipHash(ip)}, ${fee.toString()}::bigint,
                                    ${l.attempts}::int, ${l.perDay}::int, ${text(l.feeCap)}::bigint, ${l.perIp}::int,
                                    ${reserves.toString()}::bigint, ${l.addressPerDay}::int, ${text(l.addressCap)}::bigint,
                                    ${text(l.ceiling)}::bigint) as refusal`;
  const refusal = rows[0]?.refusal as Refusal | null;
  if (refusal) throw refusalError(kind, refusal);
}

/** Reserves a sponsorship of at most `fee` stroops of fees and `reserves` stroops of base reserves: its id, or the
 *  refusal as an error. */
export async function reserveSponsorship(address: string, kind: SponsorKind, ip: string, fee: bigint, reserves = 0n): Promise<string> {
  const l = sponsorLimits(kind);
  const rows = await sql()`
    select id, refusal from lite.reserve_sponsorship(${address}, ${kind}, ${await ipHash(ip)}, ${fee.toString()}::bigint,
                                                     ${l.attempts}::int, ${l.perDay}::int, ${text(l.feeCap)}::bigint, ${l.perIp}::int,
                                                     ${reserves.toString()}::bigint, ${l.addressPerDay}::int, ${text(l.addressCap)}::bigint,
                                                     ${text(l.ceiling)}::bigint)`;
  const { id, refusal } = rows[0] as { id: string | null; refusal: Refusal | null };
  if (!id) throw refusalError(kind, refusal ?? "once");
  return id;
}

/** The reserved sponsorship's transaction reached the network. */
export async function sponsorshipSent(id: string, hash: string): Promise<void> {
  await sql()`update lite.sponsorships set status = 'sent', tx_hash = ${hash}, updated_at = now() where id = ${id} and status = 'reserved'`;
}

/** Nothing reached the network: the reservation costs nothing, and the address may try again (an attempt used). */
export async function releaseSponsorship(id: string): Promise<void> {
  await sql()`update lite.sponsorships set status = 'released', updated_at = now() where id = ${id} and status = 'reserved'`;
}

/** The sponsored transaction `hash` landed or failed, at `feeCharged` stroops (which the daily caps count from then on
 *  instead of the reserved fee). A transaction that failed created nothing, so its reserves are free again. */
export async function settleSponsorship(hash: string, status: "success" | "failed", feeCharged?: string | null): Promise<void> {
  await sql()`update lite.sponsorships set status = ${status}, fee_charged = ${feeCharged ?? null}, updated_at = now()
               where tx_hash = ${hash} and status = 'sent'`;
  if (status === "failed") await sql()`update lite.sponsorships set reserves = 0 where tx_hash = ${hash} and status = 'failed' and reserves > 0`;
}
