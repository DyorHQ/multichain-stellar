// Hourly (docs/DESIGN-stellar-parity.md §6.1): drops rows nothing reads any more, at most BATCH rows a delete,
// MAX_BATCHES deletes a table and BUDGET_MS in all, so a run stays inside the indexer's budget and a backlog drains over
// the next runs. Tables in this order, each kept as long as something can still read a row:
// - sign-in challenges, once used or past their expiry: verify takes only an unused one before it expires;
// - swap quotes, an hour after they expired: a build still takes one up to a minute after;
// - plans, a day after they expired, unless one of their transactions is still pending: settling it marks its step;
// - refresh tokens, a week after they expired: a spent one is kept that long so a late reuse is still recognised; a
//   revoked one longer, while its family still has an unrevoked token that isn't a week past its expiry yet, since the
//   revoked rows are what keeps that family's session ended (_shared/auth.ts deleteExpiredRefresh, the statement a
//   refresh's cleanup sends too);
// - upload tickets, only once issued more than a week ago and settled for good: verified, missing, or rejected with its
//   file deleted once its upload URL could no longer store one. Every other ticket is kept whatever its age: the media
//   job works from those still issued or still owed a delete, and an upload whose ticket is gone reads as one from
//   before tickets were recorded, which a launch's own picture is listed on (_shared/launch_metadata.ts metadataFor),
//   so only a ticket whose answer can no longer change goes. The upload budget counts today's tickets only.
// A table whose sweep fails is reported with its error and the next one still runs; the run fails only when every sweep
// failed. A sweep cut short (its MAX_BATCHES used up, or the time spent) is named in `more` and goes on in the next run.
// The tables that clean up after themselves stay out of it: the API's rate counts and the indexer's signed calls (in the
// statements that write them), job runs (ops), reference candles (purge), earn snapshots and TTL checks.
import { deleteExpiredRefresh } from "../../_shared/auth.ts";
import { sql, tableExists } from "../../_shared/db.ts";
import { redactUrls } from "../../_shared/http.ts";
import { UPLOAD_URL_SPENT_S } from "../../_shared/media.ts";

/** The most rows one delete takes. */
export const BATCH = 1000;
/** The most deletes one table gets in a run. */
export const MAX_BATCHES = 20;
/** No delete starts once this long has passed since the run started. */
export const BUDGET_MS = 10_000;

export type SweepName = "authNonces" | "swapQuotes" | "plans" | "authRefresh" | "mediaUploads";
/** Rows deleted, or why the sweep didn't run (a migration not applied yet), or its error. */
export type SweepResult = number | { skipped: string } | { error: string };
export type HousekeepingResult = { [name in SweepName]: SweepResult } & { more?: SweepName[] };

interface Sweep {
  /** Why this database can't be swept yet (a migration not applied), or null. */
  absent?: () => Promise<string | null>;
  /** One delete of at most BATCH rows; answers how many it deleted. */
  batch: () => Promise<number>;
}

/** How many rows a delete deleted. */
const deleted = async (statement: PromiseLike<{ count: number }>): Promise<number> => (await statement).count;

