// Media for launches (docs/DESIGN-stellar-parity.md §6.9): the phone uploads each file straight to storage
// with a one-time signed URL, and the API writes the metadata JSON itself. The bucket `lite-media` is public-read and
// write-once (migration 09's trigger), and is written only these two ways:
//   uploads/<address>/<uuid>.<ext>   a launch's picture or a profile photo, uploaded by the phone;
//   launches/<address>/<uuid>.json   metadata, written by the API.
// Storage is Supabase Storage, or on a local testnet stack the API's own stand-in (localmedia.ts).
//
// - A ticket (lite.media_uploads) names an upload's path, content type and most bytes. While Moments are off, tickets
//   are issued for images only. Before its URL is issued, a ticket must fit three limits, else 429 upload_budget with
//   the one it didn't fit as detail.reason: at most 10 tickets of the user still open ('open': issued less than
//   UPLOAD_URL_SPENT_S ago and not settled, so their URL may still store a file); the user's daily budget ('address':
//   50 tickets and 200 MB, every ticket of the day); and the bucket's, every user together ('bucket': env.ts
//   mediaUploadsPerDay and mediaBytesPerDay, each ticket at what it holds or may still hold, so a ticket whose URL
//   expired with nothing stored counts nothing).
// - Every upload is checked against its ticket after it lands, when it is first used (a launch's metadata,
//   launch_metadata.ts) and by the indexer's media job every 10 minutes (sweepUploads): the stored type must be the
//   ticket's, the size above 0 and at most the ticket's, and the first bytes that kind of file (sniffType: never SVG,
//   HTML, XML or JSON). A match is verified, and stays so unless its owner gives it up as their profile photo while
//   nothing else of theirs uses it, when it is marked rejected (deleteOwnUpload, below). A launch whose URI is that
//   picture shows it once it is verified, never before: from its recording when it was verified by then, else from
//   the verification itself, which sets it on the listed launch in the same transaction (settle), and in any case
//   from the media job's next run, on every network, which sets it on each listed launch on a verified picture that
//   still shows none (repairLaunchImages: a launch recorded while the check couldn't be read, say). An upload with no ticket (from before tickets were
//   recorded, or whose ticket the hourly housekeeping deleted a week after it settled) is shown without a check. A
//   mismatch is marked rejected, taken off any launch that shows it, deleted through the Storage API, and never used.
//   Once checked, both budgets count what was stored when that is more than the ticket declared, and the bucket's
//   counts a verified upload at what was stored.
// - A profile photo (profiles.ts) is one of the user's own uploads, stored on the profile only once its check answers
//   ok; one replaced, cleared or deleted with the profile has its ticket marked rejected for good, then is deleted
//   through the Storage API, best effort, unless the profile or a launch of the user's still shows or names it
//   (deleteOwnUpload). Its upload URL may still be valid then, so the refusal is what keeps anything stored there again
//   from ever being shown, and the media job deletes it again once that URL is spent, as it does every rejected file.
import type postgres from "postgres";
import { sql } from "./db.ts";
import { env } from "./env.ts";
import { ApiError, bad, errorText } from "./http.ts";
import { inspectLocal, localMediaBase, localMediaEnabled, localUploadUrl, removeLocal, signUploadToken, writeLocal } from "./localmedia.ts";

/** What an upload may be, by its real content type: the file's extension and whether it is a photo or a video. The
 *  bucket's allowed types are these and application/json, for the API's own metadata (migrations 03 and 18,
 *  config.toml; media_verify.test.ts keeps them the same). */
export const UPLOAD_TYPES: Record<string, { ext: string; kind: "image" | "video" }> = {
  "image/jpeg": { ext: "jpg", kind: "image" },
  "image/png": { ext: "png", kind: "image" },
  "image/webp": { ext: "webp", kind: "image" },
  "image/gif": { ext: "gif", kind: "image" },
  "video/mp4": { ext: "mp4", kind: "video" },
  "video/quicktime": { ext: "mov", kind: "video" },
};

/** The kinds a ticket is issued for. While Moments are off, a launch's picture is the only upload, so videos are refused
 *  (400 bad_media); the database still takes video tickets, for when Moments come back. */
export const TICKET_KINDS: ReadonlySet<"image" | "video"> = new Set(["image"]);

/** A user's upload tickets per UTC day, and the bytes they may use in all (declared, or stored when that is more),
 *  every ticket of the day whatever became of it. */
export const UPLOADS_PER_DAY = 50;
export const UPLOAD_BYTES_PER_DAY = 200 * 1024 * 1024;
/** A user's tickets that may be open at once: still issued (not yet verified, rejected or missing) and issued less than
 *  UPLOAD_URL_SPENT_S ago, so their URL may still store a file. A slot comes back as soon as one settles or its window
 *  passes. Migration 18's 6-argument lite.reserve_media_upload uses the same number. */
