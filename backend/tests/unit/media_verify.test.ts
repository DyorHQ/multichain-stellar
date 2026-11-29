// Uploads checked against their ticket (docs/DESIGN-stellar-parity.md §6.9; docs/API-lite.md §12; _shared/media.ts):
// - a file's first bytes tell an image's type, or a video, and never take SVG, HTML, XML or JSON for either;
// - checkUpload reads Storage's authenticated copy with a range for the first bytes, with a time limit (206; a 200 that
//   ignores the range, of which only the first chunk is read; 416, or older Storage's 400, for an empty object; 404, or
//   older Storage's 400, for nothing stored): a file that fits its ticket is verified with its stored size; one of
//   another type, larger than the ticket, empty or not that kind of file is marked rejected first, taken off any launch
//   and off its uploader's profile photo, and then deleted through the Storage API, and stays rejected when that
//   delete fails; nothing stored is pending while its URL is
//   valid and missing for good after; Storage that can't answer, or a body that breaks off, is 502 storage_error and
//   changes nothing; a settled ticket answers without asking Storage, and no ticket is legacy;
// - a picture verified, by the media job or any other check, is set as the image of each listed launch whose URI is
//   that picture, made by its uploader, that shows none yet (one made on the contract directly before it was stored),
//   in the verification's own transaction, so a failure between the two leaves the ticket to check again; never a
//   rejected picture, a video, another creator's launch or an unlisted one;
// - the media job, which reads no contract and so runs where no v1 launchpad is watched too, after its checks gives
//   each listed launch on its creator's own verified picture that shows none yet (one recorded while the check
//   couldn't be read) that picture, at most REPAIR_BATCH a run, and never a launch on a picture rejected, missing or
//   still to check, another creator's, an unlisted one or one on metadata; a repair that fails fails the run only
//   once the deletes owed and the checks are done;
// - the media job deletes what rejected files are owed, then checks the issued tickets that are due, batch after batch
//   (never checked first, newest first), counts what it did, puts an upload Storage can't answer for at the back of its
//   queue so it never blocks the others, counts a file already gone as deleted, starts nothing after its deadline, and
//   is skipped until migration 18 is applied or where there is no storage;
// - a rejected file deleted before its upload URL was surely spent (UPLOAD_URL_SPENT_S after the ticket) is deleted
//   again only after that, so its last delete meets the bound the hourly housekeeping waits for;
// - a verified picture its owner gives up as their profile photo (deleteOwnUpload) has its ticket marked rejected
//   under the upload's lock before its file is deleted, is refused from then on without Storage being read, and what
//   is stored at its path again while its upload URL may still store a file is deleted by the media job once that URL
//   is spent; a delete Storage refuses is made again by the media job; one a launch of the owner's uses is left;
// - a ticket is reserved under the user's open tickets (5, over UPLOAD_URL_SPENT_S), their daily budget and the
//   bucket's (10 arguments), and each refusal is 429 upload_budget with detail.reason ('open', 'address' or 'bucket')
//   and its own message, before any URL is signed and with nothing written; videos get no ticket while Moments are off;
//   signing the URL has a time limit, and a signing refused, cut off or answering no URL is 502 storage_error with the
//   ticket given back;
// - the bucket's allowed types (config.toml, migrations 03 and 18) are the upload types and JSON, never SVG or HTML,
//   and its size limit is limits.uploadBytes.
//
// The database is a stand-in that answers media.ts's own statements from tickets held here, as Postgres would (the
// budget function itself runs on Postgres in backend/tests/sql/media_verify_test.sql).
import { assert, assertEquals, assertRejects } from "jsr:@std/assert@1";
import { fakeSql, setTestEnv, USER } from "../fixtures/routes/harness.ts";
import { PNG, storageObject, type StoredObject, TICKET } from "../fixtures/storage.ts";

setTestEnv();
const STORAGE = "https://example.supabase.co";
Deno.env.set("SUPABASE_URL", STORAGE);
Deno.env.set("SUPABASE_SERVICE_ROLE_KEY", "service-role-for-unit-tests");
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { ApiError } = await import("../../supabase/functions/_shared/http.ts");
const { env } = await import("../../supabase/functions/_shared/env.ts");
const { TESTNET } = await import("../../supabase/functions/_shared/networks.ts");
const media = await import("../../supabase/functions/_shared/media.ts");
const { media: mediaJob } = await import("../../supabase/functions/lite-indexer/jobs/media.ts");

const ME = USER.publicKey();
const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const text = (t: string) => new TextEncoder().encode(t);
const bytes = (...b: number[]) => Uint8Array.from(b);
const JPEG = bytes(0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01);
const path = (name: string, ext = "png") => `uploads/${ME}/${name}.${ext}`;

// ------------------------------------------------------------------------------------------------ stand-ins

interface Ticket {
  content_type: string;
  bytes: number;
  status: string;
  created: number;
  checked: number | null;
  deletedAt: number | null;
  actual_bytes: number | null;
}

/** lite.media_uploads in memory, by path. */
const tickets = new Map<string, Ticket>();
/** What happened, in order: each write to the database, and each request to Storage. */
const log: string[] = [];
/** What Storage holds, by path. */
const objects = new Map<string, StoredObject>();
/** Storage answers 500 for every path, or for these paths. */
let storageDown = false;
const downFor = new Set<string>();
/** Older Storage versions answer a missing object with 400 {statusCode: "404"}. */
let notFoundAs400 = false;
/** The reserve call's answer (null: the ticket was recorded; else why not), and every reserve call's text and
 *  parameters. */
let reserveRefusal: string | null = null;
const reserves: { q: string; p: unknown[] }[] = [];
/** Whether migration 18's function exists. */
let migrated = true;
/** lite.launches in memory: the launches whose URI is an upload, as the indexer recorded them. */
interface Launch {
  token: string;
  uri: string;
  creator: string;
  listed: boolean;
  image_url: string | null;
}
const launches: Launch[] = [];

function ticket(content_type: string, size: number, ageMs: number, extra: Partial<Ticket> = {}): Ticket {
  return { content_type, bytes: size, status: "issued", created: Date.now() - ageMs, checked: null, deletedAt: null, actual_bytes: null, ...extra };
}

function reset(): void {
  tickets.clear();
  objects.clear();
  log.length = 0;
  reserves.length = 0;
  limited.length = 0;
  downFor.clear();
  storageDown = false;
  notFoundAs400 = false;
  reserveRefusal = null;
  migrated = true;
  launches.length = 0;
  launchUpdateFails = false;
  ticketReadFails = false;
  repairFails = false;
}

const SWEEP_DUE =
  "select path from lite.media_uploads where status = 'issued' and created_at < now() - make_interval(secs => ?) and (checked_at is null or checked_at < now() - make_interval(secs => ?)) order by checked_at nulls first, created_at desc limit ?";
const SWEEP_STALE =
  "select path from lite.media_uploads where status = 'rejected' and (deleted_at is null or (deleted_at < created_at + make_interval(secs => ?) and created_at < now() - make_interval(secs => ?))) and (checked_at is null or checked_at < now() - make_interval(secs => ?)) order by checked_at nulls first, created_at desc limit ?";

/** A queue's order: never checked first, the newest of those first, then checked longest ago. */
const inQueueOrder = (rows: [string, Ticket][], limit: number) =>
  rows
    .sort(([, a], [, b]) => (a.checked === null) !== (b.checked === null) ? (a.checked === null ? -1 : 1) : a.checked !== b.checked ? a.checked! - b.checked! : b.created - a.created)
    .slice(0, limit)
    .map(([p]) => ({ path: p }));

/** The statuses an update's trailing guard allows ("and status = 'issued'", "and status in ('issued', 'rejected')"),
 *  or null for none. */
function guardOf(q: string): string[] | null {
  const one = / and status = '([a-z]+)'$/.exec(q);
  if (one) return [one[1]];
  const many = / and status in \(([^)]*)\)$/.exec(q);
  return many ? [...many[1].matchAll(/'([a-z]+)'/g)].map((m) => m[1]) : null;
}

/** The next update that sets a verified picture on launches fails, as a statement past its time limit would. */
let launchUpdateFails = false;
/** Reading a ticket fails, as a dropped connection would. */
let ticketReadFails = false;
/** The media job's repair fails, as a statement past its time limit (or a lock wait cut off) on lite.launches would. */
let repairFails = false;

