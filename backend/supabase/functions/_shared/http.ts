// Minimal HTTP plumbing for the Lite API: JSON in/out, typed errors, a tiny router, and the rule for which address a
// request came from (the rate limits in ratelimit.ts and the sponsorship caps in sponsor.ts count against it).

export class ApiError extends Error {
  constructor(public status: number, public code: string, message: string, public detail?: unknown) {
    super(message);
  }
}

export const bad = (code: string, message: string, detail?: unknown) => new ApiError(400, code, message, detail);
export const unauthorized = (message = "Sign in again.") => new ApiError(401, "unauthorized", message);
export const forbidden = (code: string, message: string) => new ApiError(403, code, message);
export const notFound = (what: string) => new ApiError(404, "not_found", `${what} not found.`);
/** A route that is registered in its final place but not written yet. */
export const notImplemented = () => new ApiError(501, "not_implemented", "This isn't available yet.");

/** Public reads (config, fees, markets) may be cached for 30 s (docs/DESIGN-stellar-parity.md §6.0). */
export const PUBLIC_CACHE = { "cache-control": "public, max-age=30" };

/** A viewer route's public view (no token, ?address=) may be cached for 15 s (§6.0). */
export const PUBLIC_VIEW_CACHE = { "cache-control": "public, max-age=15" };

/** A public view that may be cached for only `seconds` more, a whole number from 0 to 15: a v2 launch's state, answered
 *  from launch-wide reads the API may already have kept part of their 15 s (lite/index.ts), so a cache downstream never
 *  keeps it past 15 s from when they were read. */
export function publicViewCacheFor(seconds: number): Record<string, string> {
  return { "cache-control": `public, max-age=${seconds}` };
}

export function json(body: unknown, status = 200, headers: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(body, (_k, v) => (typeof v === "bigint" ? v.toString() : v)), {
    status,
    headers: { "content-type": "application/json; charset=utf-8", "cache-control": "no-store", ...headers },
  });
}

/** The answer to a request that failed. An error that isn't an ApiError is logged as one line, its stack with the URLs
 *  stripped (errorText), never as the error object: a database driver's error carries the statement and its
 *  parameters, an HTTP client's its request (URL, headers), and logging the object would print them. */
export function errorResponse(err: unknown): Response {
  if (err instanceof ApiError) {
    return json({ error: { code: err.code, message: err.message, detail: clientDetail(err) } }, err.status);
  }
  console.error("unhandled", errorText(err, 500, true));
  return json({ error: { code: "internal", message: "Something went wrong on our side. Try again." } }, 500);
}

/** An error's detail as a client sees it. An RPC client's own error text (`detail.raw` of rpc_unavailable, and of any
 *  5xx) can carry the RPC's URL, a keyed provider's included: it is logged here, URLs stripped, and never answered.
 *  A refused simulation keeps its `raw` (the contract's error, which the phone and the fixtures read). */
function clientDetail(err: ApiError): unknown {
  const d = err.detail;
  if (d === null || d === undefined) return null;
  const internal = err.code === "rpc_unavailable" || err.status >= 500;
  if (!internal || typeof d !== "object" || Array.isArray(d) || !("raw" in d)) return d;
  const { raw, ...rest } = d as Record<string, unknown>;
  console.warn(`${err.code}:`, redactUrls(String(raw)).slice(0, 300));
  return Object.keys(rest).length > 0 ? rest : null;
}

/** A URL as redactUrls finds it: a scheme of at most 32 characters, "://", and everything up to a space, a quote or an
 *  angle bracket. The scheme's bound keeps the cost of a long text in proportion to its length: an unbounded scheme
 *  would, from each of its letters, run to the end of a long run of letters with no "://" after it and back, so a
 *  100,000-letter message would take seconds. When more than 32 letters run straight into "://", the ones before the
 *  last 32 stay; the URL itself, and the key or password in it, is still replaced. */
