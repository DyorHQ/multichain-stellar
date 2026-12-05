// DyorHQ Lite API (Stellar). Deployed as the `lite` Edge Function with verify_jwt = false: the API checks the Lite JWT
// and the tester allowlist itself, here, before any route that needs a session runs. Routes live in routes/<area>.ts
// (docs/DESIGN-stellar-parity.md §6.1) and match in the order the modules register below; contracts v2's are wired
// here (below).
// Every plan step's builder registers itself when its module loads: load them all, whichever routes use them. Launchpad
// v2's builders are registered below, from the table launchpad_v2.ts exports.
import "../_shared/node_globals.ts";
import "../_shared/account.ts";
import "../_shared/swap.ts";
import "../_shared/earn.ts";
import "../_shared/launchpad.ts";
import "../_shared/disperse.ts";
import "../_shared/orders.ts";
import { sql } from "../_shared/db.ts";
import { checkEnv, env } from "../_shared/env.ts";
import { amountArg, ApiError, bad, clientIp, errorText, Handler, json, PUBLIC_CACHE, publicViewCacheFor, readJson, Router } from "../_shared/http.ts";
import {
  buildLaunchV2,
  forgetLaunchReads,
  LAUNCH_V2_BUILDERS,
  LAUNCH_V2_STEPS,
  LaunchpadV2Economics,
  LaunchV2BuildInput,
  launchpadV2Economics,
  launchPreviewV2,
  launchStateV2Answer,
  quoteTradeV2,
  v2Refusal,
} from "../_shared/launchpad_v2.ts";
import { NetworkConfig } from "../_shared/networks.ts";
import { onStepSettled, registerBuilder } from "../_shared/plans.ts";
import { bucketsFor, RateClass, refuseIfClosed, takeBeforeSession, takeRates } from "../_shared/ratelimit.ts";
import { isContractId, sv, USER_TX_TIMEOUT_S, view } from "../_shared/stellar.ts";
import * as account from "./routes/account.ts";
import * as activity from "./routes/activity.ts";
import * as assets from "./routes/assets.ts";
import * as auth from "./routes/auth.ts";
import * as config from "./routes/config.ts";
import * as disperse from "./routes/disperse.ts";
import * as earn from "./routes/earn.ts";
import * as fees from "./routes/fees.ts";
import * as holdings from "./routes/holdings.ts";
import * as launches from "./routes/launches.ts";
import * as markets from "./routes/markets.ts";
import * as orders from "./routes/orders.ts";
import * as media from "./routes/media.ts";
import * as moderation from "./routes/moderation.ts";
import * as plans from "./routes/plans.ts";
import * as portfolio from "./routes/portfolio.ts";
import * as profile from "./routes/profile.ts";
import * as swap from "./routes/swap.ts";

/** Routes anyone may call (§6.0): sign-in, the network's configuration, fees, market data, the launchpad's economics,
 *  Earn's markets and rate history, the local stack's stand-in for public Storage, whose uploads carry their own
 *  signature, and whether a profile handle can be had (§6.19). None reads an account's data. */
const PUBLIC =
  /^[A-Z]+ \/v1\/(auth\/|config$|fees$|markets(\/|$)|prices$|economics$|earn\/(markets|history)$|local-media\/|handle\/:handle\/available$)/;

/** Reads whose session is optional (§6.0, §6.18): with a token, the owner's view; with no Authorization header, the
 *  public view of ?address= (routes/auth.ts viewer()). The reads of on-chain facts, a v2 launch's state among them, and
 *  public profiles by address (§6.19), whose answer with a token leaves out the accounts the caller blocked. */
const VIEWER = /^GET \/v1\/(account|holdings|earn\/positions|launches(\/:token(\/state)?)?|assets|profiles)$/;

export function isPublic(route: string): boolean {
  return PUBLIC.test(route);
}

export function isViewer(route: string): boolean {
  return VIEWER.test(route);
}