const database = fakeSql((q, p) => {
  const now = Date.now();
  if (q.startsWith("select lite.reserve_media_upload(")) {
    reserves.push({ q, p });
    if (reserveRefusal === null) tickets.set(String(p[1]), ticket(String(p[2]), Number(p[3]), 0));
    return [{ refusal: reserveRefusal }];
  }
  if (q === "select to_regprocedure('lite.reserve_media_upload(text,text,text,bigint,int,int,int,bigint,int,bigint)') is not null as present") {
    return [{ present: migrated }];
  }
  // No metadata is recorded here: a launch's URI is its picture.
  if (q === "select address, name, symbol, image, description, links from lite.launch_metadata where uri = ?") return [];
  if (q === TICKET) {
    if (ticketReadFails) throw Object.assign(new Error("connection terminated unexpectedly"), { code: "08006" });
    const t = tickets.get(String(p[1]));
    return t ? [{ content_type: t.content_type, bytes: String(t.bytes), status: t.status, expired: t.created < now - Number(p[0]) * 1000 }] : [];
  }
  if (q === SWEEP_DUE) {
    const [age, again, limit] = p.map(Number);
    return inQueueOrder(
      [...tickets].filter(([, t]) => t.status === "issued" && t.created < now - age * 1000 && (t.checked === null || t.checked < now - again * 1000)),
      limit,
    );
  }
  if (q === SWEEP_STALE) {
    const [ttl, expiredAfter, again, limit] = p.map(Number);
    return inQueueOrder(
      [...tickets].filter(([, t]) =>
        t.status === "rejected" && (t.deletedAt === null || (t.deletedAt < t.created + ttl * 1000 && t.created < now - expiredAfter * 1000)) &&
        (t.checked === null || t.checked < now - again * 1000)
      ),
      limit,
    );
  }
  if (q.startsWith("update lite.media_uploads set ")) {
    log.push(`${q.replace(/ where .*/, "")} [${p.join(", ")}]`);
    // The path is always the last parameter; a trailing status guard changes only a ticket in one of those states.
    const t = tickets.get(String(p[p.length - 1]));
    const guard = guardOf(q);
    if (t && (guard === null || guard.includes(t.status))) {
      t.status = /set status = '([a-z]+)'/.exec(q)?.[1] ?? t.status;
      if (q.includes("actual_bytes = ?")) t.actual_bytes = Number(p[0]);
      if (q.includes("checked_at = now()")) t.checked = now;
      if (q.includes("deleted_at = now()")) t.deletedAt = now;
    }
    return [];
  }
  if (q.startsWith("update lite.launch_metadata set image = null where image = ?") || q.startsWith("update lite.launches set image_url = null where image_url = ?")) {
    log.push(`${q.split(" set ")[0]} [${p.join(", ")}]`);
    if (q.startsWith("update lite.launches")) for (const l of launches) if (l.image_url === p[0]) l.image_url = null;
    return [];
  }
  // A rejected picture is taken off its uploader's profile photo, by the profile's key (profiles_test.sql and
  // profiles.test.ts check the rest).
  if (q === "update lite.profiles set avatar_path = null, updated_at = now() where address = ? and avatar_path = ?") {
    log.push(`update lite.profiles [${p.join(", ")}]`);
    return [];
  }
  if (q === "update lite.launches set image_url = ?, updated_at = now() where uri = ? and creator = ? and listed and image_url is null") {
    if (launchUpdateFails) {
      launchUpdateFails = false;
      throw Object.assign(new Error("canceling statement due to statement timeout"), { code: "57014" });
    }
    log.push(`${q.replace(/ where .*/, "")} [${p.join(", ")}]`);
    for (const l of launches) if (l.uri === p[1] && l.creator === p[2] && l.listed && l.image_url === null) l.image_url = String(p[0]);
    return [];
  }
  if (q.startsWith("update lite.launches l set image_url = l.uri, updated_at = now() from (select d.token from lite.launches d join lite.media_uploads u on u.path = substr(d.uri, ?::int)")) {
    // The media job's repair, as Postgres answers it: the listed launches with no image whose URI is under the media
    // base's uploads/, whose ticket (the URI past the base) is its creator's verified image, at most `limit` of them.
    // backend/tests/sql/launch_images_test.sql runs the same statement on Postgres.
    if (repairFails) throw Object.assign(new Error("canceling statement due to statement timeout"), { code: "57014" });
    assert(q.endsWith("where d.listed and d.image_url is null and starts_with(d.uri, ?) and starts_with(u.path, 'uploads/' || d.creator || '/') and u.status = 'verified' and u.content_type like 'image/%' limit ?) due where l.token = due.token and l.listed and l.image_url is null returning l.token"), q);
    const [from, prefix, limit] = [Number(p[0]), String(p[1]), Number(p[2])];
    const due = launches.filter((l) => {
      const path = l.uri.slice(from - 1);
      const t = tickets.get(path);
      return l.listed && l.image_url === null && l.uri.startsWith(prefix) && path.startsWith(`uploads/${l.creator}/`) && t?.status === "verified" &&
        t.content_type.startsWith("image/");
    }).slice(0, limit);
    for (const l of due) l.image_url = l.uri;
    log.push(`repair [${due.map((l) => l.token).join(", ")}]`);
    return due.map((l) => ({ token: l.token }));
  }
  // deleteOwnUpload: the upload's lock, then its mark when nothing uses it. Here only a launch of the uploader's whose
  // image or URI is the picture uses it (profiles.test.ts and profiles_test.sql check the profile and metadata uses).
  if (q === "select pg_advisory_xact_lock(hashtextextended(?, 0))") {
    log.push(`lock ${p[0]}`);
    return [{}];
  }
  if (q.startsWith("with in_use as ( select exists (select 1 from lite.profiles where address = ? and avatar_path = ?)")) {
    assert(q.endsWith("marked as ( update lite.media_uploads set status = 'rejected', checked_at = now(), deleted_at = null where path = ? and not (select used from in_use) returning path) select used from in_use"), q);
    const [user, , , url] = p.map(String);
    const used = launches.some((l) => l.creator === user && (l.image_url === url || l.uri === url));
    const t = tickets.get(String(p[7]));
    if (!used && t) Object.assign(t, { status: "rejected", checked: now, deletedAt: null });
    log.push(`mark unless used [${p[7]}]`);
    return [{ used }];
  }
  if (q.startsWith("delete from lite.media_uploads where path = ?")) {
    log.push(`delete ticket [${p[0]}]`);
    tickets.delete(String(p[0]));
    return [];
  }
  throw new Error(`unexpected query: ${q}`);
});
// A transaction, as Postgres runs one: what it wrote to the tickets and launches is undone when it fails.
(database as unknown as { begin: (fn: (tx: unknown) => Promise<unknown>) => Promise<unknown> }).begin = async (fn) => {
  const saved = { tickets: [...tickets].map(([k, t]) => [k, { ...t }] as const), launches: launches.map((l) => ({ ...l })), log: log.length };
  try {
    return await fn(database);
  } catch (err) {
    tickets.clear();
    for (const [k, t] of saved.tickets) tickets.set(k, t);
    launches.splice(0, launches.length, ...saved.launches);
    log.push("rollback");
    throw err;
  }
};
replaceSql(database);

/** Each read or delete of an object, and whether it carried a time limit (an AbortSignal). */
const limited: { method: string; signal: boolean }[] = [];

/** Supabase Storage, as media.ts calls it with the service key: signing an upload URL, and reading or deleting an
 *  object, each request logged; 403 without the key. */
function storage(input: string | URL | Request, init?: RequestInit): Response {
  const req = input instanceof Request ? input : new Request(String(input), init);
  const url = new URL(req.url);
  if (url.pathname.startsWith("/storage/v1/object/lite-media/")) limited.push({ method: req.method, signal: init?.signal instanceof AbortSignal });
  if (url.origin !== STORAGE) return new Response("offline", { status: 503 });
  if (url.pathname.startsWith("/storage/v1/object/upload/sign/lite-media/")) {
    const p = url.pathname.slice("/storage/v1/object/upload/sign/lite-media/".length);
    log.push(`SIGN ${p}`);
    return Response.json({ url: `/object/upload/sign/lite-media/${p}?token=t` });
  }
  if (!url.pathname.startsWith("/storage/v1/object/lite-media/")) return new Response("offline", { status: 503 });
  const p = url.pathname.slice("/storage/v1/object/lite-media/".length);
  log.push(`${req.method} ${p}${req.headers.get("range") ? ` ${req.headers.get("range")}` : ""}`);
  if (storageDown || downFor.has(p)) return new Response("unavailable", { status: 500 });
  if (req.headers.get("authorization") !== "Bearer service-role-for-unit-tests") return new Response("forbidden", { status: 403 });
  if (req.method === "GET") return storageObject(objects.get(p), req.headers.get("range"), { notFoundAs400 });
  if (req.method === "DELETE") {
    const had = objects.delete(p);
    return had ? Response.json({ message: "Successfully deleted" }) : storageObject(undefined, null, { notFoundAs400 });
  }
  return new Response("unexpected", { status: 405 });
}
globalThis.fetch = ((input: string | URL | Request, init?: RequestInit) => Promise.resolve(storage(input, init))) as typeof fetch;

