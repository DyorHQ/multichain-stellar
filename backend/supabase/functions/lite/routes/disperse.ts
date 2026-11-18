// Disperse (docs/DESIGN-stellar-native.md §3.4): what each of a list's recipients needs to receive an asset, and the
// plan that pays them all, 50 to a transaction.
import { disperseCheck, dispersePlan } from "../../_shared/disperse.ts";
import { json, rateLimit, readJson, Router, stringArg } from "../../_shared/http.ts";
import { user } from "./auth.ts";

/** An asset id: XLM, USDC, BUSDC, a C… contract or CODE:G… (at most 12 + 1 + 56 characters). */
const ASSET_ID_MAX = 69;

export function register(router: Router): void {
  // Whether each address exists and can receive the asset, in the order asked; refuses M… addresses, as a send does.
  router.on("POST /v1/disperse/check", async ({ req }) => {
    const u = await user(req);
    rateLimit(`disperse-check:${u}`, 30);
    const body = await readJson<{ asset?: unknown; recipients?: unknown }>(req);
    return json(await disperseCheck({ asset: stringArg(body.asset, "asset", ASSET_ID_MAX), recipients: body.recipients }));
  });

  router.on("POST /v1/disperse", async ({ req }) => {
    const u = await user(req);
    rateLimit(`disperse:${u}`, 20);
    const body = await readJson<{ asset?: unknown; payouts?: unknown }>(req);
    return json(await dispersePlan(u, { asset: stringArg(body.asset, "asset", ASSET_ID_MAX), payouts: body.payouts }));
  });
}
