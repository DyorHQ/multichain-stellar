// Contract deployments by name (docs/DESIGN-stellar-parity.md §6.16), in two generations
// (docs/DESIGN-stellar-contracts-v2.md §17, §20.1): v1 (retired) and v2 (live). LITE_DEPLOYMENT picks a deployment and
// defaults to the network's name:
// - testnet: v1 from testnet.json, v2 from the owner's testnet-v2.json, imported here (BUNDLED_V2); both are bundled,
//   so the hosted functions never read a file;
// - testnet-qa: v2 from testnet-qa-v2.json and v1 from testnet-qa.json, each where it was made (read when testnet-qa is
//   first selected);
// - mainnet: nothing deployed yet.
// deploy-contracts.ts writes the v1 files and deploy-contracts-v2.ts the v2 ones; gen-pinned.ts pins the app to one
// deployment. Every format is checked here (parseDeployment, parseDeploymentV2). A file is the record of everything its
// deploy put on chain: what this API no longer serves stays in it, well-formed and unread.
import testnet from "./testnet.json" with { type: "json" };
import testnetV2 from "./testnet-v2.json" with { type: "json" };

/** The contract generations (DESIGN-stellar-contracts-v2 §17). v1 is retired: immutable and never redeployed, its
 *  launches keep selling and claiming. v2 is live. */
export const GENERATIONS = [
  { generation: 1, name: "v1", status: "retired" },
  { generation: 2, name: "v2", status: "live" },
] as const;

/** A v1 deployment. */
export interface Deployment {
  /** Its name: "testnet", "testnet-qa". */
  id: string;
  network: "testnet" | "mainnet";
  launchpad: string;
  launchTokenWasmHash: string;
  launchpadWasmHash: string;
  deployLedger: number;
  deployedAt: string;
  /** What the deploy's own smoke test created: indexed, never listed in a live feed. */
  smoke: { launches: string[] };
  /** The first ledger worth indexing, after configuration and any smoke test. Null: from deployLedger. */
  indexFromLedger: number | null;
}

/** Every deployment name and its network, deployed or not: deploy-contracts.ts makes them, LITE_DEPLOYMENT selects. */
export const DEPLOYMENT_NETWORKS: Record<string, "testnet" | "mainnet"> = {
  testnet: "testnet",
  "testnet-qa": "testnet",
  mainnet: "mainnet",
};

const CONTRACT_ID = /^C[A-Z2-7]{55}$/;
const ACCOUNT_ID = /^G[A-Z2-7]{55}$/;
const WASM_HASH = /^[0-9a-f]{64}$/;

/** deployments/<id>.json, checked: throws on anything a deploy wouldn't have written. The files also record the admin
 *  and the treasury, for the runbook. Nothing here reads them: the API never depends on who they are. */
export function parseDeployment(id: string, raw: Record<string, unknown>): Deployment {
  const fail = (what: string): never => {
    throw new Error(`deployments/${id}.json: ${what}`);
  };
  const text = (k: string): string => {
    const v = raw[k];
    if (typeof v !== "string" || v === "") fail(`${k} is missing`);
    return v as string;
  };
  const network = text("network");
  if (network !== "testnet" && network !== "mainnet") fail(`network is ${network}`);
  if (!Number.isInteger(raw.deployLedger)) fail("deployLedger is missing");
  const deployLedger = raw.deployLedger as number;
  // A smoke id that doesn't parse would leave a test item listed: refuse the file instead.
  const smoke = (raw.smoke ?? {}) as { launches?: unknown };
  const launches = smoke.launches ?? [];
  if (!Array.isArray(launches) || !launches.every((t) => typeof t === "string" && CONTRACT_ID.test(t))) {
    fail("smoke.launches must list launch token contract ids (C…)");
  }
  const from = raw.indexFromLedger ?? null;
  if (from !== null && !(Number.isInteger(from) && (from as number) >= deployLedger)) {
    fail("indexFromLedger must be a ledger at or after deployLedger, or null");
  }
  return {
    id,
    network: network as Deployment["network"],
    launchpad: text("launchpad"),
    launchTokenWasmHash: text("launchTokenWasmHash"),
    launchpadWasmHash: text("launchpadWasmHash"),
    deployLedger,
    deployedAt: text("deployedAt"),
    smoke: { launches: launches as string[] },
    indexFromLedger: from as number | null,
  };
}