/** The Storage requests in the log. */
const requests = () => log.filter((l) => /^(GET|DELETE|SIGN) /.test(l));

// ------------------------------------------------------------------------------------------------ first bytes

Deno.test("first bytes: JPEG, PNG, GIF and WebP by their signatures, MP4 and QuickTime by their boxes; SVG, HTML, XML, JSON and anything else is none", () => {
  const riff = (form: string) => new Uint8Array([...text("RIFF"), 0x24, 0x00, 0x00, 0x00, ...text(form), ...text("VP8 ")]);
  const box = (kind: string, brand = "") => new Uint8Array([0x00, 0x00, 0x00, 0x18, ...text(kind), ...text(brand)]);
  const named: [string, Uint8Array, string | null][] = [
    ["JPEG", JPEG, "image/jpeg"],
    ["PNG", PNG, "image/png"],
    ["GIF87a", text("GIF87a\x01\x00"), "image/gif"],
    ["GIF89a", text("GIF89a\x01\x00"), "image/gif"],
    ["WebP", riff("WEBP"), "image/webp"],
    ["MP4 (ftyp isom)", box("ftyp", "isom"), "video"],
    ["QuickTime (ftyp qt)", box("ftyp", "qt  "), "video"],
    ["QuickTime (moov first)", box("moov"), "video"],
    ["a RIFF that isn't WebP (WAV)", riff("WAVE"), null],
    ["SVG", text('<svg xmlns="http://www.w3.org/2000/svg"/>'), null],
    ["HTML", text("<!DOCTYPE html><html>"), null],
    ["XML", text('<?xml version="1.0"?><svg/>'), null],
    ["JSON", text('{"name":"x"}'), null],
    ["HTML after a byte-order mark", new Uint8Array([0xef, 0xbb, 0xbf, ...text("<html>")]), null],
    ["HTML after spaces", text("  \n<html>"), null],
    ["a JPEG's signature cut short", bytes(0xff, 0xd8), null],
    ["nothing", new Uint8Array(), null],
  ];
  for (const [what, head, want] of named) assertEquals(media.sniffType(head), want, what);
});

// ------------------------------------------------------------------------------------------------ checkUpload

Deno.test("an upload that fits its ticket is verified with its stored size, asked for by its first bytes only, and nothing is deleted", async () => {
  reset();
  tickets.set(path("a", "jpg"), ticket("image/jpeg", 1000, 20 * MINUTE));
  objects.set(path("a", "jpg"), { type: "image/jpeg", bytes: JPEG, size: 900 });
  assertEquals(await media.checkUpload(path("a", "jpg")), "ok");
  const url = `${STORAGE}/storage/v1/object/public/lite-media/${path("a", "jpg")}`;
  assertEquals(log, [
    `GET ${path("a", "jpg")} bytes=0-63`,
    `update lite.media_uploads set status = 'verified', actual_bytes = ?, checked_at = now() [900, ${path("a", "jpg")}]`,
    // Then set on any listed launch made on it that shows none yet (the next test).
    `update lite.launches set image_url = ?, updated_at = now() [${url}, ${url}, ${ME}]`,
  ]);
  assertEquals([tickets.get(path("a", "jpg"))!.status, tickets.get(path("a", "jpg"))!.actual_bytes], ["verified", 900]);
  // A content type with parameters or in capitals is the same type.
  tickets.set(path("b"), ticket("image/png", PNG.length, 20 * MINUTE));
  objects.set(path("b"), { type: "Image/PNG; charset=binary", bytes: PNG });
  assertEquals(await media.checkUpload(path("b")), "ok");
});

Deno.test("a picture verified is set as the image of each listed launch made on it by its uploader that shows none yet, whichever check verifies it; never a rejected picture, a video, another creator's launch or an unlisted one", async () => {
  reset();
  const url = (p: string) => `${STORAGE}/storage/v1/object/public/lite-media/${p}`;
  const stranger = "GBSTRANGERSTRANGERSTRANGERSTRANGERSTRANGERSTRANGERSTRAN";
  const [late, bad, clip] = [path("late"), path("bad"), path("clip", "mp4")];
  // Launches made on the contract directly with an upload as their URI before anything was stored there: the indexer
  // listed its creator's with no image (launch_metadata.ts metadataFor). Someone else's launch on the same picture, and
  // an unlisted one, are there too, as is a launch already showing its picture.
  launches.push(
    { token: "MINE", uri: url(late), creator: ME, listed: true, image_url: null },
    { token: "STRANGER", uri: url(late), creator: stranger, listed: true, image_url: null },
    { token: "UNLISTED", uri: url(late), creator: ME, listed: false, image_url: null },
    { token: "BAD", uri: url(bad), creator: ME, listed: true, image_url: null },
    { token: "CLIP", uri: url(clip), creator: ME, listed: true, image_url: null },
  );
  // Then the files land: a picture that fits its ticket, a page sent as a PNG, and a video.
  tickets.set(late, ticket("image/png", PNG.length, 20 * MINUTE));
  objects.set(late, { type: "image/png", bytes: PNG });
  tickets.set(bad, ticket("image/png", 1000, 21 * MINUTE));
  objects.set(bad, { type: "image/png", bytes: text("<!DOCTYPE html><p>Not a picture.</p>") });
  tickets.set(clip, ticket("video/mp4", 1000, 22 * MINUTE));
  objects.set(clip, { type: "video/mp4", bytes: new Uint8Array([0x00, 0x00, 0x00, 0x18, ...text("ftypisom")]) });
  // The media job verifies them, whatever network it runs on (it reads no contract): the picture is set on its
  // uploader's listed launch, and on nothing else.
  assertEquals(await mediaJob(), { checked: 3, verified: 2, rejected: 1, missing: 0, deleted: 1, errors: 0, shown: 0 });
  const images = () => Object.fromEntries(launches.map((l) => [l.token, l.image_url]));
  assertEquals(images(), { MINE: url(late), STRANGER: null, UNLISTED: null, BAD: null, CLIP: null });
  assertEquals(log.filter((l) => l.startsWith("update lite.launches set image_url = ?")), [
    `update lite.launches set image_url = ?, updated_at = now() [${url(late)}, ${url(late)}, ${ME}]`,
  ]);
  // A later check of a verified picture writes nothing, and an image set stays.
  log.length = 0;
  assertEquals(await media.checkUpload(late), "ok");
  assertEquals([log, images().MINE], [[], url(late)]);
  // The same from any other check that verifies a picture (a take-up's, a metadata write's: checkUpload).
  const soon = path("soon");
  launches.push({ token: "SOON", uri: url(soon), creator: ME, listed: true, image_url: null });
  tickets.set(soon, ticket("image/png", PNG.length, MINUTE));
  objects.set(soon, { type: "image/png", bytes: PNG });
  assertEquals(await media.checkUpload(soon), "ok");
  assertEquals(images().SOON, url(soon));
});

Deno.test("verifying a picture and setting it on its launches are one transaction: when setting it fails, the ticket stays issued and the next check verifies it and sets it", async () => {
  reset();
  const p = path("together");
  const url = `${STORAGE}/storage/v1/object/public/lite-media/${p}`;
  launches.push({ token: "MINE", uri: url, creator: ME, listed: true, image_url: null });
  tickets.set(p, ticket("image/png", PNG.length, 20 * MINUTE));
  objects.set(p, { type: "image/png", bytes: PNG });
  launchUpdateFails = true;
  await assertRejects(() => media.checkUpload(p));
  assertEquals([tickets.get(p)!.status, launches[0].image_url, log.at(-1)], ["issued", null, "rollback"], "neither written");
  // Checked again (the media job's next run, say): verified, and the picture set, together.
  assertEquals(await media.checkUpload(p), "ok");
  assertEquals([tickets.get(p)!.status, launches[0].image_url], ["verified", url]);
});