const URL_TEXT = /[a-z][a-z0-9+.-]{0,31}:\/\/[^\s'"`<>]*/gi;

/** `text` with every URL in it replaced by "<url>", so a keyed RPC or provider URL, or a database URL with its
 *  password, never reaches a log line. With `keepFileUrls`, a `file:` URL (a stack frame's module) stays as it is, so a
 *  stack keeps saying where it was thrown; any other URL written inside it, a second `file:` one included, is still
 *  replaced, in one pass over the file URL's text, so the cost stays in proportion to the text's length. */
export function redactUrls(text: string, opts: { keepFileUrls?: boolean } = {}): string {
  return text.replace(URL_TEXT, (url) => {
    if (opts.keepFileUrls && /^file:/i.test(url)) return url.slice(0, 5) + url.slice(5).replace(URL_TEXT, "<url>");
    return "<url>";
  });
}

/** How much of an error's text errorText reads at most, so describing a very long message (a database error quoting
 *  the value it refused, a URL parser quoting its input) costs no more than describing one of this length. */
const ERROR_TEXT_READ = 4_000;

/** What a log line or a job's result says about `err`: its message (or, with `stack`, its stack, which starts with the
 *  error's kind and message), or the text of anything thrown that isn't an error; URLs replaced (redactUrls, stack
 *  frames' file URLs kept), at most `max` characters, and never more than the first ERROR_TEXT_READ characters of the
 *  text. Nothing else of the error is read: a database driver's error carries the statement, its parameters and the
 *  row it names, an HTTP client's its request's URL and headers, and none of that is ever written; a database error's
 *  message can still quote the one value the database refused. A value that can't even be turned into text gives a
 *  fixed phrase, so describing an error never throws. Text without a URL in it comes out as it went in. */
export function errorText(err: unknown, max = 200, stack = false): string {
  let text: string;
  try {
    const e = err as { stack?: unknown; message?: unknown } | null | undefined;
    if (stack && typeof e?.stack === "string") text = e.stack;
    else if (typeof e?.message === "string") text = e.message;
    else text = String(err);
  } catch {
    text = "an error that can't be described";
  }
  // Cut before the URLs are replaced, and again after. A URL the first cut runs through keeps its start, so it is still
  // found and replaced, key and all (cut before its "://", only part of its scheme is left); the second cut counts what
  // is left once each URL is "<url>".
  return redactUrls(text.slice(0, ERROR_TEXT_READ), { keepFileUrls: stack }).slice(0, max);
}

/** `value` with every string in it, at any depth of arrays and plain objects, passed through redactUrls; everything
 *  else stays as it is. For results that are stored or answered as JSON (the indexer's job results): redacting the
 *  JSON text instead could cut a URL's closing escaped quote and leave text that no longer parses. */
export function redactDeep(value: unknown): unknown {
  if (typeof value === "string") return redactUrls(value);
  if (Array.isArray(value)) return value.map(redactDeep);
  if (value !== null && typeof value === "object") {
    const proto = Object.getPrototypeOf(value);
    if (proto !== Object.prototype && proto !== null) return value;
    return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, redactDeep(v)]));
  }
  return value;
}

/** Sign-in's routes (lite/routes/auth.ts) read a body that isn't a JSON object as one with no fields, so their 400 names
 *  the field that is missing. */
const SIGN_IN = /\/v1\/auth\//;

/** The JSON object a request carries; an empty body reads as {}. Other JSON (null, an array, a string, a number) is
 *  400 bad_arg, so no handler reads a field of something that has none; on sign-in's routes it reads as {}. */
export async function readJson<T = Record<string, unknown>>(req: Request): Promise<T> {
  const text = await req.text();
  if (text.length > 64 * 1024) throw bad("too_large", "Request body is too large.");
  if (!text) return {} as T;
  let body: unknown;
  try {
    body = JSON.parse(text);
  } catch {
    throw bad("bad_json", "Request body is not valid JSON.");
  }
  if (body !== null && typeof body === "object" && !Array.isArray(body)) return body as T;
  if (SIGN_IN.test(new URL(req.url).pathname)) return {} as T;
  throw bad("bad_arg", "The request body must be a JSON object.");
}

export type Handler = (ctx: { req: Request; params: Record<string, string>; url: URL }) => Promise<Response>;

/** Runs after a request matched `route` ("GET /v1/account") and before its handler. Throwing answers the request. */
export type Guard = (req: Request, route: string) => Promise<void>;

interface Route {
  spec: string;
  method: string;
  parts: string[];
  handler: Handler;
}

export interface Match {
  spec: string;
  params: Record<string, string>;
  handler: Handler;
}

