// Stand-ins for the route tests (backend/tests/unit/router.test.ts): the API runs with no network and no database.
// fetch answers from a small table (everything else is "offline"), postgres.js is replaced by a function that answers
// each query from canned rows, and the keys are derived from fixed seeds, so every response is the same on every run.
//
// ROUTE_REQUESTS is one request per route that reaches the route's handler without the network. The answers were
// recorded into this directory before the routes moved from lite/index.ts into lite/routes/ (one <name>.json each).
import { Keypair, StrKey } from "@stellar/stellar-sdk";
import type postgres from "postgres";
import { signJwt } from "../../../supabase/functions/_shared/auth.ts";
import { TESTNET } from "../../../supabase/functions/_shared/networks.ts";

// ------------------------------------------------------------------------------------------------ keys and env

const seeded = (byte: number) => Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(byte) as any);

/** The signed-in tester. */
export const USER = seeded(1);
/** Somebody else: a recipient. */
export const OTHER = seeded(3);
export const SPONSOR = seeded(2);
/** A launch token's contract id. */
export const TOKEN = StrKey.encodeContract(new Uint8Array(32).fill(7) as any);
export const XLM_SAC = TESTNET.assets.find((a) => a.id === "XLM")!.contract;
const BRIDGE_ID = "3f1c2a9e-0000-4000-8000-000000000002";
export const JWT_SECRET = "test-secret-test-secret-test-secret-0123456789";

/** The shared secret of a test's sponsor signing service: 64 characters, as the owner's would be. */
export const SIGNER_TOKEN = "test-signer-token-".repeat(4);
/** What mainnet needs for its sponsor (env.sponsorSigning): the signing service's URL, its token and the sponsor's
 *  address, the seeded sponsor's, and no SPONSOR_SECRET. Undefined unsets. */
export const MAINNET_SPONSOR_ENV: Record<string, string | undefined> = {
  SPONSOR_SECRET: undefined,
  SPONSOR_SIGNER_URL: "https://sponsor-signer.example",
  SPONSOR_SIGNER_TOKEN: SIGNER_TOKEN,
  SPONSOR_PUBLIC_KEY: SPONSOR.publicKey(),
};

/** Variables the API reads, as the route tests need them: testnet, the seeded sponsor, nothing hosted. */
export function setTestEnv(): void {
  Deno.env.set("LITE_JWT_SECRET", JWT_SECRET);
  Deno.env.set("LITE_NETWORK", "testnet");
  Deno.env.set("SPONSOR_SECRET", SPONSOR.secret());
  for (
    const name of [
      "KEEPER_SECRET",
      "SPONSOR_SIGNER_URL",
      "SPONSOR_SIGNER_TOKEN",
      "SPONSOR_PUBLIC_KEY",
      "LITE_ALERT_WEBHOOK",
      "LITE_SPONSOR_VAULT",
      "LITE_SPONSOR_WATCH",
      "LITE_SPONSOR_REFUSAL_ALERT",
      "LITE_ACTIVATION",
      "LITE_STARTER_SWAP",
      "LITE_DEPLOYMENT",
      "LITE_DB_URL",
      "SUPABASE_DB_URL",
      "SUPABASE_URL",
      "SUPABASE_SERVICE_ROLE_KEY",
      "STELLAR_RPC_URL",
      "LITE_MIN_BUILD",
      "LITE_LOCAL_STORAGE_DIR",
      "LITE_PUBLIC_BASE",
      "LITE_PRIVY_WALLETS",
      "LITE_FEE_CEILINGS",
      "LITE_RATE_AUTH_GLOBAL",
      "LITE_RATE_QUOTE_GLOBAL",
      "LITE_RATE_BUILD_GLOBAL",
      "LITE_RATE_UPLOAD_GLOBAL",
      "LITE_RATE_METADATA_GLOBAL",
      "LITE_RATE_STATE_GLOBAL",
      "LITE_RATE_STATE_PUBLIC_GLOBAL",
      "LITE_RATE_LIVE_GLOBAL",
      "LITE_RATE_LIVE_PUBLIC_GLOBAL",
      "LITE_RATE_PROFILE_READ_GLOBAL",
      "LITE_MEDIA_UPLOADS_PER_DAY",
      "LITE_MEDIA_BYTES_PER_DAY",
    ]
  ) Deno.env.delete(name);
}