Deno.test("the media job gives a launch recorded while its picture's check couldn't be read that picture once it is verified, on a network without a v1 launchpad, where the take-up never runs; at most REPAIR_BATCH a run, and never a picture rejected, missing or still to check, another creator's launch, an unlisted one or one on metadata", async () => {
  reset();
  const { watchContracts } = await import("../../supabase/functions/lite-indexer/jobs/watch.ts");
  const url = (p: string) => `${STORAGE}/storage/v1/object/public/lite-media/${p}`;
  const stranger = "GBSTRANGERSTRANGERSTRANGERSTRANGERSTRANGERSTRANGERSTRAN";
  Deno.env.set("LITE_NETWORK", "mainnet");
  try {
    assertEquals(env.network.contracts.launchpad, null);
    assertEquals(await watchContracts(), { skipped: "no launchpad on this network" }, "the v1 take-up doesn't run here");
    // Pictures verified before their launches were recorded, so the verification found no launch to set them on, and
    // each launch was recorded with no image while its check couldn't be read (launch_metadata.ts imageUnknown).
    const [late, rejected, missing, pending, clip, shown] = [path("late"), path("rejected"), path("missing"), path("pending"), path("clip", "mp4"), path("shown")];
    tickets.set(late, ticket("image/png", PNG.length, HOUR, { status: "verified", checked: Date.now() - 50 * MINUTE }));
    // LATE is recorded as the indexer records a launch (launchFacts) while its ticket can't be read: listed, its check
    // unknown, no image.
    const { launchFacts } = await import("../../supabase/functions/lite-indexer/handlers/launchpad.ts");
    ticketReadFails = true;
    const facts = await launchFacts({ token: "LATE", creator: ME, name: "Late Cat", symbol: "LATE", uri: url(late) }, env.network);
    ticketReadFails = false;
    assertEquals([facts.listed, facts.image, facts.imageUnknown], [true, null, true]);
    tickets.set(rejected, ticket("image/png", 100, HOUR, { status: "rejected", checked: Date.now() - 50 * MINUTE }));
    tickets.set(missing, ticket("image/png", 100, 3 * HOUR, { status: "missing", checked: Date.now() - 50 * MINUTE }));
    tickets.set(pending, ticket("image/png", 100, MINUTE));
    tickets.set(clip, ticket("video/mp4", 100, HOUR, { status: "verified", checked: Date.now() - 50 * MINUTE }));
    tickets.set(shown, ticket("image/png", PNG.length, HOUR, { status: "verified", checked: Date.now() - 50 * MINUTE }));
    launches.push(
      { token: "LATE", uri: url(late), creator: ME, listed: facts.listed, image_url: facts.image },
      { token: "STRANGER", uri: url(late), creator: stranger, listed: true, image_url: null },
      { token: "UNLISTED", uri: url(late), creator: ME, listed: false, image_url: null },
      { token: "REJECTED", uri: url(rejected), creator: ME, listed: true, image_url: null },
      { token: "MISSING", uri: url(missing), creator: ME, listed: true, image_url: null },
      { token: "PENDING", uri: url(pending), creator: ME, listed: true, image_url: null },
      { token: "CLIP", uri: url(clip), creator: ME, listed: true, image_url: null },
      { token: "META", uri: url(`launches/${ME}/0b5c2a1e-4f7d-4c1a-9e2b-6d8f3a7c5e10.json`), creator: ME, listed: true, image_url: null },
      { token: "SHOWN", uri: url(shown), creator: ME, listed: true, image_url: url(shown) },
    );
    const images = () => Object.fromEntries(launches.map((l) => [l.token, l.image_url]));
    assertEquals((await mediaJob() as { shown: number }).shown, 1);
    assertEquals(images(), {
      LATE: url(late), STRANGER: null, UNLISTED: null, REJECTED: null, MISSING: null, PENDING: null, CLIP: null, META: null, SHOWN: url(shown),
    });
    assertEquals(requests().filter((l) => l.includes(late)), [], "the repair asks Storage nothing: the ticket says verified");
    // The next run finds nothing more to do.
    assertEquals((await mediaJob() as { shown: number }).shown, 0);

    // At most REPAIR_BATCH a run: the rest the next.
    reset();
    for (let i = 0; i <= media.REPAIR_BATCH; i++) {
      const p = path(`many-${i}`);
      tickets.set(p, ticket("image/png", PNG.length, HOUR, { status: "verified", checked: Date.now() - 50 * MINUTE }));
      launches.push({ token: `MANY${i}`, uri: url(p), creator: ME, listed: true, image_url: null });
    }
    assertEquals(media.REPAIR_BATCH, 100);
    assertEquals((await mediaJob() as { shown: number }).shown, 100);
    assertEquals((await mediaJob() as { shown: number }).shown, 1);
    assert(launches.every((l) => l.image_url === l.uri));
  } finally {
    Deno.env.delete("LITE_NETWORK");
  }
});

Deno.test("a media job whose repair fails has still deleted what rejected files were owed and checked the tickets that were due, and the next run repairs", async () => {
  reset();
  // A ticket due for its check, a rejected file whose delete is owed, and a launch on a verified picture with no image.
  const [due, owed, late] = [path("due"), path("owed"), path("late")];
  const url = (p: string) => `${STORAGE}/storage/v1/object/public/lite-media/${p}`;
  tickets.set(due, ticket("image/png", PNG.length, 20 * MINUTE));
  objects.set(due, { type: "image/png", bytes: PNG });
  tickets.set(owed, ticket("image/png", 100, 40 * MINUTE, { status: "rejected", checked: Date.now() - 30 * MINUTE }));
  objects.set(owed, { type: "image/png", bytes: text("<html>") });
  tickets.set(late, ticket("image/png", PNG.length, HOUR, { status: "verified", checked: Date.now() - 50 * MINUTE }));
  launches.push({ token: "LATE", uri: url(late), creator: ME, listed: true, image_url: null });
  repairFails = true;
  await assertRejects(() => mediaJob(), Error, "statement timeout");
  assertEquals([tickets.get(due)!.status, objects.has(owed), tickets.get(owed)!.deletedAt !== null], ["verified", false, true], "checked and deleted");
  assertEquals(launches[0].image_url, null);
  // The next run: nothing more to check or delete, and the repair goes through.
  repairFails = false;
  assertEquals(await mediaJob(), { checked: 0, verified: 0, rejected: 0, missing: 0, deleted: 0, errors: 0, shown: 1 });
  assertEquals(launches[0].image_url, url(late));
});

Deno.test("an upload that doesn't fit its ticket is marked rejected with its size, taken off any launch and its uploader's profile photo, then deleted through Storage", async () => {
  const cases: [string, StoredObject][] = [
    ["more bytes than the ticket's", { type: "image/png", bytes: PNG, size: 30_000_000 }],
    ["another stored type", { type: "application/json", bytes: PNG }],
    ["SVG under the ticket's type", { type: "image/png", bytes: text('<svg xmlns="http://www.w3.org/2000/svg"><circle r="1"/></svg>') }],
    ["HTML under the ticket's type", { type: "image/png", bytes: text("<!DOCTYPE html><p>Not a picture.</p>") }],
    ["JSON under the ticket's type", { type: "image/png", bytes: text('{"image":"x"}') }],
    ["a JPEG under a PNG ticket", { type: "image/png", bytes: JPEG }],
    ["an empty object", { type: "image/png", bytes: new Uint8Array() }],
  ];
  for (const [what, object] of cases) {
    reset();
    const p = path("bad");
    tickets.set(p, ticket("image/png", 1000, 20 * MINUTE));
    objects.set(p, object);
    assertEquals(await media.checkUpload(p), "rejected", what);
    const size = object.size ?? object.bytes.length;
    const url = `${STORAGE}/storage/v1/object/public/lite-media/${p}`;
    assertEquals(log, [
      `GET ${p} bytes=0-63`,
      `update lite.media_uploads set status = 'rejected', actual_bytes = ?, checked_at = now() [${size}, ${p}]`,
      `update lite.launch_metadata [${url}]`,
      `update lite.launches [${url}]`,
      `update lite.profiles [${ME}, ${p}]`,
      `DELETE ${p}`,
      `update lite.media_uploads set deleted_at = now() [${p}]`,
    ], what);
    assertEquals(objects.has(p), false, what);
    assertEquals([tickets.get(p)!.status, tickets.get(p)!.actual_bytes], ["rejected", size], what);
  }
});