export const UPLOADS_OPEN = 10;

/** How many of a stored file's first bytes are read to tell what it is. */
const HEAD_BYTES = 64;
/** How long an upload URL stays valid: Supabase's signed upload URLs last 2 hours (the local stand-in's tokens 10
 *  minutes), so a ticket can be uploaded to until then. */
export const SIGNED_UPLOAD_TTL_S = 7200;
/** How long after its ticket an upload URL can surely no longer store a file: SIGNED_UPLOAD_TTL_S and 5 minutes more,
 *  since the URL is signed only after the ticket is recorded. Nothing stored by then is missing for good; a ticket
 *  issued longer ago no longer holds one of the user's UPLOADS_OPEN; and a rejected file's last delete is made at or
 *  after it (sweepUploads), so nothing can be stored there again and the refusal is final (the hourly housekeeping
 *  deletes only those, lite-indexer/jobs/housekeeping.ts). Migration 18's 6-argument lite.reserve_media_upload uses the
 *  same number. */
export const UPLOAD_URL_SPENT_S = SIGNED_UPLOAD_TTL_S + 300;
/** The media job checks a ticket once it is this old, and again this long after a check that found nothing stored or
 *  that Storage couldn't answer (a delete too). */
export const CHECK_AFTER_S = 600;
/** Tickets the media job takes per query; it takes batch after batch until its deadline. */
export const SWEEP_BATCH = 25;
/** How long one request to Storage may take, its body included: the check runs inside the indexer's launch recording,
 *  which must not wait on a connection that hangs. Signing an upload URL has the same limit, so a URL is signed within
 *  seconds of its ticket or never handed out, which UPLOAD_URL_SPENT_S's 5 minutes rely on (media_verify.test.ts holds
 *  it to a tenth of those 5 minutes at most, and checks that the signing asks for it). */
export const STORAGE_TIMEOUT_MS = 5_000;

const UUID = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}";
const EXTENSIONS: Record<"image" | "video", string[]> = {
  image: Object.values(UPLOAD_TYPES).filter((t) => t.kind === "image").map((t) => t.ext),
  video: Object.values(UPLOAD_TYPES).filter((t) => t.kind === "video").map((t) => t.ext),
};

function supabase(): { url: string; key: string } | null {
  return env.supabaseUrl && env.serviceRoleKey ? { url: env.supabaseUrl, key: env.serviceRoleKey } : null;
}

function storage(): { url: string; key: string } {
  const s = supabase();
  if (!s) throw new ApiError(503, "storage_unavailable", "Uploads aren't available right now.");
  return s;
}

/** The headers of a call to Storage with the service key. */
function serviceHeaders(s: { key: string }): Record<string, string> {
  return { authorization: `Bearer ${s.key}`, apikey: s.key };
}

/** Where lite-media's files are read, as `<base><path>`: the local stand-in's base on a local stack, else Supabase
 *  Storage's public bucket. Null where neither is configured (unit tests, scripts). */
export function mediaBase(): string | null {
  if (localMediaEnabled()) return localMediaBase();
  return env.supabaseUrl ? `${env.supabaseUrl}/storage/v1/object/public/${env.mediaBucket}/` : null;
}

export function publicUrl(path: string): string {
  return `${mediaBase() ?? `/storage/v1/object/public/${env.mediaBucket}/`}${path}`;
}

/** `url` as one of `user`'s uploads of `kind` on our storage (`<base>uploads/<user>/<uuid>.<ext>`), or null. */
export function ownUpload(url: unknown, user: string, kind: "image" | "video"): string | null {
  const base = mediaBase();
  if (typeof url !== "string" || !base || !url.startsWith(base)) return null;
  const path = url.slice(base.length);
  return new RegExp(`^uploads/${user}/${UUID}\\.(${EXTENSIONS[kind].join("|")})$`).test(path) ? url : null;
}

/** An upload of `kind` on our storage by anyone (`<base>uploads/G…/<uuid>.<ext>`), or null: what the indexer accepts
 *  from metadata it reads. */
export function anyUpload(url: unknown, kind: "image" | "video"): string | null {
  const base = mediaBase();
  if (typeof url !== "string" || !base || !url.startsWith(base)) return null;
  const path = url.slice(base.length);
  return new RegExp(`^uploads/G[A-Z2-7]{55}/${UUID}\\.(${EXTENSIONS[kind].join("|")})$`).test(path) ? url : null;
}

/** What lite.reserve_media_upload answers when it refuses a ticket, and what the user is told for each. The phone shows
 *  its own text for upload_budget, whichever it is. An open ticket gives its slot back once it settles: at once when a
 *  launch's metadata uses its upload, within minutes by the media job when its upload is done but unused, and only once
 *  its link has expired (UPLOAD_URL_SPENT_S) when nothing was ever stored, so finishing an upload alone doesn't free it. */
