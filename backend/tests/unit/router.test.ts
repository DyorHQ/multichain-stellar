// The Lite API's routes (lite/index.ts and lite/routes/*.ts):
// - ROUTES lists every route in the order they match, each with a path that must reach it and no other;
// - three classes (docs/DESIGN-stellar-parity.md §6.0, §6.18), as the API contract gives them: public routes (sign-in,
//   config, fees, market data, economics, Earn's markets and history, the local media stand-in) skip the session
//   check; viewer routes pass it without an Authorization header (the public view, rate-limited per IP) and are checked
//   as a session when one is sent, so a bad or expired token gets 401; every other route needs the JWT;
// - GET /v1/config serves every field of docs/DESIGN-stellar-parity.md §6.2, its rpcUrl the network's keyless public RPC
//   and never the API's own STELLAR_RPC_URL;
// - routes answer as they did before they moved from lite/index.ts into lite/routes/: the answers recorded then are
//   in backend/tests/fixtures/routes/<name>.json, and every request must get the same status, headers and body bytes
//   (config, which grew on purpose, keeps every recorded field).
// A package that adds a route adds it to ROUTES. One that changes a route's answer on purpose records them again, and
// the diff shows what changed:
//   ROUTES_RECORD=1 deno test -A --config backend/supabase/functions/deno.json backend/tests/unit/router.test.ts
import { assert, assertEquals, assertNotEquals, assertRejects } from "jsr:@std/assert@1";
import testnetDeployment from "../../supabase/functions/_shared/deployments/testnet.json" with { type: "json" };
import { fakeSql, fixtureUrl, goOffline, MAINNET_SPONSOR_ENV, OTHER, record, RecordedRoute, ROUTE_REQUESTS, routeRows, send, setTestEnv, SPONSOR, TOKEN, USER, userToken } from "../fixtures/routes/harness.ts";

setTestEnv();
// The session settings' defaults (testnet: no invite gate, an hour's access token), whatever this shell exports.
for (const name of ["LITE_INVITE_REQUIRED", "LITE_JWT_TTL_S", "LITE_REFRESH_TTL_S"]) Deno.env.delete(name);
goOffline();
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
replaceSql(fakeSql(routeRows));
const { guard, handle, isPublic, isViewer, rateClassesOf, ROUTE_RATES, router } = await import("../../supabase/functions/lite/index.ts");
const { RATE_CLASSES } = await import("../../supabase/functions/_shared/ratelimit.ts");
const { accountViewer, viewer } = await import("../../supabase/functions/lite/routes/auth.ts");
const { ApiError, json, Router } = await import("../../supabase/functions/_shared/http.ts");
const { signJwt } = await import("../../supabase/functions/_shared/auth.ts");

const ID = "3f1c2a9e-0000-4000-8000-000000000002";

/** [route, a path that reaches it, answers without a session]. */
const ROUTES: [string, string, boolean][] = [
  ["POST /v1/auth/challenge", "/v1/auth/challenge", true],
  ["POST /v1/auth/verify", "/v1/auth/verify", true],
  ["POST /v1/auth/refresh", "/v1/auth/refresh", true],
  ["POST /v1/auth/signout", "/v1/auth/signout", true],
  ["GET /v1/config", "/v1/config", true],
  ["GET /v1/fees", "/v1/fees", true],
  ["GET /v1/account", "/v1/account", false],
  ["POST /v1/account/activate", "/v1/account/activate", false],
  ["POST /v1/account/trust", "/v1/account/trust", false],
  ["POST /v1/account/faucet", "/v1/account/faucet", false],
  ["POST /v1/send", "/v1/send", false],
  ["GET /v1/recipient/:address", "/v1/recipient/GABC", false],
  ["POST /v1/disperse/check", "/v1/disperse/check", false],
  ["POST /v1/disperse", "/v1/disperse", false],
  ["POST /v1/plans/:plan/steps/:step/build", `/v1/plans/${ID}/steps/s2/build`, false],
  ["POST /v1/tx/submit", "/v1/tx/submit", false],
  ["GET /v1/tx/:hash", `/v1/tx/${"ab".repeat(32)}`, false],
  ["POST /v1/swap/quote", "/v1/swap/quote", false],
  ["POST /v1/swap/build", "/v1/swap/build", false],
  // Limit orders (plan step 3): native offers on the Stellar DEX.
  ["GET /v1/orders", "/v1/orders", false],
  ["POST /v1/orders/limit", "/v1/orders/limit", false],
  ["POST /v1/orders/cancel", "/v1/orders/cancel", false],
  ["POST /v1/orders/edit", "/v1/orders/edit", false],
  // Market data reads the reference cache and needs no session (§6.6), nor do the launchpad's economics (§6.9) or
  // Earn's markets and rate history (§6.10).
  ["GET /v1/markets", "/v1/markets", true],
  ["GET /v1/markets/:id", "/v1/markets/XLM", true],
  ["GET /v1/markets/:id/history", "/v1/markets/XLM/history", true],
  ["GET /v1/prices", "/v1/prices", true],
  ["GET /v1/assets", "/v1/assets", false],
  ["GET /v1/launches", "/v1/launches", false],
  ["GET /v1/launches/:token", `/v1/launches/${TOKEN}`, false],
  ["POST /v1/launches/:token/quote", `/v1/launches/${TOKEN}/quote`, false],
  ["POST /v1/launches/build", "/v1/launches/build", false],
  ["POST /v1/launches/metadata", "/v1/launches/metadata", false],
  ["GET /v1/economics", "/v1/economics", true],
  ["GET /v1/launchpad/me", "/v1/launchpad/me", false],
  ["GET /v1/earn/markets", "/v1/earn/markets", true],
  ["GET /v1/earn/positions", "/v1/earn/positions", false],
  ["POST /v1/earn/build", "/v1/earn/build", false],
  ["GET /v1/earn/history", "/v1/earn/history", true],
  ["POST /v1/media/upload-url", "/v1/media/upload-url", false],
  ["PUT /v1/local-media/upload/:token", "/v1/local-media/upload/t0k3n", true],
  ["GET /v1/local-media/lite-media/*path", "/v1/local-media/lite-media/uploads/GABC/1.jpg", true],
  // Contracts v2's own routes (lite/index.ts): a launch's preview and live state.
  ["POST /v1/launches/preview", "/v1/launches/preview", false],
  ["GET /v1/launches/:token/state", `/v1/launches/${TOKEN}/state`, false],
  ["GET /v1/holdings", "/v1/holdings", false],
  ["GET /v1/portfolio", "/v1/portfolio", false],
  ["GET /v1/activity", "/v1/activity", false],
  // Public profiles (§6.19): the session's own, everyone's by address (a viewer route), a handle's availability
  // (public), reports and blocks.
  ["GET /v1/profile", "/v1/profile", false],
  ["POST /v1/profile", "/v1/profile", false],
  ["DELETE /v1/profile", "/v1/profile", false],
  ["GET /v1/profiles", "/v1/profiles", false],
  ["GET /v1/handle/:handle/available", "/v1/handle/alice/available", true],
  ["POST /v1/reports", "/v1/reports", false],
  ["GET /v1/blocks", "/v1/blocks", false],
  ["POST /v1/blocks", "/v1/blocks", false],
  ["DELETE /v1/blocks/:address", "/v1/blocks/GABC", false],
];