Deno.test("a rejected upload whose delete fails is still rejected: the ticket marked, its delete left to the media job", async () => {
  reset();
  const p = path("stuck");
  tickets.set(p, ticket("image/png", 1000, 20 * MINUTE));
  objects.set(p, { type: "image/png", bytes: text("<html>") });
  // Storage reads, then refuses the delete.
  const realFetch = globalThis.fetch;
  globalThis.fetch = ((input: string | URL | Request, init?: RequestInit) =>
    (init?.method ?? (input instanceof Request ? input.method : "GET")) === "DELETE"
      ? Promise.resolve(new Response("unavailable", { status: 500 }))
      : realFetch(input, init)) as typeof fetch;
  try {
    assertEquals(await media.checkUpload(p), "rejected");
  } finally {
    globalThis.fetch = realFetch;
  }
  assertEquals([tickets.get(p)!.status, tickets.get(p)!.deletedAt, objects.has(p)], ["rejected", null, true]);
  assert(!log.some((l) => l.startsWith("update lite.media_uploads set deleted_at")), "no delete recorded");
  assertEquals(await media.checkUpload(p), "rejected");
  // The media job deletes it once CHECK_AFTER_S has passed since the rejection, not before.
  log.length = 0;
  assertEquals((await media.sweepUploads()).deleted, 0);
  assertEquals(objects.has(p), true);
  tickets.get(p)!.checked = Date.now() - 11 * MINUTE;
  assertEquals((await media.sweepUploads()).deleted, 1);
  assertEquals([objects.has(p), tickets.get(p)!.deletedAt !== null], [false, true]);
});

Deno.test("nothing stored: pending while the upload URL may still store a file, missing for good once it has expired; nothing deleted, either way Storage words it", async () => {
  for (const as400 of [false, true]) {
    reset();
    notFoundAs400 = as400;
    tickets.set(path("young"), ticket("image/png", 1000, 20 * MINUTE));
    tickets.set(path("old"), ticket("image/png", 1000, 3 * HOUR));
    assertEquals(await media.checkUpload(path("young")), "pending");
    assertEquals([tickets.get(path("young"))!.status, tickets.get(path("young"))!.checked !== null], ["issued", true]);
    assertEquals(await media.checkUpload(path("old")), "missing");
    assertEquals(tickets.get(path("old"))!.status, "missing");
    assert(!log.some((l) => l.startsWith("DELETE")), "nothing deleted");
    // Missing for good: asked again, Storage isn't.
    log.length = 0;
    assertEquals(await media.checkUpload(path("old")), "missing");
    assertEquals(requests(), []);
  }
});

Deno.test("Storage that can't answer: 502 storage_error, nothing deleted, nothing marked", async () => {
  reset();
  tickets.set(path("x"), ticket("image/png", 1000, 20 * MINUTE));
  objects.set(path("x"), { type: "image/png", bytes: text("<html>") });
  storageDown = true;
  const e = await assertRejects(() => media.checkUpload(path("x")), ApiError);
  assertEquals([e.status, e.code], [502, "storage_error"]);
  assertEquals(log, [`GET ${path("x")} bytes=0-63`]);
  assertEquals([tickets.get(path("x"))!.status, tickets.get(path("x"))!.checked], ["issued", null]);
  // A 206 without its size is no answer either.
  storageDown = false;
  const realFetch = globalThis.fetch;
  globalThis.fetch = (() => Promise.resolve(new Response(PNG.slice(), { status: 206, headers: { "content-type": "image/png", "content-range": "bytes 0-63/*" } }))) as typeof fetch;
  try {
    const again = await assertRejects(() => media.checkUpload(path("x")), ApiError);
    assertEquals(again.code, "storage_error");
  } finally {
    globalThis.fetch = realFetch;
  }
  assertEquals(tickets.get(path("x"))!.status, "issued");
});

Deno.test("a read that breaks off mid-body is 502 storage_error, not a crash; every read and delete has a time limit", async () => {
  reset();
  tickets.set(path("cut"), ticket("image/png", 1000, 20 * MINUTE));
  const cut = () =>
    new ReadableStream<Uint8Array>({
      start: (c) => c.enqueue(PNG.slice(0, 8)),
      pull: (c) => c.error(new TypeError("error reading a body from connection")),
    }, { highWaterMark: 0 });
  const realFetch = globalThis.fetch;
  globalThis.fetch = (() =>
    Promise.resolve(new Response(cut(), { status: 206, headers: { "content-type": "image/png", "content-range": "bytes 0-63/1000" } }))) as typeof fetch;
  try {
    const e = await assertRejects(() => media.checkUpload(path("cut")), ApiError);
    assertEquals([e.status, e.code], [502, "storage_error"]);
    // In the media job it is one error among the others, not the end of the run.
    tickets.set(path("cut"), ticket("image/png", 1000, 20 * MINUTE));
    assertEquals((await media.sweepUploads()).errors, 1);
  } finally {
    globalThis.fetch = realFetch;
  }
  assertEquals(tickets.get(path("cut"))!.status, "issued");
  // The time limit: an AbortSignal on each read and delete, so a connection that hangs is given up on.
  reset();
  tickets.set(path("t"), ticket("image/png", 1000, 20 * MINUTE));
  objects.set(path("t"), { type: "image/png", bytes: text("<html>") });
  assertEquals(await media.checkUpload(path("t")), "rejected");
  assertEquals(limited, [{ method: "GET", signal: true }, { method: "DELETE", signal: true }]);
});

Deno.test("an empty object is rejected however Storage words a range it can't give: any 416, or older Storage's 400", async () => {
  const answers: [string, () => Response][] = [
    ["416 with bytes */0", () => new Response(null, { status: 416, headers: { "content-range": "bytes */0" } })],
    ["416 without a content-range", () => new Response(null, { status: 416 })],
    ["416 as JSON", () => Response.json({ statusCode: "416", error: "InvalidRange", message: "The requested range is not satisfiable" }, { status: 416 })],
    ["400 with statusCode 416", () => Response.json({ statusCode: "416", error: "invalid_range", message: "Range not satisfiable" }, { status: 400 })],
    ["400 with InvalidRange", () => Response.json({ statusCode: "400", error: "InvalidRange", message: "The requested range is not satisfiable" }, { status: 400 })],
  ];
  for (const [what, answer] of answers) {
    reset();
    const p = path("empty");
    tickets.set(p, ticket("image/png", 1000, 20 * MINUTE));
    objects.set(p, { type: "image/png", bytes: new Uint8Array() });
    const realFetch = globalThis.fetch;
    globalThis.fetch = ((input: string | URL | Request, init?: RequestInit) =>
      (init?.method ?? "GET") === "GET" ? Promise.resolve(answer()) : realFetch(input, init)) as typeof fetch;
    try {
      assertEquals(await media.checkUpload(p), "rejected", what);
    } finally {
      globalThis.fetch = realFetch;
    }
    assertEquals([tickets.get(p)!.status, tickets.get(p)!.actual_bytes, objects.has(p)], ["rejected", 0, false], what);
  }
  // Another 400 is no answer: nothing marked, nothing deleted.
  reset();
  tickets.set(path("odd"), ticket("image/png", 1000, 20 * MINUTE));
  objects.set(path("odd"), { type: "image/png", bytes: PNG });
  const realFetch = globalThis.fetch;
  globalThis.fetch = ((input: string | URL | Request, init?: RequestInit) =>
    (init?.method ?? "GET") === "GET"
      ? Promise.resolve(Response.json({ statusCode: "400", error: "InvalidJWT", message: "invalid signature" }, { status: 400 }))
      : realFetch(input, init)) as typeof fetch;
  try {
    assertEquals((await assertRejects(() => media.checkUpload(path("odd")), ApiError)).code, "storage_error");
  } finally {
    globalThis.fetch = realFetch;
  }
  assertEquals([tickets.get(path("odd"))!.status, objects.has(path("odd"))], ["issued", true]);
});

Deno.test("a settled ticket answers without asking Storage; no ticket is legacy", async () => {
  reset();
  tickets.set(path("v"), ticket("image/png", 1000, HOUR, { status: "verified", actual_bytes: 500 }));
  tickets.set(path("r"), ticket("image/png", 1000, HOUR, { status: "rejected" }));
  tickets.set(path("m"), ticket("image/png", 1000, 3 * HOUR, { status: "missing" }));
  objects.set(path("r"), { type: "image/png", bytes: PNG });
  assertEquals(await media.checkUpload(path("v")), "ok");
  assertEquals(await media.checkUpload(path("r")), "rejected");
  assertEquals(await media.checkUpload(path("m")), "missing");
  assertEquals(await media.checkUpload(path("none")), "legacy");
  assertEquals(log, []);
});