/** The routes with limits of their own (_shared/ratelimit.ts RATE_CLASSES), counted on top of the request's base
 *  class, before any handler runs (guard): sign-in (challenge and verify share one count), renewal and sign-out per IP;
 *  every route that simulates on RPC or builds a transaction against its class's per-account limit and its ceiling over
 *  every caller (quotes and previews; plan builds, sends and trustlines); upload tickets and metadata writes against
 *  their per-account limit and their ceiling over every caller; Disperse, submits and Friendbot's or the sponsor's
 *  claims against their own; public profiles' writes (a handle or photo set, the profile deleted), reports, and blocks
 *  against theirs (§6.19). Every route whose method isn't GET has an entry here, and one added without an entry
 *  fails router.test.ts; the one exception that test names is the local stack's PUT /v1/local-media/upload/:token
 *  (its public class alone: it answers 404 off a local stack, and its upload carries a signed token of its own). No
 *  GET route has one: six reads that reach the RPC or Horizon count against ceilings of their own in their handlers,
 *  only when the request reads the chain and before it does, so the requests answered from what the API kept never
 *  fill them: a v2 launch's live state (`state` with a session, `state_public` without one), and the asset search,
 *  holdings, the account, Earn positions and My Launchpad (`live` and `live_public`: ratelimit.ts liveCount). Two
 *  public profile reads count in their handlers too, before the database is read: GET /v1/profiles against
 *  `profile_read`'s ceiling over every caller (and, without a token, `profile_read_public`, per IP), and
 *  GET /v1/handle/:handle/available against `handle_check`, per IP. The
 *  other GET routes that read the chain (portfolio's Earn positions, an owner's launch page, recipient checks,
 *  transaction status, on-chain activity) count in their base class alone, and go through when the counter can't
 *  answer (docs/DESIGN-stellar-parity.md §6.18). */
export const ROUTE_RATES: Record<string, RateClass[]> = {
  "POST /v1/auth/challenge": ["auth"],
  "POST /v1/auth/verify": ["auth"],
  "POST /v1/auth/refresh": ["refresh"],
  "POST /v1/auth/signout": ["signout"],
  "POST /v1/swap/quote": ["quote"],
  "POST /v1/launches/:token/quote": ["quote"],
  "POST /v1/launches/preview": ["quote"],
  "POST /v1/plans/:plan/steps/:step/build": ["build"],
  "POST /v1/swap/build": ["build"],
  "POST /v1/orders/limit": ["build"],
  "POST /v1/orders/cancel": ["build"],
  "POST /v1/orders/edit": ["build"],
  "POST /v1/launches/build": ["build"],
  "POST /v1/earn/build": ["build"],
  "POST /v1/send": ["build"],
  "POST /v1/account/trust": ["build"],
  "POST /v1/disperse": ["disperse", "build"],
  "POST /v1/disperse/check": ["disperse_check", "quote"],
  "POST /v1/tx/submit": ["submit"],
  "POST /v1/media/upload-url": ["upload"],
  "POST /v1/launches/metadata": ["metadata"],
  "POST /v1/account/activate": ["activate"],
  "POST /v1/account/faucet": ["faucet"],
  "POST /v1/profile": ["profile"],
  "DELETE /v1/profile": ["profile"],
  "POST /v1/reports": ["report"],
  "POST /v1/blocks": ["block"],
  "DELETE /v1/blocks/:address": ["block"],
};

/** The classes a request for `route` counts in: its base class (public for public routes, view for a viewer route
 *  asked without an Authorization header, session for everything else), then its route's own (ROUTE_RATES). */
export function rateClassesOf(route: string, hasToken: boolean): RateClass[] {
  const base: RateClass = isPublic(route) ? "public" : isViewer(route) && !hasToken ? "view" : "session";
  return [base, ...(ROUTE_RATES[route] ?? [])];
}