/** Routes like "GET /v1/launches/:token". A last segment "*name" takes the rest of the path, one segment or more. The
 *  path is matched from its "/v1/" segment, so the same table works behind Supabase's /functions/v1/<name>/ prefix
 *  and when served locally. The first route registered that matches wins. */
export class Router {
  private routes: Route[] = [];
  private guard: Guard | null = null;

  on(spec: string, handler: Handler): this {
    const [method, path] = spec.split(" ");
    this.routes.push({ spec, method, parts: path.split("/").filter(Boolean), handler });
    return this;
  }

  /** Checks every request a route matched before the route's handler runs. */
  before(guard: Guard): this {
    this.guard = guard;
    return this;
  }

  /** Every route, in the order they match. */
  get specs(): string[] {
    return this.routes.map((r) => r.spec);
  }

  /** The route a request for `pathname` reaches, or null. A segment whose percent-encoding doesn't decode (a lone "%",
   *  "%ZZ", a cut-off or invalid UTF-8 sequence) is 400 bad_arg whatever the route table holds, so such a path gets
   *  the same answer whichever route it was meant for, and no route sees it. */
  match(method: string, pathname: string): Match | null {
    const all = pathname.split("/").filter(Boolean);
    // Supabase serves this function under /functions/v1/<name>/ (or /<name>/ inside the runtime): the API's own
    // "v1" is the last one.
    const start = all.lastIndexOf("v1");
    const parts = start >= 0 ? all.slice(start) : all;
    parts.forEach(decodeSegment);
    for (const r of this.routes) {
      if (r.method !== method) continue;
      const params = matchParts(r.parts, parts);
      if (params) return { spec: r.spec, params, handler: r.handler };
    }
    return null;
  }

  /** Answers every request, a refusal included: matching runs inside the try, so a path that can't be decoded is
   *  answered as its ApiError (400) like any other, rather than rejecting. */
  async handle(req: Request): Promise<Response> {
    try {
      const url = new URL(req.url);
      const m = this.match(req.method, url.pathname);
      if (!m) return errorResponse(new ApiError(404, "no_route", `No route for ${req.method} ${url.pathname}`));
      if (this.guard) await this.guard(req, m.spec);
      return await m.handler({ req, params: m.params, url });
    } catch (err) {
      return errorResponse(err);
    }
  }
}

/** A path segment, percent-decoded; one that doesn't decode is 400 bad_arg (decodeURIComponent's URIError would
 *  otherwise escape as a 500). */
function decodeSegment(segment: string): string {
  try {
    return decodeURIComponent(segment);
  } catch {
    throw bad("bad_arg", "The request path isn't valid.");
  }
}

function matchParts(pattern: string[], parts: string[]): Record<string, string> | null {
  const rest = pattern.length > 0 && pattern[pattern.length - 1].startsWith("*");
  if (rest ? parts.length < pattern.length : parts.length !== pattern.length) return null;
  const params: Record<string, string> = {};
  for (let i = 0; i < pattern.length; i++) {
    const p = pattern[i];
    if (p.startsWith("*")) {
      // The rest, segment by segment: none may decode to a separator or step out of the directory.
      const segments = parts.slice(i).map(decodeSegment);
      if (segments.some((s) => s.includes("/") || s === "." || s === "..")) return null;
      params[p.slice(1)] = segments.join("/");
      break;
    }
    if (p.startsWith(":")) params[p.slice(1)] = decodeSegment(parts[i]);
    else if (p !== parts[i]) return null;
  }
  return params;
}

/** An IPv4 address in dotted decimal, each part 0-255 without leading zeros. */
const IPV4 = /^(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])(\.(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])){3}$/;
const HEXTET = /^[0-9a-fA-F]{1,4}$/;

/** The eight 16-bit groups of an IPv6 address written as a literal (with "::" and a dotted IPv4 tail allowed), or null
 *  for anything else. A zone id ("%lo0") is not part of a literal, and nothing longer than 45 characters (the longest
 *  form, with an IPv4 tail) is one. */