Deno.test("a server that ignores the range: the size from content-length, and only the first chunk read before the rest is cancelled", async () => {
  reset();
  tickets.set(path("whole"), ticket("image/png", PNG.length, 20 * MINUTE));
  objects.set(path("whole"), { type: "image/png", bytes: PNG, ignoresRange: true });
  assertEquals(await media.checkUpload(path("whole")), "ok");
  assertEquals(tickets.get(path("whole"))!.actual_bytes, PNG.length);
  tickets.set(path("long"), ticket("image/png", 10, 20 * MINUTE));
  objects.set(path("long"), { type: "image/png", bytes: PNG, ignoresRange: true });
  assertEquals(await media.checkUpload(path("long")), "rejected");
  assertEquals(tickets.get(path("long"))!.actual_bytes, PNG.length);
  // A 20 MB file, 306 chunks: one is read, and the body is cancelled.
  const big: StoredObject = { type: "image/png", bytes: PNG, size: 20_000_000, ignoresRange: true };
  tickets.set(path("big"), ticket("image/png", 20_000_000, 20 * MINUTE));
  objects.set(path("big"), big);
  assertEquals(await media.checkUpload(path("big")), "ok");
  assertEquals(tickets.get(path("big"))!.actual_bytes, 20_000_000);
  assertEquals(big.served, { chunks: 1, cancelled: true });
});

// ------------------------------------------------------------------------------------------------ the media job

Deno.test("the media job: deletes what rejected files are owed, checks the issued tickets that are due, and counts what it did", async () => {
  reset();
  const at = (name: string) => path(name);
  // Checks: due (older than 10 minutes, not checked in 10 minutes).
  tickets.set(at("ok"), ticket("image/png", PNG.length, 20 * MINUTE));
  objects.set(at("ok"), { type: "image/png", bytes: PNG });
  tickets.set(at("oversize"), ticket("image/png", 100, 21 * MINUTE));
  objects.set(at("oversize"), { type: "image/png", bytes: PNG, size: 30_000_000 });
  tickets.set(at("young-missing"), ticket("image/png", 100, 22 * MINUTE));
  tickets.set(at("old-missing"), ticket("image/png", 100, 3 * HOUR));
  // Not due: too new, or checked 2 minutes ago.
  tickets.set(at("new"), ticket("image/png", 100, MINUTE));
  tickets.set(at("checked"), ticket("image/png", 100, 30 * MINUTE, { checked: Date.now() - 2 * MINUTE }));
  // Deletes owed: a rejected file deleted while its URL was still valid (uploaded again since), now expired; one whose
  // delete failed 30 minutes ago. Not again: one deleted after its URL expired, one deleted while its URL is still
  // valid, and one whose delete failed 2 minutes ago (it waits 10).
  const rejectedAt = Date.now() - 3 * HOUR + 30 * MINUTE;
  tickets.set(at("reuploaded"), ticket("image/png", 100, 3 * HOUR, { status: "rejected", checked: rejectedAt, deletedAt: rejectedAt }));
  objects.set(at("reuploaded"), { type: "image/png", bytes: text("<html>") });
  tickets.set(at("undeleted"), ticket("image/png", 100, 40 * MINUTE, { status: "rejected", checked: Date.now() - 30 * MINUTE }));
  objects.set(at("undeleted"), { type: "image/png", bytes: text("<html>") });
  tickets.set(at("done"), ticket("image/png", 100, 5 * HOUR, { status: "rejected", checked: Date.now() - 2 * HOUR, deletedAt: Date.now() - 2 * HOUR }));
  tickets.set(at("not-yet"), ticket("image/png", 100, 50 * MINUTE, { status: "rejected", checked: Date.now() - 40 * MINUTE, deletedAt: Date.now() - 40 * MINUTE }));
  tickets.set(at("too-soon"), ticket("image/png", 100, 30 * MINUTE, { status: "rejected", checked: Date.now() - 2 * MINUTE }));
  objects.set(at("too-soon"), { type: "image/png", bytes: text("<html>") });

  assertEquals(await mediaJob(), { checked: 4, verified: 1, rejected: 1, missing: 2, deleted: 3, errors: 0, shown: 0 });
  const state = (name: string) => tickets.get(at(name))!.status;
  assertEquals(["ok", "oversize", "young-missing", "old-missing", "new", "checked"].map(state), ["verified", "rejected", "issued", "missing", "issued", "issued"]);
  assert(tickets.get(at("young-missing"))!.checked !== null, "checked, and left for its URL to expire");
  assertEquals(requests().filter((l) => l.startsWith("DELETE")).sort(), [`DELETE ${at("oversize")}`, `DELETE ${at("reuploaded")}`, `DELETE ${at("undeleted")}`].sort());
  const untouched = ["new", "checked", "done", "not-yet", "too-soon"].map(at);
  assert(!requests().some((l) => untouched.some((u) => l.includes(u))), "nothing else asked");
  for (const name of ["oversize", "reuploaded", "undeleted"]) assert(tickets.get(at(name))!.deletedAt! > Date.now() - MINUTE, `${name}'s delete recorded`);
  assertEquals([objects.has(at("reuploaded")), objects.has(at("too-soon"))], [false, true]);
  // The next run finds nothing to do.
  log.length = 0;
  assertEquals(await mediaJob(), { checked: 0, verified: 0, rejected: 0, missing: 0, deleted: 0, errors: 0, shown: 0 });
  assertEquals(requests(), []);
});

Deno.test("the media job counts a rejected file that is already gone as deleted, however Storage words it", async () => {
  for (const as400 of [false, true]) {
    reset();
    notFoundAs400 = as400;
    // Rejected and deleted while its URL was still valid, nothing uploaded again since, the URL now expired.
    const rejectedAt = Date.now() - 3 * HOUR + 20 * MINUTE;
    tickets.set(path("gone"), ticket("image/png", 100, 3 * HOUR, { status: "rejected", checked: rejectedAt, deletedAt: rejectedAt }));
    assertEquals(await mediaJob(), { checked: 0, verified: 0, rejected: 0, missing: 0, deleted: 1, errors: 0, shown: 0 }, `400: ${as400}`);
    assertEquals(requests(), [`DELETE ${path("gone")}`]);
    assert(tickets.get(path("gone"))!.deletedAt! > Date.now() - MINUTE, "its delete recorded");
    // Done: not asked again.
    log.length = 0;
    assertEquals((await media.sweepUploads()).deleted, 0);
    assertEquals(requests(), []);
  }
});

Deno.test("a rejected file deleted before its upload URL was surely spent is deleted again only once it is, so its last delete meets the bound housekeeping waits for", async () => {
  reset();
  const SECOND = 1000;
  const spent = media.UPLOAD_URL_SPENT_S * SECOND;
  // Rejected and deleted at its first check, 10 minutes after its ticket, and uploaded again since. The ticket is now
  // 2 hours and 3 minutes old: past the URL's 2 hours, but not the 5 minutes more the URL may have been signed after
  // the ticket, so it may still store a file there.
  const early = ticket("image/png", 100, (media.SIGNED_UPLOAD_TTL_S + 180) * SECOND, { status: "rejected" });
  early.checked = early.deletedAt = early.created + 10 * MINUTE;
  tickets.set(path("early"), early);
  objects.set(path("early"), { type: "image/png", bytes: text("<html>") });
  // Rejected and deleted 2 hours and 2 minutes after its ticket (a first check that came late), and uploaded again in
  // the minutes the URL could still store a file. The ticket is now 2 hours and 20 minutes old: the URL is spent.
  const late = ticket("image/png", 100, (media.UPLOAD_URL_SPENT_S + 900) * SECOND, { status: "rejected" });
  late.checked = late.deletedAt = late.created + (media.SIGNED_UPLOAD_TTL_S + 120) * SECOND;
  tickets.set(path("late"), late);
  objects.set(path("late"), { type: "image/png", bytes: text("<html>") });

  assertEquals(await media.sweepUploads(), { checked: 0, verified: 0, rejected: 0, missing: 0, deleted: 1, errors: 0 });
  assertEquals(requests(), [`DELETE ${path("late")}`]);
  assertEquals([objects.has(path("late")), objects.has(path("early"))], [false, true]);
  assert(late.deletedAt! >= late.created + spent, "the late file's last delete is at or after the URL was spent");
  assertEquals(early.deletedAt, early.created + 10 * MINUTE, "the early file waits for its URL to be spent");
  // Five minutes on, the early file's URL is spent too: deleted again, at or after that bound.
  for (const key of ["created", "checked", "deletedAt"] as const) early[key] = early[key]! - 5 * MINUTE;
  log.length = 0;
  assertEquals((await media.sweepUploads()).deleted, 1);
  assertEquals(requests(), [`DELETE ${path("early")}`]);
  assert(early.deletedAt! >= early.created + spent, "the early file's last delete is at or after the URL was spent");
  // Both final, as the hourly housekeeping requires of a rejected ticket it deletes: neither is deleted again.
  log.length = 0;
  assertEquals((await media.sweepUploads()).deleted, 0);
  assertEquals(requests(), []);
});

