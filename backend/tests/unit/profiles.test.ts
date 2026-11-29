// Public profiles through the API (lite/routes/profile.ts and moderation.ts; _shared/profiles.ts; docs/API-lite.md §18):
// - the session's own profile: 401 without a session; GET answers the caller's own row only; POST leaves a field left
//   out as it is and clears one sent as null; a handle refused by its own checks (format, reserved, blocked), taken by
//   or reading like another account's (or refused by the unique index when another took it in between), or held for
//   another account is refused with nothing written; a handle given up is held 14 days for its owner, who may take it
//   back, and is then the owner's only hold (its earlier holds deleted, never another account's); one change a day (a set, a change, a clear or a deletion with the profile each starting the day; the first
//   handle an account ever sets is never held back), 429 handle_cooldown with detail.retryAt;
// - the photo: the user's own upload, a JPEG, PNG or WebP on our storage (400 bad_image, state format, otherwise),
//   stored only once its check answers ok (pending, missing, rejected and legacy refused with their state; Storage
//   down, 502); the same photo again is no check while it is still the profile's own under the row's lock, and is
//   checked as a new photo once another request replaced it (one whose ticket is gone refused, legacy); a photo
//   replaced, cleared or deleted has its upload marked rejected,
//   under the upload's lock, and is then removed from Storage after the write, unless the profile or a launch of the
//   user's still uses it, and a removal that fails fails nothing; set again, as a photo or as a launch's picture, it is
//   refused whatever is stored at its path later; a photo marked so between a request's check and its write is refused
//   by that write, and a write that comes first keeps it from the mark; a rejected upload is taken off its uploader's
//   profile photo;
// - public reads: at most 50 distinct valid G… addresses; hidden profiles left out (but the owner's own), and with a
//   token the accounts the caller blocked; the public answer cached 15 s, the signed-in one never; counted against a
//   ceiling over every caller, and without a token 60 a minute per IP group; the availability check names the reasons, counts the caller's own handle and holds as
//   available with a valid token, and is limited per IP group;
// - reports (reason, note, never oneself, 20 a UTC day, one per account and reason in 24 hours) and blocks (add, list,
//   unblock, never oneself, 1,000 at most);
// - DELETE /v1/profile: the profile, the reports and blocks it made and the account's expired holds, in one
//   transaction, then its photo; others' rows stay; its handle is held 14 days for it, so nobody takes it at once and
//   the account sets no new one within the day; a hidden profile's row is emptied, not deleted, so it stays hidden when
//   saved again;
// - DyorHQ's take-downs as API-lite §18 writes them: a handle taken off with a hold for no account stays refused (held)
//   to its former owner, and a photo whose upload is marked rejected is refused when sent again;
// - the rate classes, counted through the guard: profile writes and reports refused when the counter can't answer,
//   blocks not.
//
// The database is a stand-in holding the four tables (and upload tickets) in memory, answering the statements
// profiles.ts and media.ts send as Postgres would; transactions are undone when they fail. Storage is a stand-in too.
// The same statements run on Postgres in backend/tests/sql/profiles_test.sql, which the last test here keeps in step
// with the stand-in's: a statement changed on one side fails the other.
import { Keypair, StrKey } from "@stellar/stellar-sdk";
import { assert, assertEquals } from "jsr:@std/assert@1";
import { fakeSql, OTHER, RateCounts, type Row, setTestEnv, USER, userToken } from "../fixtures/routes/harness.ts";
import { PNG, storageObject, type StoredObject, TICKET } from "../fixtures/storage.ts";

setTestEnv();
const STORAGE = "https://example.supabase.co";
Deno.env.set("SUPABASE_URL", STORAGE);
Deno.env.set("SUPABASE_SERVICE_ROLE_KEY", "service-role-for-unit-tests");
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { handle } = await import("../../supabase/functions/lite/index.ts");
const { forgetLocalCounts } = await import("../../supabase/functions/_shared/ratelimit.ts");
const { signJwt } = await import("../../supabase/functions/_shared/auth.ts");
const { rot13 } = await import("../../supabase/functions/_shared/handles.ts");
const media = await import("../../supabase/functions/_shared/media.ts");
const meta = await import("../../supabase/functions/_shared/launch_metadata.ts");
const { ApiError } = await import("../../supabase/functions/_shared/http.ts");

const ME = USER.publicKey();
const THEM = OTHER.publicKey();
const THIRD = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(5) as any).publicKey();
const BASE = `${STORAGE}/storage/v1/object/public/lite-media/`;
const DAY = 24 * 60 * 60 * 1000;
const tokenFor = (address: string) => signJwt({ sub: address, net: "testnet", aud: "dyorhq-lite", iss: "dyorhq-lite", exp: 4_102_444_800, iat: 1_760_400_000 });
const MY_TOKEN = await userToken();
const THEIR_TOKEN = await tokenFor(THEM);
const THIRD_TOKEN = await tokenFor(THIRD);
/** Accounts with no profile of their own, to be reported. */
const someone = (i: number) => Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(100 + i) as any).publicKey();

// ------------------------------------------------------------------------------------------------ the database

interface Profile {
  address: string;
  handle: string | null;
  handle_fold: string | null;
  avatar_path: string | null;
  hidden: boolean;
  handle_changed_at: Date | null;
}
interface Ticket {
  content_type: string;
  bytes: number;
  status: string;
  created: number;
  checked?: number | null;
  deletedAt?: number | null;
}

let profiles = new Map<string, Profile>();
let holds = new Map<string, { address: string; until: number }>();
let reports: { reporter: string; reported: string; reason: string; note: string | null; created: number }[] = [];
let blocks: { blocker: string; blocked: string; created: number }[] = [];
let tickets = new Map<string, Ticket>();
/** Launch rows that use an upload: metadata images by address, and launches' images and URIs by creator. */
let metadataImages: { address: string; image: string }[] = [];
let launchUses: { creator: string; image_url: string | null; uri: string }[] = [];
/** Every statement's kind, in order (writes and locks), and the profile rows read by address. */
let log: string[] = [];
/** The handle check answers "nobody" once, as if another account took the fold between the check and the write. */
let conflictBlind = false;
/** The table doesn't exist yet (migration 22 not applied): statements on lite.profiles fail with 42P01. */
let profilesMissing = false;
/** The next statement whose kind is named here fails, as a dropped connection would. */
let failOn: string | null = null;
/** Runs once when the lock with this key is taken, standing for another request that commits just before it. */
let onLock: { key: string; run: () => void } | null = null;

const ROW = "select address, handle, handle_fold, avatar_path, hidden, handle_changed_at from lite.profiles where address = ?";
const GIVEN_UP = "select max(until) - make_interval(days => ?) as given_up from lite.handle_holds where address = ? and until > now()";
const LOCK = "select pg_advisory_xact_lock(hashtextextended(?, 0))";
const CONFLICT =
  "select exists (select 1 from lite.profiles where handle_fold = ? and address is distinct from ?::text) as taken, exists (select 1 from lite.handle_holds where fold = ? and address is distinct from ?::text and until > now()) as held";
const HOLD_TAKEN_BACK = "delete from lite.handle_holds where fold = ? and (address = ? or until <= now())";
const HOLD =
  "insert into lite.handle_holds (fold, address, until) values (?, ?, now() + make_interval(days => ?)) on conflict (fold) do update set address = excluded.address, until = excluded.until";
const OTHER_HOLDS = "delete from lite.handle_holds where address = ? and fold <> ?";
const UPSERT =
  "insert into lite.profiles as p (address, handle, handle_fold, avatar_path, handle_changed_at) values (?, ?, ?, ?, case when ?::boolean then now() end) on conflict (address) do update set handle = excluded.handle, handle_fold = excluded.handle_fold, avatar_path = excluded.avatar_path, handle_changed_at = case when ?::boolean then now() else p.handle_changed_at end, updated_at = now() returning address, handle, handle_fold, avatar_path, hidden, handle_changed_at";
const PUBLIC_SIGNED_IN =
  "select p.address, p.handle, p.avatar_path from lite.profiles p where p.address = any(?::text[]) and (not p.hidden or p.address = ?) and (p.handle is not null or p.avatar_path is not null) and not exists (select 1 from lite.blocks b where b.blocker = ? and b.blocked = p.address)";
const PUBLIC =
  "select address, handle, avatar_path from lite.profiles where address = any(?::text[]) and not hidden and (handle is not null or avatar_path is not null)";
const MARK_UNUSED =
  "with in_use as ( select exists (select 1 from lite.profiles where address = ? and avatar_path = ?) or exists (select 1 from lite.launch_metadata where address = ? and image = ?) or exists (select 1 from lite.launches where creator = ? and (image_url = ? or uri = ?)) as used), marked as ( update lite.media_uploads set status = 'rejected', checked_at = now(), deleted_at = null where path = ? and not (select used from in_use) returning path) select used from in_use";
const UPLOAD_STATUS = "select status from lite.media_uploads where path = ?";
const REPORT_REPEAT =
  "select exists (select 1 from lite.profile_reports where reporter = ? and created_at > now() - make_interval(hours => ?) and reported = ? and reason = ?) as made";
const REPORT =
  "insert into lite.profile_reports (reporter, reported, reason, note) select ?, ?, ?, ? where (select count(*) from lite.profile_reports where reporter = ? and created_at >= date_trunc('day', now(), 'UTC')) < ? returning id";
const BLOCKS = "select blocked from lite.blocks where blocker = ? order by created_at desc, blocked limit ?";
const BLOCK_COUNT = "select count(*)::int as n, coalesce(bool_or(blocked = ?), false) as already from lite.blocks where blocker = ?";
const BLOCK = "insert into lite.blocks (blocker, blocked) values (?, ?) on conflict do nothing";
const UNBLOCK = "delete from lite.blocks where blocker = ? and blocked = ?";
const CLEAR_PHOTO = "update lite.profiles set avatar_path = null, updated_at = now() where address = ? and avatar_path = ?";
const DELETE_READ = "select handle_fold, avatar_path, hidden from lite.profiles where address = ? for update";
const EMPTY_HIDDEN =
  "update lite.profiles set handle = null, handle_fold = null, avatar_path = null, handle_changed_at = case when handle is null then handle_changed_at else now() end, updated_at = now() where address = ?";
const DELETE_ROW = "delete from lite.profiles where address = ?";
const DELETE_EXPIRED_HOLDS = "delete from lite.handle_holds where address = ? and until <= now()";
const DELETE_REPORTS = "delete from lite.profile_reports where reporter = ?";
const DELETE_BLOCKS = "delete from lite.blocks where blocker = ?";
/** Every statement profiles.ts sends, and media.ts's three about profiles (the mark of a photo given up, a ticket's
 *  state read under its upload's lock, the rejected photo cleared): profiles_test.sql runs each on Postgres. */