/** Viewer routes whose handlers serve the public view (§6.0) of the account ?address= names: 400 address_required
 *  without it. Earn's positions read Blend's pools, which the route harness can't reach: earn.test.ts covers their
 *  public view with a stand-in. */
const PUBLIC_VIEWS = ["GET /v1/account", "GET /v1/holdings", "GET /v1/earn/positions"];
/** The public views the route harness itself can serve. */
const HARNESS_PUBLIC_VIEWS = PUBLIC_VIEWS.filter((spec) => spec !== "GET /v1/earn/positions");

/** Viewer routes whose handlers serve the public view (§6.0) and need no ?address=: what each answers with neither a
 *  token nor ?address= (the route harness has no launch at TOKEN; the asset search with no q lists the registry; a v2
 *  launch's state is read live from launchpad-v2, which the harness can't reach: 500; public profiles need
 *  ?addresses=, so without it 400 bad_arg). */
const PUBLIC_BOARDS: Record<string, number> = {
  "GET /v1/assets": 200,
  "GET /v1/launches": 200,
  "GET /v1/launches/:token": 404,
  "GET /v1/launches/:token/state": 500,
  "GET /v1/profiles": 400,
};

/** Registered in their final place, answering 501 until written. */
const NOT_WRITTEN: string[] = [];

function request(spec: string, path: string, token: string | null): Request {
  const method = spec.split(" ")[0];
  return new Request(`http://127.0.0.1/functions/v1/lite${path}`, {
    method,
    headers: token ? { authorization: `Bearer ${token}` } : {},
    body: method === "GET" ? undefined : "{}",
  });
}

/** `got` holds everything `recorded` holds, unchanged: objects may have gained keys, nothing else may differ. */
function assertContains(got: unknown, recorded: unknown, at = "body"): void {
  if (Array.isArray(recorded)) {
    assert(Array.isArray(got) && got.length === recorded.length, `${at}: ${JSON.stringify(got)}`);
    recorded.forEach((v, i) => assertContains(got[i], v, `${at}[${i}]`));
  } else if (recorded !== null && typeof recorded === "object") {
    assert(got !== null && typeof got === "object" && !Array.isArray(got), `${at}: ${JSON.stringify(got)}`);
    for (const [k, v] of Object.entries(recorded)) assertContains((got as Record<string, unknown>)[k], v, `${at}.${k}`);
  } else {
    assertEquals(got, recorded, at);
  }
}

async function quietly<T>(fn: () => Promise<T>): Promise<T> {
  const error = console.error;
  console.error = () => {};
  try {
    return await fn();
  } finally {
    console.error = error;
  }
}

