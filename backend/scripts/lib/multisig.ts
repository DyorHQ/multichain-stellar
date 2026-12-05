// Multisig custody for DyorHQ's role accounts on Stellar (mainnet plan, section 1: every role that can move money or
// change a rule is a classic account that only the owner controls, with several signer keys).
//
// Three shapes, one per kind of role:
//   2-of-3            Admin, Guardian, Treasury, Sponsor vault. Three signer keys of weight 1, the account's own master
//                     key at weight 0, and the low, medium and high thresholds all at 2: any two keys act, one alone
//                     can do nothing, and losing one key never locks the account (two keys can still replace it).
//   hot-with-owners   Sponsor hot. One hot key of weight 1 signs sponsorships and fee-bumps (low and medium threshold
//                     1); the three owner keys have weight 2 each and the high threshold is 4, so any two owners can
//                     replace or remove the hot key and the hot key can never change a signer or a threshold.
//   single-key        Keeper. One key by design (master weight 1, no other signer): it only runs due work and holds a
//                     little XLM, no fees and no admin role.
//
// Everything here is pure: it checks an account as Horizon reports it, plans the SetOptions operations that give an
// account its shape, and counts the weight of the signatures on a transaction. Nothing signs or sends.
import { Buffer } from "node:buffer";
import { Keypair, Operation, StrKey, type Transaction, type xdr } from "@stellar/stellar-sdk";
import { type AccountInfo, type CheckLine, line } from "./preflight-v2.ts";

export const POLICIES = ["2-of-3", "hot-with-owners", "single-key"] as const;
export type Policy = typeof POLICIES[number];

export interface Thresholds {
  low: number;
  med: number;
  high: number;
}

/** The shape one role account must have: its policy and the public keys that sign for it. */
export interface MultisigSpec {
  policy: Policy;
  /** The role account (G…). */
  account: string;
  /** 2-of-3: the three signer keys. hot-with-owners: the three owner keys. single-key: none. */
  signers: string[];
  /** hot-with-owners only: the hot key. */
  hot?: string;
}

/** Each policy's numbers. */
export const SHAPES: Record<Policy, { signerWeight: number; signers: number; hotWeight: number; master: number; thresholds: Thresholds }> = {
  "2-of-3": { signerWeight: 1, signers: 3, hotWeight: 0, master: 0, thresholds: { low: 2, med: 2, high: 2 } },
  "hot-with-owners": { signerWeight: 2, signers: 3, hotWeight: 1, master: 0, thresholds: { low: 1, med: 1, high: 4 } },
  "single-key": { signerWeight: 0, signers: 0, hotWeight: 0, master: 1, thresholds: { low: 0, med: 0, high: 0 } },
};

export const isAccountKey = (v: unknown): v is string => typeof v === "string" && StrKey.isValidEd25519PublicKey(v);

/** The weight each key holds on the account, the master key included (Horizon lists it; a missing entry is weight 0). */
export function weights(a: AccountInfo): Map<string, number> {
  const m = new Map<string, number>();
  for (const s of a.signers) m.set(s.key, s.weight);
  if (!m.has(a.id)) m.set(a.id, 0);
  return m;
}

/** The problems with a spec on its own, before any account is read: keys that aren't G-addresses, repeats, the account
 *  as its own signer, the wrong number of keys for the policy. Empty when the spec is well-formed. */
export function specErrors(spec: MultisigSpec): string[] {
  const out: string[] = [];
  const shape = SHAPES[spec.policy];
  // A bad value is never echoed here or below: a seed pasted by mistake must not end up in a log.
  if (!isAccountKey(spec.account)) out.push("the account isn't a Stellar account address (G…)");
  if (spec.signers.length !== shape.signers) out.push(`${spec.policy} needs ${shape.signers} signer key(s), not ${spec.signers.length}`);
  const keys = [...spec.signers, ...(spec.policy === "hot-with-owners" ? [spec.hot] : [])];
  if (spec.policy === "hot-with-owners" && !spec.hot) out.push("hot-with-owners needs a hot key");
  if (spec.policy !== "hot-with-owners" && spec.hot) out.push(`${spec.policy} has no hot key`);
  for (const k of keys) {
    if (k === undefined) continue;
    if (!isAccountKey(k)) out.push(`${k === spec.hot && !spec.signers.includes(k) ? "the hot key" : `signer ${spec.signers.indexOf(k) + 1}`} isn't a Stellar public key (G…)`);
    else if (k === spec.account) out.push(`the account ${k} can't be one of its own signers: its master key goes to weight 0`);
  }
  const seen = new Set<string>();
  for (const k of keys) {
    if (k === undefined) continue;
    if (seen.has(k)) out.push(`the key ${k} is listed twice`);
    seen.add(k);
  }
  return out;
}