/** Runs before every route's handler. Public routes, and viewer routes asked without an Authorization header, pass
 *  without a session; everything else needs a valid one (401, or 403 for a revoked tester), viewer routes that carry a
 *  token included, and that check comes first. Before it, though, such a request takes one place from this isolate's
 *  own bucket for its caller (_shared/ratelimit.ts takeBeforeSession): 150 a minute per account its token names once
 *  the token's signature verifies (a CPU check with no database read; a quarter above the session class's 120), or
 *  300 per IP group (the public routes' figure) when the token doesn't verify, so one caller's flood is turned away
 *  (429 rate_limited) before the session check reads lite.testers and the refresh family, a token the check would
 *  refuse included. A phone within its own limits never meets the per-account bucket; the IP group's is shared by
 *  everyone behind that IP, so behind a busy shared IP a phone whose token expired may get 429 instead of 401, which
 *  the phone's renewal before expiry makes rare. The token is verified once for both (routes/auth.ts keeps its claims
 *  per request). Then the request is counted in every class it belongs to (rateClassesOf), per IP, per account and
 *  against the class's ceiling, in one statement (_shared/ratelimit.ts): 429 rate_limited over any of them. A
 *  ceiling's setting is read as the request is counted (takeRates), so one that can't be read is a 429 (or, for a
 *  request with no failClosed class, a count without it), never a 500. */
export async function guard(req: Request, route: string): Promise<void> {
  const classes = rateClassesOf(route, auth.hasToken(req));
  const ip = clientIp(req);
  let address: string | null = null;
  if (classes[0] === "session") {
    takeBeforeSession({ subject: await auth.tokenSubject(req), ip });
    address = await auth.user(req);
  }
  await takeRates(bucketsFor(classes, { ip, address }));
}

// ------------------------------------------------------------------------------------------------ contracts v2

// Contracts v2 (docs/DESIGN-stellar-contracts-v2.md §20; the phone's LiteClient LaunchpadV2.swift).
// - v2's own routes: a launch's preview (the terms it would bind, its 10 XLM fee and Max) and a launch's live state.
// - The routes both generations share (the economics, a launch's quote and plans) keep their route module's handler
//   for v1, wrapped here: v2's requests are answered by the v2 module, every other request as before. v1 is retired
//   but not gone: its launches keep trading and claiming (deployments/index.ts GENERATIONS).
// - Where the network has no v2 deployment (deploymentV2 null), each shared route is v1's alone and v2's own routes
//   answer 503 not_deployed.

for (const [kind, builder] of Object.entries(LAUNCH_V2_BUILDERS)) registerBuilder(kind, builder);

// A v2 launch's step that settles (GET /v1/tx/:hash answering it settled: plans.ts trackTx) drops what this isolate
// kept of that launch's launch-wide reads from before it settled, so every view this isolate serves next, public ones
// included, shows what the step did; answering the same step again drops nothing read since. The user who took the
// step sees it on their next read in any isolate all the same: their owner's view looks up when their own latest step
// on the launch settled (ownSettledAt, below) and reads the launch anew where what is kept is older. What can still be
// up to 15 s behind, in an isolate that didn't see it settle: another user's step, a keeper's graduation or harvest, an
// admin's call or another app's, and the public view of the user's own step, whose ?address= proves nothing
// (launchpad_v2.ts forgetLaunchReads, launchStateV2).
onStepSettled((intent, settledAt) => {
  const d = intent?.display;
  if (d?.generation === 2 && typeof d.token === "string") forgetLaunchReads(d.token, settledAt);
});

/** The launch actions v1 has too (launchpad.ts buildLaunch); every other v2 action is v2's alone. */
const LAUNCH_V1_ACTIONS = new Set(["create", "buy", "sell", "graduate", "claim"]);

/** The generation of the launch `token`. The indexer's row says; a launch it hasn't indexed yet is asked of launchpad-v2,
 *  and one that launchpad-v2 doesn't know is v1's (whose routes answer 404 for a token that is no launch). */
