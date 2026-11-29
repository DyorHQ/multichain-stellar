// Public profiles (docs/DESIGN-stellar-parity.md §6.19; docs/API-lite.md §18): an account's unique @handle and its
// photo, shown in place of its short G… address beside its launches, trades and holdings, and the moderation that
// public user content needs: reports, blocks, and profiles DyorHQ hides. Kept in lite.profiles, lite.handle_holds,
// lite.profile_reports and lite.blocks (migration 20261122000022), which only lite_api reaches.
//
// - The session's own profile (GET, POST and DELETE /v1/profile). A field left out of POST stays as it is, null clears
//   it. A handle goes through handles.ts's checks, then, under a lock on the account and one on each fold involved,
//   through the database's: no other account's handle may have its fold (409 handle_taken, reason taken; the unique
//   index has the last word) and no other account may hold it (reason held). Setting the same handle again changes
//   nothing. One handle change a day: within 24 hours of the last time the account's handle was set, changed, cleared
//   or deleted with its profile, another (setting one where there is none included) is 429 handle_cooldown with
//   detail.retryAt; the first handle an account ever sets is never held back. A handle changed, cleared or deleted
//   stays held 14 days for the account that gave it up, which may take it back meanwhile; that hold is also what
//   remembers when a deleted profile gave its handle up, since the row is gone. An account keeps one hold at most, for
//   the handle it gave up last: a new hold deletes its others, so changing its handle once a day can't keep a string
//   of handles from everyone else.
// - The photo is one of the user's own uploads (media.ts ownUpload: `uploads/<user>/<uuid>.<ext>` on our storage), a
//   JPEG, PNG or WebP (no GIF, so no moving pictures), and is stored only once its check against its ticket answers ok
//   (media.ts checkUpload): 400 bad_image with detail.state otherwise. The same photo again is no check at all, since a
//   verified ticket is deleted a week after it settled and would then read as "legacy", as long as it is still the
//   profile's photo once the row is locked; one another request replaced meanwhile is checked as a new photo (a photo
//   whose ticket is gone is then refused, legacy), so a photo given up is never set again unchecked. A photo
//   replaced, cleared, or deleted with the profile has its upload marked rejected for good and is deleted from
//   Storage, best effort, after the rows are written (media.ts deleteOwnUpload), so it can't be set again, as a photo
//   or as a launch's picture, whatever is stored at its path later: 400 bad_image, state rejected, or legacy once its
//   ticket is gone (housekeeping deletes a settled ticket over a week old, so a photo uploaded more than a week before
//   it is given up has none left to mark, and one given up sooner loses its mark that way later). A new photo's
//   ticket is read once more under the upload's lock as the row is written, so one marked rejected between its check
//   and the write is refused too.
// - Public reads (GET /v1/profiles): up to 50 accounts at once, hidden profiles left out (but the caller's own), and,
//   with a session, the accounts the caller blocked.
// - Reports (at most 20 a UTC day per reporter, counted by the insert itself; one per reporter, account and reason in
//   24 hours, a repeat answered as a report without a row) and blocks (at most 1,000 per blocker). Nobody reports or
//   blocks themselves. DyorHQ reads the reports with SQL and hides a profile by setting lite.profiles.hidden.
// - Deleting the profile removes its row, the reports the account made and the blocks it made, in one transaction,
//   then its photo, best effort. Its handle is held for it 14 days, as a clear holds it, so nobody can take it the
//   moment it is deleted and the account can't set a new one within the day, and that hold is its only one; the
//   account's expired holds go in any case. A profile DyorHQ hid keeps its row, emptied of its handle and photo, so
//   `hidden`, which only that row holds, still applies if the account saves a profile again.
import { StrKey } from "@stellar/stellar-sdk";
import type postgres from "postgres";
import type { Blocks, HandleAvailability, OwnProfile, PublicProfile, PublicProfiles, ReportReason } from "./contract.ts";
import { sql } from "./db.ts";
import { checkHandle, type CheckedHandle, HANDLE_COOLDOWN_MS, type HandleConflict, handleTaken, handleVerdict, HOLD_DAYS } from "./handles.ts";
import { ApiError, bad } from "./http.ts";
import { hasHidden } from "./launch_metadata.ts";
import { checkUpload, deleteOwnUpload, lockUpload, mediaBase, ownUpload, publicUrl, uploadRejected, type UploadState } from "./media.ts";

