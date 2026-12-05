// The service's own count of what the sponsor committed today (UTC): setups, starter swaps, and the fees and reserves
// together, against its daily limits. It is the backstop behind the API's caps (lite.reserve_sponsorship): a bug or a
// break-in on the API's side still can't make the sponsor spend more than this in a day.
//
// Kept in one JSON file (SIGNER_STATE_PATH) written whole to a temporary file and renamed over the old one, so a crash
// leaves either the old count or the new one. One instance of the service writes it: run exactly one (fly.toml.example).
// A transaction signed once and asked for again (the API retrying after a timeout) is signed again without counting
// twice: the same transaction can land only once.
import type { SignKind } from "../supabase/functions/_shared/sponsor_protocol.ts";
import type { SignerConfig } from "./config.ts";
import { Refusal } from "./templates.ts";

export interface DayCount {
  day: string;
  setups: number;
  starters: number;
  /** Fees and reserves committed, in stroops (decimal). */
  stroops: string;
  /** The hashes of the transactions signed today. */
  signed: string[];
}

export interface Commitment {
  kind: SignKind;
  stepHash: string;
  fee: bigint;
  reserves: bigint;
}

export const utcDay = (ms: number) => new Date(ms).toISOString().slice(0, 10);

const empty = (day: string): DayCount => ({ day, setups: 0, starters: 0, stroops: "0", signed: [] });

export class Ledger {
  #count: DayCount;
  #queue: Promise<unknown> = Promise.resolve();

  private constructor(readonly path: string, count: DayCount, readonly limits: Pick<SignerConfig, "setupsPerDay" | "startersPerDay" | "dailyStroops">) {
    this.#count = count;
  }

  /** The ledger at `path`: today's count if the file holds it, an empty one otherwise. A file that can't be read as a
   *  count stops the service from starting, rather than letting it forget what it signed. */
  static async open(path: string, limits: Pick<SignerConfig, "setupsPerDay" | "startersPerDay" | "dailyStroops">, nowMs = Date.now()): Promise<Ledger> {
    let text: string | null = null;
    try {
      text = await Deno.readTextFile(path);
    } catch (err) {
      if (!(err instanceof Deno.errors.NotFound)) throw err;
    }
    let count = empty(utcDay(nowMs));
    if (text !== null) {
      const c = JSON.parse(text) as DayCount;
      if (typeof c.day !== "string" || typeof c.setups !== "number" || typeof c.starters !== "number" || !/^\d+$/.test(String(c.stroops)) || !Array.isArray(c.signed)) {
        throw new Error(`${path} isn't a day's count`);
      }
      if (c.day === count.day) count = c;
    }
    return new Ledger(path, count, limits);
  }

  /** Today's count (a copy). */
  today(nowMs = Date.now()): DayCount {
    const c = this.#count.day === utcDay(nowMs) ? this.#count : empty(utcDay(nowMs));
    return { ...c, signed: [...c.signed] };
  }

  /** Counts `c` against today's limits and writes the new count before answering: refused (and nothing written) when
   *  it would go over any of them. A transaction already counted today passes again without counting. One at a time. */
  commit(c: Commitment, nowMs = Date.now()): Promise<void> {
    const run = this.#queue.then(() => this.#commit(c, nowMs));
    this.#queue = run.catch(() => {});
    return run;
  }

  async #commit(c: Commitment, nowMs: number): Promise<void> {
    const day = utcDay(nowMs);
    const current = this.#count.day === day ? this.#count : empty(day);
    if (current.signed.includes(c.stepHash)) return;
    const setup = c.kind !== "starter";
    const next: DayCount = {
      day,
      setups: current.setups + (setup ? 1 : 0),
      starters: current.starters + (setup ? 0 : 1),
      stroops: (BigInt(current.stroops) + c.fee + c.reserves).toString(),
      signed: [...current.signed, c.stepHash],
    };
    if (next.setups > this.limits.setupsPerDay) throw new Refusal("daily_setups", "today's setups are all used", 429);
    if (next.starters > this.limits.startersPerDay) throw new Refusal("daily_starters", "today's starter swaps are all used", 429);
    if (BigInt(next.stroops) > this.limits.dailyStroops) throw new Refusal("daily_ceiling", "today's XLM ceiling is reached", 429);
    const tmp = `${this.path}.tmp`;
    await Deno.writeTextFile(tmp, JSON.stringify(next));
    await Deno.rename(tmp, this.path);
    this.#count = next;
  }
}