export type UploadRefusal = "open" | "address" | "bucket";
const UPLOAD_REFUSALS: Record<UploadRefusal, string> = {
  open:
    "Uploads you've already started need a few minutes to clear, or their links must expire, before another can start. Try again later.",
  address: "You've uploaded a lot today. Try again tomorrow.",
  bucket: "DyorHQ's uploads are full for today. Try again tomorrow.",
};

/** POST /v1/media/upload-url: a one-time URL for one upload to `uploads/<user>/<uuid>.<ext>`, after the type (an image),
 *  the size (at most limits.uploadBytes), the user's open tickets, their daily budget and the bucket's are checked: 429
 *  upload_budget with detail.reason 'open', 'address' or 'bucket', and nothing recorded. */
export async function signedUpload(user: string, contentType: string, bytes: number): Promise<{ uploadUrl: string; publicUrl: string; path: string }> {
  const t = UPLOAD_TYPES[contentType];
  if (!t) throw bad("bad_type", "Use a JPEG, PNG, WebP or GIF image.");
  if (!TICKET_KINDS.has(t.kind)) throw bad("bad_media", "Videos can't be uploaded for now. Use a JPEG, PNG, WebP or GIF image.");
  const max = env.network.limits.uploadBytes;
  if (!Number.isSafeInteger(bytes) || bytes <= 0 || bytes > max) throw bad("too_large", `That file is too large (max ${max / 1024 / 1024} MB).`);
  const local = localMediaEnabled();
  const s = local ? null : storage();
  const path = `uploads/${user}/${crypto.randomUUID()}.${t.ext}`;
  const [{ refusal }] = await sql()`
    select lite.reserve_media_upload(${user}, ${path}, ${contentType}, ${bytes}::bigint, ${UPLOADS_OPEN}::int, ${UPLOAD_URL_SPENT_S}::int,
                                     ${UPLOADS_PER_DAY}::int, ${UPLOAD_BYTES_PER_DAY}::bigint,
                                     ${env.mediaUploadsPerDay}::int, ${env.mediaBytesPerDay.toString()}::bigint) as refusal`;
  if (refusal !== null) {
    const reason = String(refusal);
    const message = UPLOAD_REFUSALS[reason as UploadRefusal] ?? UPLOAD_REFUSALS.address;
    throw new ApiError(429, "upload_budget", message, { reason });
  }
  if (local) return { uploadUrl: localUploadUrl(await signUploadToken(path, bytes)), publicUrl: publicUrl(path), path };
  // Within STORAGE_TIMEOUT_MS, its answer included: a request cut off by then hands no URL out.
  const res = await fetch(`${s!.url}/storage/v1/object/upload/sign/${env.mediaBucket}/${path}`, {
    method: "POST",
    headers: { ...serviceHeaders(s!), "content-type": "application/json" },
    body: JSON.stringify({}),
    signal: AbortSignal.timeout(STORAGE_TIMEOUT_MS),
  }).catch(() => null);
  const body = res?.ok ? (await res.json().catch(() => null)) as { url?: unknown } | null : null;
  if (typeof body?.url !== "string") {
    if (res) await drain(res);
    // No URL was handed out: the ticket doesn't count.
    await sql()`delete from lite.media_uploads where path = ${path}`;
    throw new ApiError(502, "storage_error", "Couldn't prepare the upload. Try again.");
  }
  return { uploadUrl: `${s!.url}/storage/v1${body.url}`, publicUrl: publicUrl(path), path };
}

/** Writes an object the API makes (a metadata JSON) once, and answers its public URL. */
export async function putPublicObject(path: string, content: string, contentType: string): Promise<string> {
  if (localMediaEnabled()) {
    await writeLocal(path, new TextEncoder().encode(content));
    return publicUrl(path);
  }
  const s = storage();
  const res = await fetch(`${s.url}/storage/v1/object/${env.mediaBucket}/${path}`, {
    method: "POST",
    headers: { ...serviceHeaders(s), "content-type": contentType, "x-upsert": "false" },
    body: content,
  }).catch(() => null);
  if (!res?.ok) {
    await res?.body?.cancel();
    throw new ApiError(502, "storage_error", "Couldn't save the metadata. Try again.");
  }
  await res.body?.cancel();
  return publicUrl(path);
}

// ------------------------------------------------------------------------------------------------ checking uploads

/** What a file's first bytes say it is: an image's content type, "video" for an MP4 or QuickTime box, or null for
 *  anything else (SVG, HTML, XML, JSON, text after a byte-order mark or a space, an empty file). */