Deno.test("a picture its owner gives up as their profile photo is marked rejected before its delete, refused from then on unread, and what is stored at its path again is deleted by the media job once its upload URL is spent", async () => {
  reset();
  const SECOND = 1000;
  const spent = media.UPLOAD_URL_SPENT_S * SECOND;
  const given = `uploads/${ME}/${crypto.randomUUID()}.png`;
  // Verified 25 minutes ago, its ticket 30 minutes old: its upload URL may still store a file for 1 hour 35 more.
  const t = ticket("image/png", 1000, 30 * MINUTE, { status: "verified", actual_bytes: PNG.length });
  t.checked = Date.now() - 25 * MINUTE;
  tickets.set(given, t);
  objects.set(given, { type: "image/png", bytes: PNG });
  assertEquals(await media.deleteOwnUpload(given, ME), true);
  assertEquals(log, [
    `lock upload:${given}`,
    `mark unless used [${given}]`,
    `DELETE ${given}`,
    `update lite.media_uploads set deleted_at = now() [${given}]`,
  ]);
  assertEquals([t.status, objects.has(given)], ["rejected", false]);
  assert(t.checked !== null && t.checked >= Date.now() - MINUTE && t.deletedAt !== null && t.deletedAt >= Date.now() - MINUTE);
  // A file stored at the path again through the URL still valid: refused without reading it, as every rejected one.
  objects.set(given, { type: "image/png", bytes: text("<html><p>not a picture</p></html>") });
  log.length = 0;
  assertEquals(await media.checkUpload(given), "rejected");
  assertEquals(log, []);
  // The media job leaves it while the URL may still store a file (another delete now could be followed by another
  // upload), then deletes it once the URL is spent, at or after that bound, and never again.
  assertEquals((await media.sweepUploads()).deleted, 0);
  assertEquals(objects.has(given), true);
  for (const key of ["created", "checked", "deletedAt"] as const) t[key] = t[key]! - spent;
  log.length = 0;
  assertEquals(await media.sweepUploads(), { checked: 0, verified: 0, rejected: 0, missing: 0, deleted: 1, errors: 0 });
  assertEquals(requests(), [`DELETE ${given}`]);
  assertEquals(objects.has(given), false);
  assert(t.deletedAt! >= t.created + spent, "its last delete is at or after the URL was spent");
  log.length = 0;
  assertEquals((await media.sweepUploads()).deleted, 0);
  assertEquals(requests(), []);

  // Storage refuses the delete: rejected all the same, deleted_at empty; the media job deletes it CHECK_AFTER_S on (and
  // once more after its URL is spent, as above).
  reset();
  const stuck = `uploads/${ME}/${crypto.randomUUID()}.jpg`;
  const s2 = ticket("image/jpeg", 1000, 30 * MINUTE, { status: "verified", actual_bytes: JPEG.length });
  tickets.set(stuck, s2);
  objects.set(stuck, { type: "image/jpeg", bytes: JPEG });
  downFor.add(stuck);
  assertEquals(await media.deleteOwnUpload(stuck, ME), false);
  assertEquals([s2.status, s2.deletedAt, objects.has(stuck)], ["rejected", null, true]);
  assertEquals(await media.checkUpload(stuck), "rejected");
  downFor.delete(stuck);
  assertEquals((await media.sweepUploads()).deleted, 0, "not before CHECK_AFTER_S");
  s2.checked = s2.checked! - media.CHECK_AFTER_S * SECOND - SECOND;
  assertEquals((await media.sweepUploads()).deleted, 1);
  assertEquals(objects.has(stuck), false);

  // One a launch of the owner's shows or names is neither marked nor deleted; another creator's launch doesn't keep it.
  reset();
  const shown = `uploads/${ME}/${crypto.randomUUID()}.png`;
  const url = `${STORAGE}/storage/v1/object/public/lite-media/${shown}`;
  tickets.set(shown, ticket("image/png", 1000, 30 * MINUTE, { status: "verified" }));
  objects.set(shown, { type: "image/png", bytes: PNG });
  launches.push({ token: "CLAUNCH", uri: url, creator: ME, listed: true, image_url: url });
  assertEquals(await media.deleteOwnUpload(shown, ME), false);
  assertEquals([tickets.get(shown)!.status, objects.has(shown)], ["verified", true]);
  launches[0].creator = "GOTHERCREATORXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX";
  assertEquals(await media.deleteOwnUpload(shown, ME), true);
  assertEquals([tickets.get(shown)!.status, objects.has(shown)], ["rejected", false]);
});

Deno.test("the media job never lets uploads Storage can't answer for hold the queue: each waits at the back, and a bad upload behind them is still deleted", async () => {
  reset();
  // A full batch of tickets Storage always fails for, newer than the bad upload (so ahead of it), then the bad upload.
  const failing = Array.from({ length: media.SWEEP_BATCH }, (_, i) => path(`failing-${i}`));
  for (const p of failing) {
    tickets.set(p, ticket("image/png", 1000, 20 * MINUTE));
    downFor.add(p);
  }
  tickets.set(path("bad"), ticket("image/png", 1000, HOUR));
  objects.set(path("bad"), { type: "image/png", bytes: PNG, size: 30_000_000 });
  assertEquals(await mediaJob(), { checked: 1, verified: 0, rejected: 1, missing: 0, deleted: 1, errors: media.SWEEP_BATCH, shown: 0 });
  assertEquals([tickets.get(path("bad"))!.status, objects.has(path("bad"))], ["rejected", false]);
  for (const p of failing) assertEquals([tickets.get(p)!.status, tickets.get(p)!.checked !== null], ["issued", true], p);
  // Ten minutes on they are due again, but behind an upload never checked: that one is asked first.
  for (const p of failing) tickets.get(p)!.checked = Date.now() - 11 * MINUTE;
  tickets.set(path("bad2"), ticket("image/png", 1000, 2 * HOUR));
  objects.set(path("bad2"), { type: "image/png", bytes: text("<!DOCTYPE html>") });
  log.length = 0;
  assertEquals(await mediaJob(), { checked: 1, verified: 0, rejected: 1, missing: 0, deleted: 1, errors: media.SWEEP_BATCH, shown: 0 });
  assertEquals(requests()[0], `GET ${path("bad2")} bytes=0-63`);
  assertEquals(objects.has(path("bad2")), false);
});

Deno.test("the media job goes on past an upload Storage can't answer for, and starts nothing after its deadline", async () => {
  reset();
  tickets.set(path("down"), ticket("image/png", PNG.length, 30 * MINUTE));
  objects.set(path("down"), { type: "image/png", bytes: PNG });
  tickets.set(path("up"), ticket("image/png", PNG.length, 20 * MINUTE));
  objects.set(path("up"), { type: "image/png", bytes: PNG });
  tickets.set(path("gone"), ticket("image/png", 100, 40 * MINUTE, { status: "rejected", checked: Date.now() - 30 * MINUTE }));
  downFor.add(path("down"));
  downFor.add(path("gone"));
  assertEquals(await media.sweepUploads(), { checked: 1, verified: 1, rejected: 0, missing: 0, deleted: 0, errors: 2 });
  assertEquals([tickets.get(path("down"))!.status, tickets.get(path("gone"))!.deletedAt], ["issued", null]);
  // Both wait 10 minutes at the back of their queue.
  for (const p of [path("down"), path("gone")]) assert(tickets.get(p)!.checked! > Date.now() - MINUTE, `${p} put back`);
  // Past the deadline: nothing is asked.
  downFor.clear();
  for (const p of [path("down"), path("gone")]) tickets.get(p)!.checked = Date.now() - 11 * MINUTE;
  log.length = 0;
  assertEquals(await media.sweepUploads(Date.now() - 1), { checked: 0, verified: 0, rejected: 0, missing: 0, deleted: 0, errors: 0 });
  assertEquals(requests(), []);
});

Deno.test("the media job is skipped until migration 18 is applied, and where no storage can be checked", async () => {
  reset();
  tickets.set(path("due"), ticket("image/png", 100, HOUR));
  migrated = false;
  assertEquals(await mediaJob(), { skipped: "migration 18 isn't applied" });
  migrated = true;
  Deno.env.delete("SUPABASE_SERVICE_ROLE_KEY");
  try {
    assertEquals(await mediaJob(), { skipped: "no media storage" });
  } finally {
    Deno.env.set("SUPABASE_SERVICE_ROLE_KEY", "service-role-for-unit-tests");
  }
  assertEquals(requests(), []);
  assertEquals(tickets.get(path("due"))!.status, "issued");
});

// ------------------------------------------------------------------------------------------------ tickets