const STATEMENTS = {
  ROW, GIVEN_UP, LOCK, CONFLICT, HOLD_TAKEN_BACK, HOLD, OTHER_HOLDS, UPSERT, PUBLIC_SIGNED_IN, PUBLIC, MARK_UNUSED,
  UPLOAD_STATUS, REPORT_REPEAT, REPORT, BLOCKS, BLOCK_COUNT, BLOCK, UNBLOCK, CLEAR_PHOTO, DELETE_READ, EMPTY_HIDDEN,
  DELETE_ROW, DELETE_EXPIRED_HOLDS, DELETE_REPORTS, DELETE_BLOCKS,
};

const startOfUtcDay = (t: number) => Math.floor(t / DAY) * DAY;

let clock = 0;
const tick = () => Date.now() + ++clock;

function fail(kind: string): void {
  if (failOn !== kind) return;
  failOn = null;
  throw Object.assign(new Error("connection terminated unexpectedly"), { code: "08006" });
}

function answer(q: string, p: unknown[]): Row[] {
  if (q === "select 1 from lite.testers where address = ? and revoked_at is null") return [{ "?column?": 1 }];
  if (profilesMissing && q.includes("lite.profiles")) throw Object.assign(new Error('relation "lite.profiles" does not exist'), { code: "42P01" });
  if (q === LOCK) {
    log.push(`lock ${p[0]}`);
    const pending = onLock;
    if (pending !== null && pending.key === p[0]) {
      const { run } = pending;
      onLock = null;
      run();
    }
    return [{}];
  }
  if (q === ROW) {
    log.push(`read ${p[0]}`);
    const row = profiles.get(String(p[0]));
    return row ? [{ ...row }] : [];
  }
  if (q === GIVEN_UP) {
    const live = [...holds.values()].filter((h) => h.address === p[1] && h.until > Date.now()).map((h) => h.until);
    return [{ given_up: live.length === 0 ? null : new Date(Math.max(...live) - Number(p[0]) * DAY) }];
  }
  if (q === CONFLICT) {
    const [fold, me] = [String(p[0]), p[1] as string | null];
    if (conflictBlind) {
      conflictBlind = false;
      return [{ taken: false, held: false }];
    }
    const taken = [...profiles.values()].some((r) => r.handle_fold === fold && r.address !== me);
    const hold = holds.get(fold);
    return [{ taken, held: hold !== undefined && hold.address !== me && hold.until > Date.now() }];
  }
  if (q === HOLD_TAKEN_BACK) {
    log.push(`take back ${p[0]}`);
    const hold = holds.get(String(p[0]));
    if (hold && (hold.address === p[1] || hold.until <= Date.now())) holds.delete(String(p[0]));
    return [];
  }
  if (q === HOLD) {
    log.push(`hold ${p[0]} ${p[2]} days`);
    holds.set(String(p[0]), { address: String(p[1]), until: Date.now() + Number(p[2]) * DAY });
    return [];
  }
  if (q === OTHER_HOLDS) {
    log.push(`delete other holds but ${p[1]}`);
    for (const [fold, h] of holds) if (h.address === p[0] && fold !== p[1]) holds.delete(fold);
    return [];
  }
  if (q === UPSERT) {
    fail("upsert");
    const [address, handle, fold, photo, changed] = p as [string, string | null, string | null, string | null, boolean];
    log.push(`write ${address} ${handle} ${photo}`);
    if (fold !== null && [...profiles.values()].some((r) => r.handle_fold === fold && r.address !== address)) {
      throw Object.assign(new Error('duplicate key value violates unique constraint "profiles_handle_fold"'), { code: "23505", constraint_name: "profiles_handle_fold" });
    }
    // The migration's check: a photo only in the row's own folder.
    if (photo !== null && !photo.startsWith(`uploads/${address}/`)) throw Object.assign(new Error("check violation"), { code: "23514" });
    const before = profiles.get(address);
    const row: Profile = {
      address,
      handle,
      handle_fold: fold,
      avatar_path: photo,
      hidden: before?.hidden ?? false,
      handle_changed_at: changed ? new Date(tick()) : before?.handle_changed_at ?? null,
    };
    profiles.set(address, row);
    return [{ ...row }];
  }
  // The public reads (PUBLIC_SIGNED_IN, PUBLIC), each of their conditions applied only when the statement holds it,
  // so a statement that drops one is answered without it.
  if (/^select (p\.)?address, (p\.)?handle, (p\.)?avatar_path from lite\.profiles (p )?where (p\.)?address = any\(\?::text\[\]\)/.test(q)) {
    const addresses = p[0] as string[];
    const viewer = p.length > 1 ? String(p[1]) : null;
    log.push(`public ${addresses.length}${q === PUBLIC || q === PUBLIC_SIGNED_IN ? "" : " (another statement)"}`);
    const hidesHidden = /not (p\.)?hidden/.test(q);
    const ownHiddenShown = q.includes("or p.address = ?");
    const showsSomething = q.includes("handle is not null or");
    const leavesBlocked = q.includes("from lite.blocks b where b.blocker = ?");
    return [...profiles.values()]
      .filter((r) => addresses.includes(r.address))
      .filter((r) => !hidesHidden || !r.hidden || (ownHiddenShown && r.address === viewer))
      .filter((r) => !showsSomething || r.handle !== null || r.avatar_path !== null)
      .filter((r) => !leavesBlocked || !blocks.some((b) => b.blocker === viewer && b.blocked === r.address))
      .reverse()
      .map((r) => ({ address: r.address, handle: r.handle, avatar_path: r.avatar_path }));
  }
  if (q === MARK_UNUSED) {
    // One statement: whether the user's profile or a launch of theirs uses the upload, and, when nothing does, its
    // ticket marked rejected (whatever its state), checked now, its delete owed.
    const [user, path, , url] = p as string[];
    const used = profiles.get(user)?.avatar_path === path || metadataImages.some((m) => m.address === user && m.image === url) ||
      launchUses.some((l) => l.creator === user && (l.image_url === url || l.uri === url));
    const t = tickets.get(String(p[7]));
    if (!used && t) {
      Object.assign(t, { status: "rejected", checked: Date.now(), deletedAt: null });
      log.push(`mark rejected ${p[7]}`);
    }
    return [{ used }];
  }
  if (q === UPLOAD_STATUS) {
    log.push(`status ${p[0]}`);
    const t = tickets.get(String(p[0]));
    return t ? [{ status: t.status }] : [];
  }
  if (q === DELETE_READ) {
    log.push(`read for update ${p[0]}`);
    const row = profiles.get(String(p[0]));
    return row ? [{ handle_fold: row.handle_fold, avatar_path: row.avatar_path, hidden: row.hidden }] : [];
  }
  if (q === EMPTY_HIDDEN) {
    log.push("empty profile");
    const row = profiles.get(String(p[0]));
    if (row) Object.assign(row, { handle: null, handle_fold: null, avatar_path: null, handle_changed_at: row.handle === null ? row.handle_changed_at : new Date(tick()) });
    return [];
  }
  if (q === DELETE_ROW) {
    log.push("delete profile");
    profiles.delete(String(p[0]));
    return [];
  }
  if (q === DELETE_EXPIRED_HOLDS) {
    fail("delete expired holds");
    log.push("delete expired holds");
    for (const [fold, h] of holds) if (h.address === p[0] && h.until <= Date.now()) holds.delete(fold);
    return [];
  }
  if (q === DELETE_REPORTS) {
    fail("delete reports");
    log.push("delete reports");
    reports = reports.filter((r) => r.reporter !== p[0]);
    return [];
  }
  if (q === DELETE_BLOCKS) {
    fail("delete blocks");
    log.push("delete blocks");
    blocks = blocks.filter((b) => b.blocker !== p[0]);
    return [];
  }
  if (q === REPORT_REPEAT) {
    const [reporter, hours, reported, reason] = p as [string, number, string, string];
    const made = reports.some((r) => r.reporter === reporter && r.created > Date.now() - Number(hours) * 60 * 60 * 1000 && r.reported === reported && r.reason === reason);
    return [{ made }];
  }
  if (q === REPORT) {
    const [reporter, reported, reason, note, , perDay] = p as [string, string, string, string | null, string, number];
    const today = reports.filter((r) => r.reporter === reporter && r.created >= startOfUtcDay(Date.now())).length;
    if (today >= perDay) return [];
    reports.push({ reporter, reported, reason, note, created: Date.now() });
    log.push(`report ${reported} ${reason}`);
    return [{ id: crypto.randomUUID() }];
  }
  if (q.startsWith("select blocked from lite.blocks where blocker = ? order by created_at")) {
    const latestFirst = q.startsWith(BLOCKS.slice(0, BLOCKS.indexOf(" desc") + 5));
    return blocks.filter((b) => b.blocker === p[0]).sort((a, b) => (latestFirst ? b.created - a.created : a.created - b.created) || (a.blocked < b.blocked ? -1 : 1))
      .slice(0, Number(p[p.length - 1])).map((b) => ({ blocked: b.blocked }));
  }
  if (q === BLOCK_COUNT) {
    const mine = blocks.filter((b) => b.blocker === p[1]);
    return [{ n: mine.length, already: mine.some((b) => b.blocked === p[0]) }];
  }
  if (q === BLOCK) {
    log.push(`block ${p[1]}`);
    if (!blocks.some((b) => b.blocker === p[0] && b.blocked === p[1])) blocks.push({ blocker: String(p[0]), blocked: String(p[1]), created: tick() });
    return [];
  }
  if (q === UNBLOCK) {
    log.push(`unblock ${p[1]}`);
    blocks = blocks.filter((b) => !(b.blocker === p[0] && b.blocked === p[1]));
    return [];
  }
  // Upload tickets, as media.ts reads and settles them.
  if (q === TICKET) {
    log.push(`ticket ${p[1]}`);
    const t = tickets.get(String(p[1]));
    return t ? [{ content_type: t.content_type, bytes: String(t.bytes), status: t.status, expired: t.created < Date.now() - Number(p[0]) * 1000 }] : [];
  }
  if (q.startsWith("update lite.media_uploads set ")) {
    const t = tickets.get(String(p[p.length - 1]));
    if (t && (!q.endsWith("and status = 'issued'") || t.status === "issued")) {
      t.status = /set status = '([a-z]+)'/.exec(q)?.[1] ?? t.status;
      if (q.includes("deleted_at = now()")) {
        t.deletedAt = Date.now();
        log.push(`ticket deleted ${p[p.length - 1]}`);
      }
    }
    return [];
  }
  if (q.startsWith("update lite.launch_metadata set image = null") || q.startsWith("update lite.launches set image_url = ")) return [];
  if (q === CLEAR_PHOTO) {
    log.push(`clear photo ${p[0]}`);
    const row = profiles.get(String(p[0]));
    if (row && row.avatar_path === p[1]) row.avatar_path = null;
    return [];
  }
  throw new Error(`unexpected query: ${q}`);
}