export const DEPLOYMENTS: Record<string, Deployment | null> = {
  testnet: parseDeployment("testnet", testnet),
  mainnet: null,
};

const QA = "testnet-qa";

const files = new Map<string, Record<string, unknown> | null>();

/** deployments/<file>.json, read on first use; null when there is no such file. Only testnet-qa's files are read this
 *  way: they exist only where they were made, and testnet-qa is served only there (local-stack.sh). A hosted function
 *  can't read a file while it serves a request (Supabase allows synchronous file reads only while a module loads), so
 *  the hosted deployment's files are imported instead. A malformed file throws when its deployment is selected, never
 *  while importing this module, so it can't break networks.ts and the main deployment. */
function readDeploymentFile(file: string): Record<string, unknown> | null {
  if (!files.has(file)) {
    let text: string | null = null;
    try {
      text = Deno.readTextFileSync(new URL(`./${file}.json`, import.meta.url));
    } catch (e) {
      if (!(e instanceof Deno.errors.NotFound)) throw e;
    }
    let raw: unknown = null;
    if (text !== null) {
      try {
        raw = JSON.parse(text);
      } catch (e) {
        throw new Error(`deployments/${file}.json is not valid JSON: ${(e as Error).message}`);
      }
      if (typeof raw !== "object" || raw === null || Array.isArray(raw)) {
        throw new Error(`deployments/${file}.json is not an object`);
      }
    }
    files.set(file, raw as Record<string, unknown> | null);
  }
  return files.get(file)!;
}

function knownName(name: string): void {
  if (!Object.hasOwn(DEPLOYMENT_NETWORKS, name)) {
    throw new Error(`Unknown deployment "${name}" (LITE_DEPLOYMENT): ${Object.keys(DEPLOYMENT_NETWORKS).join(", ")}`);
  }
}

/** The v1 deployment called `name`; null where it has none: testnet-qa without testnet-qa.json, mainnet. Throws on a
 *  name nobody deployed. */
export function deploymentByName(name: string): Deployment | null {
  knownName(name);
  if (Object.hasOwn(DEPLOYMENTS, name)) return DEPLOYMENTS[name];
  const raw = readDeploymentFile(name);
  return raw ? parseDeployment(name, raw) : null;
}

/** Both generations of the deployment called `name` (LITE_DEPLOYMENT), each null where it has none yet. Throws on a
 *  name nobody deployed, and on testnet-qa where neither of its files exists. */
export function deploymentsByName(name: string): { v1: Deployment | null; v2: DeploymentV2 | null } {
  const v1 = deploymentByName(name);
  const v2 = deploymentV2ByName(name);
  if (name === QA && !v1 && !v2) {
    throw new Error(`No deployments/${QA}.json or ${V2_FILES[QA]}.json here (LITE_DEPLOYMENT): they exist only where they were made`);
  }
  return { v1, v2 };
}

// ------------------------------------------------------------------------------------------------ v2

/** Each deployment's v2 file, as deploy-contracts-v2.ts names it (its profile's deploymentFile). */
export const V2_FILES: Record<string, string> = { testnet: "testnet-v2", [QA]: "testnet-qa-v2" };

/** launchpad-v2's durations in seconds (dyor_common::LaunchDurations), named as in the contract and the file. */
export interface LaunchDurationsV2 {
  grace: number;
  /** After stuck_since, how long only the creator's venue may be retried before graduate_fallback (finding F14). */
  fallback_delay: number;
  rescue_admin: number;
  rescue_public: number;
  locked_fallback: number;
  takeover_delay: number;
  takeover_window: number;
  timelock: number;
  timelock_window: number;
  /** The locker's harvest interval (finding F6). */
  harvest_interval: number;
}