/** A session token for USER, the same on every run (HS256 over fixed claims). */
export function userToken(): Promise<string> {
  return signJwt({ sub: USER.publicKey(), net: "testnet", aud: "dyorhq-lite", iss: "dyorhq-lite", exp: 4_102_444_800, iat: 1_760_400_000 });
}

// ------------------------------------------------------------------------------------------------ network

const ORDER_BOOK = { bids: [{ price: "0.1900000" }], asks: [{ price: "0.1902000" }] };

/** Replaces fetch: testnet Horizon knows no account, mainnet Horizon's XLM/USDC book has one bid and one ask, and
 *  everything else (RPC, Friendbot, storage) is offline. Returns the URLs asked for. */
export function goOffline(): string[] {
  const asked: string[] = [];
  globalThis.fetch = ((input: string | URL | Request) => {
    const url = new URL(input instanceof Request ? input.url : String(input));
    asked.push(url.origin + url.pathname);
    if (url.host === "horizon-testnet.stellar.org" && url.pathname.startsWith("/accounts/")) {
      return Promise.resolve(Response.json({ title: "Resource Missing", status: 404 }, { status: 404 }));
    }
    if (url.host === "horizon.stellar.org" && url.pathname === "/order_book") return Promise.resolve(Response.json(ORDER_BOOK));
    return Promise.resolve(new Response("offline: unit tests make no network calls", { status: 503 }));
  }) as typeof fetch;
  return asked;
}

// ------------------------------------------------------------------------------------------------ database

export type Row = Record<string, unknown>;
/** Answers one query. `query` is the SQL text with fragments inlined, parameters as "?" and whitespace collapsed. */
export type Responder = (query: string, params: unknown[]) => Row[];

class FakeQuery implements PromiseLike<Row[]> {
  constructor(readonly text: string, readonly params: unknown[], private readonly respond: Responder) {}

  then<A = Row[], B = never>(ok?: ((rows: Row[]) => A | PromiseLike<A>) | null, fail?: ((err: unknown) => B | PromiseLike<B>) | null): Promise<A | B> {
    return Promise.resolve().then(() => this.respond(this.text, this.params)).then(ok, fail);
  }
}

/** The read-only check a step makes of its account's sponsored-fee allowance when it is built (sponsor.ts
 *  assertSponsorAvailable). Every plan asks it, so a database that doesn't answer it itself allows the step: a test
 *  about the allowance answers it with a refusal of its own. */
const ALLOWANCE_CHECK = "select lite.sponsorship_refusal(";

/** The statement every request's rate limits are counted with (_shared/ratelimit.ts takeRates). */
const TAKE_RATES = "select refusal, retry_after from lite.take_rates(";

/** lite.take_rates (migration 20261121000017) in memory, as Postgres answers it: per UTC minute (`now` is the clock),
 *  each bucket in the order given is counted while it is below its limit; the first one at its limit (or with a limit of
 *  0 or less) is the refusal, named by its class (":global" added for a ceiling), and nothing after it is counted. The
 *  buckets before it stay counted, as in Postgres. */
export class RateCounts {
  /** The clock, in ms. */
  now = Date.now();
  /** Every call's parameters: classes, keys and limits. */
  calls: { classes: string[]; keys: string[]; limits: number[] }[] = [];
  /** Every answered call's refusal (null: every bucket counted). */
  refusals: (string | null)[] = [];
  /** The database can't answer: true throws a connection error whose message carries a made-up connection URL with a
   *  password in it, as a driver's error can; a string throws an error with that SQLSTATE (42883: the function doesn't
   *  exist). */
  down: boolean | string = false;
  /** hits per "window|class|key". */
  readonly hits = new Map<string, number>();

