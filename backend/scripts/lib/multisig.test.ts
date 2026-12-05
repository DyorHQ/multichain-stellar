// Tests for multisig.ts: the shapes, the checks against an account as Horizon reports it, the weight of a
// transaction's signatures, and the SetOptions plan. Pure: no network.
import { assert, assertEquals, assertFalse, assertStringIncludes, assertThrows } from "jsr:@std/assert@1";
import { Buffer } from "node:buffer";
import { Account, Asset, BASE_FEE, Keypair, Networks, Operation, type Transaction, TransactionBuilder, type xdr } from "@stellar/stellar-sdk";
import {
  afterSetup,
  checkMultisig,
  type MultisigSpec,
  opThreshold,
  requiredWeight,
  setupBlockers,
  setupOperations,
  specErrors,
  tallySignatures,
  weights,
} from "./multisig.ts";
import type { AccountInfo } from "./preflight-v2.ts";

const kp = (n: number) => Keypair.fromRawEd25519Seed(Buffer.alloc(32, n));
const ACCOUNT = kp(1);
const [S1, S2, S3] = [kp(2), kp(3), kp(4)];
const HOT = kp(5);
const STRANGER = kp(6);
const XLM = (n: number) => BigInt(n) * 10_000_000n;

const plain = (id = ACCOUNT.publicKey(), xlm = XLM(100)): AccountInfo => ({
  id,
  sequence: "1",
  xlm,
  trustlines: [],
  signers: [{ key: id, weight: 1 }],
  thresholds: { low: 0, med: 0, high: 0 },
});
const twoOfThree: MultisigSpec = { policy: "2-of-3", account: ACCOUNT.publicKey(), signers: [S1, S2, S3].map((k) => k.publicKey()) };
const hotSpec: MultisigSpec = { policy: "hot-with-owners", account: ACCOUNT.publicKey(), signers: [S1, S2, S3].map((k) => k.publicKey()), hot: HOT.publicKey() };
const failing = (lines: { ok: boolean; label: string; detail: string }[]) => lines.filter((l) => !l.ok).map((l) => `${l.label}: ${l.detail}`);

/** A transaction from the account with the given operations, signed by `by`. */
function txOf(a: AccountInfo, ops: xdr.Operation[], by: Keypair[]): Transaction {
  const b = new TransactionBuilder(new Account(a.id, a.sequence), { fee: BASE_FEE, networkPassphrase: Networks.TESTNET });
  for (const op of ops) b.addOperation(op);
  const tx = b.setTimeout(300).build();
  for (const k of by) tx.sign(k);
  return tx;
}
const pay = () => Operation.payment({ destination: STRANGER.publicKey(), asset: Asset.native(), amount: "1" });
const bump = () => Operation.bumpSequence({ bumpTo: "0" });
/** An operation as a parsed transaction carries it (opThreshold reads its type). */
const parsed = (op: xdr.Operation) => txOf(plain(), [op], []).operations[0];

Deno.test("specErrors: a well-formed spec has none; wrong counts, repeats, the account as its own signer and secrets are named, never echoed", () => {
  assertEquals(specErrors(twoOfThree), []);
  assertEquals(specErrors(hotSpec), []);
  assertEquals(specErrors({ policy: "single-key", account: ACCOUNT.publicKey(), signers: [] }), []);
  assertStringIncludes(specErrors({ ...twoOfThree, signers: twoOfThree.signers.slice(0, 2) }).join(), "2-of-3 needs 3 signer key(s), not 2");
  assertStringIncludes(specErrors({ ...twoOfThree, signers: [S1.publicKey(), S1.publicKey(), S2.publicKey()] }).join(), "is listed twice");
  assertStringIncludes(specErrors({ ...twoOfThree, signers: [ACCOUNT.publicKey(), S2.publicKey(), S3.publicKey()] }).join(), "can't be one of its own signers");
  assertStringIncludes(specErrors({ ...hotSpec, hot: undefined }).join(), "needs a hot key");
  assertStringIncludes(specErrors({ ...twoOfThree, hot: HOT.publicKey() }).join(), "2-of-3 has no hot key");
  assertStringIncludes(specErrors({ ...hotSpec, hot: S1.publicKey() }).join(), "is listed twice");
  const secret = specErrors({ ...twoOfThree, signers: [S1.secret(), S2.publicKey(), S3.publicKey()] }).join();
  assertStringIncludes(secret, "signer 1 isn't a Stellar public key");
  assertFalse(secret.includes(S1.secret()));
  const hotSecret = specErrors({ ...hotSpec, hot: HOT.secret() }).join();
  assertStringIncludes(hotSecret, "the hot key isn't a Stellar public key");
  assertFalse(hotSecret.includes(HOT.secret()));
  assertFalse(specErrors({ ...twoOfThree, account: ACCOUNT.secret() }).join().includes(ACCOUNT.secret()));
});