const rates = new RateCounts();
const database = fakeSql(answer, { rates });
// A transaction, as Postgres runs one: what it wrote is undone when it fails.
(database as unknown as { begin: (fn: (tx: unknown) => Promise<unknown>) => Promise<unknown> }).begin = async (fn) => {
  const saved = {
    profiles: new Map([...profiles].map(([k, v]) => [k, { ...v }])),
    holds: new Map([...holds].map(([k, v]) => [k, { ...v }])),
    reports: reports.map((r) => ({ ...r })),
    blocks: blocks.map((b) => ({ ...b })),
  };
  log.push("begin");
  try {
    const out = await fn(database);
    log.push("commit");
    return out;
  } catch (err) {
    ({ profiles, holds, reports, blocks } = saved);
    log.push("rollback");
    throw err;
  }
};
replaceSql(database);

// ------------------------------------------------------------------------------------------------ Storage

/** What Storage holds, by path; the paths deleted, in order; whether it answers 500 to everything, or to deletes. */
const objects = new Map<string, StoredObject>();
let deleted: string[] = [];
let storageDown = false;
let deletesFail = false;

globalThis.fetch = ((input: string | URL | Request, init?: RequestInit) => {
  const req = input instanceof Request ? input : new Request(String(input), init);
  const url = new URL(req.url);
  const prefix = "/storage/v1/object/lite-media/";
  if (url.origin !== STORAGE || !url.pathname.startsWith(prefix)) return Promise.resolve(new Response("offline", { status: 503 }));
  const path = url.pathname.slice(prefix.length);
  if (storageDown || (deletesFail && req.method === "DELETE")) return Promise.resolve(new Response("unavailable", { status: 500 }));
  if (req.method === "DELETE") {
    log.push(`storage delete ${path}`);
    deleted.push(path);
    objects.delete(path);
    return Promise.resolve(Response.json({ message: "Successfully deleted" }));
  }
  return Promise.resolve(storageObject(objects.get(path), req.headers.get("range")));
}) as typeof fetch;

// ------------------------------------------------------------------------------------------------ helpers

function reset(): void {
  profiles = new Map();
  holds = new Map();
  reports = [];
  blocks = [];
  tickets = new Map();
  metadataImages = [];
  launchUses = [];
  log = [];
  deleted = [];
  objects.clear();
  conflictBlind = false;
  profilesMissing = false;
  failOn = null;
  onLock = null;
  storageDown = false;
  deletesFail = false;
  rates.hits.clear();
  rates.calls.length = 0;
  rates.refusals.length = 0;
  rates.down = false;
  forgetLocalCounts();
}

/** A verified upload of `owner`'s: its path, and its public URL (what the phone sends as avatarUrl). */
function photo(owner = ME, ext = "jpg", status = "verified"): { path: string; url: string } {
  const path = `uploads/${owner}/${crypto.randomUUID()}.${ext}`;
  tickets.set(path, { content_type: ext === "png" ? "image/png" : ext === "webp" ? "image/webp" : "image/jpeg", bytes: 1000, status, created: Date.now() - 20 * 60_000 });
  return { path, url: `${BASE}${path}` };
}

/** Time passing, as the database sees it: every handle change and every hold `ms` earlier. */
function age(ms: number): void {
  for (const row of profiles.values()) if (row.handle_changed_at) row.handle_changed_at = new Date(row.handle_changed_at.getTime() - ms);
  for (const h of holds.values()) h.until -= ms;
}

/** A profile row as the database would hold it. */
function seed(address: string, row: Partial<Profile> = {}): Profile {
  const p: Profile = { address, handle: null, handle_fold: null, avatar_path: null, hidden: false, handle_changed_at: null, ...row };
  profiles.set(address, p);
  return p;
}

interface Answer {
  status: number;
  cache: string | null;
  body: any;
}

async function call(method: string, path: string, opts: { token?: string | null; body?: unknown; ip?: string } = {}): Promise<Answer> {
  const headers: Record<string, string> = { "x-forwarded-for": opts.ip ?? "198.51.100.7" };
  if (opts.token) headers.authorization = `Bearer ${opts.token}`;
  const body = opts.body === undefined ? undefined : typeof opts.body === "string" ? opts.body : JSON.stringify(opts.body);
  const error = console.error;
  const warn = console.warn;
  console.error = () => {};
  console.warn = () => {};
  try {
    const res = await handle(new Request(`http://127.0.0.1/functions/v1/lite${path}`, { method, headers, body }));
    const text = await res.text();
    return { status: res.status, cache: res.headers.get("cache-control"), body: text ? JSON.parse(text) : null };
  } finally {
    console.error = error;
    console.warn = warn;
  }
}

const save = (body: unknown, token = MY_TOKEN) => call("POST", "/v1/profile", { token, body });
const errorOf = (a: Answer) => [a.status, a.body?.error?.code, a.body?.error?.detail ?? null];
const writes = () => log.filter((l) => l.startsWith("write "));

// ------------------------------------------------------------------------------------------------ the own profile

Deno.test("every profile route but the two public reads answers 401 without a session; the public batch and the availability check answer without one", async () => {
  reset();
  const sessionOnly: [string, string][] = [
    ["GET", "/v1/profile"],
    ["POST", "/v1/profile"],
    ["DELETE", "/v1/profile"],
    ["POST", "/v1/reports"],
    ["GET", "/v1/blocks"],
    ["POST", "/v1/blocks"],
    ["DELETE", `/v1/blocks/${THEM}`],
  ];
  for (const [method, path] of sessionOnly) {
    const a = await call(method, path, method === "POST" ? { body: {} } : {});
    assertEquals([a.status, a.body.error.code], [401, "unauthorized"], `${method} ${path}`);
  }
  assertEquals(log.filter((l) => !l.startsWith("lock")), [], "nothing read without a session");
  assertEquals((await call("GET", `/v1/profiles?addresses=${THEM}`)).status, 200);
  assertEquals((await call("GET", "/v1/handle/alice/available")).status, 200);
});

Deno.test("GET /v1/profile answers the session's own profile only, with nulls and hidden false when none was ever saved", async () => {
  reset();
  seed(THEM, { handle: "them", handle_fold: "THEM", avatar_path: `uploads/${THEM}/${crypto.randomUUID()}.png` });
  const none = await call("GET", "/v1/profile", { token: MY_TOKEN });
  assertEquals([none.status, none.cache], [200, "no-store"]);
  assertEquals(none.body, { address: ME, handle: null, avatarUrl: null, hidden: false, handleChangeableAt: null });
  const mine = photo();
  seed(ME, { handle: "me_here", handle_fold: "MEHERE", avatar_path: mine.path, hidden: true, handle_changed_at: new Date(Date.now() - 2 * DAY) });
  const got = await call("GET", "/v1/profile", { token: MY_TOKEN });
  assertEquals(got.body, { address: ME, handle: "me_here", avatarUrl: mine.url, hidden: true, handleChangeableAt: null });
  // Another account named in the query, or in a body, changes nothing: the session's account is the only one.
  const named = await call("GET", `/v1/profile?address=${THEM}`, { token: MY_TOKEN });
  assertEquals(named.body.address, ME);
  assertEquals(log.filter((l) => l.startsWith("read ")), [`read ${ME}`, `read ${ME}`, `read ${ME}`], "only the caller's own row is read");
  profiles.get(ME)!.handle_changed_at = new Date(Date.now() - 2 * DAY);
  const written = await save({ address: THEM, handle: "renamed" });
  assertEquals([written.body.address, profiles.get(ME)?.handle, profiles.get(THEM)?.handle], [ME, "renamed", "them"]);
});

Deno.test("POST /v1/profile: a field left out stays as it is, null clears it, and a body with neither changes nothing", async () => {
  reset();
  const first = await save({ handle: "Alice_01" });
  assertEquals([first.status, first.body.handle, first.body.avatarUrl, first.body.hidden], [200, "alice_01", null, false]);
  assertEquals(profiles.get(ME)?.handle_fold, "AIICEOI");
  const pic = photo();
  const withPhoto = await save({ avatarUrl: pic.url });
  assertEquals([withPhoto.status, withPhoto.body.handle, withPhoto.body.avatarUrl], [200, "alice_01", pic.url], "the handle left out stays");
  // Past the day's cooldown, the handle cleared: the photo, left out, stays.
  profiles.get(ME)!.handle_changed_at = new Date(Date.now() - DAY - 60_000);
  const cleared = await save({ handle: null });
  assertEquals([cleared.status, cleared.body.handle, cleared.body.avatarUrl], [200, null, pic.url]);
  assertEquals([profiles.get(ME)?.handle, profiles.get(ME)?.handle_fold], [null, null]);
  const photoCleared = await save({ avatarUrl: null });
  assertEquals([photoCleared.status, photoCleared.body.avatarUrl, profiles.get(ME)?.avatar_path], [200, null, null]);
  // Neither field, or only fields the API doesn't know: nothing is written, and the profile is answered as it is.
  log = [];
  for (const body of [{}, { displayName: "Alice", bio: "hi" }]) {
    const same = await save(body);
    assertEquals([same.status, same.body.address, same.body.handle], [200, ME, null]);
  }
  assertEquals(writes(), []);
  // Clearing what was never set writes nothing either, and creates no row.
  reset();
  const nothing = await save({ handle: null, avatarUrl: null });
  assertEquals([nothing.status, nothing.body], [200, { address: ME, handle: null, avatarUrl: null, hidden: false, handleChangeableAt: null }]);
  assertEquals([writes(), profiles.has(ME)], [[], false]);
});

Deno.test("POST /v1/profile refuses a handle its own checks refuse, with detail.reason format, reserved or blocked, and writes nothing", async () => {
  reset();
  const cases: [unknown, string][] = [
    ["ab", "format"],
    ["al-ice", "format"],
    ["___", "format"],
    [42, "format"],
    ["dyorhq", "reserved"],
    ["dy0r_hq", "reserved"],
    ["the_admin", "reserved"],
    [rot13("shpx_lbh"), "blocked"],
  ];
  for (const [handle, reason] of cases) {
    const a = await save({ handle });
    assertEquals(errorOf(a), [400, "bad_handle", { reason }], String(handle));
  }
  assertEquals([writes(), profiles.size], [[], 0]);
});

Deno.test("a handle another account holds, or one that reads like it, is 409 handle_taken (taken); so is one the unique index refuses when another account took it in between", async () => {
  reset();
  seed(THEM, { handle: "alice1", handle_fold: "AIICEI", handle_changed_at: new Date() });
  for (const alike of ["alice1", "a_l_i_c_e_1", "ALICEI", "al1ce1"]) {
    assertEquals(errorOf(await save({ handle: alike })), [409, "handle_taken", { reason: "taken" }], alike);
  }
  assertEquals(writes(), []);
  // The check answers nobody, as if THEM took the fold just after it: the unique index refuses the write, and the
  // transaction is undone.
  conflictBlind = true;
  assertEquals(errorOf(await save({ handle: "alice_1" })), [409, "handle_taken", { reason: "taken" }]);
  assert(log.includes("rollback"));
  assertEquals(profiles.has(ME), false);
  // Its own handle stays its own: THEM setting it again changes nothing.
  log = [];
  assertEquals((await save({ handle: "alice1" }, THEIR_TOKEN)).status, 200);
  assertEquals(writes(), []);
});