export const LAUNCH_DURATION_KEYS: readonly (keyof LaunchDurationsV2)[] = [
  "grace",
  "fallback_delay",
  "rescue_admin",
  "rescue_public",
  "locked_fallback",
  "takeover_delay",
  "takeover_window",
  "timelock",
  "timelock_window",
  "harvest_interval",
];

const MINUTE = 60;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;

/** dyor-common's two sets of launch durations (contracts/common/src/durations.rs, §14.3), which
 *  deploy-contracts-v2.ts deploys and no other (lib/v2-profile.ts checkDurations; a unit test compares the values):
 *  production on every deployment but testnet-qa. The pins and the verifiers bind the production values for the
 *  owner's testnet. */
export const DURATION_SETS_V2: Readonly<Record<"production" | "testnet-qa", { launch: LaunchDurationsV2 }>> = {
  production: {
    launch: {
      grace: HOUR,
      fallback_delay: HOUR,
      rescue_admin: 7 * DAY,
      rescue_public: 30 * DAY,
      locked_fallback: DAY,
      takeover_delay: 3 * DAY,
      takeover_window: 3 * DAY,
      timelock: 48 * HOUR,
      timelock_window: 7 * DAY,
      harvest_interval: HOUR,
    },
  },
  "testnet-qa": {
    launch: {
      grace: MINUTE,
      fallback_delay: MINUTE,
      rescue_admin: 5 * MINUTE,
      rescue_public: 15 * MINUTE,
      locked_fallback: 2 * MINUTE,
      takeover_delay: 2 * MINUTE,
      takeover_window: 5 * MINUTE,
      timelock: 2 * MINUTE,
      timelock_window: 10 * MINUTE,
      harvest_interval: MINUTE,
    },
  },
};

export type VenueKindV2 = "Soroswap" | "Aquarius" | "HoldOnly" | "QaFail";

/** One row of launchpad-v2's venue table, as the deploy read it back from venues() (finding F8). */
export interface VenueV2 {
  id: number;
  kind: VenueKindV2;
  executor: string;
  feeFraction: number;
  enabled: boolean;
}

/** A v2 deployment: deployments/<name>-v2.json, as deploy-contracts-v2.ts's deploymentRecord() writes it. */
export interface DeploymentV2 {
  /** The file's name: "testnet-v2", "testnet-qa-v2". */
  id: string;
  /** The deployment it belongs to (LITE_DEPLOYMENT): "testnet", "testnet-qa". */
  deployment: string;
  network: "testnet";
  /** deploy-contracts-v2.ts's --generation: the redeploy counter in the salts, not the contract generation. */
  saltGeneration: number;
  /** The singletons. execAquarius only where the deployment has the Aquarius venue. */
  contracts: {
    launchpadV2: string;
    lpLocker: string;
    execSoroswap: string;
    execAquarius: string | null;
    /** Disperse (docs/DESIGN-stellar-native.md §3.2), where the deployment has one: it has no admin and no state, so
     *  it is deployed on its own, after the rest. Null until then, and the Disperse routes answer not_deployed. */
    disperse: string | null;
  };
  /** testnet-qa only: the failing venue, which the indexer watches and the e2e calls directly. Never in
   *  contractAllowlist and never pinned in the app. Null elsewhere. */
  qa: { qaExecFail: string } | null;
  /** testnet-qa's own classic quote asset (the venue-locked one); null elsewhere. */
  qaAsset: { code: string; issuer: string; sac: string } | null;
  /** The sha256 of each WASM this API's contracts run, by camel-case name (launchpadV2, launchTokenV2, …), as the
   *  deploy uploaded it. */
  wasmHashes: Record<string, string>;
  /** The contracts the launchpad creates at runtime have no fixed address: they are recognised by this hash. */
  runtimeWasmHashes: { launchTokenV2: string };
  venues: VenueV2[];
  /** launchpad-v2's quote_economics() per quote ("XLM", "USDC", "QA"), as read at deploy time. Live reads win. */
  quotes: Record<string, unknown>;
  aquarius: { enabled: boolean; reason: string | null };
  /** The launch durations: the "production" set everywhere but testnet-qa (§14.3). */
  durations: { set: "production" | "testnet-qa"; launch: LaunchDurationsV2 };
  ttl: { threshold: number; extend_to: number };
  deployLedger: number;
  deployedAt: string;
}