type Q = postgres.Sql | postgres.TransactionSql;

/** A profile's row as the API reads it. */
export interface ProfileRow {
  address: string;
  handle: string | null;
  handle_fold: string | null;
  avatar_path: string | null;
  hidden: boolean;
  handle_changed_at: Date | string | null;
}

/** Accounts one GET /v1/profiles may name. */
export const PROFILES_MAX = 50;
/** Accounts one account may block. */
export const BLOCKS_MAX = 1000;
/** Reports one account may make a UTC day. */
export const REPORTS_PER_DAY = 20;
/** How long a report stands for its reporter, account and reason: another within it is answered without a row. */
export const REPORT_REPEAT_HOURS = 24;
/** A report's note, at most, in characters. */
export const REPORT_NOTE_MAX = 200;
export const REPORT_REASONS: readonly ReportReason[] = ["spam", "impersonation", "offensive", "other"];

/** A photo's extensions: the upload types that are still pictures. */
const PHOTO = /\.(jpg|png|webp)$/;

/** The unique index on lite.profiles.handle_fold (migration 20261122000022). */
const FOLD_INDEX = "profiles_handle_fold";

// ------------------------------------------------------------------------------------------------ reading

const toIso = (at: Date | string | number) => new Date(at).toISOString();

/** When the account's handle may next be set, changed or cleared, in ms, or null when it may now: a day after the later
 *  of its row's last handle change (`handle_changed_at`: a set, a change or a clear) and the last time it gave a handle
 *  up (`givenUp`, lastGivenUp: a deleted profile leaves no row, only its hold). An account that never had a handle has
 *  neither, so its first is never held back. */
function changeableAt(row: ProfileRow | null, givenUp: number | null, now: number): number | null {
  const changed = row?.handle_changed_at ? new Date(row.handle_changed_at).getTime() : NaN;
  const last = Math.max(Number.isFinite(changed) ? changed : -Infinity, givenUp ?? -Infinity);
  if (last === -Infinity) return null;
  const at = last + HANDLE_COOLDOWN_MS;
  return at > now ? at : null;
}

/** The own profile's answer for `address`, from its row (null: never saved, or deleted) and the last time it gave a
 *  handle up (lastGivenUp). */
export function ownProfileView(address: string, row: ProfileRow | null, givenUp: number | null = null, now = Date.now()): OwnProfile {
  const at = changeableAt(row, givenUp, now);
  return {
    address,
    handle: row?.handle ?? null,
    avatarUrl: row?.avatar_path ? publicUrl(row.avatar_path) : null,
    hidden: row?.hidden === true,
    handleChangeableAt: at === null ? null : toIso(at),
  };
}

async function profileRow(q: Q, address: string): Promise<ProfileRow | null> {
  const [row] = await q`
    select address, handle, handle_fold, avatar_path, hidden, handle_changed_at from lite.profiles where address = ${address}`;
  return (row as ProfileRow | undefined) ?? null;
}

/** When `address` last gave a handle up (changed it, cleared it, or deleted its profile with one), in ms, from the
 *  latest of the holds kept for it (each until HOLD_DAYS after it was given up, which Postgres takes back off as it
 *  added them, so a change of clocks between can't move it), or null when none is held now. One lookup by the
 *  account's index (handle_holds_address). */
async function lastGivenUp(q: Q, address: string): Promise<number | null> {
  const [row] = await q`
    select max(until) - make_interval(days => ${HOLD_DAYS}) as given_up from lite.handle_holds where address = ${address} and until > now()`;
  const at = row?.given_up === null || row?.given_up === undefined ? NaN : new Date(row.given_up as Date | string).getTime();
  return Number.isFinite(at) ? at : null;
}

/** GET /v1/profile. */
export async function ownProfile(address: string): Promise<OwnProfile> {
  const row = await profileRow(sql(), address);
  return ownProfileView(address, row, await lastGivenUp(sql(), address));
}

