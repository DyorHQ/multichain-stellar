// Account: balances and the XLM position (a viewer route), activation, trustlines, testnet's one claim of Friendbot's
// test XLM, sends and recipient checks (§1.1 decision 7, §4.3, §6.4).
import { accountView, activate, publicAccountView, recipient, sendPlan, testnetFaucet, trustPlan } from "../../_shared/account.ts";
import { amountArg, bad, clientIp, json, PUBLIC_VIEW_CACHE, readJson, Router, stringArg } from "../../_shared/http.ts";
import { liveCount } from "../../_shared/ratelimit.ts";
import { accountViewer, user } from "./auth.ts";

/** An asset id: XLM, USDC, BUSDC, a C… contract or CODE:G… (at most 12 + 1 + 56 characters). */
const ASSET_ID_MAX = 69;

export function register(router: Router): void {
  // The owner's view with a token; without one, the public view of ?address= (400 address_required with neither).
  // Each answer read from the chain counts against a ceiling over every caller (ratelimit.ts liveCount), once, before
  // Horizon is asked: every owner's view (the account on Horizon, and a balance() per launch token, each time) against
  // `live`; a public view against `live_public` only when this isolate holds no 15 s copy of it.
  router.on("GET /v1/account", async ({ req }) => {
    const v = await accountViewer(req);
    const count = liveCount(v.scope === "owner", clientIp(req));
    if (v.scope === "owner") {
      await count();
      return json(await accountView(v.address, "owner", clientIp(req)));
    }
    return json(await publicAccountView(v.address, { count }), 200, PUBLIC_VIEW_CACHE);
  });

  // Activation and the faucet ask Friendbot (or DyorHQ's sponsor) for something: each is limited per IP and per address
  // before it gets here (_shared/ratelimit.ts RATE_CLASSES activate and faucet).
  router.on("POST /v1/account/activate", async ({ req }) => {
    const u = await user(req);
    return json(await activate(u, clientIp(req)));
  });

  router.on("POST /v1/account/trust", async ({ req }) => {
    const u = await user(req);
    const body = await readJson<{ asset?: unknown }>(req);
    return json(await trustPlan(u, stringArg(body.asset, "asset", ASSET_ID_MAX)));
  });

  router.on("POST /v1/account/faucet", async ({ req }) => {
    const u = await user(req);
    return json(await testnetFaucet(u));
  });

  router.on("POST /v1/send", async ({ req }) => {
    const u = await user(req);
    const body = await readJson<{ asset?: unknown; to?: unknown; amount?: unknown; memo?: unknown; memoType?: unknown }>(req);
    const amount = amountArg(body.amount, "amount");
    const to = stringArg(body.to, "to", 69);
    // Exchanges often need a memo on deposits to them: text, a number (id) or a hash.
    const memo = body.memo === undefined || body.memo === null || body.memo === "" ? null : stringArg(body.memo, "memo", 100);
    const memoType = memo ? String(body.memoType ?? "text") : null;
    if (memoType && !["text", "id", "hash"].includes(memoType)) throw bad("bad_memo", "memoType is text, id or hash.");
    return json(await sendPlan(u, { asset: stringArg(body.asset, "asset", ASSET_ID_MAX), to, amount, memo, memoType }));
  });

  // Whether an address exists and can receive an asset; refuses M… addresses (§6.4).
  router.on("GET /v1/recipient/:address", async ({ req, params, url }) => {
    await user(req);
    const asset = url.searchParams.get("asset");
    return json(await recipient(params.address, asset ? stringArg(asset, "asset", ASSET_ID_MAX) : null));
  });
}