Deno.test("checkMultisig: a plain single-key account fails every 2-of-3 rule that matters; after setup it passes them all", () => {
  const before = checkMultisig("admin", plain(), twoOfThree);
  const bad = failing(before).join("\n");
  assertStringIncludes(bad, "admin master key is weight 0: master weight 1");
  assertStringIncludes(bad, `admin signer ${S1.publicKey()} has weight 1: not a signer`);
  assertStringIncludes(bad, "admin thresholds are low 2, medium 2, high 2: low 0, medium 0, high 0");
  assertStringIncludes(bad, `admin: no key acts alone: ${ACCOUNT.publicKey()}`);
  assertEquals(failing(checkMultisig("admin", afterSetup(plain(), twoOfThree), twoOfThree)), []);
  assertEquals(failing(checkMultisig("sponsor hot", afterSetup(plain(), hotSpec), hotSpec)), []);
  assertEquals(checkMultisig("admin", null, twoOfThree).map((l) => l.ok), [false]);
});

Deno.test("checkMultisig: an extra signer, a key that acts alone, a lockout and an owner set that can't act are each refused", () => {
  const good = afterSetup(plain(), twoOfThree);
  const extra = { ...good, signers: [...good.signers, { key: STRANGER.publicKey(), weight: 1 }] };
  assertStringIncludes(failing(checkMultisig("treasury", extra, twoOfThree)).join(), `treasury has no unexpected signer: ${STRANGER.publicKey()} (weight 1)`);
  const heavy = { ...good, signers: good.signers.map((s) => s.key === S1.publicKey() ? { ...s, weight: 2 } : s) };
  assertStringIncludes(failing(checkMultisig("treasury", heavy, twoOfThree)).join(), `${S1.publicKey()} meets the medium threshold 2 alone`);
  const locked = { ...good, thresholds: { low: 2, med: 2, high: 4 } };
  const lockedBad = failing(checkMultisig("treasury", locked, twoOfThree)).join("\n");
  assertStringIncludes(lockedBad, "treasury can't be locked: all its keys together meet the high threshold: total weight 3, high 4");
  assertStringIncludes(lockedBad, "two of them give only 2, high 4");
  const hashSigner = { ...good, signers: [...good.signers, { key: "TABCDEF", weight: 1 }] };
  assertStringIncludes(failing(checkMultisig("treasury", hashSigner, twoOfThree)).join(), "signers are all keys");

  // The sponsor hot account: a hot key heavy enough to change signers is refused.
  const hot = afterSetup(plain(), hotSpec);
  const hotHeavy = { ...hot, signers: hot.signers.map((s) => s.key === HOT.publicKey() ? { ...s, weight: 4 } : s) };
  assertStringIncludes(failing(checkMultisig("sponsor hot", hotHeavy, hotSpec)).join(), "the hot key can't change signers or thresholds: hot weight 4, high 4");
});

Deno.test("checkMultisig: the keeper is a single key with no other signer", () => {
  const spec: MultisigSpec = { policy: "single-key", account: ACCOUNT.publicKey(), signers: [] };
  assertEquals(failing(checkMultisig("keeper", plain(), spec)), []);
  const shared = { ...plain(), signers: [{ key: ACCOUNT.publicKey(), weight: 1 }, { key: S1.publicKey(), weight: 1 }] };
  assertStringIncludes(failing(checkMultisig("keeper", shared, spec)).join(), "keeper has no other signer");
  const zero = { ...plain(), signers: [{ key: ACCOUNT.publicKey(), weight: 0 }] };
  assertStringIncludes(failing(checkMultisig("keeper", zero, spec)).join(), "keeper master key signs: master weight 0");
});

Deno.test("setupOperations: one SetOptions per signer, then the master weight and thresholds; the master's one signature is enough for all of them on the account as it was", () => {
  const ops = setupOperations(twoOfThree);
  assertEquals(ops.length, 4);
  const hot = setupOperations(hotSpec);
  assertEquals(hot.length, 5);
  assertThrows(() => setupOperations({ ...twoOfThree, signers: twoOfThree.signers.slice(0, 2) }), Error, "breaks a rule");
  assertThrows(() => setupOperations({ policy: "single-key", account: ACCOUNT.publicKey(), signers: [] }), Error, "needs no setup");
  // Signed by the master key alone, checked against the account before the change: weight 1, which is what it needs.
  const a = plain();
  const b = new TransactionBuilder(new Account(a.id, a.sequence), { fee: BASE_FEE, networkPassphrase: Networks.TESTNET });
  for (const op of ops) b.addOperation(op);
  const tx = b.setTimeout(300).build();
  tx.sign(ACCOUNT);
  const tally = tallySignatures(tx, a);
  assertEquals(tally.signedBy, [ACCOUNT.publicKey()]);
  assert(tally.weight >= tally.needed);
  // After it, the account's own key no longer signs anything: the same call by it alone is short.
  const after = afterSetup(a, twoOfThree);
  assertEquals(weights(after).get(ACCOUNT.publicKey()), 0);
  assertEquals(tallySignatures(tx, after).weight, 0);
});