/** The operation threshold Stellar applies to an operation (CAP-0007 and the protocol's per-operation table). */
export function opThreshold(op: Transaction["operations"][number]): keyof Thresholds {
  // As a string: the SDK's union may not list every operation type the protocol has (TTL operations included).
  switch (op.type as string) {
    case "allowTrust":
    case "setTrustLineFlags":
    case "bumpSequence":
    case "extendFootprintTtl":
    case "restoreFootprint":
      return "low";
    case "accountMerge":
      return "high";
    case "setOptions": {
      const o = op as unknown as Operation.SetOptions;
      // Loose != null: a SetOptions read back from XDR carries its unset fields as null, not undefined.
      const touchesSigners = o.signer != null || o.masterWeight != null || o.lowThreshold != null ||
        o.medThreshold != null || o.highThreshold != null;
      return touchesSigners ? "high" : "med";
    }
    default:
      return "med";
  }
}

/** The weight a transaction needs from its source account: the highest threshold among its operations that have no
 *  source of their own, and at least the low threshold (sequence number and fee), and never less than 1. */
export function requiredWeight(tx: Transaction, a: AccountInfo): number {
  let need = a.thresholds.low;
  for (const op of tx.operations) {
    if (op.source && op.source !== tx.source) continue;
    need = Math.max(need, a.thresholds[opThreshold(op)]);
  }
  return Math.max(need, 1);
}

export interface SignatureTally {
  /** The keys whose signatures are on the transaction, each once, in order. */
  signedBy: string[];
  weight: number;
  needed: number;
  /** Problems that make the envelope unusable: a signature from a key that isn't a signer, a key that signed twice. */
  problems: string[];
}

/** Which signers of `a` have signed `tx`, and their total weight against what `tx` needs. A signature that verifies
 *  against no key of the account, or a second signature by the same key, is a problem: a co-signer must never pass
 *  on an envelope that carries anything but its own account's signatures. */
export function tallySignatures(tx: Transaction, a: AccountInfo, sigs: xdr.DecoratedSignature[] = tx.signatures): SignatureTally {
  const w = weights(a);
  const hash = tx.hash();
  const signedBy: string[] = [];
  const problems: string[] = [];
  sigs.forEach((s, i) => {
    const hint = Buffer.from(s.hint()).toString("hex");
    const by = [...w.keys()].find((k) => {
      if (!isAccountKey(k)) return false;
      const kp = Keypair.fromPublicKey(k);
      return Buffer.from(kp.signatureHint()).toString("hex") === hint && kp.verify(hash, s.signature());
    });
    if (!by) problems.push(`signature ${i + 1} is from a key that isn't a signer of ${a.id}, or isn't over this transaction`);
    else if (signedBy.includes(by)) problems.push(`signature ${i + 1} repeats ${by}'s signature`);
    else signedBy.push(by);
  });
  const weight = signedBy.reduce((sum, k) => sum + (w.get(k) ?? 0), 0);
  return { signedBy, weight, needed: requiredWeight(tx, a), problems };
}

/** One ✓/✗ line per rule of the policy, for the account as Horizon reports it. */
export function checkMultisig(label: string, a: AccountInfo | null, spec: MultisigSpec): CheckLine[] {
  const out: CheckLine[] = [];
  const shape = SHAPES[spec.policy];
  if (!a) return [line(false, `${label} account exists`, `${spec.account} not found`)];
  out.push(line(true, `${label} account exists`, spec.account));
  const w = weights(a);
  const master = w.get(a.id) ?? 0;
  const t = a.thresholds;
  const others = [...w.entries()].filter(([k, v]) => k !== a.id && v > 0);

  if (spec.policy === "single-key") {
    out.push(line(master >= 1, `${label} master key signs`, `master weight ${master}`));
    out.push(line(others.length === 0, `${label} has no other signer`, others.length ? `also signed by ${others.map(([k, v]) => `${k} (weight ${v})`).join(", ")}` : ""));
    const top = Math.max(t.low, t.med, t.high);
    out.push(line(top <= master, `${label} thresholds are within the master key's weight`, `low ${t.low}, medium ${t.med}, high ${t.high}`));
    return out;
  }

  out.push(line(master === 0, `${label} master key is weight 0`, master === 0 ? "" : `master weight ${master}: the account's own key can still sign`));
  const expected = new Map<string, number>(spec.signers.map((k) => [k, shape.signerWeight]));
  if (spec.hot) expected.set(spec.hot, shape.hotWeight);
  for (const [k, want] of expected) {
    const got = w.get(k) ?? 0;
    const who = k === spec.hot ? "hot key" : "signer";
    out.push(line(got === want, `${label} ${who} ${k} has weight ${want}`, got === want ? "" : got === 0 ? "not a signer" : `weight ${got}`));
  }
  const extra = others.filter(([k]) => !expected.has(k));
  out.push(line(extra.length === 0, `${label} has no unexpected signer`, extra.map(([k, v]) => `${k} (weight ${v})`).join(", ")));
  const nonEd = a.signers.filter((s) => s.weight > 0 && !isAccountKey(s.key));
  out.push(line(nonEd.length === 0, `${label} signers are all keys (no pre-authorized or hash signers)`, nonEd.map((s) => s.key).join(", ")));
  const want = shape.thresholds;
  const exact = t.low === want.low && t.med === want.med && t.high === want.high;
  out.push(line(exact, `${label} thresholds are low ${want.low}, medium ${want.med}, high ${want.high}`, exact ? "" : `low ${t.low}, medium ${t.med}, high ${t.high}`));

  // What the numbers mean, checked from the live weights (so a wrong signer weight shows up here too).
  const ownerWeights = spec.signers.map((k) => w.get(k) ?? 0);
  const total = [...w.values()].reduce((s, v) => s + v, 0);
  out.push(line(total >= t.high, `${label} can't be locked: all its keys together meet the high threshold`, `total weight ${total}, high ${t.high}`));
  const lightest = [...ownerWeights].sort((x, y) => x - y);
  const lightestTwo = (lightest[0] ?? 0) + (lightest[1] ?? 0);
  const who = spec.policy === "2-of-3" ? "signers" : "owner keys";
  out.push(line(lightestTwo >= t.high, `${label}: any two of its ${who} can change its signers`, lightestTwo >= t.high ? "" : `two of them give only ${lightestTwo}, high ${t.high}`));
  if (spec.policy === "2-of-3") {
    const alone = [...w.entries()].filter(([, v]) => v >= t.med);
    out.push(line(alone.length === 0, `${label}: no key acts alone`, alone.length ? `${alone.map(([k]) => k).join(", ")} meets the medium threshold ${t.med} alone` : ""));
  } else {
    const hot = spec.hot ? w.get(spec.hot) ?? 0 : 0;
    out.push(line(hot < t.high, `${label}: the hot key can't change signers or thresholds`, `hot weight ${hot}, high ${t.high}`));
    const oneOwner = Math.max(...ownerWeights, 0);
    out.push(line(oneOwner < t.high, `${label}: one owner key alone can't change signers or thresholds`, `owner weight ${oneOwner}, high ${t.high}`));
  }
  return out;
}