if (Deno.env.get("ROUTES_RECORD") === "1") {
  Deno.test("record every route's answers", async () => await record(handle));
} else {
  const token = await userToken();

  Deno.test("every route is in the table, in the order they match", () => {
    assertEquals(router.specs, ROUTES.map(([spec]) => spec));
  });

  Deno.test("every path reaches its own route, behind Supabase's prefix or not", () => {
    for (const [spec, path] of ROUTES) {
      const method = spec.split(" ")[0];
      assertEquals(router.match(method, `/functions/v1/lite${path}`)?.spec, spec, path);
      assertEquals(router.match(method, `/lite${path}`)?.spec, spec, path);
    }
  });

  Deno.test("public: sign-in, config, fees, market data, economics, Earn's markets and history, a handle's availability; nothing else", () => {
    const open = [
      "POST /v1/auth/verify",
      "POST /v1/auth/refresh",
      "POST /v1/auth/signout",
      "GET /v1/config",
      "GET /v1/fees",
      "GET /v1/markets",
      "GET /v1/markets/:id",
      "GET /v1/markets/:id/history",
      "GET /v1/prices",
      "GET /v1/economics",
      "GET /v1/earn/markets",
      "GET /v1/earn/history",
      "GET /v1/handle/:handle/available",
    ];
    for (const r of open) assert(isPublic(r) && !isViewer(r), r);
    const closed = ["GET /v1/assets", "GET /v1/holdings", "GET /v1/portfolio", "GET /v1/feesx", "GET /v1/marketsx", "GET /v1/configs", "GET /v1/account"];
    const v2 = ["GET /v1/launches/:token/state", "POST /v1/launches/preview"];
    const profiles = [
      "GET /v1/profile",
      "POST /v1/profile",
      "DELETE /v1/profile",
      "GET /v1/profiles",
      "GET /v1/handle/:handle",
      "GET /v1/handle/:handle/availablex",
      "POST /v1/reports",
      "GET /v1/blocks",
      "POST /v1/blocks",
      "DELETE /v1/blocks/:address",
    ];
    for (const r of [...closed, ...v2, ...profiles, "GET /v1/economicsx", "GET /v1/earn/positions", "POST /v1/earn/build", "GET /v1/earn/historyx", "GET /v1/earn/markets/x"]) {
      assert(!isPublic(r), r);
    }
    for (const [spec, , open] of ROUTES) if (open) assert(isPublic(spec), spec);
  });

  Deno.test("viewer: the on-chain reads and public profiles by address, GET only; history, writes, quotes, the own profile, reports and blocks stay session routes", () => {
    const viewers = [
      "GET /v1/account",
      "GET /v1/holdings",
      "GET /v1/earn/positions",
      "GET /v1/launches",
      "GET /v1/launches/:token",
      "GET /v1/assets",
      "GET /v1/launches/:token/state",
      "GET /v1/profiles",
    ];
    for (const r of viewers) assert(isViewer(r) && !isPublic(r), r);
    const sessions = [
      "GET /v1/portfolio",
      "GET /v1/activity",
      "GET /v1/launchpad/me",
      "GET /v1/tx/:hash",
      "POST /v1/account/activate",
      "POST /v1/launches/:token/quote",
      "POST /v1/launches/build",
      "POST /v1/account",
      "GET /v1/accounts",
      "GET /v1/account/x",
      "GET /v1/launches/:token/x",
      "POST /v1/launches/preview",
      "GET /v1/profile",
      "POST /v1/profile",
      "DELETE /v1/profile",
      "POST /v1/profiles",
      "GET /v1/profiles/x",
      "POST /v1/reports",
      "GET /v1/blocks",
      "POST /v1/blocks",
      "DELETE /v1/blocks/:address",
    ];
    for (const r of sessions) assert(!isViewer(r) && !isPublic(r), r);
  });

  Deno.test("every route's class is the API contract's (_shared/contract.ts Routes)", async () => {
    const source = await Deno.readTextFile(new URL("../../supabase/functions/_shared/contract.ts", import.meta.url));
    const contract = new Map([...source.matchAll(/"([A-Z]+ \/v1\/[^"]+)":\s*\{\s*auth:\s*"(\w+)"/g)].map((m) => [m[1], m[2]]));
    assert(contract.size >= 40, `${contract.size} routes in the contract`);
    const classOf = (spec: string) => (isPublic(spec) ? "public" : isViewer(spec) ? "viewer" : "session");
    for (const [spec, auth] of contract) {
      // The local media stand-in's upload carries its own signed token: public, as far as the session check goes.
      assertEquals(classOf(spec), auth === "upload" ? "public" : auth, spec);
    }
    // Every route served is in the contract (the media stand-in's path under its own parameter names).
    for (const spec of router.specs) {
      const named = spec.replace("lite-media/*path", "lite-media/:folder/:owner/:file");
      assert(contract.has(named), `${spec} isn't in the contract`);
    }
  });

  // Viewer routes pass the guard without a header and serve the public view. Those about an account (PUBLIC_VIEWS) need
  // ?address= there; the asset search, the launch board and its pages (PUBLIC_BOARDS) need none.
  Deno.test("without a session, every route answers 401 but the open ones, the public views and the public boards", async () => {
    for (const [spec, path, open] of ROUTES) {
      const res = await quietly(() => handle(request(spec, path, null)));
      const text = await res.text();
      if (PUBLIC_VIEWS.includes(spec)) assertEquals([res.status, JSON.parse(text).error.code], [400, "address_required"], spec);
      else if (Object.hasOwn(PUBLIC_BOARDS, spec)) assertEquals(res.status, PUBLIC_BOARDS[spec], spec);
      else if (open) assertNotEquals(res.status, 401, spec);
      else assertEquals([res.status, JSON.parse(text).error.message], [401, "Sign in on Stellar to continue."], spec);
    }
  });

  Deno.test("public views: ?address= with no token gets the public view, cached 15 s", async () => {
    for (const spec of HARNESS_PUBLIC_VIEWS) {
      const [, path] = ROUTES.find(([s]) => s === spec)!;
      const res = await quietly(() => handle(request(spec, `${path}?address=${OTHER.publicKey()}`, null)));
      assertEquals([res.status, res.headers.get("cache-control"), (await res.json()).view], [200, "public, max-age=15", "public"], spec);
    }
  });

  Deno.test("the local media stand-in answers only on a local testnet stack", async () => {
    // The local media stand-in answers only on a local testnet stack: here it isn't configured.
    for (const [spec, path] of ROUTES.filter(([s]) => s.includes("local-media"))) {
      const res = await quietly(() => handle(request(spec, path, null)));
      assertEquals([res.status, (await res.json()).error.code], [404, "not_found"], spec);
    }
  });

  Deno.test("the guard lets a viewer route through without an Authorization header, and checks one that is sent", async () => {
    const expired = await signJwt({ sub: USER.publicKey(), net: "testnet", aud: "dyorhq-lite", iss: "dyorhq-lite", exp: 1_760_400_060, iat: 1_760_400_000 });
    // Tokens that don't parse: three one-letter segments, a signature that isn't base64url, segments out of place, and
    // a signature cut to a length base64 can't have.
    const [h, b, s] = token.split(".");
    const malformed = ["a.b.c", `${h}.${b}.!!!`, `${b}.${b}.${s}`, `${h}.${b}.${s.slice(0, -2)}`];
    for (const spec of ROUTES.map(([s]) => s).filter(isViewer)) {
      const [, path] = ROUTES.find(([s]) => s === spec)!;
      // A stand-in handler shows whether the request got past the guard.
      const r = new Router().before(guard).on(spec, () => Promise.resolve(json({ reached: true })));
      const ask = (authorization?: string) =>
        r.handle(new Request(`http://127.0.0.1/functions/v1/lite${path}?address=${USER.publicKey()}`, { headers: authorization ? { authorization } : {} }));
      const anonymous = await ask();
      assertEquals([anonymous.status, await anonymous.json()], [200, { reached: true }], spec);
      const signedIn = await ask(`Bearer ${token}`);
      assertEquals([signedIn.status, await signedIn.json()], [200, { reached: true }], spec);
      const refusals = [
        ["Bearer not-a-token", "Sign in again."],
        ...malformed.map((t) => [`Bearer ${t}`, "Sign in again."]),
        [`Bearer ${expired}`, "Your session expired. Sign in again."],
        ["Basic dXNlcg==", "Sign in on Stellar to continue."],
      ];
      for (const [authorization, message] of refusals) {
        const refused = await ask(authorization);
        assertEquals([refused.status, (await refused.json()).error], [401, { code: "unauthorized", message, detail: null }], `${spec} ${authorization}`);
      }
    }
    // Session routes still need the JWT, whatever the query names.
    for (const spec of ["GET /v1/activity", "GET /v1/portfolio", "GET /v1/launchpad/me", "POST /v1/send"]) {
      await assertRejects(() => guard(new Request(`http://127.0.0.1/lite/v1/x?address=${USER.publicKey()}`), spec), ApiError, "Sign in on Stellar to continue.");
    }
  });

  Deno.test("viewer routes: a bad or expired token gets 401 from the API, never the public view", async () => {
    const expired = await signJwt({ sub: USER.publicKey(), net: "testnet", aud: "dyorhq-lite", iss: "dyorhq-lite", exp: 1_760_400_060, iat: 1_760_400_000 });
    for (const [spec, path] of ROUTES.filter(([s]) => isViewer(s))) {
      for (const bad of ["not-a-token", "a.b.c", expired]) {
        const res = await handle(request(spec, `${path}?address=${USER.publicKey()}`, bad));
        assertEquals([res.status, (await res.json()).error.code], [401, "unauthorized"], `${spec} ${bad}`);
      }
    }
  });

  Deno.test("a path segment whose percent-encoding doesn't decode is 400 bad_arg on every route, before the session check, never 500", async () => {
    const errors: unknown[][] = [];
    const error = console.error;
    console.error = (...args: unknown[]) => void errors.push(args);
    try {
      const res = await handle(request("GET /v1/markets/:id", "/v1/markets/%E0%A4%A", null));
      assertEquals([res.status, (await res.json()).error], [400, { code: "bad_arg", message: "The request path isn't valid.", detail: null }]);
      // Every route with a parameter, its first parameter's segment replaced, with no token and with one.
      for (const [spec, path] of ROUTES.filter(([s]) => /[:*]/.test(s))) {
        const at = spec.split(" ")[1].split("/").findIndex((p) => p.startsWith(":") || p.startsWith("*"));
        const broken = path.split("/").map((p, i) => (i === at ? "%E0%A4%A" : p)).join("/");
        for (const t of [null, token]) {
          const res = await handle(request(spec, broken, t));
          assertEquals([res.status, (await res.json()).error.code], [400, "bad_arg"], `${spec} ${broken}`);
        }
      }
      // A fixed segment, and a path that no route would match once decoded.
      for (const path of ["/v1/con%ZZfig", "/v1/nope/%ZZ", "/v1/launches/%"]) {
        const res = await handle(request("GET /v1/x", path, null));
        assertEquals([res.status, (await res.json()).error.code], [400, "bad_arg"], path);
      }
    } finally {
      console.error = error;
    }
    assertEquals(errors, []);
  });

  Deno.test("an error that escapes the router is answered 500 and logged as one line of text, its URLs and fields left out", async () => {
    // The router answers every request itself; this stands in for anything that still escapes it.
    const escaped = Object.assign(new TypeError("error sending request for url (https://user:FAKEKEY0123456789@rpc.example/v1)"), {
      query: "select 1 from lite.testers where address = $1",
      parameters: ["GFAKEPARAM0123456789"],
    });
    const errors: unknown[][] = [];
    const error = console.error;
    console.error = (...args: unknown[]) => void errors.push(args);
    (router as unknown as { handle: () => Promise<Response> }).handle = () => Promise.reject(escaped);
    try {
      const res = await handle(request("GET /v1/config", "/v1/config", null));
      assertEquals([res.status, (await res.json()).error.code], [500, "internal"]);
    } finally {
      delete (router as unknown as { handle?: unknown }).handle;
      console.error = error;
    }
    assertEquals(errors.length, 1);
    assert(errors[0].every((a) => typeof a === "string"), `only text is logged, never the error object: ${Deno.inspect(errors[0])}`);
    const [label, text] = errors[0] as string[];
    assertEquals(label, "unhandled");
    assert(text.startsWith("TypeError: error sending request for url (<url>") && text.includes("router.test.ts"), text);
    const logged = Deno.inspect(errors[0]);
    for (const leak of ["FAKEKEY", "rpc.example", "GFAKEPARAM", "lite.testers"]) assert(!logged.includes(leak), `${leak} in ${logged}`);
    // The router's own prototype answers again.
    assertEquals((await handle(request("GET /v1/config", "/v1/config", null))).status, 200);
  });

  Deno.test("header-less viewer reads are limited to 120 a minute per IP", async () => {
    const r = new Router().before(guard).on("GET /v1/account", () => Promise.resolve(json({ reached: true })));
    const ask = () => r.handle(new Request("http://127.0.0.1/lite/v1/account", { headers: { "x-forwarded-for": "198.51.100.120" } }));
    for (let i = 0; i < 120; i++) assertEquals((await ask()).status, 200, `request ${i + 1}`);
    const over = await ask();
    assertEquals([over.status, (await over.json()).error.code], [429, "rate_limited"]);
  });

  Deno.test("every route counts in a rate class; every route whose method isn't GET has classes of its own, the local stack's upload stand-in alone excepted, and no GET has; the routes that cost RPC work or money, profile writes and reports are refused when the counter can't answer, blocks aren't, and a launch's live state, five other reads that may reach the chain and the public profile reads count their own classes in their handlers", () => {
    for (const spec of router.specs) {
      for (const signedIn of [false, true]) {
        const classes = rateClassesOf(spec, signedIn);
        assert(classes.length > 0 && classes.every((c) => Object.hasOwn(RATE_CLASSES, c)), `${spec}: ${classes}`);
      }
    }
    for (const spec of Object.keys(ROUTE_RATES)) assert(router.specs.includes(spec), `${spec} is in ROUTE_RATES but isn't a route`);
    // Every method but GET: a POST, PUT, PATCH or DELETE route added later fails here until it has classes of its own,
    // so it can't run on its base class alone (which lets everything through when the counter can't answer). The one
    // route left on its base class: the local stack's stand-in for Storage's signed upload, public (its upload carries
    // a signed token of its own) and 404 off a local stack (localmedia.test.ts).
    const BASE_CLASS_ONLY = new Set(["PUT /v1/local-media/upload/:token"]);
    for (const spec of BASE_CLASS_ONLY) {
      assert(router.specs.includes(spec), `${spec} is allowed its base class alone but isn't a route`);
      assertEquals([Object.hasOwn(ROUTE_RATES, spec), rateClassesOf(spec, false), rateClassesOf(spec, true)], [false, ["public"], ["public"]], spec);
    }
    const unlimited = router.specs.filter((s) => !s.startsWith("GET ") && !BASE_CLASS_ONLY.has(s) && !Object.hasOwn(ROUTE_RATES, s));
    assertEquals(unlimited, [], "routes whose method isn't GET with no rate class of their own");
    // No GET has classes of its own: six reads that may reach the RPC or Horizon count against ceilings of their own in
    // their handlers, only for a request that reads the chain (a v2 launch's live state against `state` or
    // `state_public`: launchpad_v2.test.ts; the asset search, holdings, the account, Earn positions and My Launchpad
    // against `live` or `live_public`: live_reads.test.ts), so guard counts them in their base class alone. The other
    // GETs that read the chain (portfolio, a launch's page, recipient checks, transaction status, on-chain activity)
    // have their base class alone.
    assertEquals(Object.keys(ROUTE_RATES).filter((spec) => spec.startsWith("GET ")), []);
    // The base class: public routes count as public, viewer routes without a token as view, everything else (viewer
    // routes with one included) as the session's account.
    assertEquals(rateClassesOf("GET /v1/config", true), ["public"]);
    assertEquals(rateClassesOf("GET /v1/account", false), ["view"]);
    assertEquals(rateClassesOf("GET /v1/account", true), ["session"]);
    assertEquals(rateClassesOf("GET /v1/activity", false), ["session"]);
    assertEquals(rateClassesOf("POST /v1/auth/challenge", false), ["public", "auth"]);
    assertEquals(rateClassesOf("POST /v1/disperse/check", true), ["session", "disperse_check", "quote"]);
    assertEquals(rateClassesOf("GET /v1/launches/:token/state", false), ["view"]);
    assertEquals(rateClassesOf("GET /v1/launches/:token/state", true), ["session"]);
    // Public profiles (§6.19): writes and deletion in `profile`, reports in `report`, blocks and unblocks in `block`;
    // the public batch in its base class (`profile_read`, and `profile_read_public` without a token, counted by its
    // handler), the availability check in `public` (`handle_check` counted by its handler: profiles.test.ts).
    assertEquals(rateClassesOf("POST /v1/profile", true), ["session", "profile"]);
    assertEquals(rateClassesOf("DELETE /v1/profile", true), ["session", "profile"]);
    assertEquals(rateClassesOf("POST /v1/reports", true), ["session", "report"]);
    assertEquals(rateClassesOf("POST /v1/blocks", true), ["session", "block"]);
    assertEquals(rateClassesOf("DELETE /v1/blocks/:address", true), ["session", "block"]);
    assertEquals(rateClassesOf("GET /v1/profiles", false), ["view"]);
    assertEquals(rateClassesOf("GET /v1/profiles", true), ["session"]);
    assertEquals(rateClassesOf("GET /v1/handle/:handle/available", true), ["public"]);
    const costly = [
      "POST /v1/auth/challenge",
      "POST /v1/auth/verify",
      "POST /v1/swap/quote",
      "POST /v1/swap/build",
      "POST /v1/orders/limit",
      "POST /v1/orders/cancel",
      "POST /v1/orders/edit",
      "POST /v1/launches/:token/quote",
      "POST /v1/launches/build",
      "POST /v1/launches/preview",
      "POST /v1/plans/:plan/steps/:step/build",
      "POST /v1/earn/build",
      "POST /v1/send",
      "POST /v1/account/trust",
      "POST /v1/disperse",
      "POST /v1/disperse/check",
      "POST /v1/tx/submit",
      "POST /v1/media/upload-url",
      "POST /v1/launches/metadata",
      "POST /v1/account/activate",
      "POST /v1/account/faucet",
      "POST /v1/profile",
      "DELETE /v1/profile",
      "POST /v1/reports",
    ];
    const closed = (spec: string, signedIn: boolean) => rateClassesOf(spec, signedIn).some((c) => RATE_CLASSES[c].failClosed);
    for (const spec of costly) assert(router.specs.includes(spec) && closed(spec, true) && closed(spec, false), spec);
    // Every other read (public, viewer and session ones, a launch's live state, the five live reads and the public
    // profile reads included: their own classes, refused when the counter can't answer, are counted in their handlers),
    // blocks, renewal and sign-out go through guard.
    for (const spec of router.specs.filter((s) => !costly.includes(s))) {
      for (const signedIn of [false, true]) assert(!closed(spec, signedIn), `${spec}${signedIn ? " signed in" : ""}`);
    }
    // Each class's numbers a minute: per IP, per account, whether it has a ceiling over every caller, and whether it is
    // refused when the counter can't answer.
    const table = Object.fromEntries(Object.entries(RATE_CLASSES).map(([c, l]) => [c, [l.perIp ?? null, l.perAddress ?? null, l.global !== undefined, l.failClosed]]));
    assertEquals(table, {
      public: [300, null, false, false],
      view: [120, null, false, false],
      session: [null, 120, false, false],
      auth: [20, null, true, true],
      refresh: [30, null, false, false],
      signout: [20, null, false, false],
      quote: [null, 60, true, true],
      build: [null, 60, true, true],
      disperse: [null, 20, false, true],
      disperse_check: [null, 30, false, true],
      submit: [null, 20, false, true],
      upload: [null, 10, true, true],
      metadata: [null, 10, true, true],
      activate: [30, 5, false, true],
      faucet: [30, 3, false, true],
      state: [null, null, true, true],
      state_public: [null, null, true, true],
      live: [null, null, true, true],
      live_public: [null, null, true, true],
      profile: [null, 10, false, true],
      report: [null, 5, false, true],
      block: [null, 30, false, false],
      profile_read: [null, null, true, true],
      profile_read_public: [60, null, false, true],
      handle_check: [30, null, false, true],
    });
  });

  Deno.test("viewer(): the token's account, or the public view of ?address=; accountViewer() needs one of them", async () => {
    const at = (query: string, authorization?: string) =>
      new Request(`http://127.0.0.1/functions/v1/lite/v1/account${query}`, { headers: authorization ? { authorization } : {} });
    const me = USER.publicKey();
    const other = OTHER.publicKey();
    assertEquals(await viewer(at(`?address=${other}`)), { address: other, scope: "public" });
    assertEquals(await viewer(at("")), { address: null, scope: "public" });
    // With a token, the token's account, whatever ?address= names.
    assertEquals(await viewer(at(`?address=${other}`, `Bearer ${token}`)), { address: me, scope: "owner" });
    await assertRejects(() => viewer(at("", "Bearer not-a-token")), ApiError, "Sign in again.");
    const badAddress = await viewer(at("?address=GNOPE")).catch((e) => e);
    assertEquals([badAddress.status, badAddress.code], [400, "bad_address"]);
    assertEquals(await accountViewer(at(`?address=${other}`)), { address: other, scope: "public" });
    assertEquals(await accountViewer(at("", `Bearer ${token}`)), { address: me, scope: "owner" });
    const missing = await accountViewer(at("")).catch((e) => e);
    const fixture = JSON.parse(await Deno.readTextFile(new URL("../fixtures/api/error-address-required.json", import.meta.url)));
    assertEquals({ error: { code: missing.code, message: missing.message, detail: null } }, fixture);
    assertEquals(missing.status, 400);
  });

  Deno.test("a POST body that is JSON but not an object is 400 bad_arg on every route that reads one (sign-in reads it as no fields)", async () => {
    const other = await signJwt({ sub: OTHER.publicKey(), net: "testnet", aud: "dyorhq-lite", iss: "dyorhq-lite", exp: 4_102_444_800, iat: 1_760_400_000 });
    const bodyless = ["POST /v1/account/activate", "POST /v1/account/faucet", "POST /v1/plans/:plan/steps/:step/build"];
    const reading = ROUTES.filter(([spec, , open]) => spec.startsWith("POST ") && !open && !bodyless.includes(spec) && !NOT_WRITTEN.includes(spec));
    assert(reading.length >= 12, `${reading.length} routes`);
    for (const [spec, path] of reading) {
      for (const body of ["null", "[]", '"x"', "7"]) {
        const res = await quietly(() => handle(new Request(`http://127.0.0.1/functions/v1/lite${path}`, { method: "POST", headers: { authorization: `Bearer ${other}` }, body })));
        assertEquals([res.status, (await res.json()).error.code], [400, "bad_arg"], `${spec} ${body}`);
      }
    }
  });

  Deno.test("routes not written yet answer 501, after the session check", async () => {
    for (const spec of NOT_WRITTEN) {
      const [, path] = ROUTES.find(([s]) => s === spec)!;
      const res = await handle(request(spec, path, token));
      assertEquals([res.status, (await res.json()).error.code], [501, "not_implemented"], spec);
    }
  });

  Deno.test("GET /v1/config serves every field of §6.2, with testnet's values", async () => {
    const res = await handle(request("GET /v1/config", "/v1/config", null));
    assertEquals([res.status, res.headers.get("cache-control")], [200, "public, max-age=30"]);
    const c = await res.json();
    assertEquals(Object.keys(c), [
      "network",
      "passphrase",
      "rpcUrl",
      "horizonUrl",
      "activation",
      "sponsor",
      "deployment",
      "explorer",
      "fees",
      "faucet",
      "limits",
      "pricing",
      "assets",
      "contracts",
      "allowlist",
      "bridge",
      "flags",
      "minBuild",
      "inviteRequired",
      "privyWallets",
    ]);
    assertEquals(c.network, "testnet");
    assertEquals(c.passphrase, "Test SDF Network ; September 2015");
    assertEquals(c.rpcUrl, "https://soroban-testnet.stellar.org");
    assertEquals(c.horizonUrl, "https://horizon-testnet.stellar.org");
    assertEquals(c.activation, "sponsored");
    assertEquals(c.sponsor, SPONSOR.publicKey());
    assertEquals(c.deployment, { id: "testnet", launchpad: testnetDeployment.launchpad });
    assertEquals(c.explorer, "https://stellar.expert/explorer/testnet");
    assertEquals(c.fees, { payer: "user", maxFee: "6000000", maxInclusionPerOp: "10000", starterInnerFeeMax: "1000000", starterSwap: false, fundingFloor: "1000000" });
    assertEquals(c.faucet, { amount: "10000" });
    assertEquals(c.limits, { launchName: [1, 32], launchSymbol: [2, 10], uriMax: 256, uploadBytes: 26214400, disperseMin: 2, disperseMax: 100, disperseBatch: 50 });
    assertEquals(c.pricing, { kind: "reference", source: "Kraken", network: "mainnet", note: "Testnet assets have no market. XLM and USDC are valued at mainnet market prices." });
    assertEquals(Object.keys(c.assets[0]), ["id", "code", "name", "decimals", "contract", "classic", "note", "priceRef", "logo", "listed"]);
    assertEquals(c.assets.map((a: Record<string, unknown>) => [a.id, a.priceRef, a.logo, a.listed]), [["XLM", "XLM", "XLM", true], ["USDC", "USDC", "USDC", true], ["BUSDC", "USDC", null, false]]);
    assertEquals(c.contracts.launchpad, testnetDeployment.launchpad);
    assertEquals(c.flags, { enabled: true, maintenance: false });
    assertEquals(c.minBuild, 1);
    assertEquals(c.inviteRequired, false);
    // On unless the owner's LITE_PRIVY_WALLETS says off.
    assertEquals(c.privyWallets, true);
  });

  Deno.test("GET /v1/config answers the network's keyless RPC, never STELLAR_RPC_URL", async () => {
    // The API's own RPC, a provider's URL with its key in the path: valid on both networks, and never published.
    const key = "KEY0123456789abcdef";
    Deno.env.set("STELLAR_RPC_URL", `https://rpc.provider.example/v1/${key}`);
    try {
      const testnet = await handle(request("GET /v1/config", "/v1/config", null));
      const testnetText = await testnet.text();
      assertEquals([testnet.status, JSON.parse(testnetText).rpcUrl], [200, "https://soroban-testnet.stellar.org"]);
      assert(!testnetText.includes(key) && !testnetText.includes("rpc.provider"), "testnet's config never carries the API's RPC");
      // Mainnet has no keyless public RPC yet: an empty string, which the app still decodes as one. Its sponsor signs
      // through its signing service, so it has that service's settings and no SPONSOR_SECRET.
      Deno.env.set("LITE_NETWORK", "mainnet");
      for (const [k, v] of Object.entries(MAINNET_SPONSOR_ENV)) v === undefined ? Deno.env.delete(k) : Deno.env.set(k, v);
      const mainnet = await handle(request("GET /v1/config", "/v1/config", null));
      const mainnetText = await mainnet.text();
      assertEquals([mainnet.status, JSON.parse(mainnetText).network, JSON.parse(mainnetText).rpcUrl], [200, "mainnet", ""]);
      assert(!mainnetText.includes(key) && !mainnetText.includes("rpc.provider"), "mainnet's config never carries the API's RPC");
      assertEquals(JSON.parse(mainnetText).sponsor, SPONSOR.publicKey(), "mainnet's sponsor is SPONSOR_PUBLIC_KEY");
    } finally {
      Deno.env.delete("STELLAR_RPC_URL");
      Deno.env.set("LITE_NETWORK", "testnet");
      for (const k of ["SPONSOR_SIGNER_URL", "SPONSOR_SIGNER_TOKEN", "SPONSOR_PUBLIC_KEY"]) Deno.env.delete(k);
      Deno.env.set("SPONSOR_SECRET", SPONSOR.secret());
    }
  });

  Deno.test("GET /v1/config: privyWallets follows LITE_PRIVY_WALLETS, the owner's switch", async () => {
    try {
      for (const [setting, expected] of [["off", false], ["on", true]] as const) {
        Deno.env.set("LITE_PRIVY_WALLETS", setting);
        const res = await handle(request("GET /v1/config", "/v1/config", null));
        assertEquals((await res.json()).privyWallets, expected, setting);
      }
    } finally {
      Deno.env.delete("LITE_PRIVY_WALLETS");
    }
  });

  Deno.test("GET /v1/config: inviteRequired follows LITE_INVITE_REQUIRED on testnet, for QA", async () => {
    Deno.env.set("LITE_INVITE_REQUIRED", "1");
    try {
      assertEquals((await (await handle(request("GET /v1/config", "/v1/config", null))).json()).inviteRequired, true);
    } finally {
      Deno.env.delete("LITE_INVITE_REQUIRED");
    }
  });

  Deno.test("GET /v1/config: a testnet stack may activate through Friendbot; the user pays fees and no starter swap is offered either way", async () => {
    Deno.env.set("LITE_ACTIVATION", "friendbot");
    try {
      const c = await (await handle(request("GET /v1/config", "/v1/config", null))).json();
      assertEquals([c.activation, c.fees.starterSwap, c.fees.payer], ["friendbot", false, "user"]);
    } finally {
      Deno.env.delete("LITE_ACTIVATION");
    }
  });

  for (const r of ROUTE_REQUESTS) {
    Deno.test(`${r.method} ${r.path} answers as recorded (${r.name})`, async () => {
      const recorded: RecordedRoute = JSON.parse(await Deno.readTextFile(fixtureUrl(r.name)));
      const got = await send(handle, r, r.auth ? token : null);
      if (r.grown) {
        // Grown on purpose (r.grown says how): what was recorded is still there, unchanged.
        assertEquals([got.status, got.headers["content-type"]], [recorded.response.status, recorded.response.headers["content-type"]]);
        assertContains(got.body, recorded.response.body);
        return;
      }
      assertEquals({ status: got.status, headers: got.headers }, { status: recorded.response.status, headers: recorded.response.headers });
      assertEquals(got.text, JSON.stringify(recorded.response.body));
      if (r.auth) {
        const anonymous = await send(handle, r, null);
        assertEquals(anonymous.status, 401);
        assertEquals({ status: anonymous.status, headers: anonymous.headers }, { status: recorded.anonymous!.status, headers: recorded.anonymous!.headers });
        assertEquals(anonymous.text, JSON.stringify(recorded.anonymous!.body));
      }
    });
  }
}