/** `?addresses=` as the distinct accounts it names, in the order first named: 1 to PROFILES_MAX valid G… addresses,
 *  comma-separated, else 400 bad_arg. */
export function profileAddresses(raw: string | null): string[] {
  if (!raw) throw bad("bad_arg", `Name 1 to ${PROFILES_MAX} accounts with ?addresses=G…,G….`);
  const out = new Set<string>();
  for (const part of raw.split(",")) {
    const address = part.trim();
    if (!StrKey.isValidEd25519PublicKey(address)) throw bad("bad_arg", "addresses lists Stellar account addresses (G…), separated by commas.");
    out.add(address);
    if (out.size > PROFILES_MAX) throw bad("bad_arg", `At most ${PROFILES_MAX} accounts at a time.`);
  }
  return [...out];
}

/** GET /v1/profiles: the profiles of `addresses` that show something (a handle or a photo), in the order named. A
 *  hidden profile is left out, but for `viewer`'s own; with a `viewer` (the session's account), so is every account
 *  it blocked. One statement, each profile found by its key, each block by the blocker's. */
export async function publicProfiles(addresses: string[], viewer: string | null): Promise<PublicProfiles> {
  const rows = viewer
    ? await sql()`
        select p.address, p.handle, p.avatar_path from lite.profiles p
         where p.address = any(${addresses}::text[]) and (not p.hidden or p.address = ${viewer})
           and (p.handle is not null or p.avatar_path is not null)
           and not exists (select 1 from lite.blocks b where b.blocker = ${viewer} and b.blocked = p.address)`
    : await sql()`
        select address, handle, avatar_path from lite.profiles
         where address = any(${addresses}::text[]) and not hidden and (handle is not null or avatar_path is not null)`;
  const byAddress = new Map(rows.map((r) => [String(r.address), r]));
  const profiles: PublicProfile[] = [];
  for (const address of addresses) {
    const r = byAddress.get(address);
    if (!r) continue;
    profiles.push({
      address,
      handle: (r.handle as string | null) ?? null,
      avatarUrl: r.avatar_path ? publicUrl(String(r.avatar_path)) : null,
    });
  }
  return { profiles };
}

// ------------------------------------------------------------------------------------------------ handles

/** Waits for the transaction lock `key` (released when the transaction ends). */
async function lock(q: Q, key: string): Promise<void> {
  await q`select pg_advisory_xact_lock(hashtextextended(${key}, 0))`;
}

/** Holds `fold`, a handle `address` just gave up, for it HOLD_DAYS from now (a hold already on the fold, the account's
 *  own or an expired one, is replaced), then deletes the account's other holds: an account keeps one at most, for the
 *  handle it gave up last, so changing its handle once a day can't keep up to HOLD_DAYS handles from everyone else at
 *  once. A handle it gave up before is then free to anyone, and to it, as one never held. The new hold is the latest,
 *  so when the account last gave a handle up (lastGivenUp) stays the same. Called under the account's lock and the
 *  fold's; the other holds' folds aren't locked: deleting a hold only frees its fold, and a request that takes a fold
 *  reads its hold under that fold's own lock, so it sees the hold or its absence, never half of either. A hold for an
 *  address no key signs for (DyorHQ's take-down, docs/API-lite.md §18) is never an account's own, so none is deleted
 *  here. */
async function hold(q: Q, fold: string, address: string): Promise<void> {
  await q`
    insert into lite.handle_holds (fold, address, until) values (${fold}, ${address}, now() + make_interval(days => ${HOLD_DAYS}))
    on conflict (fold) do update set address = excluded.address, until = excluded.until`;
  await q`delete from lite.handle_holds where address = ${address} and fold <> ${fold}`;
}

/** Whether another account than `address` holds `fold` as its handle ("taken") or has it held ("held", a hold not
 *  yet expired), or null; with `address` null, any account. */
