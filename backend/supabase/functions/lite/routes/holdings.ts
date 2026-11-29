// Holdings: GET /v1/holdings, everything the account holds, valued, for Home and Portfolio (§6.5). A viewer route: the
// owner's view with a token; without one, the public view of ?address= (400 address_required with neither).
// Each answer read from the chain counts against a ceiling over every caller (ratelimit.ts liveCount), once, before
// Horizon or the RPC is asked: every owner's view (it reads the account on Horizon, and a balance() per launch token,
// each time) against `live`; a public view against `live_public` only when this isolate holds no 15 s copy of it.
import { holdings, publicHoldings } from "../../_shared/holdings.ts";
import { clientIp, json, PUBLIC_VIEW_CACHE, Router } from "../../_shared/http.ts";
import { liveCount } from "../../_shared/ratelimit.ts";
import { accountViewer } from "./auth.ts";

export function register(router: Router): void {
  router.on("GET /v1/holdings", async ({ req }) => {
    const v = await accountViewer(req);
    const count = liveCount(v.scope === "owner", clientIp(req));
    if (v.scope === "owner") {
      await count();
      return json(await holdings(v.address, "owner"));
    }
    return json(await publicHoldings(v.address, Date.now(), { count }), 200, PUBLIC_VIEW_CACHE);
  });
}
