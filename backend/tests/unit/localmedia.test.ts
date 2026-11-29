// The local media stand-in (docs/DESIGN-stellar-parity.md §6.9, §6.17, §12.5; docs/API-lite.md §12; WP-16): it answers
// on testnet with LITE_LOCAL_STORAGE_DIR only, and is refused on mainnet; an upload's token is an HMAC of its path, size
// and expiry under LITE_JWT_SECRET, valid 10 minutes; a path takes one file; the content type must be the path's and
// the size at most the ticket's; reads answer the stored bytes and their type with nosniff, and nothing outside the
// directory; a stored file is checked against its ticket as on Storage (an SVG sent as a PNG is rejected and deleted).
// The routes run through the API's own handler, without a session.
import { assert, assertEquals, assertRejects } from "jsr:@std/assert@1";
import { fakeSql, goOffline, JWT_SECRET, setTestEnv, USER } from "../fixtures/routes/harness.ts";
import { PNG, TICKET } from "../fixtures/storage.ts";

setTestEnv();
goOffline();
const DIR = await Deno.makeTempDir({ prefix: "lite-media-test-" });
const PUBLIC_BASE = "http://127.0.0.1:21600/lite";
Deno.env.set("LITE_LOCAL_STORAGE_DIR", DIR);
Deno.env.set("LITE_PUBLIC_BASE", PUBLIC_BASE);
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
/** lite.media_uploads in memory: each ticket the API reserves, as media.ts reads it back, with the checks' updates. */
const tickets = new Map<string, { content_type: string; bytes: number; status: string; expired: boolean; actual_bytes: number | null; deleted: boolean }>();
replaceSql(fakeSql((q, p) => {
  if (q.startsWith("select lite.reserve_media_upload(")) {
    tickets.set(String(p[1]), { content_type: String(p[2]), bytes: Number(p[3]), status: "issued", expired: false, actual_bytes: null, deleted: false });
    return [{ refusal: null }];
  }
  if (q === TICKET) {
    const t = tickets.get(String(p[1]));
    return t ? [t] : [];
  }
  if (q.startsWith("update lite.media_uploads set ")) {
    // The path is always the last parameter; "and status = 'issued'" changes only a ticket still issued.
    const t = tickets.get(String(p[p.length - 1]));
    if (t && (!q.endsWith("and status = 'issued'") || t.status === "issued")) {
      t.status = /set status = '([a-z]+)'/.exec(q)?.[1] ?? t.status;
      if (q.includes("actual_bytes = ?")) t.actual_bytes = Number(p[0]);
      if (q.includes("deleted_at = now()")) t.deleted = true;
    }
    return [];
  }
  // A rejected picture is taken off any launch and its uploader's profile photo, and a verified one set on a listed
  // launch made on it: none here.
  if (q.startsWith("update lite.launch_metadata set image = null") || q.startsWith("update lite.launches set image_url = null")) return [];
  if (q.startsWith("update lite.profiles set avatar_path = null")) return [];
  if (q.startsWith("update lite.launches set image_url = ?, updated_at = now() where uri = ? and creator = ? and listed and image_url is null")) return [];
  throw new Error(`unexpected query: ${q}`);
}));
const { ApiError } = await import("../../supabase/functions/_shared/http.ts");
const { env } = await import("../../supabase/functions/_shared/env.ts");
const local = await import("../../supabase/functions/_shared/localmedia.ts");
const media = await import("../../supabase/functions/_shared/media.ts");
const { handle } = await import("../../supabase/functions/lite/index.ts");

const ME = USER.publicKey();
const NOW = Date.UTC(2026, 9, 14, 14, 0);

/** Runs `fn` with these variables set (undefined: unset), then puts every one back. */
async function withEnv<T>(vars: Record<string, string | undefined>, fn: () => Promise<T>): Promise<T> {
  const before = Object.fromEntries(Object.keys(vars).map((k) => [k, Deno.env.get(k)]));
  const apply = (vs: Record<string, string | undefined>) => {
    for (const [k, v] of Object.entries(vs)) v === undefined ? Deno.env.delete(k) : Deno.env.set(k, v);
  };
  apply(vars);
  try {
    return await fn();
  } finally {
    apply(before);
  }
}

/** A request to the API, as the phone (or the e2e test) sends it to a URL the API handed out. */
async function send(
  url: string,
  init: RequestInit = {},
): Promise<{ status: number; type: string | null; cache: string | null; sniff: string | null; bytes: Uint8Array; error: string | null }> {
  const res = await handle(new Request(url, init));
  const bytes = new Uint8Array(await res.arrayBuffer());
  const type = res.headers.get("content-type");
  const error = type?.startsWith("application/json") && res.status >= 400 ? JSON.parse(new TextDecoder().decode(bytes)).error.code : null;
  return { status: res.status, type, cache: res.headers.get("cache-control"), sniff: res.headers.get("x-content-type-options"), bytes, error };
}

const put = (url: string, body: Uint8Array<ArrayBuffer>, type = "image/png") => send(url, { method: "PUT", headers: { "content-type": type }, body });