/** The account as it would be after setupOperations: the same id, master and signers changed, thresholds set. */
export function afterSetup(a: AccountInfo, spec: MultisigSpec): AccountInfo {
  const shape = SHAPES[spec.policy];
  const signers = [{ key: a.id, weight: shape.master }, ...spec.signers.map((key) => ({ key, weight: shape.signerWeight }))];
  if (spec.hot) signers.push({ key: spec.hot, weight: shape.hotWeight });
  return { ...a, signers, thresholds: { ...shape.thresholds } };
}

/** XLM (stroops) one signer locks as a reserve: half a base reserve per subentry. */
export const SIGNER_RESERVE = 5_000_000n;

/** The SetOptions operations that turn a single-key account into the policy's shape: each signer added first, then
 *  the master weight and the thresholds in the last operation. In one transaction signed by the master key, every
 *  operation is checked against the account as it was (master weight 1, thresholds 0), so the master's one signature
 *  covers them all, and the account is never left half-converted. */
export function setupOperations(spec: MultisigSpec): xdr.Operation[] {
  const errors = specErrors(spec);
  if (errors.length) throw new Error(`the multisig plan breaks a rule:\n  ${errors.join("\n  ")}`);
  if (spec.policy === "single-key") throw new Error("a single-key account needs no setup: its master key is its signer");
  const shape = SHAPES[spec.policy];
  const ops: xdr.Operation[] = spec.signers.map((k) => Operation.setOptions({ signer: { ed25519PublicKey: k, weight: shape.signerWeight } }));
  if (spec.hot) ops.push(Operation.setOptions({ signer: { ed25519PublicKey: spec.hot, weight: shape.hotWeight } }));
  ops.push(Operation.setOptions({ masterWeight: shape.master, lowThreshold: shape.thresholds.low, medThreshold: shape.thresholds.med, highThreshold: shape.thresholds.high }));
  return ops;
}

/** Why an account can't be converted by setupOperations as it stands: it must still be a plain single-key account
 *  (master weight 1 or more, no other signer, thresholds within the master's weight), and hold the reserve the new
 *  signers lock. Empty when it can. */
export function setupBlockers(a: AccountInfo, spec: MultisigSpec): string[] {
  const out: string[] = [];
  const w = weights(a);
  const master = w.get(a.id) ?? 0;
  const others = [...w.entries()].filter(([k, v]) => k !== a.id && v > 0);
  if (master < 1) out.push(`${a.id}'s master key has weight ${master}: it can't sign the change (it may already be a multisig)`);
  if (others.length) out.push(`${a.id} already has other signers (${others.map(([k]) => k).join(", ")}): change them by hand, with the keys that hold it`);
  if (Math.max(a.thresholds.low, a.thresholds.med, a.thresholds.high) > master) out.push(`${a.id}'s thresholds are above its master key's weight`);
  const added = BigInt(spec.signers.length + (spec.hot ? 1 : 0));
  const need = added * SIGNER_RESERVE + 10_000_000n;
  if (a.xlm < need) out.push(`${a.id} holds ${a.xlm} stroops; the ${added} new signer(s) lock ${added * SIGNER_RESERVE} more, and it needs about 1 XLM above that for fees`);
  return out;
}