  take(params: unknown[]): Row[] {
    const [classes, keys, limits] = params as [string[], string[], number[]];
    this.calls.push({ classes: [...classes], keys: [...keys], limits: [...limits] });
    if (this.down !== false) {
      const message = this.down === true
        ? "connect ECONNREFUSED (postgres://lite_api:not-a-password@db.example.test:5432/postgres)"
        : "function lite.take_rates(text[], text[], integer[]) does not exist";
      throw Object.assign(new Error(message), {
        code: this.down === true ? "ECONNREFUSED" : this.down,
      });
    }
    if (classes.length !== keys.length || classes.length !== limits.length) throw Object.assign(new Error("arrays differ in length"), { code: "22023" });
    const window = Math.floor(this.now / 60_000) * 60_000;
    const retryAfter = Math.max(1, Math.ceil((window + 60_000 - this.now) / 1000));
    for (let i = 0; i < classes.length; i++) {
      if (limits[i] === null || limits[i] === undefined) continue;
      const id = `${window}|${classes[i]}|${keys[i]}`;
      const n = this.hits.get(id) ?? 0;
      if (limits[i] <= 0 || n >= limits[i]) {
        const refusal = classes[i] + (keys[i] === "*" ? ":global" : "");
        this.refusals.push(refusal);
        return [{ refusal, retry_after: retryAfter }];
      }
      this.hits.set(id, n + 1);
    }
    this.refusals.push(null);
    return [{ refusal: null, retry_after: null }];
  }

  /** The hits counted for (class, key) in the current minute. */
  count(cls: string, key: string): number {
    return this.hits.get(`${Math.floor(this.now / 60_000) * 60_000}|${cls}|${key}`) ?? 0;
  }
}

/** A stand-in for postgres.js: tagged queries (and fragments inside them), sql.unsafe, sql.json, sql.begin and
 *  sql.end. A query runs when it is awaited, as with postgres.js, so a fragment never reaches the responder alone.
 *  The rate limits' statement is answered before `answer` sees anything, so no responder (and no query log a test keeps)
 *  ever meets it: by `opts.rates` when given, otherwise as a counter that refuses nothing. */
export function fakeSql(answer: Responder, opts: { rates?: RateCounts } = {}): postgres.Sql {
  const respond: Responder = (q, ps) => {
    if (q.startsWith(TAKE_RATES)) return opts.rates ? opts.rates.take(ps) : [{ refusal: null, retry_after: null }];
    try {
      return answer(q, ps);
    } catch (err) {
      if (q.startsWith(ALLOWANCE_CHECK) && String((err as Error)?.message).startsWith("unexpected query")) return [{ refusal: null }];
      throw err;
    }
  };
  const tag = (strings: TemplateStringsArray, ...values: unknown[]) => {
    let text = strings[0];
    const params: unknown[] = [];
    values.forEach((v, i) => {
      if (v instanceof FakeQuery) {
        text += v.text;
        params.push(...v.params);
      } else {
        text += "?";
        params.push(v);
      }
      text += strings[i + 1];
    });
    return new FakeQuery(text.replace(/\s+/g, " ").trim(), params, respond);
  };
  const sql: any = Object.assign(tag, {
    unsafe: (text: string, params: unknown[] = []) => new FakeQuery(text.replace(/\s+/g, " ").trim(), params, respond),
    json: (v: unknown) => v,
    begin: async (fn: (tx: unknown) => unknown) => await fn(sql),
    end: async () => {},
  });
  return sql as postgres.Sql;
}

const at = (iso: string) => new Date(iso);