Deno.test("the stand-in: on testnet with LITE_LOCAL_STORAGE_DIR, its base the Debug build's pinned one; refused on mainnet", async () => {
  assert(local.localMediaEnabled());
  assertEquals(media.mediaBase(), `${PUBLIC_BASE}/v1/local-media/lite-media/`);
  const path = `uploads/${ME}/${crypto.randomUUID()}.png`;
  const token = await local.signUploadToken(path, PNG.length);
  for (const vars of [{ LITE_NETWORK: "mainnet" }, { LITE_LOCAL_STORAGE_DIR: undefined }]) {
    await withEnv(vars, async () => {
      assertEquals(local.localMediaEnabled(), false);
      assertEquals((await put(`${PUBLIC_BASE}/v1/local-media/upload/${token}`, PNG)).status, 404);
      assertEquals((await send(`${PUBLIC_BASE}/v1/local-media/lite-media/${path}`)).error, "not_found");
    });
  }
  // Mainnet refuses the settings themselves.
  await withEnv({ LITE_NETWORK: "mainnet" }, () => {
    let refused = false;
    try {
      env.localStorageDir;
    } catch {
      refused = true;
    }
    assert(refused, "LITE_LOCAL_STORAGE_DIR is refused on mainnet");
    return Promise.resolve();
  });
  assertEquals(await Array.fromAsync(Deno.readDir(DIR)), [], "nothing was stored");
});

Deno.test("tokens: an HMAC of path, size and expiry under LITE_JWT_SECRET, valid 10 minutes", async () => {
  const path = `uploads/${ME}/${crypto.randomUUID()}.mp4`;
  const token = await local.signUploadToken(path, 1_000, NOW);
  assertEquals(await local.readUploadToken(token, NOW + 599_000), { path, maxBytes: 1_000, expiresAt: NOW / 1000 + 600 });
  const refused = async (t: string, now = NOW) => {
    const e = await assertRejects(() => local.readUploadToken(t, now), ApiError);
    assertEquals([e.status, e.code], [401, "unauthorized"], t);
  };
  await refused(token, NOW + 600_000);
  const [payload, mac] = token.split(".");
  const other = btoa(JSON.stringify({ p: `uploads/${ME}/${crypto.randomUUID()}.mp4`, n: 1_000, e: NOW / 1000 + 600 })).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
  await refused(`${other}.${mac}`);
  await refused(`${payload}.${mac.slice(0, -2)}AA`);
  await refused(`${payload}.${mac}.x`);
  await refused(payload);
  await refused("not-a-token");
  // Signed under another secret.
  const foreign = await withEnv({ LITE_JWT_SECRET: `${JWT_SECRET}-other` }, () => local.signUploadToken(path, 1_000, NOW));
  await refused(foreign);
  // A path outside lite-media's folders is never granted, however it was signed.
  await refused(await local.signUploadToken("uploads/../../etc/passwd", 1_000, NOW));
  await refused(await local.signUploadToken(`avatars/${ME}/${crypto.randomUUID()}.png`, 1_000, NOW));
});

Deno.test("an upload ticket on the local stack: URLs on LITE_PUBLIC_BASE; the upload lands, is served with its type, and only once", async () => {
  const ticket = await media.signedUpload(ME, "image/png", PNG.length);
  assert(ticket.uploadUrl.startsWith(`${PUBLIC_BASE}/v1/local-media/upload/`), ticket.uploadUrl);
  assertEquals(ticket.publicUrl, `${PUBLIC_BASE}/v1/local-media/lite-media/${ticket.path}`);
  assertEquals((await put(ticket.uploadUrl, PNG)).status, 204);
  const read = await send(ticket.publicUrl);
  assertEquals([read.status, read.type, read.cache, read.sniff], [200, "image/png", "public, max-age=31536000, immutable", "nosniff"]);
  assertEquals(read.bytes, PNG);
  // Write-once: a second PUT to the same path is refused, and the first file stays.
  const again = await put(ticket.uploadUrl, PNG.slice(0, 20));
  assertEquals([again.status, again.error], [409, "already_uploaded"]);
  assertEquals((await send(ticket.publicUrl)).bytes, PNG);
});

Deno.test("an upload must name the path's content type and fit the ticket's size; a refused one leaves nothing behind", async () => {
  const ticket = await media.signedUpload(ME, "image/png", PNG.length);
  for (const type of ["image/jpeg", "application/octet-stream", ""]) {
    const wrong = await put(ticket.uploadUrl, PNG, type);
    assertEquals([wrong.status, wrong.error], [400, "bad_type"], type);
  }
  const big = new Uint8Array(PNG.length + 1);
  assertEquals((await put(ticket.uploadUrl, big)).error, "too_large");
  // Streamed without a length: refused as it passes the size.
  const stream = new ReadableStream<Uint8Array>({
    start(c) {
      c.enqueue(PNG);
      c.enqueue(new Uint8Array(1));
      c.close();
    },
  });
  assertEquals((await send(ticket.uploadUrl, { method: "PUT", headers: { "content-type": "image/png" }, body: stream })).error, "too_large");
  assertEquals((await send(ticket.publicUrl)).error, "not_found");
  assertEquals((await put(ticket.uploadUrl, PNG)).status, 204);
  const dir = `${DIR}/uploads/${ME}`;
  const files = (await Array.fromAsync(Deno.readDir(dir))).map((e) => e.name);
  assert(files.every((f) => !f.endsWith(".part")), `no partial file is left: ${files.join(", ")}`);
});