async function conflictOf(q: Q, fold: string, address: string | null): Promise<HandleConflict | null> {
  const [row] = await q`
    select exists (select 1 from lite.profiles where handle_fold = ${fold} and address is distinct from ${address}::text) as taken,
           exists (select 1 from lite.handle_holds where fold = ${fold} and address is distinct from ${address}::text
                                                   and until > now()) as held`;
  if (row?.taken === true) return "taken";
  if (row?.held === true) return "held";
  return null;
}

/** GET /v1/handle/:handle/available: whether `raw` could be taken now, and if not, why. `viewer` is the account a valid
 *  token names (routes/auth.ts tokenSubject), when the request carries one: its own handle and the handles held for it
 *  count as available to it. */
export async function handleAvailability(raw: string, viewer: string | null): Promise<HandleAvailability> {
  const v = handleVerdict(raw);
  if ("refusal" in v) return { available: false, reason: v.refusal };
  const conflict = await conflictOf(sql(), v.fold, viewer);
  return conflict ? { available: false, reason: conflict } : { available: true };
}

// ------------------------------------------------------------------------------------------------ the photo

const BAD_IMAGE: Record<Exclude<UploadState, "ok"> | "format", string> = {
  format: "Choose a JPEG, PNG or WebP photo uploaded from this account.",
  pending: "The photo is still uploading. Try again in a moment.",
  missing: "The photo didn't finish uploading. Choose it again.",
  rejected: "That photo didn't upload as a picture. Choose it again.",
  legacy: "Upload the photo through DyorHQ first.",
};

/** `url` as the storage path of a photo `user` uploaded (a JPEG, PNG or WebP in their own folder), or 400 bad_image
 *  with detail.state "format". */
export function photoPath(url: unknown, user: string): string {
  const own = ownUpload(url, user, "image");
  const base = mediaBase();
  if (own === null || base === null || !PHOTO.test(own)) throw bad("bad_image", BAD_IMAGE.format, { state: "format" });
  return own.slice(base.length);
}

/** The upload at `path` checked against its ticket (media.ts checkUpload): ok, or 400 bad_image with detail.state
 *  pending, missing, rejected or legacy; Storage that can't answer is media.ts's 502 storage_error. */
async function requireCheckedPhoto(path: string): Promise<void> {
  const state = await checkUpload(path);
  if (state !== "ok") throw bad("bad_image", BAD_IMAGE[state], { state });
}

/** A new photo's ticket read once more in the write's transaction, under the upload's lock (media.ts lockUpload, the
 *  one deleteOwnUpload marks an upload rejected under): 400 bad_image, state rejected, when it is rejected by now. The
 *  check before the transaction answered ok: a photo that skipped it, sent as the profile's own, reaches here only
 *  once it was checked as a new photo, after the row's lock found it no longer the profile's own (writeProfile,
 *  saveProfile). So a photo given up in between (another request of the account's replaced it, and its deletion
 *  marked it rejected) is refused here, or else its mark comes after this write commits and finds it used; and one
 *  whose ticket is gone was refused by that check as legacy, since a missing ticket isn't rejected here
 *  (uploadRejected). A database read only: the check that reads Storage stays outside the transaction. */
async function requireUsablePhoto(tx: Q, path: string): Promise<void> {
  await lockUpload(tx, path);
  if (await uploadRejected(tx, path)) throw bad("bad_image", BAD_IMAGE.rejected, { state: "rejected" });
}

// ------------------------------------------------------------------------------------------------ writing

/** 429 handle_cooldown: the handle may change again at `at` (ms), named in detail.retryAt. */
function cooldown(at: number): ApiError {
  return new ApiError(429, "handle_cooldown", "You can change your handle once a day. Try again later.", { retryAt: toIso(at) });
}

/** POST /v1/profile's body read: for each field, undefined when left out, null to clear it, else the value checked
 *  (handles.ts checkHandle; photoPath). */
function readUpdate(body: Record<string, unknown>, user: string): { handle?: CheckedHandle | null; photo?: string | null } {
  const out: { handle?: CheckedHandle | null; photo?: string | null } = {};
  if (Object.hasOwn(body, "handle")) out.handle = body.handle === null ? null : checkHandle(body.handle);
  if (Object.hasOwn(body, "avatarUrl")) out.photo = body.avatarUrl === null ? null : photoPath(body.avatarUrl, user);
  return out;
}