export async function launchGeneration(net: NetworkConfig, token: string): Promise<1 | 2> {
  if (!net.contracts.launchpadV2 || !isContractId(token)) return 1;
  const [row] = await sql()`select generation from lite.launches where token = ${token}`;
  if (row) return Number(row.generation) === 2 ? 2 : 1;
  try {
    await view(net.contracts.launchpadV2, "get_launch", [sv.addr(token)]);
    return 2;
  } catch (err) {
    const refusal = v2Refusal(err);
    if (refusal instanceof ApiError && refusal.status === 404) return 1;
    throw refusal;
  }
}

/** Whether a POST /v1/launches/build body is v2's (LaunchRequestV2): create (new launches are v2's), an action only v2
 *  has, or a shared action on a v2 launch. Anything else, an unknown action included, is v1's to answer.
 *  `generationOf` is launchGeneration's answer for a token (tests answer it themselves). */
export async function isLaunchV2Request(
  net: NetworkConfig,
  b: Record<string, unknown>,
  generationOf: (token: string) => Promise<1 | 2> = (token) => launchGeneration(net, token),
): Promise<boolean> {
  const action = b.action;
  if (typeof action !== "string" || action === "harvest" || !Object.hasOwn(LAUNCH_V2_STEPS, action)) return false;
  if (action === "create" || !LAUNCH_V1_ACTIONS.has(action)) return true;
  // v1's claim without a token claims every launch the creator made; v2's names its launch.
  return typeof b.token === "string" && (await generationOf(b.token)) === 2;
}

/** The last graduation failure the indexer recorded for a stuck v2 launch, which the status read names as
 *  recorded. Null when there is none, and when the database can't say: the read then
 *  simulates the failure instead. */
async function recordedFailure(read: () => Promise<Record<string, unknown>[]>): Promise<{ origin: number; code: number } | null> {
  try {
    const [row] = await read();
    return row && row.fail_origin !== null && row.fail_code !== null ? { origin: Number(row.fail_origin), code: Number(row.fail_code) } : null;
  } catch (err) {
    console.warn("recorded graduation failure unavailable:", errorText(err, 200));
    return null;
  }
}

function launchFailure(net: NetworkConfig, token: string) {
  if (!net.deploymentV2 || !isContractId(token)) return Promise.resolve(null);
  return recordedFailure(() => sql()`select fail_origin, fail_code from lite.launches where token = ${token} and generation = 2 and stuck_since is not null`);
}

/** How far back the owner's settled-step lookup looks (ownSettledAt), in seconds: the time a user's transaction is
 *  valid for from when it was built (stellar.ts USER_TX_TIMEOUT_S, which every builder's transaction is given), and a
 *  minute more. A step's row is written after its transaction was built, so a step logged earlier than this landed
 *  over a minute ago, before any launch-wide read an isolate could still use (kept LAUNCH_READS_TTL_MS, 15 s; in
 *  flight LAUNCH_READS_IN_FLIGHT_MS, 10 s at most), however late its row was settled. Derived, so the two move
 *  together: 660 s, 11 minutes, today. */
export const OWN_SETTLED_WINDOW_S = USER_TX_TIMEOUT_S + 60;

/** When `address`'s own latest step on the v2 launch `token` settled (success or failed), in ms by the database's
 *  clock: the latest updated_at among its lite.tx_log rows no longer pending whose intent names the launch as
 *  onStepSettled reads it (display.generation 2, display.token), null when none has settled. The owner's view of a
 *  launch's state asks it on every request its ceiling lets through, so a launch-wide read from before the user's own
 *  settled step isn't shown to them, in any isolate (launchpad_v2.ts launchStateV2). Only steps logged in the last
 *  OWN_SETTLED_WINDOW_S (11 minutes) are looked at, which tx_log_address (address, created_at desc) finds by both the
 *  address and the time (tx_log_section, which has the section between them, would narrow by the address alone;
 *  backend/tests/sql/launch_state_test.sql checks that the plan uses tx_log_address on a log with statistics). What
 *  the database can't answer is thrown: the request then reads the launch anew. */
