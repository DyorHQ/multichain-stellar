// Activity: the account's transactions, bridge transfers and anchor transfers, newest first (§6.10), by section, kind,
// period and market, a page at a time (`next`, then ?cursor=). With ?onchain=1 (Recent Activity), the account's payments
// on the ledger that DyorHQ didn't make too: a deposit from another wallet. A session route: DyorHQ's history.
import { activityPage, cursorArg, kindArg, marketArg, periodArg, sectionArg } from "../../_shared/activity.ts";
import { bad, intArg, json, Router } from "../../_shared/http.ts";
import { user } from "./auth.ts";

/** Items answered when ?limit= is absent, and at most. */
const LIMIT_DEFAULT = 80;
const LIMIT_MAX = 200;

/** ?onchain=: 1 to merge the account's payments on the ledger, 0 (or absent) for DyorHQ's items alone. */
function onchainArg(v: string | null): boolean {
  if (v === null || v === "" || v === "0") return false;
  if (v === "1") return true;
  throw bad("bad_arg", "onchain is 1 or 0.");
}

export function register(router: Router): void {
  router.on("GET /v1/activity", async ({ req, url }) => {
    const u = await user(req);
    const q = url.searchParams;
    const onchain = onchainArg(q.get("onchain"));
    const page = await activityPage(u, {
      section: sectionArg(q.get("section")),
      kind: kindArg(q.get("kind")),
      period: periodArg(q.get("period"), "all"),
      market: marketArg(q.get("market")),
      limit: intArg(q.get("limit") ?? LIMIT_DEFAULT, "limit", 1, LIMIT_MAX),
      cursor: cursorArg(q.get("cursor")),
      onchain,
    });
    return json({ items: page.items, next: page.next, ...(onchain ? { onchain: page.onchain } : {}) });
  });
}
