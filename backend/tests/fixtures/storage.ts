// Stand-ins for the upload checks' tests (backend/tests/unit/media_verify.test.ts, launch.test.ts, watch.test.ts):
// Supabase Storage's authenticated object read, as _shared/media.ts asks it (a range for the first bytes), and the
// statement media.ts reads an upload's ticket with.

/** A 1×1 PNG. */
export const PNG = Uint8Array.from(atob("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="), (c) => c.charCodeAt(0));

/** The statement media.ts reads a ticket with, as the fake postgres.js writes it (parameters as "?"): the seconds after
 *  which an upload URL has surely expired, then the path. */
export const TICKET =
  "select content_type, bytes, status, created_at < now() - make_interval(secs => ?) as expired from lite.media_uploads where path = ?";

/** An object as the fake Storage holds it: its content type and bytes. `size`, when given, is the object's size, of
 *  which `bytes` are only the start (no test needs 30 MB in memory). `ignoresRange` answers a range with the whole
 *  object (200), as a server that doesn't take ranges does: a body streamed in chunks of 64 KiB (`bytes` first, then
 *  zeros up to `size`), only as the reader asks for them, and `served` counts the chunks handed out and records whether
 *  the reader cancelled the rest. */
export interface StoredObject {
  type: string;
  bytes: Uint8Array;
  size?: number;
  ignoresRange?: boolean;
  served?: { chunks: number; cancelled: boolean };
}

/** The chunk size of a streamed body, as a network read hands it over. */
const CHUNK = 64 * 1024;

/** The whole object as a stream that makes each chunk only when the reader asks for it (no read-ahead), recording in
 *  `object.served` what it handed out. */
function streamed(object: StoredObject, size: number): ReadableStream<Uint8Array> {
  const served: { chunks: number; cancelled: boolean } = (object.served = { chunks: 0, cancelled: false });
  let sent = 0;
  return new ReadableStream<Uint8Array>({
    pull(controller) {
      if (sent >= size) return controller.close();
      const chunk = new Uint8Array(Math.min(CHUNK, size - sent));
      chunk.set(object.bytes.subarray(sent, sent + chunk.length));
      sent += chunk.length;
      served.chunks++;
      controller.enqueue(chunk);
    },
    cancel() {
      served.cancelled = true;
    },
  }, { highWaterMark: 0 });
}

/** What Storage answers GET /storage/v1/object/<bucket>/<path> with: 206 and content-range for a range, 416 with
 *  "bytes *\/0" for an empty object, 200 and content-length for no range (or one ignored), and for nothing stored 404
 *  or, as older Storage versions do, 400 with {statusCode: "404"}. */
export function storageObject(object: StoredObject | undefined, range: string | null, opts: { notFoundAs400?: boolean } = {}): Response {
  if (!object) {
    const body = { statusCode: "404", error: "not_found", message: "Object not found" };
    return Response.json(body, { status: opts.notFoundAs400 ? 400 : 404 });
  }
  const size = object.size ?? object.bytes.length;
  const asked = range === null ? null : /^bytes=([0-9]+)-([0-9]+)$/.exec(range);
  if (object.ignoresRange) {
    return new Response(streamed(object, size), { status: 200, headers: { "content-type": object.type, "content-length": String(size) } });
  }
  if (asked === null) {
    return new Response(object.bytes.slice(), { status: 200, headers: { "content-type": object.type, "content-length": String(size) } });
  }
  const start = Number(asked[1]);
  if (start >= size) return new Response(null, { status: 416, headers: { "content-range": `bytes */${size}` } });
  const end = Math.min(Number(asked[2]), size - 1);
  return new Response(object.bytes.slice(start, end + 1), {
    status: 206,
    headers: { "content-type": object.type, "content-range": `bytes ${start}-${end}/${size}` },
  });
}