Deno.test("a handle given up is held 14 days for its owner: another account gets 409 handle_taken (held), the owner takes it back, and an expired hold is free", async () => {
  reset();
  assertEquals((await save({ handle: "alice" })).status, 200);
  age(2 * DAY);
  assertEquals((await save({ handle: "alice_new" })).status, 200);
  assert(log.includes("hold AIICE 14 days"), log.join("\n"));
  assertEquals(holds.get("AIICE")?.address, ME);
  assert(Math.abs(holds.get("AIICE")!.until - (Date.now() + 14 * DAY)) < 60_000);
  // Someone else: held, by the write and by the availability check.
  assertEquals(errorOf(await save({ handle: "alice" }, THEIR_TOKEN)), [409, "handle_taken", { reason: "held" }]);
  assertEquals(errorOf(await save({ handle: "AL1CE" }, THEIR_TOKEN)), [409, "handle_taken", { reason: "held" }], "a look-alike is held too");
  assertEquals((await call("GET", "/v1/handle/alice/available", { token: THEIR_TOKEN })).body, { available: false, reason: "held" });
  assertEquals((await call("GET", "/v1/handle/alice/available")).body, { available: false, reason: "held" });
  // The owner may take it back (a change, so after the day's cooldown), and the hold goes.
  assertEquals((await call("GET", "/v1/handle/alice/available", { token: MY_TOKEN })).body, { available: true });
  age(2 * DAY);
  const back = await save({ handle: "alice" });
  assertEquals([back.status, back.body.handle], [200, "alice"]);
  assertEquals(holds.has("AIICE"), false, "the hold taken back");
  assertEquals(holds.get("AIICENEW")?.address, ME, "the handle given up now held in its place");
  // An expired hold is anyone's.
  holds.set("AIICENEW", { address: ME, until: Date.now() - 1000 });
  const taken = await save({ handle: "alice_new" }, THEIR_TOKEN);
  assertEquals([taken.status, taken.body.handle], [200, "alice_new"]);
  assertEquals(holds.has("AIICENEW"), false, "the expired hold removed as the handle is taken");
  // Changing to a handle with the same fold holds nothing: nothing was given up.
  age(2 * DAY);
  log = [];
  assertEquals((await save({ handle: "a_lice" })).status, 200);
  assertEquals(log.filter((l) => l.startsWith("hold ")), []);
  // The locks: the account's first, then each fold involved, in one order.
  age(2 * DAY);
  log = [];
  await save({ handle: "zed" });
  assertEquals(log.filter((l) => l.startsWith("lock ")), [`lock profile:${ME}`, "lock handle:AIICE", "lock handle:ZED"]);
});

Deno.test("an account keeps one hold at most: a handle given up deletes the account's other holds, so changing handles day after day holds only the last one given up", async () => {
  reset();
  // Another account's hold, and DyorHQ's take-down hold for an address no key signs for, are never the account's own.
  const NOBODY = `G${"A".repeat(55)}`;
  holds.set("THEIRS", { address: THEM, until: Date.now() + DAY });
  holds.set("IMPOSTER", { address: NOBODY, until: Infinity });
  assertEquals((await save({ handle: "alice" })).status, 200);
  age(2 * DAY);
  assertEquals((await save({ handle: "bob" })).status, 200);
  assertEquals(holds.get("AIICE")?.address, ME);
  age(2 * DAY);
  log = [];
  const third = await save({ handle: "carol" });
  assertEquals(third.status, 200);
  assertEquals(log.filter((l) => l.startsWith("hold ") || l.startsWith("delete other holds")), ["hold BOB 14 days", "delete other holds but BOB"]);
  assertEquals([...holds].filter(([, h]) => h.address === ME).map(([fold]) => fold), ["BOB"], "only the handle given up last is held for it");
  assertEquals([holds.get("THEIRS")?.address, holds.get("IMPOSTER")?.address], [THEM, NOBODY]);
  // The handle given up before is anyone's again, at once.
  assertEquals((await call("GET", "/v1/handle/alice/available")).body, { available: true });
  assertEquals((await save({ handle: "alice" }, THEIR_TOKEN)).status, 200);
  assertEquals(errorOf(await save({ handle: "bob" }, THIRD_TOKEN)), [409, "handle_taken", { reason: "held" }], "the last one is still held");
  // The day between changes still runs from the last handle given up.
  assertEquals(third.body.handleChangeableAt, new Date(profiles.get(ME)!.handle_changed_at!.getTime() + DAY).toISOString());
  // A clear holds what it gives up the same way, and so does a deletion (the deletion's own test).
  age(2 * DAY);
  assertEquals((await save({ handle: null })).status, 200);
  assertEquals([...holds].filter(([, h]) => h.address === ME).map(([fold]) => fold), ["CAROI"]);
  assertEquals((await save({ handle: "bob" }, THIRD_TOKEN)).status, 200, "bob, held before, is free once carol is held");
});

Deno.test("one handle change a day: a change, a clear, or a new handle after a clear within the day is 429 handle_cooldown with detail.retryAt; the same handle again is no change; the first handle an account sets is never held back", async () => {
  reset();
  const first = await save({ handle: "carol" });
  const setAt = profiles.get(ME)!.handle_changed_at!.getTime();
  assertEquals([first.status, first.body.handleChangeableAt], [200, new Date(setAt + DAY).toISOString()]);
  for (const body of [{ handle: "carol_2" }, { handle: null }]) {
    const a = await save(body);
    assertEquals(errorOf(a), [429, "handle_cooldown", { retryAt: new Date(setAt + DAY).toISOString() }], JSON.stringify(body));
  }
  assertEquals(profiles.get(ME)?.handle, "carol");
  // The same handle, however it is typed, is no change; a photo alone isn't a handle change either.
  log = [];
  const same = await save({ handle: " CAROL " });
  assertEquals([same.status, writes()], [200, []]);
  const pic = photo();
  const withPhoto = await save({ avatarUrl: pic.url });
  assertEquals([withPhoto.status, profiles.get(ME)!.handle_changed_at!.getTime()], [200, setAt]);
  // A refused change writes nothing, the photo sent with it included.
  const other = photo();
  assertEquals((await save({ handle: "carol_3", avatarUrl: other.url })).status, 429);
  assertEquals(profiles.get(ME)?.avatar_path, pic.path);
  // A day later the handle may change, and the next change waits a day from then.
  age(DAY + 1000);
  const changed = await save({ handle: "carol_2" });
  assertEquals([changed.status, changed.body.handle], [200, "carol_2"]);
  assert(changed.body.handleChangeableAt !== null);
  // Clearing it counts as a change: a new handle waits a day from the clear, and the profile says when.
  age(DAY + 1000);
  const cleared = await save({ handle: null });
  const clearedAt = profiles.get(ME)!.handle_changed_at!.getTime();
  const nextAt = new Date(clearedAt + DAY).toISOString();
  assertEquals([cleared.status, cleared.body.handle, cleared.body.handleChangeableAt], [200, null, nextAt]);
  assertEquals((await call("GET", "/v1/profile", { token: MY_TOKEN })).body.handleChangeableAt, nextAt);
  assertEquals(errorOf(await save({ handle: "dave" })), [429, "handle_cooldown", { retryAt: nextAt }]);
  assertEquals(errorOf(await save({ handle: "carol_2" })), [429, "handle_cooldown", { retryAt: nextAt }], "taking it back is a change too");
  // A day later (and a fresh minute for the profile class, 10 writes a minute), the new handle is set.
  age(DAY + 1000);
  forgetLocalCounts();
  rates.hits.clear();
  const again = await save({ handle: "dave" });
  assertEquals([again.status, again.body.handle], [200, "dave"]);
  // An account that never had a handle sets its first at once, a photo saved before it or not.
  reset();
  assertEquals((await save({ avatarUrl: photo().url })).status, 200);
  assertEquals((await save({ handle: "erin" })).status, 200);
});

// ------------------------------------------------------------------------------------------------ the photo

Deno.test("the photo must be one of the user's own uploads on our storage, a JPEG, PNG or WebP: anything else is 400 bad_image, state format, with nothing written", async () => {
  reset();
  const file = crypto.randomUUID();
  const cases: unknown[] = [
    `${BASE}uploads/${THEM}/${file}.jpg`,
    `https://elsewhere.example/storage/v1/object/public/lite-media/uploads/${ME}/${file}.jpg`,
    `${BASE}uploads/${ME}/${file}.gif`,
    `${BASE}uploads/${ME}/${file}.mp4`,
    `${BASE}uploads/${ME}/../${THEM}/${file}.jpg`,
    `${BASE}uploads/${ME}/photo.jpg`,
    `${BASE}launches/${ME}/${file}.json`,
    `uploads/${ME}/${file}.jpg`,
    42,
    { url: `${BASE}uploads/${ME}/${file}.jpg` },
  ];
  for (const avatarUrl of cases) {
    assertEquals(errorOf(await save({ avatarUrl })), [400, "bad_image", { state: "format" }], JSON.stringify(avatarUrl));
  }
  assertEquals([writes(), log.filter((l) => l.startsWith("ticket "))], [[], []]);
  // A fresh minute for the profile class (10 writes a minute), then each kind of still picture.
  forgetLocalCounts();
  rates.hits.clear();
  for (const ext of ["jpg", "png", "webp"]) assertEquals((await save({ avatarUrl: photo(ME, ext).url })).status, 200, ext);
});

Deno.test("a new photo is stored only once its check answers ok: pending, missing, rejected and legacy are 400 bad_image with that state, Storage that can't answer is 502 storage_error, and nothing is written", async () => {
  reset();
  // Nothing stored yet, the upload's link still valid.
  const pending = photo(ME, "jpg", "issued");
  tickets.get(pending.path)!.created = Date.now() - 60_000;
  assertEquals(errorOf(await save({ avatarUrl: pending.url })), [400, "bad_image", { state: "pending" }]);
  assertEquals(errorOf(await save({ avatarUrl: photo(ME, "jpg", "missing").url })), [400, "bad_image", { state: "missing" }]);
  assertEquals(errorOf(await save({ avatarUrl: photo(ME, "png", "rejected").url })), [400, "bad_image", { state: "rejected" }]);
  const legacy = photo();
  tickets.delete(legacy.path);
  assertEquals(errorOf(await save({ avatarUrl: legacy.url })), [400, "bad_image", { state: "legacy" }]);
  storageDown = true;
  const unreadable = photo(ME, "jpg", "issued");
  assertEquals(errorOf(await save({ avatarUrl: unreadable.url })), [502, "storage_error", null]);
  storageDown = false;
  assertEquals([writes(), profiles.size], [[], 0]);
  // The upload lands and fits its ticket: verified by this check, and stored.
  objects.set(pending.path, { type: "image/jpeg", bytes: Uint8Array.from([0xff, 0xd8, 0xff, 0xe0, 0, 0x10]) });
  const ok = await save({ avatarUrl: pending.url });
  assertEquals([ok.status, ok.body.avatarUrl, tickets.get(pending.path)?.status], [200, pending.url, "verified"]);
});