function ipv6Groups(text: string): number[] | null {
  if (text.length > 45 || !/^[0-9a-fA-F:.]+$/.test(text)) return null;
  const halves = text.split("::");
  if (halves.length > 2) return null;
  // One side of "::": hextets, and a dotted IPv4 tail only at the very end of the address.
  const side = (part: string, last: boolean): number[] | null => {
    if (part === "") return [];
    const groups: number[] = [];
    const pieces = part.split(":");
    for (let i = 0; i < pieces.length; i++) {
      const p = pieces[i];
      if (last && i === pieces.length - 1 && IPV4.test(p)) {
        const [a, b, c, d] = p.split(".").map(Number);
        groups.push((a << 8) | b, (c << 8) | d);
      } else if (HEXTET.test(p)) groups.push(parseInt(p, 16));
      else return null;
    }
    return groups;
  };
  if (halves.length === 1) {
    const all = side(halves[0], true);
    return all && all.length === 8 ? all : null;
  }
  const head = side(halves[0], false);
  const tail = side(halves[1], true);
  if (!head || !tail || head.length + tail.length > 7) return null;
  return [...head, ...new Array(8 - head.length - tail.length).fill(0), ...tail];
}

/** Whether `text` is an IPv4 or IPv6 literal, exactly: no port, no zone id, no list, no spaces. */
export function isIpLiteral(text: string): boolean {
  return IPV4.test(text) || ipv6Groups(text) !== null;
}

/** The caller's IP, for the rate limits and the sponsorship caps (sponsor.ts keeps only its HMAC). Cloudflare, in front
 *  of the hosted functions, sets cf-connecting-ip to the address that connected to it, whatever the request said: when
 *  it is there it is the answer, provided it is an IP literal; a value that isn't one gives "unknown" (never the
 *  fallback below), so made-up values can't each open a counter of their own. Without it, the right-most
 *  X-Forwarded-For entry, the hop the nearest proxy appended, when that is an IP literal; every entry before it is
 *  whatever the caller sent, so none of those is ever taken. "unknown" otherwise. No other header (X-Real-IP,
 *  True-Client-IP, Forwarded, ...) is ever read: a caller can set any of them. */
export function clientIp(req: Request): string {
  const edge = req.headers.get("cf-connecting-ip")?.trim();
  if (edge) return isIpLiteral(edge) ? edge : "unknown";
  const forwarded = (req.headers.get("x-forwarded-for") ?? "").split(",").map((s) => s.trim()).filter((s) => s !== "");
  const nearest = forwarded.at(-1);
  return nearest !== undefined && isIpLiteral(nearest) ? nearest : "unknown";
}

/** The group of addresses a per-IP rate limit counts `ip` (clientIp's answer) in: an IPv4 address alone; an
 *  IPv4-mapped IPv6 address (::ffff:a.b.c.d) as that IPv4 address; any other IPv6 address as its /64 prefix
 *  ("2001:db8:1:2::/64"), since one connection is routinely given a whole /64 and can move through it at will.
 *  "unknown" stays "unknown". The sponsorship caps keep the whole address (sponsor.ts). */
export function ipBucket(ip: string): string {
  if (IPV4.test(ip)) return ip;
  const g = ipv6Groups(ip);
  if (!g) return ip;
  if (g.slice(0, 5).every((x) => x === 0) && g[5] === 0xffff) return [g[6] >> 8, g[6] & 0xff, g[7] >> 8, g[7] & 0xff].join(".");
  return `${g.slice(0, 4).map((x) => x.toString(16)).join(":")}::/64`;
}

// ---------------------------------------------------------------------------------------------- validation helpers

const STROOPS = /^[0-9]{1,30}$/;

/** An amount in base units (stroops for 7-decimal assets), as a decimal string. */
export function amountArg(v: unknown, name: string): bigint {
  if (typeof v !== "string" || !STROOPS.test(v)) throw bad("bad_amount", `${name} must be a whole number of base units, as a string.`);
  const n = BigInt(v);
  if (n <= 0n) throw bad("bad_amount", `${name} must be positive.`);
  return n;
}

export function stringArg(v: unknown, name: string, max = 256): string {
  if (typeof v !== "string" || v.length === 0 || v.length > max) throw bad("bad_arg", `${name} is missing or too long.`);
  return v;
}

export function intArg(v: unknown, name: string, min: number, max: number): number {
  const n = typeof v === "number" ? v : Number(v);
  if (!Number.isInteger(n) || n < min || n > max) throw bad("bad_arg", `${name} must be an integer from ${min} to ${max}.`);
  return n;
}
