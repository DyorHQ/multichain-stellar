// Moderation of public profiles (docs/DESIGN-stellar-parity.md §6.19; docs/API-lite.md §18; _shared/profiles.ts):
// reports, which DyorHQ reads with SQL, and the session's own blocks, whose accounts' profiles it no longer sees
// (GET /v1/profiles). Session routes. Limits (_shared/ratelimit.ts, lite/index.ts ROUTE_RATES): a report counts in
// `report`, 5 a minute per account and refused when the counter can't answer, and at most 20 a UTC day per reporter
// (profiles.ts); a block and an unblock in `block`, 30 a minute per account, which goes through when the counter can't
// answer.
import { json, readJson, Router } from "../../_shared/http.ts";
import { block, blocksOf, report, unblock } from "../../_shared/profiles.ts";
import { user } from "./auth.ts";

export function register(router: Router): void {
  router.on("POST /v1/reports", async ({ req }) => {
    const u = await user(req);
    await report(u, await readJson(req));
    return new Response(null, { status: 204 });
  });

  router.on("GET /v1/blocks", async ({ req }) => json(await blocksOf(await user(req))));

  router.on("POST /v1/blocks", async ({ req }) => {
    const u = await user(req);
    await block(u, await readJson(req));
    return new Response(null, { status: 204 });
  });

  router.on("DELETE /v1/blocks/:address", async ({ req, params }) => {
    await unblock(await user(req), params.address);
    return new Response(null, { status: 204 });
  });
}