Deno.test("the same photo again is no check: a ticket housekeeping deleted a week after it settled doesn't refuse the photo the profile already shows", async () => {
  reset();
  const pic = photo();
  assertEquals((await save({ avatarUrl: pic.url })).status, 200);
  tickets.delete(pic.path);
  log = [];
  const again = await save({ avatarUrl: pic.url, handle: "newname" });
  assertEquals([again.status, again.body.avatarUrl, again.body.handle], [200, pic.url, "newname"]);
  assertEquals(log.filter((l) => l.startsWith("ticket ")), [], "no check of the photo already shown");
  assertEquals(deleted, []);
});

Deno.test("a photo replaced, cleared or deleted with the profile is removed from Storage after the write, unless a launch of the user's still uses it; a removal that fails fails nothing", async () => {
  reset();
  const [a, b, c] = [photo(), photo(ME, "png"), photo(ME, "webp")];
  for (const p of [a, b, c]) objects.set(p.path, { type: "image/jpeg", bytes: PNG });
  await save({ avatarUrl: a.url });
  assertEquals(deleted, []);
  await save({ avatarUrl: b.url });
  assertEquals(deleted, [a.path], "replaced: the old photo removed");
  assert(log.indexOf(`storage delete ${a.path}`) > log.lastIndexOf("commit"), "removed once the write is committed");
  await save({ avatarUrl: null });
  assertEquals(deleted, [a.path, b.path], "cleared: removed");
  // A photo a launch of the user's shows (its metadata's image, a launch's image or URI) stays in Storage.
  for (const use of ["metadata", "image", "uri"] as const) {
    reset();
    const kept = photo();
    seed(ME, { avatar_path: kept.path });
    if (use === "metadata") metadataImages.push({ address: ME, image: kept.url });
    else launchUses.push({ creator: ME, image_url: use === "image" ? kept.url : null, uri: use === "uri" ? kept.url : "ipfs://x" });
    assertEquals((await save({ avatarUrl: null })).status, 200, use);
    assertEquals(deleted, [], use);
  }
  // Another account's launch using the same URL doesn't keep it (it can't be theirs).
  reset();
  const mine = photo();
  seed(ME, { avatar_path: mine.path });
  launchUses.push({ creator: THEM, image_url: mine.url, uri: "x" });
  await save({ avatarUrl: null });
  assertEquals(deleted, [mine.path]);
  // Storage refuses the removal: the request still succeeds, the photo cleared.
  reset();
  const stuck = photo();
  seed(ME, { avatar_path: stuck.path });
  deletesFail = true;
  const cleared = await save({ avatarUrl: null });
  assertEquals([cleared.status, cleared.body.avatarUrl, profiles.get(ME)?.avatar_path], [200, null, null]);
});

Deno.test("a photo replaced, cleared or deleted has its upload marked rejected before its delete: set again it is 400 bad_image (rejected), whatever is stored at its path later, and a launch can't take it as its picture", async () => {
  reset();
  const [a, b, c] = [photo(), photo(ME, "png"), photo(ME, "webp")];
  for (const p of [a, b, c]) objects.set(p.path, { type: "image/jpeg", bytes: PNG });
  assertEquals((await save({ avatarUrl: a.url })).status, 200);
  log = [];
  assertEquals((await save({ avatarUrl: b.url })).status, 200);
  // Replaced: marked under its upload's lock, in a transaction of its own after the write, then deleted, then the
  // delete recorded.
  const after = log.slice(log.indexOf("commit") + 1).filter((l) => !l.startsWith("ticket ") || l.startsWith("ticket deleted"));
  assertEquals(after, ["begin", `lock upload:${a.path}`, `mark rejected ${a.path}`, "commit", `storage delete ${a.path}`, `ticket deleted ${a.path}`]);
  const ta = tickets.get(a.path)!;
  assertEquals(ta.status, "rejected");
  assert(ta.checked !== null && ta.checked !== undefined && ta.deletedAt !== null && ta.deletedAt !== undefined);
  // Something is stored at the path again (its upload link may still be valid): never read, never shown.
  objects.set(a.path, { type: "image/jpeg", bytes: new TextEncoder().encode("<html><p>not the photo</p></html>") });
  log = [];
  assertEquals(await media.checkUpload(a.path), "rejected");
  assertEquals(errorOf(await save({ avatarUrl: a.url })), [400, "bad_image", { state: "rejected" }]);
  assertEquals(profiles.get(ME)?.avatar_path, b.path);
  const asPicture = await meta.writeLaunchMetadata(ME, { name: "E2E Cat", symbol: "ECAT", imageUrl: a.url }).catch((e) => e);
  assert(asPicture instanceof ApiError, String(asPicture));
  assertEquals([asPicture.status, asPicture.code], [400, "bad_media"]);
  // Cleared: the same.
  assertEquals((await save({ avatarUrl: null })).status, 200);
  assertEquals([tickets.get(b.path)?.status, deleted], ["rejected", [a.path, b.path]]);
  assertEquals(errorOf(await save({ avatarUrl: b.url })), [400, "bad_image", { state: "rejected" }]);
  assertEquals(await media.checkUpload(b.path), "rejected");
  // Deleted with the profile: the same.
  assertEquals((await save({ avatarUrl: c.url })).status, 200);
  assertEquals((await call("DELETE", "/v1/profile", { token: MY_TOKEN })).status, 204);
  assertEquals(tickets.get(c.path)?.status, "rejected");
  assertEquals(errorOf(await save({ avatarUrl: c.url })), [400, "bad_image", { state: "rejected" }]);
  // A photo a launch of the user's still uses is neither marked nor deleted, and may be set again.
  reset();
  const kept = photo();
  seed(ME, { avatar_path: kept.path });
  metadataImages.push({ address: ME, image: kept.url });
  assertEquals((await save({ avatarUrl: null })).status, 200);
  assertEquals([tickets.get(kept.path)?.status, deleted], ["verified", []]);
  assertEquals((await save({ avatarUrl: kept.url })).status, 200);
  // Storage refuses the delete: rejected all the same, its delete left to the media job (deleted_at empty).
  reset();
  const stuck = photo();
  seed(ME, { avatar_path: stuck.path });
  deletesFail = true;
  assertEquals((await save({ avatarUrl: null })).status, 200);
  assertEquals([tickets.get(stuck.path)?.status, tickets.get(stuck.path)?.deletedAt ?? null], ["rejected", null]);
  deletesFail = false;
  assertEquals(errorOf(await save({ avatarUrl: stuck.url })), [400, "bad_image", { state: "rejected" }]);
});

Deno.test("a photo given up while another request sets it again never passes that request: its mark before the write's read of the ticket refuses it, and a write before the mark keeps it", async () => {
  reset();
  // The photo shown now is P; a request sends P again (no check: it is the profile's own), while another request of
  // the account's, just before this one's write, replaces it with Q and marks P rejected as its deletion begins. Under
  // the row's lock P is no longer the profile's own: nothing is written, and P is checked as a new photo, which reads
  // its ticket rejected.
  const [P, Q] = [photo(), photo(ME, "png")];
  seed(ME, { avatar_path: P.path });
  onLock = {
    key: `profile:${ME}`,
    run: () => {
      profiles.get(ME)!.avatar_path = Q.path;
      tickets.get(P.path)!.status = "rejected";
    },
  };
  assertEquals(errorOf(await save({ avatarUrl: P.url })), [400, "bad_image", { state: "rejected" }]);
  assertEquals(writes(), [], "nothing written");
  assertEquals(log.filter((l) => l !== `read ${ME}`), ["begin", `lock profile:${ME}`, "commit", `ticket ${P.path}`]);
  // A new photo whose check answered ok, marked rejected between that check and the write: refused by the ticket's
  // second read, under the upload's lock, in the write's transaction.
  reset();
  const R = photo();
  onLock = { key: `profile:${ME}`, run: () => void (tickets.get(R.path)!.status = "rejected") };
  assertEquals(errorOf(await save({ avatarUrl: R.url })), [400, "bad_image", { state: "rejected" }]);
  assertEquals(writes(), []);
  const begin = log.indexOf("begin");
  assert(begin < log.indexOf(`lock upload:${R.path}`) && log.indexOf(`lock upload:${R.path}`) < log.indexOf(`status ${R.path}`), "the ticket read under the upload's lock");
  assertEquals(log.slice(log.indexOf(`status ${R.path}`) + 1), ["rollback"], "in the write's transaction");
  // The write first: the mark then finds the photo used, and leaves it, ticket and file.
  reset();
  const S = photo();
  objects.set(S.path, { type: "image/jpeg", bytes: PNG });
  assertEquals((await save({ avatarUrl: S.url })).status, 200);
  log = [];
  assertEquals(await media.deleteOwnUpload(S.path, ME), false);
  assertEquals([tickets.get(S.path)?.status, deleted, objects.has(S.path)], ["verified", [], true]);
  assertEquals(log, ["begin", `lock upload:${S.path}`, "commit"]);
});

