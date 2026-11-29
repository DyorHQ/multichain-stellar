// The functions' npm packages as deno.lock resolves them (backend/supabase/functions/deno.json, package.json).
// - Blend's SDK (@blend-capital/blend-sdk 3.3.1) pins its own Stellar SDK exactly, 16.3.0, and that one pins an older
//   axios. Left alone, the lock carries two Stellar SDKs and two axios versions. package.json's "overrides" moves
//   Blend's Stellar SDK onto the one deno.json pins (the same 16.x line), so the functions carry one Stellar SDK and the
//   axios it brings; Blend only reads pools and positions through it (_shared/earn.ts), and earn.test.ts drives its
//   pool read through the real SDK. follow-redirects, which Blend and axios both ask for, is overridden to a fixed
//   version too.
// - Deno takes "overrides" from package.json only (a deno.json "overrides" field changes nothing), and a package.json
//   beside deno.json would switch Deno to a node_modules directory nobody installs; deno.json's "nodeModulesDir":
//   "none" keeps it resolving npm packages from its own cache, as before.
// - When deno.json's Stellar SDK pin moves, the override moves with it. Deno applies a changed override only when it
//   resolves afresh, so relock from the repository root with:
//     rm backend/supabase/functions/deno.lock
//     deno install --config backend/supabase/functions/deno.json
//     deno install --config backend/supabase/functions/deno.json --entrypoint backend/tests/unit/*.test.ts
//   and read the lock's diff. CI runs deno with --frozen, so a lock that doesn't match deno.json and package.json fails
//   there, and .github/workflows/deps.yml runs deno audit on the lock.
import { assert, assertEquals } from "jsr:@std/assert@1";

const FUNCTIONS = new URL("../../supabase/functions/", import.meta.url);
const read = (name: string) => JSON.parse(Deno.readTextFileSync(new URL(name, FUNCTIONS)));

const denoJson = read("deno.json");
const lock = read("deno.lock");
const SDK = "@stellar/stellar-sdk";

/** The version deno.json's import map pins the Stellar SDK to. */
function pinnedSdk(): string {
  const spec: string = denoJson.imports[SDK];
  const prefix = `npm:${SDK}@`;
  assert(spec.startsWith(prefix), `deno.json imports ${SDK} as ${spec}`);
  const version = spec.slice(prefix.length);
  assert(/^\d+\.\d+\.\d+$/.test(version), `deno.json pins ${SDK} to an exact version, not ${version}`);
  return version;
}

/** Every version of an npm package in the lock, sorted. */
function versions(name: string): string[] {
  const prefix = `${name}@`;
  return Object.keys(lock.npm).filter((key) => key.startsWith(prefix)).map((key) => key.slice(prefix.length)).sort();
}

/** a >= b for x.y.z versions; anything after the three numbers (a peer suffix) is ignored. */
function atLeast(a: string, b: string): boolean {
  const parts = (v: string) => {
    const m = v.match(/^(\d+)\.(\d+)\.(\d+)/);
    assert(m, `${v} is not an x.y.z version`);
    return m.slice(1).map(Number);
  };
  const [x, y] = [parts(a), parts(b)];
  for (let i = 0; i < 3; i++) if (x[i] !== y[i]) return x[i] > y[i];
  return true;
}

Deno.test("the functions carry one Stellar SDK: the version deno.json pins, Blend's included", () => {
  assertEquals(versions(SDK), [pinnedSdk()]);
  const blend = Object.keys(lock.npm).filter((key) => key.startsWith("@blend-capital/blend-sdk@"));
  assert(blend.length > 0, "Blend's SDK is in the lock");
  for (const key of blend) {
    const sdk = (lock.npm[key].dependencies as string[]).filter((d) => d === SDK || d.startsWith(`${SDK}@`));
    assert(sdk.every((d) => d === SDK || d === `${SDK}@${pinnedSdk()}`), `${key} resolves ${sdk.join(", ")}`);
  }
});

Deno.test("the HTTP client packages are at or above their fixed versions: axios 1.20.0, follow-redirects 1.16.2", () => {
  const floors: Record<string, string> = { "axios": "1.20.0", "follow-redirects": "1.16.2" };
  for (const [name, floor] of Object.entries(floors)) {
    for (const v of versions(name)) assert(atLeast(v, floor), `${name}@${v} is below ${floor}`);
  }
});

Deno.test("package.json's override names the Stellar SDK deno.json pins, and the lock was made with it", () => {
  const packageJson = read("package.json");
  assertEquals(packageJson.overrides?.[SDK], pinnedSdk());
  assertEquals(lock.workspace?.packageJson?.overrides, packageJson.overrides, "the lock records these overrides");
});

Deno.test("with a package.json beside it, deno.json keeps Deno resolving npm packages from its cache", () => {
  assertEquals(denoJson.nodeModulesDir, "none");
});