Deno.test("a ticket is reserved under the user's open tickets, their daily budget and the bucket's; each refusal is 429 upload_budget with its reason, before any URL is signed and with nothing written", async () => {
  reset();
  const t = await media.signedUpload(ME, "image/png", 10);
  assert(new RegExp(`^uploads/${ME}/[0-9a-f-]{36}\\.png$`).test(t.path), t.path);
  assertEquals(t.publicUrl, `${STORAGE}/storage/v1/object/public/lite-media/${t.path}`);
  assertEquals(reserves.length, 1);
  assertEquals(
    reserves[0].q,
    "select lite.reserve_media_upload(?, ?, ?, ?::bigint, ?::int, ?::int, ?::int, ?::bigint, ?::int, ?::bigint) as refusal",
  );
  // The open tickets (5, over the time the URL may still store a file), the user's day (50 and 200 MB), the bucket's.
  assertEquals(
    reserves[0].p,
    [ME, t.path, "image/png", 10, 10, 7500, 50, 209_715_200, env.mediaUploadsPerDay, env.mediaBytesPerDay.toString()],
  );
  assertEquals(
    [media.UPLOADS_OPEN, media.UPLOAD_URL_SPENT_S, media.UPLOADS_PER_DAY, media.UPLOAD_BYTES_PER_DAY],
    [10, 7500, 50, 209_715_200],
  );
  assertEquals([env.mediaUploadsPerDay, env.mediaBytesPerDay], [1000, 2_147_483_648n]);
  assertEquals(requests(), [`SIGN ${t.path}`]);
  // Refused for each reason: 429 upload_budget (the phone's own text), the reason in detail, the server's message for
  // it, no URL signed and nothing written (the ticket was never recorded, so there is nothing to give back).
  const messages: [string, string][] = [
    [
      "open",
      "Uploads you've already started need a few minutes to clear, or their links must expire, before another can start. Try again later.",
    ],
    ["address", "You've uploaded a lot today. Try again tomorrow."],
    ["bucket", "DyorHQ's uploads are full for today. Try again tomorrow."],
  ];
  for (const [reason, message] of messages) {
    reset();
    reserveRefusal = reason;
    const e = await assertRejects(() => media.signedUpload(ME, "image/png", 10), ApiError);
    assertEquals([e.status, e.code, e.message, e.detail], [429, "upload_budget", message, { reason }], reason);
    assertEquals([reserves.length, tickets.size, log], [1, 0, []], reason);
  }
  // A video gets no ticket while Moments are off: refused before the budget is asked.
  reset();
  for (const type of ["video/mp4", "video/quicktime"]) {
    const v = await assertRejects(() => media.signedUpload(ME, type, 10), ApiError);
    assertEquals([v.status, v.code], [400, "bad_media"], type);
  }
  assertEquals([reserves.length, requests().length], [0, 0]);
});

Deno.test("signing an upload URL has a time limit of 5 s, far within the 5 minutes an upload URL's window adds after its ticket, and a signing that is refused, cut off at that limit or answers no URL hands nothing out: 502 storage_error and the ticket given back", async () => {
  // The limit, against the margin UPLOAD_URL_SPENT_S keeps past a URL's own lifetime for the time between a ticket and
  // its URL: a tenth of it at most.
  assertEquals(media.STORAGE_TIMEOUT_MS, 5_000);
  assert(media.STORAGE_TIMEOUT_MS * 10 <= (media.UPLOAD_URL_SPENT_S - media.SIGNED_UPLOAD_TTL_S) * 1000, `${media.STORAGE_TIMEOUT_MS} ms`);
  const realFetch = globalThis.fetch;
  const realTimeout = AbortSignal.timeout;
  /** Cut off when its signal says the time is up, with the signal's own reason, as fetch is. Without one it answers
   *  nothing for 2 s, then fails as no connection does and records that it was never cut off (neverCutOff), which fails
   *  the test: signedUpload turns any failure into 502 storage_error, so the answer alone can't tell. */
  let neverCutOff = false;
  const cutOff = (signal: AbortSignal | null | undefined) =>
    new Promise<Response>((_, reject) => {
      const guard = setTimeout(() => (neverCutOff = true, reject(new TypeError("connection refused"))), 2_000);
      signal?.addEventListener("abort", () => (clearTimeout(guard), reject(signal.reason)), { once: true });
    });
  const answers: [string, (signal: AbortSignal | null | undefined) => Promise<Response>][] = [
    ["a refusal", () => Promise.resolve(new Response("unavailable", { status: 500 }))],
    ["no connection", () => Promise.reject(new TypeError("connection refused"))],
    ["the time limit reached", cutOff],
    ["an answer without a URL", () => Promise.resolve(Response.json({}))],
    ["an answer that isn't JSON", () => Promise.resolve(new Response("<html>", { status: 200 }))],
  ];
  for (const [what, answer] of answers) {
    reset();
    const signed: boolean[] = [];
    // Each signal the signing asks for records its time limit, and is cut off 10 ms on, so the test needn't wait 5 s.
    const limits: number[] = [];
    AbortSignal.timeout = (ms: number) => (limits.push(ms), realTimeout.call(AbortSignal, 10));
    globalThis.fetch = ((_input: string | URL | Request, init?: RequestInit) => {
      signed.push(init?.signal instanceof AbortSignal && !init.signal.aborted);
      return answer(init?.signal);
    }) as typeof fetch;
    try {
      const e = await assertRejects(() => media.signedUpload(ME, "image/png", 10), ApiError, undefined, what);
      assertEquals([e.status, e.code], [502, "storage_error"], what);
    } finally {
      globalThis.fetch = realFetch;
      AbortSignal.timeout = realTimeout;
    }
    assertEquals(signed, [true], `${what}: one signing, with a time limit`);
    assertEquals(limits, [media.STORAGE_TIMEOUT_MS], `${what}: the signing's time limit`);
    assert(!neverCutOff, `${what}: the signing was cut off by its own time limit`);
    assertEquals([reserves.length, tickets.size], [1, 0], `${what}: the ticket was recorded, then given back`);
    assertEquals(log, [`delete ticket [${reserves[0].p[1]}]`], what);
  }
});

// ------------------------------------------------------------------------------------------------ the bucket's settings

Deno.test("the bucket takes only the types tickets are issued for and JSON, never SVG or HTML, at most limits.uploadBytes", async () => {
  const root = new URL("../../supabase/", import.meta.url);
  const read = (name: string) => Deno.readTextFile(new URL(name, root));
  // Today's settings (config.toml, and migration 18, which applies them again): the types tickets are issued for, and
  // the JSON the API writes. Migration 03 is history: what it set may be wider, but only types the API knows.
  const ticketed = Object.entries(media.UPLOAD_TYPES).filter(([, t]) => media.TICKET_KINDS.has(t.kind)).map(([type]) => type);
  const want = [...ticketed, "application/json"].sort();
  const known = new Set([...Object.keys(media.UPLOAD_TYPES), "application/json"]);
  const lists = (source: string) => [...source.matchAll(/allowed_mime_types\s*=\s*(?:array)?\[([^\]]*)\]/g), ...source.matchAll(/array\[('image[^\]]*)\]/g)];
  const toml = await read("config.toml");
  const bucket = /\[storage\.buckets\.lite-media\]([\s\S]*?)(?:\n\[|$)/.exec(toml)?.[1] ?? "";
  const sources: [string, string][] = [
    ["config.toml", bucket],
    ["migration 03", await read("migrations/20261011000003_lite_storage.sql")],
    ["migration 18", await read("migrations/20261121000018_lite_media_verify.sql")],
  ];
  for (const [name, source] of sources) {
    const found = lists(source).map((m) => [...m[1].matchAll(/['"]([^'"]+)['"]/g)].map((x) => x[1]).sort());
    assert(found.length > 0, `${name} sets the bucket's types`);
    for (const types of found) {
      if (name === "migration 03") assert(types.every((t) => known.has(t)) && want.every((t) => types.includes(t)), `${name}: ${types}`);
      else assertEquals(types, want, name);
      assert(!types.some((t) => /svg|html|xml|javascript/.test(t)), `${name}: ${types}`);
    }
  }
  assertEquals(/file_size_limit\s*=\s*"25MiB"/.test(bucket), true, "config.toml: 25 MiB");
  assertEquals(TESTNET.limits.uploadBytes, 25 * 1024 * 1024);
  for (const [name, source] of sources.slice(1)) {
    const limits = [...source.matchAll(/(?:file_size_limit\s*=\s*|true,\s*)([0-9]{6,})/g)].map((m) => Number(m[1]));
    assert(limits.length > 0, `${name} sets the bucket's size limit`);
    for (const limit of limits) assertEquals(limit, TESTNET.limits.uploadBytes, name);
  }
});