/** What writeProfile wrote: see there. */
type Written = { row: ProfileRow | null; givenUp: number | null; replaced: string | null };

/** POST /v1/profile for `address`: see the module's notes. Answers the profile as written. */
export async function saveProfile(address: string, body: Record<string, unknown>): Promise<OwnProfile> {
  const update = readUpdate(body, address);
  const photo = update.photo;
  // A new photo is checked before the transaction, so no lock waits on Storage. The photo the profile shows now isn't
  // checked again (its ticket is deleted a week after it settled), as long as it is still the profile's photo once
  // the row is locked (writeProfile).
  let checked = false;
  if (typeof photo === "string" && photo !== (await profileRow(sql(), address))?.avatar_path) {
    await requireCheckedPhoto(photo);
    checked = true;
  }
  let written: Written;
  try {
    let tried = await sql().begin((tx) => writeProfile(tx, address, update, checked));
    if (tried === "unchecked") {
      // Another request of the account's replaced the photo between the read above and the row's lock: sent again
      // now, it is a new photo, checked as one (a photo whose ticket is gone is refused as legacy), then written
      // again.
      await requireCheckedPhoto(photo as string);
      tried = await sql().begin((tx) => writeProfile(tx, address, update, true));
    }
    // A photo checked is never answered "unchecked", so the second write is the last.
    written = tried as Written;
  } catch (err) {
    // Another account took the fold between the check and the write: the unique index refused it.
    const e = err as { code?: unknown; constraint_name?: unknown };
    if (e?.code === "23505" && e.constraint_name === FOLD_INDEX) throw handleTaken("taken");
    throw err;
  }
  if (written.replaced) await deleteOwnUpload(written.replaced, address);
  return ownProfileView(address, written.row, written.givenUp);
}

/** The write itself, in `tx`: the account's lock, its row read again and when it last gave a handle up, the handle's
 *  checks under the locks of the folds involved (the new one and the one given up, in one order for every request),
 *  the hold of a handle given up, a new photo's ticket read again under its upload's lock (requireUsablePhoto), then
 *  the row. Answers the row as it stands after, when the account last gave a handle up before this write (a handle
 *  changed here moves handle_changed_at, which then counts), and the photo it replaced or cleared (to delete once
 *  committed). `checked` says whether the photo sent was checked before the transaction; one that wasn't was sent as
 *  the profile's own. Still the profile's photo under the lock, it changes nothing; no longer so (another request
 *  replaced it, and may have deleted its file, which leaves nothing to mark when its ticket is gone), nothing is
 *  written and the answer is "unchecked", for saveProfile to check it as a new photo and write again. */
async function writeProfile(
  tx: Q,
  address: string,
  update: { handle?: CheckedHandle | null; photo?: string | null },
  checked: boolean,
): Promise<Written | "unchecked"> {
  await lock(tx, `profile:${address}`);
  const row = await profileRow(tx, address);
  if (typeof update.photo === "string" && !checked && update.photo !== (row?.avatar_path ?? null)) return "unchecked";
  const givenUp = await lastGivenUp(tx, address);
  let handle = row?.handle ?? null;
  let fold = row?.handle_fold ?? null;
  let handleChanged = false;
  if (update.handle !== undefined && (update.handle?.handle ?? null) !== handle) {
    const now = Date.now();
    const at = changeableAt(row, givenUp, now);
    if (at !== null) throw cooldown(at);
    const folds = [...new Set([update.handle?.fold, fold].filter((f): f is string => typeof f === "string"))].sort();
    for (const f of folds) await lock(tx, `handle:${f}`);
    if (update.handle) {
      const conflict = await conflictOf(tx, update.handle.fold, address);
      if (conflict) throw handleTaken(conflict);
      // The account's own hold on it, taken back, and an expired one left by anyone.
      await tx`delete from lite.handle_holds where fold = ${update.handle.fold} and (address = ${address} or until <= now())`;
    }
    if (fold !== null && fold !== update.handle?.fold) await hold(tx, fold, address);
    handle = update.handle?.handle ?? null;
    fold = update.handle?.fold ?? null;
    handleChanged = true;
  }
  const before = row?.avatar_path ?? null;
  const photo = update.photo === undefined ? before : update.photo;
  if (!handleChanged && photo === before) return { row, givenUp, replaced: null };
  if (photo !== null && photo !== before) await requireUsablePhoto(tx, photo);
  const [saved] = await tx`
    insert into lite.profiles as p (address, handle, handle_fold, avatar_path, handle_changed_at)
    values (${address}, ${handle}, ${fold}, ${photo}, case when ${handleChanged}::boolean then now() end)
    on conflict (address) do update
       set handle = excluded.handle, handle_fold = excluded.handle_fold, avatar_path = excluded.avatar_path,
           handle_changed_at = case when ${handleChanged}::boolean then now() else p.handle_changed_at end,
           updated_at = now()
    returning address, handle, handle_fold, avatar_path, hidden, handle_changed_at`;
  return { row: saved as ProfileRow, givenUp, replaced: before !== null && before !== photo ? before : null };
}