/** The sweeps, in the order they run. */
const SWEEPS: { [name in SweepName]: Sweep } = {
  authNonces: {
    batch: () =>
      deleted(sql()`
        delete from lite.auth_nonces
         where nonce in (select nonce from lite.auth_nonces where used_at is not null or expires_at < now() limit ${BATCH})`),
  },
  swapQuotes: {
    batch: () =>
      deleted(sql()`
        delete from lite.swap_quotes
         where id in (select id from lite.swap_quotes where expires_at < now() - interval '1 hour' limit ${BATCH})`),
  },
  // A plan's transactions keep their rows: the foreign key sets their plan_id to null.
  plans: {
    batch: () =>
      deleted(sql()`
        delete from lite.plans
         where id in (select p.id from lite.plans p
                       where p.expires_at < now() - interval '1 day'
                         and not exists (select 1 from lite.tx_log t where t.plan_id = p.id and t.status = 'pending')
                       limit ${BATCH})`),
  },
  // The same statement as a refresh's own cleanup, so the two can't keep different rows.
  authRefresh: {
    absent: async () => (await tableExists("lite.auth_refresh")) ? null : "migration 12 isn't applied",
    batch: () => deleted(deleteExpiredRefresh(BATCH)),
  },
  // A missing ticket was marked so only once its upload URL could no longer store a file (UPLOAD_URL_SPENT_S after the
  // ticket, _shared/media.ts settle). A rejected one goes only when its file was deleted by then too: a file uploaded
  // again after an earlier delete is never checked, so its ticket's refusal is all that keeps it unused. Such a ticket
  // stays until the media job deletes its file again, which it does once UPLOAD_URL_SPENT_S has passed since the
  // ticket, for every rejected file last deleted before then (sweepUploads), so that delete always meets this bound;
  // one whose delete failed stays too, and the job deletes it again.
  mediaUploads: {
    absent: async () => (await ticketStates()) ? null : "migration 18 isn't applied",
    batch: () =>
      deleted(sql()`
        delete from lite.media_uploads
         where path in (select path from lite.media_uploads
                         where created_at < now() - interval '7 days'
                           and (status in ('verified', 'missing')
                                or (status = 'rejected' and deleted_at is not null
                                    and deleted_at >= created_at + make_interval(secs => ${UPLOAD_URL_SPENT_S})))
                         limit ${BATCH})`),
  },
};

/** Whether the upload tickets carry their state (status and deleted_at, migration 18). */
async function ticketStates(): Promise<boolean> {
  const rows = await sql()`
    select count(*) = 2 as present from pg_attribute
     where attrelid = to_regclass('lite.media_uploads') and attname in ('status', 'deleted_at') and not attisdropped`;
  return rows[0]?.present === true;
}

/** Runs one sweep's deletes until one comes back short, MAX_BATCHES have run, or `deadline` has passed (no delete
 *  starts after it). `more`: it stopped while rows may be left. */
async function sweep(table: Sweep, deadline: number, now: () => number): Promise<{ deleted: number; more: boolean }> {
  let deleted = 0;
  for (let i = 0; i < MAX_BATCHES; i++) {
    if (now() >= deadline) return { deleted, more: true };
    const n = await table.batch();
    deleted += n;
    if (n < BATCH) return { deleted, more: false };
  }
  return { deleted, more: true };
}

export async function housekeeping(now: () => number = Date.now): Promise<HousekeepingResult> {
  const deadline = now() + BUDGET_MS;
  const out: Partial<Record<SweepName, SweepResult>> = {};
  const more: SweepName[] = [];
  let failed = 0;
  const names = Object.keys(SWEEPS) as SweepName[];
  for (const name of names) {
    // Out of time before it started: nothing deleted, and the next run takes it up.
    if (now() >= deadline) {
      out[name] = 0;
      more.push(name);
      continue;
    }
    try {
      const skipped = await SWEEPS[name].absent?.();
      if (skipped) {
        out[name] = { skipped };
        continue;
      }
      const done = await sweep(SWEEPS[name], deadline, now);
      out[name] = done.deleted;
      if (done.more) more.push(name);
    } catch (err) {
      failed++;
      out[name] = { error: redactUrls(String((err as Error)?.message ?? err)).slice(0, 200) };
    }
  }
  // Every sweep failed (the database out of reach, most likely): the run fails with the first sweep's error as reported
  // above, its URLs redacted; runJobs records the message in lite.job_runs and answers it to the cron, stripping URLs
  // again (errorText).
  if (failed === names.length) throw new Error((out[names[0]] as { error: string }).error);
  return { ...(out as { [name in SweepName]: SweepResult }), ...(more.length ? { more } : {}) };
}