Deno.test("setupBlockers: only a plain single-key account with enough XLM can be converted", () => {
  assertEquals(setupBlockers(plain(), twoOfThree), []);
  assertStringIncludes(setupBlockers(afterSetup(plain(), twoOfThree), twoOfThree).join(), "master key has weight 0");
  const withSigner = { ...plain(), signers: [...plain().signers, { key: STRANGER.publicKey(), weight: 1 }] };
  assertStringIncludes(setupBlockers(withSigner, twoOfThree).join(), "already has other signers");
  assertStringIncludes(setupBlockers({ ...plain(), thresholds: { low: 0, med: 2, high: 2 } }, twoOfThree).join(), "thresholds are above");
  assertStringIncludes(setupBlockers(plain(ACCOUNT.publicKey(), XLM(2)), twoOfThree).join(), "the 3 new signer(s) lock 15000000 more");
  assertEquals(setupBlockers(plain(ACCOUNT.publicKey(), XLM(3)), twoOfThree), []);
});

Deno.test("opThreshold and requiredWeight follow the protocol's table, never below 1", () => {
  assertEquals(opThreshold(parsed(bump())), "low");
  assertEquals(opThreshold(parsed(pay())), "med");
  assertEquals(opThreshold(parsed(Operation.setOptions({ homeDomain: "dyorhq.ai" }))), "med");
  assertEquals(opThreshold(parsed(Operation.setOptions({ masterWeight: 0 }))), "high");
  assertEquals(opThreshold(parsed(Operation.setOptions({ signer: { ed25519PublicKey: S1.publicKey(), weight: 1 } }))), "high");
  assertEquals(opThreshold(parsed(Operation.accountMerge({ destination: STRANGER.publicKey() }))), "high");
  const a = { ...plain(), thresholds: { low: 1, med: 2, high: 3 } };
  assertEquals(requiredWeight(txOf(a, [bump()], []), a), 1);
  assertEquals(requiredWeight(txOf(a, [bump(), Operation.setOptions({ homeDomain: "x" })], []), a), 2);
  assertEquals(requiredWeight(txOf(a, [Operation.setOptions({ masterWeight: 0 })], []), a), 3);
  assertEquals(requiredWeight(txOf(plain(), [bump()], []), plain()), 1, "thresholds of 0 still need one signature");
  // An operation with another source is that account's to authorize, not this one's.
  assertEquals(requiredWeight(txOf(a, [Operation.accountMerge({ destination: STRANGER.publicKey(), source: STRANGER.publicKey() })], []), a), 1);
});

Deno.test("tallySignatures: two of three reach the threshold; a stranger's signature and a repeated one are problems", () => {
  const a = afterSetup(plain(), twoOfThree);
  const one = tallySignatures(txOf(a, [bump()], [S1]), a);
  assertEquals([one.weight, one.needed, one.problems], [1, 2, []]);
  const two = tallySignatures(txOf(a, [bump()], [S1, S3]), a);
  assertEquals(two.signedBy, [S1.publicKey(), S3.publicKey()]);
  assertEquals([two.weight, two.needed], [2, 2]);
  const stranger = tallySignatures(txOf(a, [bump()], [S1, STRANGER]), a);
  assertEquals(stranger.weight, 1);
  assertStringIncludes(stranger.problems.join(), "signature 2 is from a key that isn't a signer");
  const tx = txOf(a, [bump()], [S2]);
  tx.addDecoratedSignature(tx.signatures[0]);
  assertStringIncludes(tallySignatures(tx, a).problems.join(), `signature 2 repeats ${S2.publicKey()}'s signature`);
  // A signature over another transaction doesn't count, even from a signer.
  const other = txOf(a, [pay()], [S1]);
  const mixed = txOf(a, [bump()], []);
  mixed.addDecoratedSignature(other.signatures[0]);
  assertEquals(tallySignatures(mixed, a).weight, 0);
  assertStringIncludes(tallySignatures(mixed, a).problems.join(), "isn't over this transaction");
});