/** DELETE /v1/profile, in one transaction: the profile's row, the reports the account made and its blocks; its handle,
 *  if it had one, held for it HOLD_DAYS as a clear holds it (under the fold's lock, as writeProfile takes it), so
 *  nobody takes it the moment it is deleted and the account sets no new one within the day (lastGivenUp), and that
 *  hold its only one (hold); the account's holds already expired deleted in any case, so an account that had no handle
 *  keeps only the live hold it had. A profile DyorHQ hid isn't deleted but emptied (no handle, no photo; a handle
 *  removed counts as a change), since its row is the only place `hidden` is kept and a profile saved again must stay
 *  hidden. The row is read `for update`, so DyorHQ hiding it at the same moment either waits for this
 *  transaction (its upsert then writes a hidden row anew) or is seen here. Then its photo, best effort. Nothing to
 *  delete is the same answer. */
export async function deleteProfile(address: string): Promise<void> {
  const photo = await sql().begin(async (tx) => {
    await lock(tx, `profile:${address}`);
    const [row] = await tx`select handle_fold, avatar_path, hidden from lite.profiles where address = ${address} for update`;
    const fold = (row?.handle_fold as string | null | undefined) ?? null;
    if (fold !== null) await lock(tx, `handle:${fold}`);
    if (row?.hidden === true) {
      await tx`
        update lite.profiles
           set handle = null, handle_fold = null, avatar_path = null,
               handle_changed_at = case when handle is null then handle_changed_at else now() end, updated_at = now()
         where address = ${address}`;
    } else if (row) {
      await tx`delete from lite.profiles where address = ${address}`;
    }
    if (fold !== null) await hold(tx, fold, address);
    await tx`delete from lite.handle_holds where address = ${address} and until <= now()`;
    await tx`delete from lite.profile_reports where reporter = ${address}`;
    await tx`delete from lite.blocks where blocker = ${address}`;
    return (row?.avatar_path as string | null | undefined) ?? null;
  });
  if (photo) await deleteOwnUpload(photo, address);
}

// ------------------------------------------------------------------------------------------------ moderation

/** `v` as the account a report or a block names, other than `user`'s own: 400 bad_arg otherwise. */
function otherAccount(v: unknown, user: string, what: "report" | "block"): string {
  if (typeof v !== "string" || !StrKey.isValidEd25519PublicKey(v)) throw bad("bad_arg", "address must be a Stellar account address (G…).");
  if (v === user) throw bad("bad_arg", `You can't ${what} yourself.`);
  return v;
}

/** A report's note: null when left out, null or blank; else trimmed and composed, at most REPORT_NOTE_MAX characters,
 *  line breaks allowed but no other control or invisible character (400 bad_arg). */
