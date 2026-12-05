// Before it signs, the service finds the request in the API's own records, through a read-only database role
// (lite_sponsor_signer, migration 20261205000023): the plan step it names holds this very transaction's hash and
// hasn't expired, and the sponsorship it names was reserved for this account and this kind, in the last 15 minutes,
// for at least the fee it would pay, and is still only reserved. A request the API never recorded (a forged one, or one
// replayed from elsewhere) is refused even with a valid token.
import postgres from "postgres";
import type { SignKind } from "../supabase/functions/_shared/sponsor_protocol.ts";
import { Refusal } from "./templates.ts";

export interface RecordQuery {
  kind: SignKind;
  user: string;
  planId: string;
  stepId: string;
  stepHash: string;
  sponsorship: string;
  fee: bigint;
}

/** What a request's records say: `null` when they let it be signed, otherwise why not. */
export type Records = (q: RecordQuery) => Promise<string | null>;

/** The sponsorship kind lite.sponsorships records for each request (sponsor.ts SponsorKind). */
const RECORDED_KIND: Record<SignKind, string> = { activate: "activate", setup_trustline: "activate", starter: "starter" };

/** Records read from the database at `url` (the lite_sponsor_signer role), over TLS off this machine. */
export function databaseRecords(url: string): Records {
  const sql = postgres(url, { max: 2, idle_timeout: 30, connect_timeout: 5, prepare: false });
  return async (q) => {
    const rows = await sql`
      select s.address, s.kind, s.status, s.fee_reserved::text as fee_reserved,
             s.created_at > now() - interval '15 minutes' as recent,
             exists (
               select 1 from lite.plans p, jsonb_array_elements(p.steps) st
                where p.id = ${q.planId}::uuid and p.address = ${q.user} and p.expires_at > now()
                  and st ->> 'id' = ${q.stepId} and st ->> 'hash' = ${q.stepHash}
             ) as planned
        from lite.sponsorships s
       where s.id = ${q.sponsorship}::uuid`;
    return recordProblem(q, rows[0] as RecordRow | undefined);
  };
}

export interface RecordRow {
  address: string;
  kind: string;
  status: string;
  fee_reserved: string;
  recent: boolean;
  planned: boolean;
}

/** Why `row` (the sponsorship the request names, with whether its plan step holds this transaction) doesn't let the
 *  request be signed, or null when it does. */
export function recordProblem(q: RecordQuery, row: RecordRow | undefined): string | null {
  if (!row) return "no such sponsorship";
  if (row.address !== q.user) return "the sponsorship is another account's";
  if (row.kind !== RECORDED_KIND[q.kind]) return "the sponsorship is of another kind";
  if (row.status !== "reserved") return `the sponsorship is ${row.status}`;
  if (!row.recent) return "the sponsorship is too old";
  if (BigInt(row.fee_reserved) < q.fee) return "the sponsorship reserved less than the fee";
  if (!row.planned) return "no plan step holds this transaction";
  return null;
}

/** Records checked, or refused with `not_recorded`; a database that can't answer refuses too (`records_unavailable`). */
export async function checkRecords(records: Records, q: RecordQuery): Promise<void> {
  let problem: string | null;
  try {
    problem = await records(q);
  } catch (err) {
    throw new Refusal("records_unavailable", `the records couldn't be read: ${err instanceof Error ? err.message.slice(0, 120) : "error"}`, 503);
  }
  if (problem) throw new Refusal("not_recorded", problem);
}