const LAUNCH_ROW: Row = {
  token: TOKEN,
  creator: OTHER.publicKey(),
  quote: XLM_SAC,
  name: "E2E Cat",
  symbol: "ECAT",
  uri: "",
  launch_index: 0,
  supply: "10000000000000000",
  quote_reserve: "300000000000",
  token_reserve: "9000000000000000",
  real_quote: "1000000000",
  threshold: "50000000000",
  completed: false,
  graduated: false,
  pair: null,
  last_price: "0.0000333",
  volume_quote: "1000000000",
  trades: 4,
  created_at: at("2026-10-13T07:00:00.000Z"),
  updated_at: at("2026-10-13T07:10:00.000Z"),
};

/** The database behind ROUTE_REQUESTS. A query nobody expected fails the request, so a route that starts reading
 *  something new shows up as a changed answer. */
export const routeRows: Responder = (q) => {
  if (/^select 1 from lite\.testers where address = \? and revoked_at is null$/.test(q)) return [{ "?column?": 1 }];
  if (q.startsWith("select value from lite.app_config")) return [{ value: { enabled: true, maintenance: false } }];
  if (q.startsWith("update lite.auth_nonces set used_at")) return [];
  if (q.startsWith("select 1 from lite.tx_log where address = ? and kind = 'faucet'")) return [{ "?column?": 1 }];
  // Friendbot's claim, activation's and the faucet's, is made under this lock per address (account.ts).
  if (q === "select pg_advisory_xact_lock(hashtextextended(?, 0))") return [{}];
  if (/^select \* from lite\.launches .*order by/.test(q)) return [LAUNCH_ROW];
  if (q === "select * from lite.launches where token = ?") return [];
  // The launch board and a launch's page (launchpad.ts launchQuery): the board lists LAUNCH_ROW, and TOKEN has no page.
  if (q.startsWith("select l.*, greatest(l.burned, coalesce(b.burned, 0)) as burned_total")) return q.includes("where l.token = ?") ? [] : [LAUNCH_ROW];
  // Nobody holds a launch token (holdings.ts).
  if (q.startsWith("select l.*, coalesce(tb.balance, 0) as indexed_balance")) return [];
  // GET /v1/activity (activity.ts): one swap logged before migration 05 (no section, fee or result), a transfer to
  // Monad and a cash deposit from before decision 7.
  if (q.startsWith("select hash, address, kind, intent, status, ledger, created_at, section, fee_charged, fee_payer, result from lite.tx_log t where t.address = ?")) {
    return [{
      hash: "ab".repeat(32),
      address: USER.publicKey(),
      kind: "swap",
      intent: { summary: "Swap 50 XLM for at least 9.5 USDC", display: { venue: "soroswap", sell: "XLM", buy: "USDC" } },
      status: "success",
      ledger: 5_200_000,
      created_at: at("2026-10-13T08:00:00.000Z"),
    }];
  }
  if (q.startsWith("select id, direction, amount, status, source_tx, dest_tx, created_at from lite.bridge_transfers b where b.address = ?")) {
    return [{ id: BRIDGE_ID, direction: "stellar_to_monad", amount: "10000000", status: "attesting", source_tx: null, dest_tx: null, created_at: at("2026-10-13T07:30:00.000Z") }];
  }
  if (q.startsWith("select id, anchor, kind, asset, amount, status, created_at from lite.anchor_transfers c where c.address = ?")) {
    return [{ id: "5d0c1b7e-0000-4000-8000-000000000003", anchor: "testanchor.stellar.org", kind: "deposit", asset: "USDC", amount: null, status: "incomplete", created_at: at("2026-10-13T07:00:00.000Z") }];
  }
  if (q.startsWith("select token, quote, last_price from lite.launches where last_price is not null")) {
    return [{ token: TOKEN, quote: XLM_SAC, last_price: "0.0000333" }];
  }
  // The reference cache (migration 06), quoted a moment ago so that every price is current.
  if (q === "select ref, usd, source, market, change_24h, volume_24h_usd, quoted_at from lite.ref_quotes") {
    return [
      { ref: "XLM", usd: "0.1901", source: "kraken", market: "Kraken XLM/USD", change_24h: "-0.0123", volume_24h_usd: "3712345.2", quoted_at: new Date() },
      { ref: "USDC", usd: "0.9999", source: "kraken", market: "Kraken USDC/USD", change_24h: "0.0001", volume_24h_usd: "912003.5", quoted_at: new Date() },
    ];
  }
  throw new Error(`unexpected query: ${q}`);
};