Deno.test("a photo sent as the profile's own is checked as a new photo when another request replaced it before the row's lock: one whose ticket housekeeping deleted is 400 bad_image (legacy), never set again on a deleted file", async () => {
  reset();
  // P, the photo shown now, uploaded over a week ago: housekeeping deleted its verified ticket. A request sends P again
  // (no check: it is the profile's own when read), while another request of the account's, just before this one's
  // write, replaces it with Q and deletes P's file, with no ticket left to mark.
  const [P, Q] = [photo(), photo(ME, "png")];
  tickets.delete(P.path);
  objects.set(P.path, { type: "image/jpeg", bytes: PNG });
  seed(ME, { avatar_path: P.path });
  onLock = {
    key: `profile:${ME}`,
    run: () => {
      profiles.get(ME)!.avatar_path = Q.path;
      objects.delete(P.path);
    },
  };
  assertEquals(errorOf(await save({ avatarUrl: P.url })), [400, "bad_image", { state: "legacy" }]);
  assertEquals([writes(), profiles.get(ME)?.avatar_path], [[], Q.path], "the profile keeps Q");
  // Under the row's lock, P is no longer the profile's: nothing is written there, and P is checked as a new photo.
  assertEquals(log.filter((l) => l !== `read ${ME}`), ["begin", `lock profile:${ME}`, "commit", `ticket ${P.path}`]);
  // The same race with the handle changed too: refused whole, the handle untouched.
  reset();
  const P2 = photo();
  tickets.delete(P2.path);
  seed(ME, { avatar_path: P2.path, handle: "before", handle_fold: "BEFORE" });
  onLock = { key: `profile:${ME}`, run: () => void (profiles.get(ME)!.avatar_path = null) };
  assertEquals(errorOf(await save({ avatarUrl: P2.url, handle: "after" })), [400, "bad_image", { state: "legacy" }]);
  assertEquals([writes(), profiles.get(ME)?.handle, profiles.get(ME)?.avatar_path], [[], "before", null]);
  // A photo replaced in between that is still usable (a launch of the user's shows it, so it wasn't given up): checked
  // as a new photo (its verified ticket answers ok without Storage), then written in a second transaction, its ticket
  // read again under the upload's lock.
  reset();
  const [K, L] = [photo(), photo(ME, "png")];
  seed(ME, { avatar_path: K.path });
  launchUses.push({ creator: ME, image_url: null, uri: K.url });
  onLock = { key: `profile:${ME}`, run: () => void (profiles.get(ME)!.avatar_path = L.path) };
  const back = await save({ avatarUrl: K.url });
  assertEquals([back.status, back.body.avatarUrl, profiles.get(ME)?.avatar_path], [200, K.url, K.path]);
  assertEquals(log.filter((l) => l !== `read ${ME}` && !l.startsWith("storage ")).slice(0, 9), [
    "begin", `lock profile:${ME}`, "commit", `ticket ${K.path}`,
    "begin", `lock profile:${ME}`, `lock upload:${K.path}`, `status ${K.path}`, `write ${ME} null ${K.path}`,
  ]);
  // Still the profile's own under the lock: no check, no write, as before.
  reset();
  const S = photo();
  tickets.delete(S.path);
  seed(ME, { avatar_path: S.path });
  const same = await save({ avatarUrl: S.url });
  assertEquals([same.status, same.body.avatarUrl], [200, S.url]);
  assertEquals([log.filter((l) => l.startsWith("ticket ") || l.startsWith("status ")), writes()], [[], []]);
});

Deno.test("deleteOwnUpload removes only a picture in the user's own folder", async () => {
  reset();
  const theirs = photo(THEM);
  assertEquals(await media.deleteOwnUpload(theirs.path, ME), false);
  assertEquals(await media.deleteOwnUpload(`uploads/${ME}/../${THEM}/x.jpg`, ME), false);
  assertEquals(await media.deleteOwnUpload(`launches/${ME}/${crypto.randomUUID()}.json`, ME), false);
  assertEquals(deleted, []);
  const mine = photo();
  assertEquals(await media.deleteOwnUpload(mine.path, ME), true);
  assertEquals(deleted, [mine.path]);
});

Deno.test("a rejected upload is taken off its uploader's profile photo, found by the profile's key; before migration 22 the rejection goes on without it", async () => {
  reset();
  const bad = photo(ME, "png", "issued");
  seed(ME, { avatar_path: bad.path });
  objects.set(bad.path, { type: "image/png", bytes: new TextEncoder().encode("<!DOCTYPE html><p>no</p>") });
  assertEquals(await media.checkUpload(bad.path), "rejected");
  assert(log.includes(`clear photo ${ME}`), log.join("\n"));
  assertEquals(profiles.get(ME)?.avatar_path, null);
  // No lite.profiles yet: the upload is still rejected and deleted.
  reset();
  const early = photo(ME, "png", "issued");
  objects.set(early.path, { type: "image/png", bytes: new TextEncoder().encode("<svg/>") });
  profilesMissing = true;
  assertEquals(await media.checkUpload(early.path), "rejected");
  assertEquals([tickets.get(early.path)?.status, deleted], ["rejected", [early.path]]);
});

// ------------------------------------------------------------------------------------------------ public reads

Deno.test("GET /v1/profiles: 1 to 50 distinct valid G… addresses, else 400 bad_arg; profiles in the order named, those with nothing to show and unknown accounts left out", async () => {
  reset();
  const many = Array.from({ length: 51 }, (_, i) => Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(i + 10) as any).publicKey());
  for (const query of ["", "?addresses=", `?addresses=${many.join(",")}`, `?addresses=${THEM},GABC`, `?addresses=${THEM},`, `?addresses=${THEM.toLowerCase()}`, `?addresses=${THEM},,${ME}`]) {
    const a = await call("GET", `/v1/profiles${query}`);
    assertEquals([a.status, a.body.error.code], [400, "bad_arg"], query.slice(0, 60));
  }
  assertEquals(log.filter((l) => l.startsWith("public")), [], "nothing read for a refused request");
  // 50 distinct, repeats allowed.
  assertEquals((await call("GET", `/v1/profiles?addresses=${[...many.slice(0, 50), many[0], many[1]].join(",")}`)).status, 200);
  assertEquals(log.filter((l) => l.startsWith("public")), ["public 50"]);
  const pic = photo(THIRD, "png");
  seed(THEM, { handle: "them", handle_fold: "THEM" });
  seed(THIRD, { avatar_path: pic.path });
  seed(ME);
  const a = await call("GET", `/v1/profiles?addresses=${THIRD},${ME},${THEM},${many[0]}`);
  assertEquals([a.status, a.cache], [200, "public, max-age=15"]);
  assertEquals(a.body, {
    profiles: [
      { address: THIRD, handle: null, avatarUrl: pic.url },
      { address: THEM, handle: "them", avatarUrl: null },
    ],
  });
});

Deno.test("GET /v1/profiles leaves hidden profiles out for everyone but their owner, and with a token the accounts the caller blocked; the public answer may be cached 15 s, the signed-in one never", async () => {
  reset();
  seed(ME, { handle: "me", handle_fold: "ME", hidden: true });
  seed(THEM, { handle: "them", handle_fold: "THEM" });
  seed(THIRD, { handle: "third", handle_fold: "THIRD" });
  blocks.push({ blocker: ME, blocked: THIRD, created: Date.now() });
  const q = `/v1/profiles?addresses=${ME},${THEM},${THIRD}`;
  const anonymous = await call("GET", q);
  assertEquals([anonymous.cache, anonymous.body.profiles.map((p: { handle: string }) => p.handle)], ["public, max-age=15", ["them", "third"]]);
  const mine = await call("GET", q, { token: MY_TOKEN });
  assertEquals([mine.cache, mine.body.profiles.map((p: { handle: string }) => p.handle)], ["no-store", ["me", "them"]], "my own hidden profile shown to me, the blocked one left out");
  const theirs = await call("GET", q, { token: THEIR_TOKEN });
  assertEquals([theirs.cache, theirs.body.profiles.map((p: { handle: string }) => p.handle)], ["no-store", ["them", "third"]], "another's block doesn't apply to them");
  // A bad token is 401, never the public view.
  assertEquals((await call("GET", q, { token: "not-a-token" })).status, 401);
});

Deno.test("GET /v1/profiles counts against profile_read's ceiling over every caller before the database is read; full, at 0 or with the counter down it is 429 rate_limited", async () => {
  reset();
  seed(THEM, { handle: "them", handle_fold: "THEM" });
  const q = `/v1/profiles?addresses=${THEM}`;
  Deno.env.set("LITE_RATE_PROFILE_READ_GLOBAL", "2");
  try {
    assertEquals((await call("GET", q, { ip: "198.51.100.1" })).status, 200);
    assertEquals((await call("GET", q, { token: MY_TOKEN })).status, 200);
    const over = await call("GET", q, { ip: "198.51.100.2" });
    assertEquals([over.status, over.body.error.code], [429, "rate_limited"]);
    assertEquals(log.filter((l) => l.startsWith("public")).length, 2, "the refused request read nothing");
    assertEquals(rates.count("profile_read", "*"), 2);
    Deno.env.set("LITE_RATE_PROFILE_READ_GLOBAL", "0");
    reset();
    assertEquals((await call("GET", q)).status, 429);
  } finally {
    Deno.env.delete("LITE_RATE_PROFILE_READ_GLOBAL");
  }
  reset();
  rates.down = true;
  assertEquals((await call("GET", q)).status, 429, "refused when the counter can't answer");
});

Deno.test("GET /v1/handle/:handle/available: the handle's own reasons, then taken or held by another account; a valid token's own handle and holds count as available; never cached", async () => {
  reset();
  seed(THEM, { handle: "bob", handle_fold: "BOB" });
  holds.set("CAROI", { address: THEM, until: Date.now() + DAY });
  const ask = async (h: string, token?: string) => (await call("GET", `/v1/handle/${encodeURIComponent(h)}/available`, { token })).body;
  assertEquals(await ask("alice"), { available: true });
  assertEquals(await ask("Alice"), { available: true });
  assertEquals(await ask("a"), { available: false, reason: "format" });
  assertEquals(await ask("al ice"), { available: false, reason: "format" });
  assertEquals(await ask("dy0rhq"), { available: false, reason: "reserved" });
  assertEquals(await ask(rot13("ovgpu")), { available: false, reason: "blocked" });
  assertEquals(await ask("bob"), { available: false, reason: "taken" });
  assertEquals(await ask("B0B"), { available: false, reason: "taken" });
  assertEquals(await ask("carol"), { available: false, reason: "held" });
  assertEquals(await ask("bob", THEIR_TOKEN), { available: true }, "its own handle");
  assertEquals(await ask("carol", THEIR_TOKEN), { available: true }, "its own hold");
  assertEquals(await ask("bob", MY_TOKEN), { available: false, reason: "taken" });
  assertEquals(await ask("bob", "not-a-token"), { available: false, reason: "taken" }, "a token that doesn't verify is no one");
  assertEquals((await call("GET", "/v1/handle/alice/available")).cache, "no-store");
});

Deno.test("GET /v1/profiles without a token is limited to 60 a minute per IP group, counted before the read; with a token it isn't, and another IP group has its own", async () => {
  reset();
  seed(THEM, { handle: "them", handle_fold: "THEM" });
  const q = `/v1/profiles?addresses=${THEM}`;
  for (let i = 0; i < 60; i++) assertEquals((await call("GET", q, { ip: "203.0.113.20" })).status, 200, `request ${i + 1}`);
  const over = await call("GET", q, { ip: "203.0.113.20" });
  assertEquals([over.status, over.body.error.code], [429, "rate_limited"]);
  assertEquals(log.filter((l) => l.startsWith("public")).length, 60, "the refused request read nothing");
  assertEquals((await call("GET", q, { ip: "203.0.113.21" })).status, 200, "another IP group has its own");
  // Signed in, from the same IP group: counted per account by its base class and in the ceiling, not per IP here.
  const signedIn = await call("GET", q, { ip: "203.0.113.20", token: MY_TOKEN });
  assertEquals(signedIn.status, 200);
  assertEquals(rates.calls.at(-1)?.classes.includes("profile_read_public"), false);
  assert(rates.calls.some((c) => c.classes.includes("profile_read_public")), "the public reads counted in it");
  // Refused when the counter can't answer, as every profile read is.
  reset();
  rates.down = true;
  assertEquals((await call("GET", q)).status, 429);
});