async function ownSettledAt(token: string, address: string): Promise<number | null> {
  const [row] = await sql()`
    select max(updated_at) as settled_at
      from lite.tx_log
     where address = ${address}
       and created_at > now() - make_interval(secs => ${OWN_SETTLED_WINDOW_S})
       and status <> 'pending'
       and (intent -> 'display' -> 'generation') = '2'::jsonb
       and (intent -> 'display' ->> 'token') = ${token}`;
  const at = row?.settled_at as Date | string | null | undefined;
  return at === null || at === undefined ? null : new Date(at).getTime();
}

/** GET /v1/economics' body where v2 is deployed (§20.2): v2's launchpad block, with generation 2. The phone's v2 model
 *  reads it (StellarEconomicsV2); its v1 model still decodes it, because the block holds every field of v1's. */
export function economicsBodyV2(launchpad: LaunchpadV2Economics | null) {
  return { launchpad };
}

/** v2's block, read live and kept 5 minutes. */
async function economicsV2(net: NetworkConfig) {
  return economicsBodyV2(await launchpadV2Economics(net));
}

/** The routes both generations share, each wrapped around its route module's own (v1) handler. */
export const SHARED_ROUTES: Record<string, (v1: Handler) => Handler> = {
  "GET /v1/economics": (v1) => async (ctx) => {
    const net = env.network;
    return net.deploymentV2 ? json(await economicsV2(net), 200, PUBLIC_CACHE) : await v1(ctx);
  },

  // Buy, sell and, on a rescued launch, refund (at its fixed rate, no fees). The request is checked before the launch's
  // generation is looked up, so a bad body is 400 on launches of either generation, and never waits on the RPC.
  "POST /v1/launches/:token/quote": (v1) => async (ctx) => {
    const net = env.network;
    if (!net.deploymentV2) return await v1(ctx);
    const b = await readJson(ctx.req.clone());
    if (b.side !== "buy" && b.side !== "sell" && b.side !== "refund") throw bad("bad_side", "side is buy, sell or refund.");
    const amount = amountArg(b.amount, "amount");
    if ((await launchGeneration(net, ctx.params.token)) === 1) return await v1(ctx);
    return json(await quoteTradeV2(await auth.user(ctx.req), ctx.params.token, b.side, amount));
  },

  // Every v2 launch action; a recipient change answers its harvest backlog beside the plan (V7).
  "POST /v1/launches/build": (v1) => async (ctx) => {
    const net = env.network;
    if (!net.deploymentV2) return await v1(ctx);
    const b = await readJson(ctx.req.clone());
    if (!(await isLaunchV2Request(net, b))) return await v1(ctx);
    return json(await buildLaunchV2(await auth.user(ctx.req), b as Partial<LaunchV2BuildInput>));
  },
};

