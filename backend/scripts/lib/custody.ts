// The custody files: one reviewed file per network that names every role account DyorHQ uses and the public keys
// that sign for it (mainnet plan, section 1, "No random addresses"). They live beside the deployment files,
// backend/supabase/functions/_shared/deployments/custody-<network>.json, and hold public keys only: a secret never
// goes in them, in this repository or in the app.
//
// Until the owner sends the details every slot is null, a placeholder. Nothing here invents an address: a script that
// needs a role refuses to run while its slot is empty (requireComplete), and custody-check.ts lists every empty slot.
//
// Each role names its policy in the file, from the ones CUSTODY_ROLES allows for it: a multisig (the plan's default),
// or a single key, its own account for that one function. Either way the rules between roles hold: every role is a
// different account, and no key signs for two roles. Code reads the role's account from here and never cares which
// policy it has, so switching a role between the two is an edit to this file and nothing else.
import { isAccountKey, type MultisigSpec, type Policy, specErrors } from "./multisig.ts";

export const CUSTODY_FORMAT = "dyorhq-custody/1";

/** Every role a custody file may name: the policies it may have (the first is the plan's default) and what it is for. */
export const CUSTODY_ROLES = {
  admin: { policies: ["2-of-3", "single-key"], what: "admin of DyorHQ's contracts (pause, fee ceiling, asset and venue lists, the DCA beta allowlist and caps) and deployer" },
  guardian: { policies: ["2-of-3", "single-key"], what: "can only cancel a pending treasury, venue or guardian change, or pause new DCA plans and runs; never moves funds" },
  treasury: { policies: ["2-of-3", "single-key"], what: "receives every fee: the Soroswap partner payout and the DCA fee" },
  sponsorVault: { policies: ["2-of-3", "single-key"], what: "holds the sponsor's XLM stock and refills the sponsor hot account" },
  sponsorHot: { policies: ["hot-with-owners", "single-key"], what: "pays new accounts' reserves and setup fee-bumps from about two days of float" },
  keeper: { policies: ["single-key"], what: "runs due recurring buys and extends contract lifetimes; holds a little XLM, no fees, no admin" },
} as const satisfies Record<string, { policies: readonly Policy[]; what: string }>;
export type CustodyRole = keyof typeof CUSTODY_ROLES;

/** The roles each network's file must name. Testnet's rehearsal covers the three roles its v2 contracts use; its
 *  sponsor stays the single Friendbot-funded key it has today. */
export const NETWORK_ROLES: Record<"mainnet" | "testnet", CustodyRole[]> = {
  mainnet: ["admin", "guardian", "treasury", "sponsorVault", "sponsorHot", "keeper"],
  testnet: ["admin", "guardian", "treasury"],
};

/** One role as the file has it: null where a value is still a placeholder. */
export interface CustodySlot {
  role: CustodyRole;
  policy: Policy;
  account: string | null;
  signers: (string | null)[];
  hot: string | null;
}

export interface Custody {
  network: "mainnet" | "testnet";
  slots: CustodySlot[];
  /** Every placeholder, as "<role>.account", "<role>.signers[1]", "<role>.hot". */
  empty: string[];
}

const fail = (file: string, why: string): never => {
  throw new Error(`${file}: ${why}`);
};

/** Reads a custody file and checks its form: the format, the network, exactly that network's roles, each role's policy
 *  one CUSTODY_ROLES allows for it, and every value null or a valid G-address. Throws on anything else. The rules
 *  between roles are custodyErrors'. */
export function parseCustody(text: string, network: "mainnet" | "testnet", file = `custody-${network}.json`): Custody {
  let raw: any;
  try {
    raw = JSON.parse(text);
  } catch {
    return fail(file, "not valid JSON");
  }
  if (typeof raw !== "object" || raw === null || Array.isArray(raw)) fail(file, "not an object");
  if (raw.format !== CUSTODY_FORMAT) fail(file, `its format isn't ${CUSTODY_FORMAT}`);
  if (raw.network !== network) fail(file, `it is for ${String(raw.network)}, not ${network}`);
  const roles = raw.roles;
  if (typeof roles !== "object" || roles === null || Array.isArray(roles)) fail(file, "it has no roles");
  const want = NETWORK_ROLES[network];
  const extra = Object.keys(roles).filter((k) => !want.includes(k as CustodyRole));
  if (extra.length) fail(file, `it names roles ${network} doesn't have: ${extra.join(", ")}`);
  const slots: CustodySlot[] = [];
  const empty: string[] = [];
  const key = (v: unknown, where: string): string | null => {
    if (v === null) {
      empty.push(where);
      return null;
    }
    // A bad value is never echoed: a seed pasted by mistake must not end up in a log.
    if (!isAccountKey(v)) fail(file, `${where} isn't a Stellar public key (G…): only public keys, or null until one is known, ever go in this file`);
    return v as string;
  };
  for (const role of want) {
    const r = roles[role];
    if (typeof r !== "object" || r === null) fail(file, `the ${role} role is missing`);
    const allowedPolicies = CUSTODY_ROLES[role].policies as readonly Policy[];
    if (!allowedPolicies.includes(r.policy)) {
      fail(file, `${role}.policy must be ${allowedPolicies.map((p) => JSON.stringify(p)).join(" or ")}`);
    }
    const policy = r.policy as Policy;
    const allowed = new Set(["policy", "account", "signers", "hot", "note"]);
    const unknown = Object.keys(r).filter((k) => !allowed.has(k));
    if (unknown.length) fail(file, `${role} has fields a custody file doesn't use: ${unknown.join(", ")}`);
    const account = key(r.account, `${role}.account`);
    const wantSigners = policy === "single-key" ? 0 : 3;
    if (policy === "single-key") {
      if (r.signers !== undefined && !(Array.isArray(r.signers) && r.signers.length === 0)) fail(file, `${role} is a single key: it lists no signers`);
    } else if (!Array.isArray(r.signers) || r.signers.length !== wantSigners) {
      fail(file, `${role}.signers must list ${wantSigners} keys (null until each is known)`);
    }
    const signers = policy === "single-key" ? [] : (r.signers as unknown[]).map((v, i) => key(v, `${role}.signers[${i + 1}]`));
    let hot: string | null = null;
    if (policy === "hot-with-owners") hot = key(r.hot === undefined ? null : r.hot, `${role}.hot`);
    else if (r.hot !== undefined) fail(file, `${role} has no hot key`);
    slots.push({ role, policy, account, signers, hot });
  }
  return { network, slots, empty };
}