// ------------------------------------------------------------------------------------------------ requests

export interface RouteRequest {
  /** The fixture's file name, without .json. */
  name: string;
  method: string;
  /** From the API's own /v1/; requests go through Supabase's /functions/v1/lite/ prefix. */
  path: string;
  body?: unknown;
  /** Sent signed in as USER, and once more without a token. */
  auth: boolean;
  /** Top-level body fields that follow the clock: compared as "<volatile>". */
  volatile?: string[];
  /** Its answer gained fields on purpose since the recording: every recorded field must still be there, unchanged. */
  grown?: string;
  /** Variables set for this request alone (LITE_ACTIVATION=friendbot, for an answer recorded on such a stack). */
  env?: Record<string, string>;
}

const DEAD = "0x000000000000000000000000000000000000dEaD";

export const ROUTE_REQUESTS: RouteRequest[] = [
  { name: "auth-challenge-bad-address", method: "POST", path: "/v1/auth/challenge", body: { address: "not-an-address" }, auth: false },
  { name: "auth-verify-used-nonce", method: "POST", path: "/v1/auth/verify", body: { address: USER.publicKey(), nonce: "n0", signature: "c2ln" }, auth: false },
  { name: "config", method: "GET", path: "/v1/config", auth: false, grown: "the fields of docs/DESIGN-stellar-parity.md §6.2, and public caching" },
  { name: "account", method: "GET", path: "/v1/account", auth: true, grown: "the fields of docs/DESIGN-stellar-parity.md §6.4, and the public view without a token" },
  { name: "account-activate-friendbot-down", method: "POST", path: "/v1/account/activate", auth: true, env: { LITE_ACTIVATION: "friendbot" } },
  { name: "account-trust-native", method: "POST", path: "/v1/account/trust", body: { asset: "XLM" }, auth: true },
  { name: "account-faucet-used", method: "POST", path: "/v1/account/faucet", auth: true },
  { name: "send-bad-memo-type", method: "POST", path: "/v1/send", body: { asset: "XLM", to: OTHER.publicKey(), amount: "10000000", memo: "x", memoType: "emoji" }, auth: true },
  { name: "disperse-check-bad-address", method: "POST", path: "/v1/disperse/check", body: { asset: "XLM", recipients: [OTHER.publicKey(), "not-an-address"] }, auth: true },
  { name: "disperse-bad-amount", method: "POST", path: "/v1/disperse", body: { asset: "XLM", payouts: [{ to: OTHER.publicKey(), amount: "0" }, { to: USER.publicKey(), amount: "10000000" }] }, auth: true },
  { name: "plan-build-unknown", method: "POST", path: "/v1/plans/nope/steps/s1/build", auth: true },
  { name: "tx-submit-unknown-plan", method: "POST", path: "/v1/tx/submit", body: { planId: "nope", stepId: "s1", signedXdr: "AAAA" }, auth: true },
  { name: "tx-status-unknown", method: "GET", path: "/v1/tx/nope", auth: true },
  { name: "swap-quote-same-asset", method: "POST", path: "/v1/swap/quote", body: { sell: "XLM", buy: "XLM", amount: "10000000" }, auth: true },
  { name: "swap-build-unknown", method: "POST", path: "/v1/swap/build", body: { quoteId: "nope" }, auth: true },
  { name: "earn-markets-rpc-down", method: "GET", path: "/v1/earn/markets", auth: false },
  { name: "earn-positions-rpc-down", method: "GET", path: "/v1/earn/positions", auth: true, grown: "the public view without a token (§6.0): 400 address_required without ?address=" },
  { name: "earn-build-bad-action", method: "POST", path: "/v1/earn/build", body: { action: "borrow", pool: "C", asset: "XLM", amount: "1" }, auth: true },
  { name: "launches", method: "GET", path: "/v1/launches?sort=hot&limit=5", auth: true, grown: "the fields of docs/DESIGN-stellar-parity.md §6.9, and the public view without a token" },
  { name: "launch-unknown", method: "GET", path: `/v1/launches/${TOKEN}`, auth: true, grown: "the public view without a token (§6.0): still 404 for a token with no launch" },
  { name: "launch-quote-bad-side", method: "POST", path: `/v1/launches/${TOKEN}/quote`, body: { side: "hold", amount: "1" }, auth: true },
  { name: "launch-build-no-name", method: "POST", path: "/v1/launches/build", body: { action: "create", quote: "XLM", name: "", symbol: "ECAT" }, auth: true },
  { name: "media-upload-bad-type", method: "POST", path: "/v1/media/upload-url", body: { contentType: "text/plain", bytes: 10 }, auth: true },
  { name: "activity", method: "GET", path: "/v1/activity", auth: true, grown: "the fields of docs/DESIGN-stellar-parity.md §6.10: section, hash, fees, result, ref, names, words and usd" },
  { name: "prices", method: "GET", path: "/v1/prices", auth: false, volatile: ["at"] },
  { name: "no-route", method: "GET", path: "/v1/nope", auth: false },
];