Deno.test("the availability check is limited to 30 a minute per IP group, counted before anything is read, and refused when the counter can't answer", async () => {
  reset();
  for (let i = 0; i < 30; i++) assertEquals((await call("GET", `/v1/handle/name${i}/available`, { ip: "203.0.113.9" })).status, 200, `request ${i + 1}`);
  const over = await call("GET", "/v1/handle/name30/available", { ip: "203.0.113.9" });
  assertEquals([over.status, over.body.error.code], [429, "rate_limited"]);
  assertEquals((await call("GET", "/v1/handle/name30/available", { ip: "203.0.113.10" })).status, 200, "another IP group has its own");
  reset();
  rates.down = true;
  assertEquals((await call("GET", "/v1/handle/alice/available")).status, 429);
});

// ------------------------------------------------------------------------------------------------ moderation

Deno.test("POST /v1/reports: a G… other than oneself, one of four reasons, an optional note of at most 200 characters with no invisible character; 204", async () => {
  reset();
  // Each report on a fresh minute, so the per-minute class (5) never answers here.
  const report = (body: unknown) => {
    forgetLocalCounts();
    rates.hits.clear();
    return call("POST", "/v1/reports", { token: MY_TOKEN, body });
  };
  const refused: [unknown, string][] = [
    [{ address: ME, reason: "spam" }, "yourself"],
    [{ address: "GABC", reason: "spam" }, "not an address"],
    [{ address: THEM, reason: "rude" }, "not a reason"],
    [{ address: THEM }, "no reason"],
    [{ address: THEM, reason: "other", note: "x".repeat(201) }, "a note of 201"],
    [{ address: THEM, reason: "other", note: 5 }, "a note that isn't text"],
    [{ address: THEM, reason: "other", note: `see ${String.fromCodePoint(0x202e)}here` }, "a direction override"],
  ];
  for (const [body, what] of refused) assertEquals(errorOf(await report(body)).slice(0, 2), [400, "bad_arg"], what);
  assertEquals(reports, []);
  for (const reason of ["spam", "impersonation", "offensive", "other"]) assertEquals((await report({ address: THEM, reason })).status, 204, reason);
  // Notes, each on a report of another account (one report per account and reason a day: the next test).
  assertEquals((await report({ address: someone(1), reason: "other", note: `  ${"é".repeat(200)}  ` })).status, 204);
  assertEquals((await report({ address: someone(2), reason: "other", note: "line one\nline two" })).status, 204);
  assertEquals((await report({ address: someone(3), reason: "other", note: "   " })).status, 204);
  assertEquals(reports.map((r) => r.note), [null, null, null, null, "é".repeat(200), "line one\nline two", null]);
  assertEquals(reports.map((r) => r.reported), [THEM, THEM, THEM, THEM, someone(1), someone(2), someone(3)]);
  assertEquals(reports.every((r) => r.reporter === ME), true);
});

Deno.test("POST /v1/reports: one report per reporter, account and reason in 24 hours; a repeat is 204 with no row and doesn't count toward the 20 a day", async () => {
  reset();
  const report = (body: unknown, token = MY_TOKEN) => {
    forgetLocalCounts();
    rates.hits.clear();
    return call("POST", "/v1/reports", { token, body });
  };
  assertEquals((await report({ address: THEM, reason: "spam", note: "first" })).status, 204);
  // The same account and reason again, with or without a note: answered as a report, nothing recorded.
  for (const note of [undefined, "again, louder", "first"]) assertEquals((await report({ address: THEM, reason: "spam", note })).status, 204, String(note));
  assertEquals(reports.map((r) => [r.reported, r.reason, r.note]), [[THEM, "spam", "first"]]);
  assert(log.includes(`lock reports:${ME}`));
  // Another reason, another account, or another reporter is a report of its own.
  assertEquals((await report({ address: THEM, reason: "impersonation" })).status, 204);
  assertEquals((await report({ address: THIRD, reason: "spam" })).status, 204);
  assertEquals((await report({ address: THEM, reason: "spam" }, THIRD_TOKEN)).status, 204);
  assertEquals(reports.map((r) => [r.reporter, r.reported, r.reason]), [[ME, THEM, "spam"], [ME, THEM, "impersonation"], [ME, THIRD, "spam"], [THIRD, THEM, "spam"]]);
  // 24 hours on, the same report is recorded again.
  for (const r of reports) r.created -= 24 * 60 * 60 * 1000 + 1000;
  assertEquals((await report({ address: THEM, reason: "spam", note: "still at it" })).status, 204);
  assertEquals(reports.length, 5);
  assertEquals(reports.at(-1)?.note, "still at it");
  // A repeat at the day's cap is still 204, not 429: nothing would be recorded either way.
  reset();
  reports.push({ reporter: ME, reported: THEM, reason: "spam", note: null, created: Date.now() });
  for (let i = 1; i < 20; i++) reports.push({ reporter: ME, reported: someone(i), reason: "spam", note: null, created: Date.now() });
  assertEquals((await report({ address: THEM, reason: "spam" })).status, 204, "a repeat");
  assertEquals((await report({ address: THIRD, reason: "spam" })).status, 429, "a new report past the cap");
  assertEquals(reports.length, 20);
});

Deno.test("POST /v1/reports: at most 20 a UTC day per reporter, counted by the insert under the reporter's lock; past it 429 rate_limited with nothing recorded, and yesterday's don't count", async () => {
  reset();
  for (let i = 0; i < 5; i++) reports.push({ reporter: ME, reported: THEM, reason: "spam", note: null, created: startOfUtcDay(Date.now()) - 60_000 });
  for (let i = 0; i < 20; i++) {
    forgetLocalCounts();
    rates.hits.clear();
    assertEquals((await call("POST", "/v1/reports", { token: MY_TOKEN, body: { address: someone(i), reason: "spam" } })).status, 204, `report ${i + 1}`);
  }
  forgetLocalCounts();
  rates.hits.clear();
  const over = await call("POST", "/v1/reports", { token: MY_TOKEN, body: { address: THIRD, reason: "offensive" } });
  assertEquals([over.status, over.body.error.code], [429, "rate_limited"]);
  assertEquals(reports.length, 25);
  assert(log.includes(`lock reports:${ME}`));
  // Another reporter has its own 20.
  assertEquals((await call("POST", "/v1/reports", { token: THEIR_TOKEN, body: { address: ME, reason: "spam" } })).status, 204);
});

Deno.test("blocks: one added twice is one, listed the latest first, unblocked (one not blocked too), never oneself, at most 1,000 per blocker", async () => {
  reset();
  const blockOne = (address: string, token = MY_TOKEN) => call("POST", "/v1/blocks", { token, body: { address } });
  assertEquals((await blockOne(THEM)).status, 204);
  assertEquals((await blockOne(THIRD)).status, 204);
  assertEquals((await blockOne(THEM)).status, 204);
  assertEquals(blocks.filter((b) => b.blocker === ME).length, 2);
  const listed = await call("GET", "/v1/blocks", { token: MY_TOKEN });
  assertEquals([listed.status, listed.cache, listed.body], [200, "no-store", { blocked: [THIRD, THEM] }]);
  assertEquals((await call("GET", "/v1/blocks", { token: THEIR_TOKEN })).body, { blocked: [] }, "each account's own list");
  for (const [address, what] of [[ME, "yourself"], ["GABC", "not an address"], [THEM.toLowerCase(), "lower case"]]) {
    assertEquals(errorOf(await blockOne(address)).slice(0, 2), [400, "bad_arg"], what);
  }
  assertEquals(errorOf(await call("POST", "/v1/blocks", { token: MY_TOKEN, body: {} })).slice(0, 2), [400, "bad_arg"]);
  assertEquals((await call("DELETE", `/v1/blocks/${THEM}`, { token: MY_TOKEN })).status, 204);
  assertEquals((await call("DELETE", `/v1/blocks/${THEM}`, { token: MY_TOKEN })).status, 204, "one not blocked");
  assertEquals((await call("GET", "/v1/blocks", { token: MY_TOKEN })).body, { blocked: [THIRD] });
  assertEquals(errorOf(await call("DELETE", "/v1/blocks/GABC", { token: MY_TOKEN })).slice(0, 2), [400, "bad_arg"]);
  // At 1,000 blocks a new one is refused; one already blocked is still no change.
  reset();
  for (let i = 0; i < 1000; i++) blocks.push({ blocker: ME, blocked: `G${String(i).padStart(55, "A")}`, created: i });
  blocks.push({ blocker: ME, blocked: THIRD, created: 0 });
  blocks.splice(999, 1);
  const full = await blockOne(THEM);
  assertEquals(errorOf(full), [400, "bad_arg", { reason: "limit", max: 1000 }]);
  assertEquals((await blockOne(THIRD)).status, 204, "already blocked");
  assert(log.includes(`lock blocks:${ME}`));
});

// ------------------------------------------------------------------------------------------------ deletion