const filled = (s: CustodySlot) => [s.account, ...s.signers, s.hot].filter((v): v is string => v !== null);

/** The rules between roles, on the values that are filled in (placeholders are never an error here):
 *  - each role's own spec is well-formed (no repeated key, the account isn't its own signer);
 *  - every role account is a different account, and no role account signs for another role;
 *  - the guardian's keys are none of the admin's, so one set of keys can't both propose and wave through a change;
 *  - the keeper's key signs for no other role;
 *  - the sponsor hot account's owner keys are the sponsor vault's keys, and its hot key is nobody else's. */
export function custodyErrors(c: Custody): string[] {
  const out: string[] = [];
  const by = new Map(c.slots.map((s) => [s.role, s]));
  for (const s of c.slots) {
    if (!s.account) continue;
    const spec: MultisigSpec = { policy: s.policy, account: s.account, signers: s.signers.filter((k): k is string => !!k), hot: s.hot ?? undefined };
    const errs = specErrors(spec).filter((e) => !/needs \d+ signer key|needs a hot key/.test(e));
    for (const e of errs) out.push(`${s.role}: ${e}`);
  }
  const accounts = new Map<string, CustodyRole>();
  for (const s of c.slots) {
    if (!s.account) continue;
    const other = accounts.get(s.account);
    if (other) out.push(`${s.role} and ${other} are the same account ${s.account}: each role has its own`);
    accounts.set(s.account, s.role);
  }
  for (const s of c.slots) {
    for (const k of [...s.signers, s.hot]) {
      if (k && accounts.has(k) && accounts.get(k) !== s.role) out.push(`${s.role} is signed by ${k}, which is the ${accounts.get(k)} account`);
    }
  }
  const admin = by.get("admin");
  const guardian = by.get("guardian");
  if (admin && guardian) {
    const shared = guardian.signers.filter((k) => k && admin.signers.includes(k));
    if (shared.length) out.push(`the guardian shares ${shared.join(", ")} with the admin: the guardian's three keys must be other keys`);
  }
  const keeper = by.get("keeper");
  if (keeper?.account) {
    for (const s of c.slots) if (s.role !== "keeper" && filled(s).includes(keeper.account)) out.push(`the keeper's key ${keeper.account} also signs for ${s.role}: the keeper is a hot key and holds no other role`);
  }
  const vault = by.get("sponsorVault");
  const hot = by.get("sponsorHot");
  if (vault && hot) {
    const v = vault.signers.filter((k): k is string => !!k);
    const h = hot.signers.filter((k): k is string => !!k);
    if (vault.policy === "2-of-3" && hot.policy === "hot-with-owners" && v.length === 3 && h.length === 3 && [...v].sort().join() !== [...h].sort().join()) {
      out.push("the sponsor hot account's owner keys must be the sponsor vault's three keys");
    }
    if (hot.hot) {
      for (const s of c.slots) {
        if (s.role === "sponsorHot") continue;
        if (filled(s).includes(hot.hot)) out.push(`the sponsor hot key ${hot.hot} also signs for ${s.role}: it is a hot key and holds no other role`);
      }
    }
  }
  return out;
}

/** Every role's spec, for a script that needs them all: throws, naming every placeholder and broken rule, while any
 *  slot is empty or a rule fails. */
export function requireComplete(c: Custody): Map<CustodyRole, MultisigSpec> {
  const problems = [...c.empty.map((e) => `${e} is still a placeholder`), ...custodyErrors(c)];
  if (problems.length) {
    throw new Error(`the ${c.network} custody file isn't complete, so nothing runs against it:\n  ${problems.join("\n  ")}`);
  }
  return new Map(c.slots.map((s) => [s.role, { policy: s.policy, account: s.account!, signers: s.signers as string[], hot: s.hot ?? undefined }]));
}

/** Where the custody files live, from the repository root. */
export const custodyPath = (root: string, network: "mainnet" | "testnet") =>
  `${root}backend/supabase/functions/_shared/deployments/custody-${network}.json`;