export interface Answer {
  status: number;
  headers: { "content-type": string | null; "cache-control": string | null };
  body: unknown;
  /** The exact bytes, for comparison; not stored. */
  text?: string;
}

export interface RecordedRoute {
  request: { method: string; path: string; body?: unknown; auth: boolean };
  response: Answer;
  /** The same request without a token (routes that need one). */
  anonymous?: Answer;
}

export function fixtureUrl(name: string): URL {
  return new URL(`./${name}.json`, import.meta.url);
}

/** Sends `r` (signed in when `token` is given) and reads the answer. console.error is held back meanwhile: a route
 *  that fails offline logs its error, which is expected here. */
export async function send(handle: (req: Request) => Promise<Response>, r: RouteRequest, token: string | null): Promise<Answer> {
  const headers: Record<string, string> = {};
  if (token) headers.authorization = `Bearer ${token}`;
  if (r.body !== undefined) headers["content-type"] = "application/json";
  const req = new Request(`http://127.0.0.1/functions/v1/lite${r.path}`, {
    method: r.method,
    headers,
    body: r.body === undefined ? undefined : JSON.stringify(r.body),
  });
  const error = console.error;
  console.error = () => {};
  for (const [name, value] of Object.entries(r.env ?? {})) Deno.env.set(name, value);
  try {
    const res = await handle(req);
    const text = mask(await res.text(), r.volatile);
    return {
      status: res.status,
      headers: { "content-type": res.headers.get("content-type"), "cache-control": res.headers.get("cache-control") },
      body: JSON.parse(text),
      text,
    };
  } finally {
    console.error = error;
    for (const name of Object.keys(r.env ?? {})) Deno.env.delete(name);
  }
}

function mask(text: string, volatile: string[] = []): string {
  if (volatile.length === 0) return text;
  const body = JSON.parse(text);
  for (const k of volatile) if (k in body) body[k] = "<volatile>";
  return JSON.stringify(body);
}

/** Records every request's answers into this directory. */
export async function record(handle: (req: Request) => Promise<Response>): Promise<void> {
  const token = await userToken();
  for (const r of ROUTE_REQUESTS) {
    const strip = ({ text: _text, ...a }: Answer): Answer => a;
    const entry: RecordedRoute = {
      request: { method: r.method, path: r.path, ...(r.body === undefined ? {} : { body: r.body }), auth: r.auth },
      response: strip(await send(handle, r, r.auth ? token : null)),
      ...(r.auth ? { anonymous: strip(await send(handle, r, null)) } : {}),
    };
    await Deno.writeTextFile(fixtureUrl(r.name), JSON.stringify(entry, null, 2) + "\n");
  }
}