Deno.test("DELETE /v1/profile removes the profile, the reports it made, its blocks and its other holds in one transaction, then its photo; 204 with nothing to delete, and others' rows stay", async () => {
  reset();
  const pic = photo();
  seed(ME, { handle: "me", handle_fold: "ME", avatar_path: pic.path, handle_changed_at: new Date(Date.now() - 3 * DAY) });
  seed(THEM, { handle: "them", handle_fold: "THEM" });
  holds.set("OIDME", { address: ME, until: Date.now() + DAY });
  holds.set("EXPIRED", { address: ME, until: Date.now() - DAY });
  holds.set("THEIRS", { address: THEM, until: Date.now() - DAY });
  reports.push({ reporter: ME, reported: THEM, reason: "spam", note: null, created: Date.now() });
  reports.push({ reporter: THEM, reported: ME, reason: "spam", note: null, created: Date.now() });
  blocks.push({ blocker: ME, blocked: THEM, created: 1 }, { blocker: THEM, blocked: ME, created: 2 });
  const gone = await call("DELETE", "/v1/profile", { token: MY_TOKEN });
  assertEquals([gone.status, gone.body], [204, null]);
  assertEquals([profiles.has(ME), profiles.has(THEM)], [false, true]);
  // Its handle held for it, and that hold its only one (its earlier live hold and its expired one gone); another
  // account's expired hold isn't its own.
  assertEquals([...holds.keys()].sort(), ["ME", "THEIRS"]);
  assertEquals(holds.get("ME")?.address, ME);
  assert(Math.abs(holds.get("ME")!.until - (Date.now() + 14 * DAY)) < 60_000);
  assertEquals(reports.map((r) => r.reporter), [THEM], "reports made by others, about it included, stay");
  assertEquals(blocks.map((b) => b.blocker), [THEM]);
  assertEquals(deleted, [pic.path]);
  const steps = ["begin", "commit", `lock profile:${ME}`, `read for update ${ME}`, "lock handle:ME", "delete profile", "hold ME 14 days", "delete other holds but ME", "delete expired holds", "delete reports", "delete blocks"];
  const deletion = log.slice(0, log.indexOf("commit") + 1);
  assertEquals(deletion.filter((l) => steps.includes(l)), ["begin", `lock profile:${ME}`, `read for update ${ME}`, "lock handle:ME", "delete profile", "hold ME 14 days", "delete other holds but ME", "delete expired holds", "delete reports", "delete blocks", "commit"]);
  // Then the photo, in a transaction of its own once that one is committed: marked rejected under its upload's lock,
  // then deleted from Storage.
  assertEquals(log.slice(deletion.length).filter((l) => !l.startsWith("ticket ")), ["begin", `lock upload:${pic.path}`, `mark rejected ${pic.path}`, "commit", `storage delete ${pic.path}`]);
  // Nothing to delete: still 204, and nothing held.
  log = [];
  assertEquals((await call("DELETE", "/v1/profile", { token: MY_TOKEN })).status, 204);
  assertEquals(log.filter((l) => l.startsWith("hold ") || l === "delete profile"), []);
  // A statement that fails undoes the rest: the profile and its rows are all still there, and the photo too.
  reset();
  const kept = photo();
  seed(ME, { handle: "me", handle_fold: "ME", avatar_path: kept.path });
  reports.push({ reporter: ME, reported: THEM, reason: "spam", note: null, created: Date.now() });
  failOn = "delete reports";
  assertEquals((await call("DELETE", "/v1/profile", { token: MY_TOKEN })).status, 500);
  assertEquals([profiles.has(ME), reports.length, holds.size, deleted], [true, 1, 0, []]);
});

Deno.test("DELETE /v1/profile holds the handle it deletes, as a clear does: another account gets 409 held at once, and the account sets no new handle within the day (429 handle_cooldown with retryAt), then may take it back", async () => {
  reset();
  assertEquals((await save({ handle: "alice" })).status, 200);
  assertEquals((await call("DELETE", "/v1/profile", { token: MY_TOKEN })).status, 204);
  const nextAt = new Date(holds.get("AIICE")!.until - 13 * DAY).toISOString();
  // Nobody takes it the moment it is deleted.
  assertEquals(errorOf(await save({ handle: "alice" }, THEIR_TOKEN)), [409, "handle_taken", { reason: "held" }]);
  assertEquals((await call("GET", "/v1/handle/alice/available")).body, { available: false, reason: "held" });
  // The account itself: no new handle, and not its old one, within the day; its profile says when; a photo alone is fine.
  assertEquals((await call("GET", "/v1/profile", { token: MY_TOKEN })).body, { address: ME, handle: null, avatarUrl: null, hidden: false, handleChangeableAt: nextAt });
  for (const handle of ["bob", "alice"]) assertEquals(errorOf(await save({ handle })), [429, "handle_cooldown", { retryAt: nextAt }], handle);
  const pic = photo();
  const withPhoto = await save({ avatarUrl: pic.url });
  assertEquals([withPhoto.status, withPhoto.body.handleChangeableAt], [200, nextAt]);
  assertEquals(errorOf(await save({ handle: "bob" })), [429, "handle_cooldown", { retryAt: nextAt }], "a row made since doesn't reset the day");
  // Set, delete, set again can't cycle through handles: the second delete holds its handle too.
  age(DAY + 1000);
  assertEquals((await save({ handle: "alice" })).status, 200, "taken back a day later");
  assertEquals(holds.has("AIICE"), false);
  age(DAY + 1000);
  assertEquals((await call("DELETE", "/v1/profile", { token: MY_TOKEN })).status, 204);
  assertEquals(errorOf(await save({ handle: "carol" })), [429, "handle_cooldown", { retryAt: new Date(holds.get("AIICE")!.until - 13 * DAY).toISOString() }]);
});

Deno.test("a profile DyorHQ hid stays hidden when its owner deletes it and saves it again: its row is emptied, not deleted", async () => {
  reset();
  const pic = photo();
  seed(ME, { handle: "me_here", handle_fold: "MEHERE", avatar_path: pic.path, hidden: true, handle_changed_at: new Date(Date.now() - 3 * DAY) });
  reports.push({ reporter: ME, reported: THEM, reason: "spam", note: null, created: Date.now() });
  blocks.push({ blocker: ME, blocked: THEM, created: 1 });
  assertEquals((await call("DELETE", "/v1/profile", { token: MY_TOKEN })).status, 204);
  const row = profiles.get(ME);
  assertEquals([row?.hidden, row?.handle, row?.handle_fold, row?.avatar_path], [true, null, null, null]);
  assert(log.includes("empty profile") && !log.includes("delete profile"));
  assertEquals([holds.get("MEHERE")?.address, reports, blocks, deleted], [ME, [], [], [pic.path]]);
  // A day later the owner saves a handle and a photo again: still hidden from everyone else, shown to its owner.
  age(DAY + 1000);
  const again = photo();
  const saved = await save({ handle: "me_again", avatarUrl: again.url });
  assertEquals([saved.status, saved.body.handle, saved.body.avatarUrl, saved.body.hidden], [200, "me_again", again.url, true]);
  const q = `/v1/profiles?addresses=${ME}`;
  assertEquals((await call("GET", q)).body, { profiles: [] });
  assertEquals((await call("GET", q, { token: THEIR_TOKEN })).body, { profiles: [] });
  assertEquals((await call("GET", q, { token: MY_TOKEN })).body.profiles.map((p: { handle: string }) => p.handle), ["me_again"]);
  // A hidden row without a handle keeps its change time: nothing was given up, so nothing waits.
  reset();
  seed(ME, { hidden: true });
  assertEquals((await call("DELETE", "/v1/profile", { token: MY_TOKEN })).status, 204);
  assertEquals([profiles.get(ME)?.hidden, profiles.get(ME)?.handle_changed_at, holds.size], [true, null, 0]);
  assertEquals((await save({ handle: "fresh" })).status, 200);
});

Deno.test("DyorHQ's take-downs, as API-lite §18 writes them, stick: a handle held for no account is 409 held to its former owner too, and a photo whose upload is marked rejected is 400 bad_image (rejected) when sent again", async () => {
  reset();
  const pic = photo();
  seed(ME, { handle: "imposter", handle_fold: "IMPOSTER", avatar_path: pic.path, handle_changed_at: new Date(Date.now() - 3 * DAY) });
  // The owner's SQL: the fold held for an address no key signs for (not a valid account key), until 'infinity'; the
  // handle taken off; the upload's ticket marked rejected and the photo taken off.
  const NOBODY = `G${"A".repeat(55)}`;
  assertEquals(StrKey.isValidEd25519PublicKey(NOBODY), false);
  holds.set("IMPOSTER", { address: NOBODY, until: Infinity });
  Object.assign(profiles.get(ME)!, { handle: null, handle_fold: null, avatar_path: null });
  tickets.get(pic.path)!.status = "rejected";
  assertEquals(errorOf(await save({ handle: "imposter" })), [409, "handle_taken", { reason: "held" }]);
  assertEquals(errorOf(await save({ handle: "imp0ster" })), [409, "handle_taken", { reason: "held" }], "a look-alike too");
  assertEquals((await call("GET", "/v1/handle/imposter/available", { token: MY_TOKEN })).body, { available: false, reason: "held" });
  assertEquals(errorOf(await save({ avatarUrl: pic.url })), [400, "bad_image", { state: "rejected" }]);
  // The hold for nobody isn't the account's own: another handle is not held back by it.
  assertEquals((await save({ handle: "someone_else" })).status, 200);
});

// ------------------------------------------------------------------------------------------------ limits

Deno.test("profile writes count in profile (10 a minute per account) and reports in report (5), both refused when the counter can't answer; blocks count in block (30) and go through when it can't", async () => {
  reset();
  for (let i = 0; i < 10; i++) assertEquals((await save({})).status, 200, `write ${i + 1}`);
  const over = await save({});
  assertEquals([over.status, over.body.error.code], [429, "rate_limited"]);
  assertEquals((await call("DELETE", "/v1/profile", { token: MY_TOKEN })).status, 429, "DELETE shares the profile class");
  assertEquals((await save({}, THEIR_TOKEN)).status, 200, "another account has its own");
  reset();
  for (let i = 0; i < 5; i++) assertEquals((await call("POST", "/v1/reports", { token: MY_TOKEN, body: { address: THEM, reason: "spam" } })).status, 204);
  assertEquals((await call("POST", "/v1/reports", { token: MY_TOKEN, body: { address: THEM, reason: "spam" } })).status, 429);
  reset();
  for (let i = 0; i < 30; i++) assertEquals((await call("POST", "/v1/blocks", { token: MY_TOKEN, body: { address: THEM } })).status, 204);
  assertEquals((await call("DELETE", `/v1/blocks/${THEM}`, { token: MY_TOKEN })).status, 429, "unblocking shares the block class");
  // The counter down: profile writes, deletion and reports refused; blocks go through.
  reset();
  rates.down = true;
  assertEquals((await save({ handle: "alice" })).status, 429);
  assertEquals((await call("DELETE", "/v1/profile", { token: MY_TOKEN })).status, 429);
  assertEquals((await call("POST", "/v1/reports", { token: MY_TOKEN, body: { address: THEM, reason: "spam" } })).status, 429);
  assertEquals((await call("POST", "/v1/blocks", { token: MY_TOKEN, body: { address: THEM } })).status, 204);
  assertEquals((await call("DELETE", `/v1/blocks/${THEM}`, { token: MY_TOKEN })).status, 204);
  assertEquals([writes(), reports, profiles.has(ME)], [[], [], false]);
});

// ------------------------------------------------------------------------------------------------ the SQL on Postgres

Deno.test("every statement the stand-in answers for profiles.ts and media.ts is run on Postgres by profiles_test.sql, with the same text", async () => {
  const file = await Deno.readTextFile(new URL("../sql/profiles_test.sql", import.meta.url));
  const text = file.replace(/--[^\n]*/g, "").replace(/\s+/g, " ");
  for (const [name, statement] of Object.entries(STATEMENTS)) {
    // Each parameter is numbered there ($1, $2, …), as the API's driver numbers them.
    const pattern = statement.split("?").map((part) => part.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join("\\$[0-9]+");
    assert(new RegExp(pattern).test(text), `profiles_test.sql doesn't run ${name}: ${statement}`);
  }
});
