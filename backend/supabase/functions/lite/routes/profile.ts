// Public profiles (docs/DESIGN-stellar-parity.md §6.19; docs/API-lite.md §18; _shared/profiles.ts): the session's own
// profile (a unique @handle and a checked photo), everyone's public profiles by address, and whether a handle can be
// had. Limits (_shared/ratelimit.ts): POST and DELETE /v1/profile count in `profile`, 10 a minute per account, refused
// when the counter can't answer (lite/index.ts ROUTE_RATES); the two public reads count in their handlers, before the
// database is read: GET /v1/profiles against `profile_read` (a ceiling over every caller) and, without a token,
// `profile_read_public` (60 a minute per IP group), GET /v1/handle/:handle/available against `handle_check` (30 a
// minute per IP group), each refused when the counter can't answer.
import { clientIp, json, PUBLIC_VIEW_CACHE, readJson, Router } from "../../_shared/http.ts";
import { deleteProfile, handleAvailability, ownProfile, profileAddresses, publicProfiles, saveProfile } from "../../_shared/profiles.ts";
import { bucketsFor, type RateClass, takeRates } from "../../_shared/ratelimit.ts";
import { hasToken, tokenSubject, user } from "./auth.ts";

export function register(router: Router): void {
  router.on("GET /v1/profile", async ({ req }) => json(await ownProfile(await user(req))));

  // A field left out stays as it is; null clears it. Answers the profile as written.
  router.on("POST /v1/profile", async ({ req }) => {
    const u = await user(req);
    return json(await saveProfile(u, await readJson(req)));
  });

  // Account deletion: the profile, its photo, the reports the account made and its blocks. 204 whether or not there
  // was a profile.
  router.on("DELETE /v1/profile", async ({ req }) => {
    await deleteProfile(await user(req));
    return new Response(null, { status: 204 });
  });

  // A viewer route (lite/index.ts VIEWER): no token needed. With one (checked by the guard: a bad or expired token is
  // 401), the accounts its account blocked are left out and the answer is the caller's own, never cached; without one
  // it may be cached 15 s, as every public view.
  router.on("GET /v1/profiles", async ({ req, url }) => {
    const viewer = hasToken(req) ? await user(req) : null;
    const addresses = profileAddresses(url.searchParams.get("addresses"));
    const classes: RateClass[] = viewer ? ["profile_read"] : ["profile_read_public", "profile_read"];
    await takeRates(bucketsFor(classes, { ip: clientIp(req), address: viewer }));
    const body = await publicProfiles(addresses, viewer);
    return viewer ? json(body) : json(body, 200, PUBLIC_VIEW_CACHE);
  });

  // Public (lite/index.ts PUBLIC). A request whose token verifies (no database read) is answered for that account: its
  // own handle, and the handles held for it, count as available. Never cached: a handle can be taken at any moment.
  router.on("GET /v1/handle/:handle/available", async ({ req, params }) => {
    await takeRates(bucketsFor(["handle_check"], { ip: clientIp(req) }));
    return json(await handleAvailability(params.handle, await tokenSubject(req)));
  });
}