/** v2's own routes. */
const contractsV2 = {
  register(router: Router): void {
    // The terms a launch would bind now, its fee, the Create screen's Max and any XLM shortfall (§20.3, F18, V12).
    router.on("POST /v1/launches/preview", async ({ req }) => json(await launchPreviewV2(await auth.user(req), await readJson(req))));

    // Status, recipient, takeover, creator fees, holder rewards and the viewer's owed fees: `you` is the session's
    // account or ?address='s, null with neither. The launch-wide reads are kept 15 s per launch in this isolate and
    // shared by every caller, owner's views and public views alike, their recorded failure asked only when they are
    // read anew, and those from before one of the launch's steps settled here dropped (above). An owner's view also
    // looks up, once it is counted, when the user's own latest step on the launch settled (ownSettledAt: one indexed
    // database read) and reads the launch-wide reads anew when what is kept or in flight started before that, or less
    // than 5 s after, or when the lookup fails; the public view, ?address= included, doesn't, its address being
    // unproven. The viewer's own reads run on every request that has a viewer (launchpad_v2.ts launchStateV2). A
    // request that simulates (the launch-wide reads read anew, or a viewer) counts once, before anything is read,
    // against a ceiling over every caller: LITE_RATE_STATE_GLOBAL with a session, LITE_RATE_STATE_PUBLIC_GLOBAL without
    // one, so anonymous requests can't use up signed-in users' share. Both refuse (429 rate_limited) when the counter
    // can't answer. A request without a viewer answered from what was kept, or from a read in flight, counts in its
    // base class alone (guard). A ceiling set to 0 (or one that can't be read) closes its side of the route, every
    // request on it refused before anything is read, a view answered from what was kept included. The public view's
    // answer may be cached (public) for what is left of the 15 s its launch-wide reads are kept (max-age, whole
    // seconds, rounded down, 0 at least, and 0 when this isolate doesn't keep them: LaunchStateAnswer.keptForS), never
    // a flat 15 on top of the API's own keep, so a cache downstream, the phone's included, shows nothing older than
    // 15 s from when those reads were read; the owner's view is no-store.
    router.on("GET /v1/launches/:token/state", async ({ req, params }) => {
      const v = await auth.viewer(req);
      const signedIn = v.scope === "owner";
      refuseIfClosed(signedIn ? "state" : "state_public");
      const owner = signedIn ? v.address : null;
      const { state, keptForS } = await launchStateV2Answer(params.token, v.address, {
        failure: () => launchFailure(env.network, params.token),
        count: () => takeRates(bucketsFor([signedIn ? "state" : "state_public"], { ip: clientIp(req), address: owner })),
        ...(owner ? { ownSettledAt: () => ownSettledAt(params.token, owner) } : {}),
      });
      return signedIn ? json(state) : json(state, 200, publicViewCacheFor(keptForS));
    });
  },
};

/** A router whose shared routes answer both generations: each is registered as its module gives it, behind its v2
 *  wrapper (SHARED_ROUTES). */
export class LiteRouter extends Router {
  override on(spec: string, handler: Handler): this {
    return super.on(spec, Object.hasOwn(SHARED_ROUTES, spec) ? SHARED_ROUTES[spec](handler) : handler);
  }
}

// ------------------------------------------------------------------------------------------------ the API

const MODULES = [auth, config, fees, account, disperse, plans, swap, orders, markets, assets, launches, earn, media, contractsV2, holdings, portfolio, activity, profile, moderation];

export const router = new LiteRouter().before(guard);
for (const m of MODULES) m.register(router);
for (const spec of Object.keys(SHARED_ROUTES)) {
  if (!router.specs.includes(spec)) throw new Error(`${spec}: a shared route no module registers`);
}

/** The API's request handler. Running this file serves it; tests import it. The router answers every request itself,
 *  a refusal included; anything that still escapes it is answered 500 here and logged as one line, its stack with the
 *  URLs stripped (errorText), never as the error object, whose own fields can hold a statement's parameters or a
 *  request's URL. */
export function handle(req: Request): Promise<Response> {
  if (req.method === "OPTIONS") return Promise.resolve(new Response(null, { status: 204 }));
  return router.handle(req).catch((err) => {
    if (err instanceof ApiError) return json({ error: { code: err.code, message: err.message } }, err.status);
    console.error("unhandled", errorText(err, 500, true));
    return json({ error: { code: "internal", message: "Something went wrong on our side." } }, 500);
  });
}

if (import.meta.main) {
  // Refuses to start on a missing or unsafe setting (env.ts checkEnv): without a LITE_JWT_SECRET of at least 32
  // characters, which signs every session (`sessions`); without the lite_api role's connection, rather than reaching
  // the database another way, or with one that turns TLS off for a database off this machine; with an unknown network,
  // or a STELLAR_RPC_URL that isn't https (plain http only for a testnet RPC on this machine) or, off testnet, carries a
  // user name or password; with a LITE_MIN_BUILD that isn't a whole build number; or with a rate ceiling
  // (LITE_RATE_*_GLOBAL) or a daily media budget (LITE_MEDIA_*_PER_DAY) that isn't a whole number, or, where Postgres is
  // sent it as an int, is above one.
  checkEnv({ sessions: true });
  Deno.serve(handle);
}