const SINGLETON_KEYS = ["launchpadV2", "lpLocker", "execSoroswap"] as const;
const QA_CONTRACTS = ["qaExecFail"] as const;
const RUNTIME_KEYS = ["launchTokenV2"] as const;
/** A testnet-qa test contract, by its name in a file: the failing venue, and every contract made to fail beside it. */
const isQaOnly = (key: string) => /QaFail$|^qaExecFail$/.test(key);
const VENUE_KINDS: readonly VenueKindV2[] = ["Soroswap", "Aquarius", "HoldOnly", "QaFail"];

/** deployments/<id>.json of v2, checked: throws on anything deploy-contracts-v2.ts wouldn't have written, and on any
 *  test-only piece (qa-exec-fail and the other contracts made to fail, the QA durations) outside testnet-qa. The
 *  launch durations must be the deployment's own set exactly, value by value, not only by its label (§14.3).
 *  The file also records the deployer and the roles (admin, guardians, treasury), for the record, and whatever else
 *  its deploy put on chain that this API doesn't serve: a contract id or a WASM hash under another name is checked to
 *  be one and left unread. Nothing here reads the roles: the API never depends on who they are, and the treasury is
 *  settable. */
export function parseDeploymentV2(id: string, raw: Record<string, unknown>): DeploymentV2 {
  const fail = (what: string): never => {
    throw new Error(`deployments/${id}.json: ${what}`);
  };
  const object = (v: unknown, what: string): Record<string, unknown> => {
    if (typeof v !== "object" || v === null || Array.isArray(v)) fail(`${what} must be an object`);
    return v as Record<string, unknown>;
  };
  const text = (k: string): string => {
    const v = raw[k];
    if (typeof v !== "string" || v === "") fail(`${k} is missing`);
    return v as string;
  };
  const whole = (v: unknown, what: string, min = 0): number => {
    if (!Number.isSafeInteger(v) || (v as number) < min) fail(`${what} must be a whole number from ${min}`);
    return v as number;
  };
  const deployment = text("deployment");
  if (V2_FILES[deployment] !== id) fail(`it is ${deployment}'s v2 deployment, not ${id}`);
  if (text("name") !== id) fail(`name is ${raw.name}`);
  if (text("network") !== "testnet") fail(`network is ${raw.network}: v2 is on testnet only (decision O4)`);
  const qaDeployment = deployment === QA;

  const contracts = object(raw.contracts, "contracts");
  // Every entry is a contract id, the ones this API doesn't read included.
  const malformed = Object.keys(contracts).filter((k) => typeof contracts[k] !== "string" || !CONTRACT_ID.test(contracts[k] as string));
  if (malformed.length) fail(`contracts.${malformed[0]} must be a contract id (C…)`);
  const contract = (k: string): string => {
    const v = contracts[k];
    if (typeof v !== "string" || !CONTRACT_ID.test(v)) fail(`contracts.${k} must be a contract id (C…)`);
    return v as string;
  };
  const singletons = Object.fromEntries(SINGLETON_KEYS.map((k) => [k, contract(k)])) as Record<typeof SINGLETON_KEYS[number], string>;
  const aquarius = object(raw.aquarius, "aquarius");
  if (typeof aquarius.enabled !== "boolean") fail("aquarius.enabled must be true or false");
  if (aquarius.reason !== null && typeof aquarius.reason !== "string") fail("aquarius.reason must be text or null");
  if (aquarius.enabled !== ("execAquarius" in contracts)) {
    fail(`contracts.execAquarius must be there exactly when aquarius.enabled is true`);
  }
  const execAquarius = aquarius.enabled ? contract("execAquarius") : null;
  const disperse = "disperse" in contracts ? contract("disperse") : null;
  const qaThere = Object.keys(contracts).filter(isQaOnly);
  if (!qaDeployment && qaThere.length) fail(`${qaThere.join(", ")}: testnet-qa only (decision O3, finding F4)`);
  if (qaDeployment && QA_CONTRACTS.some((k) => !(k in contracts))) fail(`testnet-qa needs ${QA_CONTRACTS.join(", ")}`);
  const qa = qaDeployment ? Object.fromEntries(QA_CONTRACTS.map((k) => [k, contract(k)])) as DeploymentV2["qa"] : null;

  const hashes = object(raw.wasmHashes, "wasmHashes");
  const needHashes = ["launchpadV2", "launchTokenV2", "execSoroswap", "lpLocker"];
  if (execAquarius) needHashes.push("execAquarius");
  if (disperse) needHashes.push("disperse");
  if (qaDeployment) needHashes.push("qaExecFail");
  for (const k of needHashes) {
    if (typeof hashes[k] !== "string" || !WASM_HASH.test(hashes[k] as string)) fail(`wasmHashes.${k} must be a sha256 in hex`);
  }
  // Every other entry is a hash too; Disperse's goes with its contract, and a test contract's with testnet-qa.
  for (const [k, v] of Object.entries(hashes)) {
    if (typeof v !== "string" || !WASM_HASH.test(v)) fail(`wasmHashes.${k} must be a sha256 in hex`);
  }
  if (!disperse && "disperse" in hashes) fail("wasmHashes: unexpected disperse");
  const qaHashes = Object.keys(hashes).filter(isQaOnly);
  if (!qaDeployment && qaHashes.length) fail(`wasmHashes: unexpected ${qaHashes.join(", ")}`);
  // The hashes this API reads: what its deploy uploaded besides stays in the file.
  const wasmHashes = Object.fromEntries(needHashes.map((k) => [k, hashes[k] as string]));
  const runtimeWasmHashes = Object.fromEntries(RUNTIME_KEYS.map((k) => [k, wasmHashes[k]])) as DeploymentV2["runtimeWasmHashes"];

  // Each venue's executor is this deployment's executor of that kind, read back from the chain (finding F8).
  const executorOf: Partial<Record<VenueKindV2, string | null>> = {
    Soroswap: singletons.execSoroswap,
    Aquarius: execAquarius,
    QaFail: qa?.qaExecFail ?? null,
  };
  if (!Array.isArray(raw.venues) || raw.venues.length === 0) fail("venues must list the venue table");
  const venues = (raw.venues as unknown[]).map((v, i): VenueV2 => {
    const row = object(v, `venues[${i}]`);
    const kind = row.kind as VenueKindV2;
    if (!VENUE_KINDS.includes(kind)) fail(`venues[${i}].kind is ${row.kind}`);
    if (typeof row.executor !== "string" || !CONTRACT_ID.test(row.executor)) fail(`venues[${i}].executor must be a contract id`);
    if (kind in executorOf && row.executor !== executorOf[kind]) fail(`venues[${i}]: a ${kind} venue whose executor isn't this deployment's`);
    if (typeof row.enabled !== "boolean") fail(`venues[${i}].enabled must be true or false`);
    return { id: whole(row.id, `venues[${i}].id`), kind, executor: row.executor as string, feeFraction: whole(row.feeFraction, `venues[${i}].feeFraction`), enabled: row.enabled as boolean };
  });
  if (new Set(venues.map((v) => v.id)).size !== venues.length) fail("venues: an id repeats");
  if (!venues.some((v) => v.kind === "Soroswap")) fail("venues: no Soroswap venue (every quote's fallback is one)");

  const durations = object(raw.durations, "durations");
  const set = durations.set;
  if (set !== (qaDeployment ? "testnet-qa" : "production")) {
    fail(`durations.set is ${set}: ${deployment} deploys the ${qaDeployment ? "testnet-qa" : "production"} set (decision O3)`);
  }
  const durationSet = <K extends string>(v: unknown, what: string, keys: readonly K[]): Record<K, number> => {
    const d = object(v, what);
    const extra = Object.keys(d).filter((k) => !(keys as readonly string[]).includes(k));
    if (extra.length) fail(`${what}: unknown ${extra.join(", ")}`);
    return Object.fromEntries(keys.map((k) => [k, whole(d[k], `${what}.${k}`, 1)])) as Record<K, number>;
  };
  const launch = durationSet(durations.launch, "durations.launch", LAUNCH_DURATION_KEYS);
  // A set labelled production but holding other values would be pinned in the app: compare every value,
  // harvest_interval (equal in both sets) and fallback_delay included.
  const own = DURATION_SETS_V2[set as "production" | "testnet-qa"];
  for (const [k, v] of Object.entries(own.launch)) {
    const value = (launch as unknown as Record<string, number>)[k];
    if (value !== v) fail(`durations.launch.${k} is ${value} s: the ${set} set has ${v} s (§14.3)`);
  }

  const ttl = object(raw.ttl, "ttl");
  const quotes = object(raw.quotes, "quotes");
  const qaAsset = raw.qaAsset === undefined ? null : object(raw.qaAsset, "qaAsset");
  if (!qaDeployment && qaAsset) fail("qaAsset: testnet-qa only (decision O3)");
  if (qaAsset && !(typeof qaAsset.code === "string" && ACCOUNT_ID.test(String(qaAsset.issuer)) && CONTRACT_ID.test(String(qaAsset.sac)))) {
    fail("qaAsset must be {code, issuer, sac}");
  }
  if (typeof raw.deployer !== "string" || !ACCOUNT_ID.test(raw.deployer)) fail("deployer must be an account (G…)");
  return {
    id,
    deployment,
    network: "testnet",
    saltGeneration: whole(raw.generation, "generation", 1),
    contracts: { ...singletons, execAquarius, disperse },
    qa,
    qaAsset: qaAsset ? { code: qaAsset.code as string, issuer: qaAsset.issuer as string, sac: qaAsset.sac as string } : null,
    wasmHashes,
    runtimeWasmHashes,
    venues,
    quotes,
    aquarius: { enabled: aquarius.enabled as boolean, reason: (aquarius.reason as string | null) ?? null },
    durations: { set: set as "production" | "testnet-qa", launch },
    ttl: { threshold: whole(ttl.threshold, "ttl.threshold", 1), extend_to: whole(ttl.extend_to, "ttl.extend_to", 1) },
    deployLedger: whole(raw.deployLedger, "deployLedger", 1),
    deployedAt: text("deployedAt"),
  };
}

/** v2 files bundled with the functions, by file. testnet's v2 deployment comes from here only: a hosted function has
 *  only what is imported, and it can't read a file while serving. The owner's testnet-v2.json is imported beside
 *  testnet.json (a unit test and gen-pinned.ts check it is). testnet-qa-v2.json is never bundled: it is read where it
 *  exists. */
export const BUNDLED_V2: Readonly<Record<string, Record<string, unknown>>> = { "testnet-v2": testnetV2 };

const v2Parsed = new Map<string, DeploymentV2 | null>();

/** The v2 deployment of the deployment called `name`; null until its file exists (bundled, or testnet-qa's on disk),
 *  and the v2 routes answer not_deployed. Throws on a name nobody deployed. */
export function deploymentV2ByName(name: string): DeploymentV2 | null {
  knownName(name);
  const file = V2_FILES[name];
  if (!file) return null;
  if (!v2Parsed.has(file)) {
    const raw = BUNDLED_V2[file] ?? (name === QA ? readDeploymentFile(file) : null);
    v2Parsed.set(file, raw ? parseDeploymentV2(file, raw) : null);
  }
  return v2Parsed.get(file)!;
}