Deno.test("an upload that isn't what its ticket said lands (the upload checks only the declared type and size), then is rejected when checked: deleted and no longer served", async () => {
  const svg = new TextEncoder().encode('<svg xmlns="http://www.w3.org/2000/svg"/>');
  const ticket = await media.signedUpload(ME, "image/png", svg.length);
  assertEquals((await put(ticket.uploadUrl, svg, "image/png")).status, 204);
  assertEquals(await media.checkUpload(ticket.path), "rejected");
  assertEquals([tickets.get(ticket.path)?.status, tickets.get(ticket.path)?.actual_bytes, tickets.get(ticket.path)?.deleted], ["rejected", svg.length, true]);
  assertEquals((await send(ticket.publicUrl)).error, "not_found");
  // Settled: asked again, it stays rejected, even with a real PNG stored at the path since.
  await Deno.writeFile(`${DIR}/${ticket.path}`, PNG);
  assertEquals(await media.checkUpload(ticket.path), "rejected");
  // A real PNG fits its ticket: verified with its size, and still served.
  const png = await media.signedUpload(ME, "image/png", PNG.length);
  assertEquals(await media.checkUpload(png.path), "pending", "nothing uploaded yet");
  assertEquals(tickets.get(png.path)?.status, "issued", "still open: its link hasn't expired");
  assertEquals((await put(png.uploadUrl, PNG)).status, 204);
  assertEquals(await media.checkUpload(png.path), "ok");
  assertEquals([tickets.get(png.path)?.status, tickets.get(png.path)?.actual_bytes, tickets.get(png.path)?.deleted], ["verified", PNG.length, false]);
  assertEquals((await send(png.publicUrl)).bytes, PNG);
  // Deleting where nothing is stored (already deleted, or never uploaded) is already done, as Storage's 404 is.
  await local.removeLocal(ticket.path);
  await local.removeLocal(ticket.path);
  await local.removeLocal(`uploads/${ME}/${crypto.randomUUID()}.png`);
  assertEquals(await local.inspectLocal(ticket.path), null);
});

Deno.test("tickets are issued for images only while Moments are off: a video is 400 bad_media, and no ticket is reserved", async () => {
  for (const type of ["video/mp4", "video/quicktime"]) {
    const before = tickets.size;
    const e = await assertRejects(() => media.signedUpload(ME, type, 1_000), ApiError);
    assertEquals([e.status, e.code], [400, "bad_media"], type);
    assertEquals(tickets.size, before, type);
  }
});

Deno.test("expired or forged upload links: 401 unauthorized, nothing stored", async () => {
  const path = `uploads/${ME}/${crypto.randomUUID()}.png`;
  const expired = await local.signUploadToken(path, PNG.length, Date.now() - 601_000);
  const r = await put(`${PUBLIC_BASE}/v1/local-media/upload/${expired}`, PNG);
  assertEquals([r.status, r.error], [401, "unauthorized"]);
  const forged = await withEnv({ LITE_JWT_SECRET: `${JWT_SECRET}-other` }, () => local.signUploadToken(path, PNG.length));
  assertEquals((await put(`${PUBLIC_BASE}/v1/local-media/upload/${forged}`, PNG)).error, "unauthorized");
  assertEquals((await send(`${PUBLIC_BASE}/v1/local-media/lite-media/${path}`)).error, "not_found");
});

Deno.test("reads: only lite-media's paths, never outside the directory", async () => {
  await Deno.writeTextFile(`${DIR}/secret.txt`, "outside lite-media's paths");
  for (const p of ["secret.txt", "uploads/../secret.txt", "uploads/%2E%2E/secret.txt", `uploads/${ME}/..%2F..%2Fsecret.txt`, `uploads/${ME}/x.png`]) {
    const r = await send(`${PUBLIC_BASE}/v1/local-media/lite-media/${p}`);
    assertEquals(r.status, 404, p);
    assert(!new TextDecoder().decode(r.bytes).includes("outside lite-media"), p);
  }
});

Deno.test("the API's own metadata JSON on the local stack: written once, served as application/json", async () => {
  const path = `launches/${ME}/${crypto.randomUUID()}.json`;
  const url = await media.putPublicObject(path, JSON.stringify({ name: "Accra" }), "application/json");
  assertEquals(url, `${PUBLIC_BASE}/v1/local-media/lite-media/${path}`);
  const read = await send(url);
  assertEquals([read.status, read.type, JSON.parse(new TextDecoder().decode(read.bytes))], [200, "application/json", { name: "Accra" }]);
  const e = await assertRejects(() => media.putPublicObject(path, "{}", "application/json"), ApiError);
  assertEquals([e.status, e.code], [409, "already_uploaded"]);
});

Deno.test("cleanup: the test's media directory", async () => {
  await Deno.remove(DIR, { recursive: true });
});