function reportNote(v: unknown): string | null {
  if (v === undefined || v === null) return null;
  if (typeof v !== "string" || v.length > REPORT_NOTE_MAX * 4) throw bad("bad_arg", `note: at most ${REPORT_NOTE_MAX} characters.`);
  const note = v.trim().normalize("NFC");
  if (note === "") return null;
  if ([...note].length > REPORT_NOTE_MAX) throw bad("bad_arg", `note: at most ${REPORT_NOTE_MAX} characters.`);
  if (hasHidden(note, true)) throw bad("bad_arg", "note: no control or invisible characters.");
  return note;
}

/** POST /v1/reports: one report of `body.address` by `reporter`, with its reason and note. One per reporter, account
 *  and reason within REPORT_REPEAT_HOURS: a repeat is answered as a report is, with nothing recorded and nothing
 *  counted, whatever its note (DyorHQ has the first). At most REPORTS_PER_DAY a UTC day per reporter, counted by the
 *  insert itself: past it, 429 rate_limited and nothing recorded. Both under the reporter's lock, so two at once can't
 *  both be the first of a kind, or both take the last place. Each read by the reporter's index (reporter,
 *  created_at). */
export async function report(reporter: string, body: Record<string, unknown>): Promise<void> {
  const reported = otherAccount(body.address, reporter, "report");
  const reason = body.reason;
  if (typeof reason !== "string" || !REPORT_REASONS.includes(reason as ReportReason)) {
    throw bad("bad_arg", "reason is spam, impersonation, offensive or other.");
  }
  const note = reportNote(body.note);
  const recorded = await sql().begin(async (tx) => {
    await lock(tx, `reports:${reporter}`);
    const [repeat] = await tx`
      select exists (select 1 from lite.profile_reports
                      where reporter = ${reporter}
                        and created_at > now() - make_interval(hours => ${REPORT_REPEAT_HOURS})
                        and reported = ${reported} and reason = ${reason}) as made`;
    if (repeat?.made === true) return true;
    const rows = await tx`
      insert into lite.profile_reports (reporter, reported, reason, note)
      select ${reporter}, ${reported}, ${reason}, ${note}
       where (select count(*) from lite.profile_reports
               where reporter = ${reporter} and created_at >= date_trunc('day', now(), 'UTC')) < ${REPORTS_PER_DAY}
      returning id`;
    return rows.length > 0;
  });
  if (!recorded) throw new ApiError(429, "rate_limited", "You've sent a lot of reports today. Try again tomorrow.");
}

/** GET /v1/blocks: the accounts `blocker` blocked, the latest first. */
export async function blocksOf(blocker: string): Promise<Blocks> {
  const rows = await sql()`
    select blocked from lite.blocks where blocker = ${blocker} order by created_at desc, blocked limit ${BLOCKS_MAX}`;
  return { blocked: rows.map((r) => String(r.blocked)) };
}

/** POST /v1/blocks: `blocker` blocks `body.address`. Blocking an account already blocked changes nothing. Past
 *  BLOCKS_MAX, 400 bad_arg with detail {reason: "limit", max}, under the blocker's lock. */
export async function block(blocker: string, body: Record<string, unknown>): Promise<void> {
  const blocked = otherAccount(body.address, blocker, "block");
  await sql().begin(async (tx) => {
    await lock(tx, `blocks:${blocker}`);
    const [have] = await tx`
      select count(*)::int as n, coalesce(bool_or(blocked = ${blocked}), false) as already from lite.blocks where blocker = ${blocker}`;
    if (have?.already === true) return;
    if (Number(have?.n ?? 0) >= BLOCKS_MAX) {
      throw bad("bad_arg", `You've blocked ${BLOCKS_MAX.toLocaleString("en-US")} accounts. Unblock one first.`, { reason: "limit", max: BLOCKS_MAX });
    }
    await tx`insert into lite.blocks (blocker, blocked) values (${blocker}, ${blocked}) on conflict do nothing`;
  });
}

/** DELETE /v1/blocks/:address: `blocker` unblocks `address`. One not blocked is the same answer. */
export async function unblock(blocker: string, address: string): Promise<void> {
  if (!StrKey.isValidEd25519PublicKey(address)) throw bad("bad_arg", "address must be a Stellar account address (G…).");
  await sql()`delete from lite.blocks where blocker = ${blocker} and blocked = ${address}`;
}