export function sniffType(head: Uint8Array): string | "video" | null {
  const bytesAt = (off: number, bytes: number[]) => bytes.every((b, i) => head[off + i] === b);
  const textAt = (off: number, text: string) => bytesAt(off, [...text].map((c) => c.charCodeAt(0)));
  if (bytesAt(0, [0xff, 0xd8, 0xff])) return "image/jpeg";
  if (bytesAt(0, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) return "image/png";
  if (textAt(0, "GIF87a") || textAt(0, "GIF89a")) return "image/gif";
  if (textAt(0, "RIFF") && textAt(8, "WEBP")) return "image/webp";
  if (["ftyp", "moov", "mdat", "wide", "free", "skip"].some((box) => textAt(4, box))) return "video";
  return null;
}

/** A stored object as checked: its size, its content type (lower case, without parameters) and its first bytes. */
interface Stored {
  size: number;
  contentType: string;
  head: Uint8Array;
}

function checkFailed(): ApiError {
  return new ApiError(502, "storage_error", "Couldn't check the upload. Try again.");
}

function removeFailed(): ApiError {
  return new ApiError(502, "storage_error", "Couldn't remove the upload. Try again.");
}

async function drain(res: Response): Promise<void> {
  await res.body?.cancel().catch(() => {});
}

/** What an error answer from Storage says, for the two that are answers rather than failures:
 *  - "not_found": nothing is stored there (404, or as older Storage versions word it, 400 with a JSON statusCode "404");
 *  - "empty": no byte of the range exists (416, or 400 with a JSON statusCode "416" or error "InvalidRange"). The check
 *    asks from byte 0, which only an empty object can't give, whatever the answer's content-range says.
 *  Anything else is null. Reads the body only for a 400. */
async function storageAnswer(res: Response): Promise<"not_found" | "empty" | null> {
  if (res.status === 404) return "not_found";
  if (res.status === 416) return "empty";
  if (res.status !== 400) return null;
  const body = (await res.json().catch(() => null)) as { statusCode?: unknown; error?: unknown; code?: unknown } | null;
  const status = String(body?.statusCode);
  if (status === "404") return "not_found";
  if (status === "416" || body?.error === "InvalidRange" || body?.code === "InvalidRange") return "empty";
  return null;
}

/** The first HEAD_BYTES of a body; the rest is never downloaded. */
async function headOf(res: Response): Promise<Uint8Array> {
  if (!res.body) return new Uint8Array();
  const reader = res.body.getReader();
  const head = new Uint8Array(HEAD_BYTES);
  let n = 0;
  try {
    while (n < HEAD_BYTES) {
      const { done, value } = await reader.read();
      if (done) break;
      const take = value.subarray(0, HEAD_BYTES - n);
      head.set(take, n);
      n += take.length;
    }
  } finally {
    await reader.cancel().catch(() => {});
  }
  return head.subarray(0, n);
}

/** A whole number of bytes from a header's text, or null. */
function byteCount(text: string | null | undefined): number | null {
  if (typeof text !== "string" || !/^[0-9]+$/.test(text.trim())) return null;
  const n = Number(text.trim());
  return Number.isSafeInteger(n) ? n : null;
}

/** The object stored at `path`, read through Storage's authenticated download (never the CDN's public copy) with a
 *  range for its first bytes, or null when nothing is stored there. Any answer that isn't clear (another status, no
 *  size, no connection, a body cut off or slower than STORAGE_TIMEOUT_MS) is 502 storage_error: only a clear answer
 *  may mark or delete an upload. */
async function inspectStored(path: string): Promise<Stored | null> {
  if (localMediaEnabled()) return await inspectLocal(path, HEAD_BYTES);
  const s = storage();
  const res = await fetch(`${s.url}/storage/v1/object/${env.mediaBucket}/${path}`, {
    headers: { ...serviceHeaders(s), range: `bytes=0-${HEAD_BYTES - 1}` },
    signal: AbortSignal.timeout(STORAGE_TIMEOUT_MS),
  }).catch(() => null);
  if (!res) throw checkFailed();
  try {
    const contentType = (res.headers.get("content-type") ?? "").split(";")[0].trim().toLowerCase();
    if (res.status === 206 || res.status === 200) {
      // 206: content-range "bytes 0-63/<size>". 200: a server that ignored the range sends the whole object, so its
      // size is its content-length, and only its first read is kept.
      const size = res.status === 206
        ? byteCount(/\/([0-9]+)$/.exec((res.headers.get("content-range") ?? "").trim())?.[1])
        : byteCount(res.headers.get("content-length"));
      if (size === null) throw checkFailed();
      return { size, contentType, head: await headOf(res) };
    }
    const answer = await storageAnswer(res);
    if (answer === "empty") return { size: 0, contentType, head: new Uint8Array() };
    if (answer === "not_found") return null;
    throw checkFailed();
  } catch (err) {
    // A body that breaks off or times out mid-read is no answer either.
    throw err instanceof ApiError ? err : checkFailed();
  } finally {
    await drain(res);
  }
}

/** Deletes the object at `path` through the Storage API (never by SQL on storage.objects); nothing stored there is
 *  already done. Anything else, or no answer within STORAGE_TIMEOUT_MS, is 502 storage_error. */
async function deleteStored(path: string): Promise<void> {
  if (localMediaEnabled()) return await removeLocal(path);
  const s = storage();
  const res = await fetch(`${s.url}/storage/v1/object/${env.mediaBucket}/${path}`, {
    method: "DELETE",
    headers: serviceHeaders(s),
    signal: AbortSignal.timeout(STORAGE_TIMEOUT_MS),
  }).catch(() => null);
  if (!res) throw removeFailed();
  const done = res.ok || (await storageAnswer(res).catch(() => null)) === "not_found";
  await drain(res);
  if (!done) throw removeFailed();
}

/** Whether a stored object is what its ticket allowed: the ticket's content type, more than 0 and at most the ticket's
 *  bytes, and first bytes of that kind of file. */
function fitsTicket(stored: Stored, ticket: Record<string, unknown>): boolean {
  const type = String(ticket.content_type);
  const kind = UPLOAD_TYPES[type]?.kind;
  if (kind === undefined || stored.contentType !== type) return false;
  if (stored.size <= 0 || stored.size > Number(ticket.bytes)) return false;
  return sniffType(stored.head) === (kind === "video" ? "video" : type);
}

/** An upload that doesn't fit its ticket: marked rejected first (so it can't be used whatever follows), taken off any
 *  launch that shows it and off its uploader's profile photo, then deleted. Answers whether the delete was done: one
 *  Storage refuses leaves deleted_at empty, and the media job deletes again once CHECK_AFTER_S has passed; the upload
 *  is rejected either way. Only a ticket still issued is marked here; a verified one is marked rejected only when its
 *  owner stops using it (deleteOwnUpload), which finds nothing to take it off. */
async function rejectUpload(path: string, size: number): Promise<boolean> {
  await sql()`update lite.media_uploads set status = 'rejected', actual_bytes = ${size}, checked_at = now() where path = ${path} and status = 'issued'`;
  const url = publicUrl(path);
  await sql()`update lite.launch_metadata set image = null where image = ${url}`;
  await sql()`update lite.launches set image_url = null where image_url = ${url}`;
  await clearProfilePhoto(path);
  try {
    await deleteStored(path);
  } catch (err) {
    if (!(err instanceof ApiError)) throw err;
    return false;
  }
  await sql()`update lite.media_uploads set deleted_at = now() where path = ${path}`;
  return true;
}

/** A rejected upload taken off its uploader's profile photo (`uploads/<address>/<file>`: only that address's profile
 *  can hold it, migration 22's check), found by the profile's key. Defensive: a profile stores a photo only once its
 *  check answered ok (profiles.ts), rejectUpload changes only a ticket still issued, and deleteOwnUpload marks a
 *  verified one rejected only when nothing uses it, so today this finds nothing; it keeps a rejected file off every
 *  profile whatever changes. Until
 *  migration 20261122000022 is applied there is no lite.profiles, and the media job's rejections go on without this
 *  (42P01: the table doesn't exist). */
async function clearProfilePhoto(path: string): Promise<void> {
  const owner = path.split("/")[1] ?? "";
  try {
    await sql()`update lite.profiles set avatar_path = null, updated_at = now() where address = ${owner} and avatar_path = ${path}`;
  } catch (err) {
    if ((err as { code?: unknown })?.code !== "42P01") throw err;
  }
}

/** Waits for the transaction lock on the upload at `path`, released when `q`'s transaction ends. deleteOwnUpload holds
 *  it while it marks the upload rejected, and every write that puts one of the user's own uploads to use after its
 *  check holds it while it reads the ticket again and records the use, all in one transaction: profiles.ts, a new
 *  profile photo; launch_metadata.ts, a metadata's image; the indexer, a launch whose URI is the picture itself, v1's
 *  or v2's (lite-indexer handlers/launchpad.ts underUploadLock). So the two never pass each other. Either the use
 *  commits first, and the mark then finds the upload used and leaves it, or the mark commits first, and the use then
 *  reads the ticket rejected (uploadRejected), though the check before it answered ok: a photo or a metadata is
 *  refused, and a launch is recorded as a rejected upload's launch is, not listed and with no image. A write that
 *  only shows an upload on a launch whose URI already names it (showVerified, repairLaunchImages, the indexer's
 *  take-up) adds no use: the mark already finds that launch, so it takes no lock. */
export async function lockUpload(q: postgres.Sql | postgres.TransactionSql, path: string): Promise<void> {
  await q`select pg_advisory_xact_lock(hashtextextended(${`upload:${path}`}, 0))`;
}

/** Whether the upload at `path` has its ticket marked rejected, read in `q`, under lockUpload. No ticket is not
 *  rejected: every caller checked the upload just before (checkUpload), and that check answered for it: legacy, which
 *  only the indexer accepts (a launch on an upload from before tickets), or ok for a verified ticket the hourly
 *  housekeeping deleted since. A profile photo sent again as the profile's own skips that check only while it is
 *  still the profile's photo under the row's lock, which is no use at all; one replaced in between is checked as a
 *  new photo first (profiles.ts saveProfile, writeProfile), so a photo whose ticket is gone is refused there as
 *  legacy, never passed here unchecked. */
export async function uploadRejected(q: postgres.Sql | postgres.TransactionSql, path: string): Promise<boolean> {
  const [ticket] = await q`select status from lite.media_uploads where path = ${path}`;
  return ticket?.status === "rejected";
}

/** Stops `user`'s own picture at `path` being used and deletes it through the Storage API, best effort: a profile
 *  photo replaced, cleared or deleted with its profile (profiles.ts), so it doesn't stay public at its link. Only a
 *  picture in the user's own folder (`uploads/<user>/<uuid>.<ext>`), and never one the user's profile holds again or a
 *  launch of theirs still shows or names (a metadata's image, a launch's image or its URI: the same upload can be both
 *  a launch's picture and the profile photo), each looked up by the user's own indexes.
 *  Before the delete, under the upload's lock (lockUpload), one statement marks its ticket rejected (checked_at now,
 *  deleted_at emptied), whatever its state, only when nothing above uses it, and answers whether something did. The
 *  mark is what makes the delete final: the upload URL may still be valid (UPLOAD_URL_SPENT_S after the ticket), and
 *  the bucket's write-once rule refuses only a write over a stored file, so a file can be stored at the path again
 *  after the delete. Without the mark its verified ticket would answer ok for it unread (settle), and it could be set
 *  as a photo or a launch's picture again; rejected, every check refuses it, and the media job deletes whatever is
 *  stored there again once the URL is spent (sweepUploads, pass 1: a rejected ticket whose last delete came before
 *  then). Once the delete is done, deleted_at is set; one Storage refuses leaves it empty, and the media job deletes
 *  again once CHECK_AFTER_S has passed. A path with no ticket left (the hourly housekeeping deleted it a week after it
 *  settled) has nothing to mark: its URL was spent long before, so nothing can be stored there again, and the check
 *  of a photo or a metadata's image refuses it as legacy (a photo the profile held is checked so once it is no longer
 *  the profile's own, profiles.ts writeProfile).
 *  Answers whether it was deleted (nothing stored there counts as deleted); anything that fails, Storage or the
 *  database, is logged as one line (errorText: no URL, no statement or parameter) and answers false, so the request
 *  that replaced or cleared the photo still succeeds. */
export async function deleteOwnUpload(path: string, user: string): Promise<boolean> {
  if (!new RegExp(`^uploads/${user}/${UUID}\\.(${EXTENSIONS.image.join("|")})$`).test(path)) return false;
  try {
    const url = publicUrl(path);
    const used = await sql().begin(async (tx) => {
      await lockUpload(tx, path);
      const [row] = await tx`
        with in_use as (
          select exists (select 1 from lite.profiles where address = ${user} and avatar_path = ${path})
              or exists (select 1 from lite.launch_metadata where address = ${user} and image = ${url})
              or exists (select 1 from lite.launches where creator = ${user} and (image_url = ${url} or uri = ${url})) as used),
        marked as (
          update lite.media_uploads set status = 'rejected', checked_at = now(), deleted_at = null
           where path = ${path} and not (select used from in_use)
           returning path)
        select used from in_use`;
      return row?.used !== false;
    });
    if (used) return false;
    await deleteStored(path);
    await sql()`update lite.media_uploads set deleted_at = now() where path = ${path}`;
    return true;
  } catch (err) {
    console.warn("a replaced profile photo was left in Storage:", errorText(err));
    return false;
  }
}

/** A picture just verified, set as the image of each listed launch whose URI is that picture itself, made by the address
 *  that uploaded it (`uploads/<creator>/<file>`), that shows none yet: a launch made on the contract directly before
 *  its picture was stored, which the indexer listed with no image (launch_metadata.ts metadataFor). Whichever check
 *  verifies it (the media job's, the indexer's take-up, a metadata write), and on any network, a v1 launchpad or not;
 *  `q` is the verification's own transaction (settle), so the two are written together or not at all. A launch on
 *  metadata never matches (its URI is the metadata's JSON), nor one unlisted. A launch recorded after this ran, with
 *  no image (its check couldn't be read then), gets it from the media job's repair (repairLaunchImages). */
async function showVerified(q: postgres.Sql | postgres.TransactionSql, path: string): Promise<void> {
  const url = publicUrl(path);
  const creator = path.split("/")[1] ?? "";
  await q`update lite.launches set image_url = ${url}, updated_at = now() where uri = ${url} and creator = ${creator} and listed and image_url is null`;
}

/** Listed launches the media job gives their verified picture per run (repairLaunchImages). */
export const REPAIR_BATCH = 100;

/** The media job's repair, on every network (a v1 launchpad or not): each listed launch whose URI is its creator's own
 *  uploaded picture (`<media base>uploads/<creator>/<file>`), whose ticket is a verified image, and that shows no image
 *  yet, gets that picture as its image. The verification sets it at once (showVerified), but only on a launch already
 *  recorded then: a launch the indexer recorded afterwards while the picture's check couldn't be read (Storage or the
 *  ticket down: launch_metadata.ts metadataFor's imageUnknown), or recorded in the moment between its facts being read
 *  and its row written while another check verified the picture, would otherwise wait for the v1 take-up
 *  (lite-indexer/jobs/watch.ts), which runs only where a v1 launchpad is watched. At most REPAIR_BATCH launches a run,
 *  each found by an index (migration 18's launches_without_image, over the listed launches with no image) and its
 *  ticket by its path (the table's key). Never a launch on metadata, an unlisted one, another creator's launch on the
 *  picture, or a picture rejected, missing or still to check. Answers how many launches it gave an image. */
export async function repairLaunchImages(): Promise<number> {
  const base = mediaBase();
  if (!base) return 0;
  const rows = await sql()`
    update lite.launches l set image_url = l.uri, updated_at = now()
      from (select d.token
              from lite.launches d
              join lite.media_uploads u on u.path = substr(d.uri, ${base.length + 1}::int)
             where d.listed and d.image_url is null and starts_with(d.uri, ${`${base}uploads/`})
               and starts_with(u.path, 'uploads/' || d.creator || '/')
               and u.status = 'verified' and u.content_type like 'image/%'
             limit ${REPAIR_BATCH}) due
     where l.token = due.token and l.listed and l.image_url is null
     returning l.token`;
  return rows.length;
}

/** An upload, by its ticket:
 *  - ok: it fits its ticket (checked once; a verified upload is never read again, which is why one its owner stops
 *    using is marked rejected before its file is deleted: deleteOwnUpload);
 *  - legacy: it has no ticket, as uploads from before tickets were recorded, and those whose ticket the hourly
 *    housekeeping deleted once it was over a week old and settled for good (lite-indexer/jobs/housekeeping.ts):
 *    verified, missing, or rejected with its file deleted once its upload URL could no longer store one;
 *  - pending: nothing is stored there yet, and its upload URL may still store a file;
 *  - missing: nothing was stored there before its upload URL expired (for good);
 *  - rejected: it didn't fit its ticket, or its owner replaced, cleared or deleted it as their profile photo
 *    (deleteOwnUpload), and was deleted (or will be, by the media job); for good, whatever is stored there later.
 *  A settled ticket (ok, missing, rejected) answers without a network call. Storage that can't answer is 502
 *  storage_error. */
export type UploadState = "ok" | "legacy" | "pending" | "missing" | "rejected";

async function settle(path: string): Promise<{ state: UploadState; deleted: boolean }> {
  const [ticket] = await sql()`
    select content_type, bytes, status, created_at < now() - make_interval(secs => ${UPLOAD_URL_SPENT_S}) as expired
      from lite.media_uploads where path = ${path}`;
  if (!ticket) return { state: "legacy", deleted: false };
  if (ticket.status === "verified") return { state: "ok", deleted: false };
  if (ticket.status === "rejected" || ticket.status === "missing") return { state: ticket.status, deleted: false };
  const stored = await inspectStored(path);
  if (stored === null) {
    if (ticket.expired === true) {
      await sql()`update lite.media_uploads set status = 'missing', checked_at = now() where path = ${path} and status = 'issued'`;
      return { state: "missing", deleted: false };
    }
    await sql()`update lite.media_uploads set checked_at = now() where path = ${path} and status = 'issued'`;
    return { state: "pending", deleted: false };
  }
  if (!fitsTicket(stored, ticket)) return { state: "rejected", deleted: await rejectUpload(path, stored.size) };
  // Verified, and the picture set on the listed launches made on it, in one transaction: a failure between the two
  // (a dropped connection, a statement past its time limit) leaves the ticket issued, to be checked again, never
  // verified with its launches still showing nothing.
  await sql().begin(async (tx) => {
    await tx`update lite.media_uploads set status = 'verified', actual_bytes = ${stored.size}, checked_at = now() where path = ${path} and status = 'issued'`;
    if (UPLOAD_TYPES[String(ticket.content_type)]?.kind === "image") await showVerified(tx, path);
  });
  return { state: "ok", deleted: false };
}

/** The upload at `path` (`uploads/<address>/<file>`) checked against its ticket: see UploadState. */
export async function checkUpload(path: string): Promise<UploadState> {
  return (await settle(path)).state;
}

/** Whether uploads can be checked here: on the local stand-in, or on Supabase Storage with the service key. */
export function uploadsCheckable(): boolean {
  return localMediaEnabled() || supabase() !== null;
}

/** What one run of the media job did. `missing` counts every check that found nothing stored, whether for good or
 *  while its upload URL is still valid; `deleted` every file deleted, in either pass. */
export interface SweepResult {
  checked: number;
  verified: number;
  rejected: number;
  missing: number;
  deleted: number;
  errors: number;
}

/** Runs `each` on the paths `next` answers, batch after batch, until a batch brings no path not yet taken in this run,
 *  or one comes back short, or `deadline` has passed (no new path starts after it). Storage that can't answer for one
 *  path is counted in `errors` and puts that path at the back of its queue (checked_at now: not due again for
 *  CHECK_AFTER_S, and then after every path waiting longer), so a path that keeps failing never holds a place. */
async function eachDue(
  next: () => Promise<readonly { path?: unknown }[]>,
  each: (path: string) => Promise<void>,
  out: SweepResult,
  deadline: number,
  now: () => number,
): Promise<void> {
  const taken = new Set<string>();
  while (now() < deadline) {
    const rows = await next();
    const paths = rows.map((r) => String(r.path)).filter((p) => !taken.has(p));
    for (const path of paths) {
      if (now() >= deadline) return;
      taken.add(path);
      try {
        await each(path);
      } catch (err) {
        if (!(err instanceof ApiError)) throw err;
        out.errors++;
        await sql()`update lite.media_uploads set checked_at = now() where path = ${path} and status in ('issued', 'rejected')`;
      }
    }
    if (paths.length === 0 || rows.length < SWEEP_BATCH) return;
  }
}

/** The indexer's media job (lite-indexer/jobs/media.ts), in two passes, each in batches of SWEEP_BATCH until
 *  `deadline`. Each queue takes the paths never checked first, the newest of them first (an upload served now matters
 *  more than an old backlog), then those checked longest ago:
 *  1. deletes still owed for rejected uploads: one whose delete failed and, once UPLOAD_URL_SPENT_S has passed since its
 *     ticket, one deleted before then, while its URL could still store a file there (a rejected ticket stays rejected
 *     whatever is uploaded later). So the last delete of every rejected file is made at or after UPLOAD_URL_SPENT_S,
 *     when nothing can be stored there again, which is what the hourly housekeeping waits for before it deletes the
 *     ticket (lite-indexer/jobs/housekeeping.ts). Few, so they go first;
 *  2. tickets still issued, at least CHECK_AFTER_S old and not checked in that long, each checked (checkUpload).
 *  Storage that can't answer for one upload is counted in `errors`, and that upload waits CHECK_AFTER_S at the back of
 *  its queue while the others go on. */
export async function sweepUploads(deadline: number = Date.now() + 10_000, now: () => number = Date.now): Promise<SweepResult> {
  const out: SweepResult = { checked: 0, verified: 0, rejected: 0, missing: 0, deleted: 0, errors: 0 };
  await eachDue(
    () =>
      sql()`
        select path from lite.media_uploads
         where status = 'rejected'
           and (deleted_at is null
                or (deleted_at < created_at + make_interval(secs => ${UPLOAD_URL_SPENT_S})
                    and created_at < now() - make_interval(secs => ${UPLOAD_URL_SPENT_S})))
           and (checked_at is null or checked_at < now() - make_interval(secs => ${CHECK_AFTER_S}))
         order by checked_at nulls first, created_at desc limit ${SWEEP_BATCH}`,
    async (path) => {
      await deleteStored(path);
      await sql()`update lite.media_uploads set deleted_at = now() where path = ${path}`;
      out.deleted++;
    },
    out,
    deadline,
    now,
  );
  await eachDue(
    () =>
      sql()`
        select path from lite.media_uploads
         where status = 'issued' and created_at < now() - make_interval(secs => ${CHECK_AFTER_S})
           and (checked_at is null or checked_at < now() - make_interval(secs => ${CHECK_AFTER_S}))
         order by checked_at nulls first, created_at desc limit ${SWEEP_BATCH}`,
    async (path) => {
      const { state, deleted } = await settle(path);
      out.checked++;
      if (state === "ok") out.verified++;
      if (state === "rejected") out.rejected++;
      if (state === "pending" || state === "missing") out.missing++;
      if (deleted) out.deleted++;
    },
    out,
    deadline,
    now,
  );
  return out;
}
