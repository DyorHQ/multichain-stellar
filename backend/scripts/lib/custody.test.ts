// Tests for custody.ts: the custody files' form, the rules between roles, and that the files in the repository hold
// exactly the owner's accounts where he sent them, and placeholders everywhere else.
import { assertEquals, assertFalse, assertStringIncludes, assertThrows } from "jsr:@std/assert@1";
import { Buffer } from "node:buffer";
import { Keypair } from "@stellar/stellar-sdk";
import { type Custody, custodyErrors, custodyPath, NETWORK_ROLES, parseCustody, requireComplete } from "./custody.ts";

const repo = new URL("../../../", import.meta.url).pathname;
const kp = (n: number) => Keypair.fromRawEd25519Seed(Buffer.alloc(32, n)).publicKey();
const keys = (from: number) => [kp(from), kp(from + 1), kp(from + 2)];

/** A complete mainnet file that keeps every rule: each role its own account and keys. */
function mainnet() {
  return {
    format: "dyorhq-custody/1",
    network: "mainnet",
    roles: {
      admin: { policy: "2-of-3", account: kp(1), signers: keys(10) },
      guardian: { policy: "2-of-3", account: kp(2), signers: keys(20) },
      treasury: { policy: "2-of-3", account: kp(3), signers: keys(30) },
      sponsorHot: { policy: "hot-with-owners", account: kp(5), signers: keys(40), hot: kp(50) },
      keeper: { policy: "single-key", account: kp(6), signers: [] },
    },
  };
}
const parse = (f: unknown, network: "mainnet" | "testnet" = "mainnet"): Custody => parseCustody(JSON.stringify(f), network);
const errorsOf = (mutate: (f: ReturnType<typeof mainnet>) => void) => {
  const f = mainnet();
  mutate(f);
  return custodyErrors(parse(f)).join("\n");
};

/** The mainnet accounts the owner sent (2026-12-05): one single-key account per function, no sponsor vault. The
 *  sponsor hot account is still a placeholder until he resends it. */
const OWNER_MAINNET: Record<string, string | null> = {
  admin: "GCNORDLUEAMRREWXV35ZF2LZC22SOTTF45V334DCVB5GPT5LVD37LSBK",
  guardian: "GA2AYDEI3CM6NNHDXUSM3XU3OPMTSJHYLMFSS7RMW2H66YIW7N5A62O2",
  treasury: "GDHIVVDS3R6PLVTXESN2MUAG4XUQWPTVP2LC63PX6ASEEND2J3LO2UXE",
  sponsorHot: null,
  keeper: "GA4VRJU4MMLHFNS3VIYGDRPLKOHG5HXWCNN2RSNWUTDOZXARV3AWWV5U",
};

Deno.test("the mainnet custody file holds exactly the owner's accounts, one single key per function, and nothing invented", async () => {
  const c = parseCustody(await Deno.readTextFile(custodyPath(repo, "mainnet")), "mainnet");
  assertEquals(c.slots.map((s) => s.role), NETWORK_ROLES.mainnet);
  assertEquals(Object.fromEntries(c.slots.map((s) => [s.role, s.account])), OWNER_MAINNET);
  for (const s of c.slots) {
    assertEquals(s.policy, "single-key", s.role);
    assertEquals([s.signers, s.hot], [[], null], s.role);
  }
  assertEquals(c.empty, ["sponsorHot.account"]);
  assertEquals(custodyErrors(c), []);
  assertThrows(() => requireComplete(c), Error, "sponsorHot.account is still a placeholder");
});

Deno.test("the testnet custody file is placeholders only: every slot null, nothing invented", async () => {
  const c = parseCustody(await Deno.readTextFile(custodyPath(repo, "testnet")), "testnet");
  assertEquals(c.slots.map((s) => s.role), NETWORK_ROLES.testnet);
  for (const s of c.slots) {
    assertEquals(s.account, null, `testnet ${s.role}.account`);
    assertEquals(s.signers.every((k) => k === null), true, `testnet ${s.role}.signers`);
    assertEquals(s.hot, null);
  }
  assertEquals(custodyErrors(c), []);
  assertThrows(() => requireComplete(c), Error, "isn't complete, so nothing runs against it");
});

Deno.test("mainnet has no sponsor vault role", () => {
  const f = mainnet() as any;
  f.roles.sponsorVault = { policy: "2-of-3", account: kp(4), signers: keys(60) };
  assertThrows(() => parse(f), Error, "roles mainnet doesn't have: sponsorVault");
});

Deno.test("a complete file that keeps every rule parses and gives every role's spec", () => {
  const c = parse(mainnet());
  assertEquals(c.empty, []);
  assertEquals(custodyErrors(c), []);
  const specs = requireComplete(c);
  assertEquals(specs.get("admin")?.policy, "2-of-3");
  assertEquals(specs.get("sponsorHot")?.hot, kp(50));
  assertEquals(specs.get("keeper")?.signers, []);
});

Deno.test("parseCustody refuses a wrong format, network, role set or policy, and never echoes a bad value", () => {
  const f = mainnet();
  assertThrows(() => parse({ ...f, format: "x" }), Error, "format isn't dyorhq-custody/1");
  assertThrows(() => parse(f, "testnet"), Error, "it is for mainnet, not testnet");
  assertThrows(() => parseCustody("{", "mainnet"), Error, "not valid JSON");
  const extra = mainnet() as any;
  extra.roles.platform = { policy: "2-of-3", account: null, signers: [null, null, null] };
  assertThrows(() => parse(extra), Error, "roles mainnet doesn't have: platform");
  const missing = mainnet() as any;
  delete missing.roles.keeper;
  assertThrows(() => parse(missing), Error, "the keeper role is missing");
  // Only the policies a role allows: the keeper is never a multisig, nothing is a "1-of-1" or a made-up shape.
  const keeperMulti = mainnet() as any;
  keeperMulti.roles.keeper = { policy: "2-of-3", account: kp(6), signers: keys(60) };
  assertThrows(() => parse(keeperMulti), Error, 'keeper.policy must be "single-key"');
  const madeUp = mainnet() as any;
  madeUp.roles.admin.policy = "1-of-1";
  assertThrows(() => parse(madeUp), Error, 'admin.policy must be "2-of-3" or "single-key"');
  const two = mainnet() as any;
  two.roles.treasury.signers = keys(30).slice(0, 2);
  assertThrows(() => parse(two), Error, "treasury.signers must list 3 keys");
  const field = mainnet() as any;
  field.roles.guardian.secret = "x";
  assertThrows(() => parse(field), Error, "fields a custody file doesn't use: secret");
  const keeperSigners = mainnet() as any;
  keeperSigners.roles.keeper.signers = [kp(7)];
  assertThrows(() => parse(keeperSigners), Error, "keeper is a single key: it lists no signers");
  // A seed pasted in by mistake: refused, and its value is in no message.
  const seed = Keypair.random().secret();
  const pasted = mainnet() as any;
  pasted.roles.admin.signers[1] = seed;
  const e = assertThrows(() => parse(pasted), Error, "admin.signers[2] isn't a Stellar public key");
  assertFalse(e.message.includes(seed));
});

Deno.test("custodyErrors: roles share no account, the guardian's keys are none of the admin's, hot keys hold no other role", () => {
  assertStringIncludes(errorsOf((f) => (f.roles.treasury.account = kp(1))), "treasury and admin are the same account");
  assertStringIncludes(errorsOf((f) => (f.roles.guardian.signers[0] = kp(10))), `the guardian shares ${kp(10)} with the admin`);
  assertStringIncludes(errorsOf((f) => (f.roles.admin.signers[0] = kp(3))), `admin is signed by ${kp(3)}, which is the treasury account`);
  assertStringIncludes(errorsOf((f) => (f.roles.treasury.signers[2] = kp(6))), `the keeper's key ${kp(6)} also signs for treasury`);
  assertStringIncludes(errorsOf((f) => (f.roles.sponsorHot.hot = kp(30))), `the sponsor hot key ${kp(30)} also signs for treasury`);
  assertStringIncludes(errorsOf((f) => (f.roles.admin.signers[2] = kp(10))), "admin: the key");
  assertStringIncludes(errorsOf((f) => (f.roles.admin.signers[2] = kp(1))), "admin: the account");
});

Deno.test("custodyErrors ignores placeholders; requireComplete names every one", () => {
  const f = mainnet() as any;
  f.roles.treasury.account = null;
  f.roles.guardian.signers[1] = null;
  f.roles.sponsorHot.hot = null;
  const c = parse(f);
  assertEquals(custodyErrors(c), []);
  assertEquals(c.empty, ["guardian.signers[2]", "treasury.account", "sponsorHot.hot"]);
  const e = assertThrows(() => requireComplete(c), Error);
  for (const p of c.empty) assertStringIncludes(e.message, `${p} is still a placeholder`);
});

/** The owner's other option: a separate single-key account for each function, no multisig. */
function separateKeys() {
  const f = mainnet() as any;
  for (const [role, n] of [["admin", 1], ["guardian", 2], ["treasury", 3], ["sponsorHot", 5]] as const) {
    f.roles[role] = { policy: "single-key", account: kp(n), signers: [] };
  }
  return f;
}

Deno.test("a separate single-key account per function is a complete file too, with the same rules between roles", () => {
  const c = parse(separateKeys());
  assertEquals(c.empty, []);
  assertEquals(custodyErrors(c), []);
  const specs = requireComplete(c);
  for (const s of specs.values()) assertEquals(s.policy, "single-key");
  // One account for two functions is still refused.
  const shared = separateKeys();
  shared.roles.treasury.account = kp(1);
  assertStringIncludes(custodyErrors(parse(shared)).join(), "treasury and admin are the same account");
  // A single key lists no signers, and a single-key sponsor hot account has no hot key.
  const withSigners = separateKeys();
  withSigners.roles.admin.signers = keys(10);
  assertThrows(() => parse(withSigners), Error, "admin is a single key: it lists no signers");
  const withHot = separateKeys();
  withHot.roles.sponsorHot.hot = kp(50);
  assertThrows(() => parse(withHot), Error, "sponsorHot has no hot key");
  // A mix works: a multisig treasury beside single-key roles, and a sponsor hot account with owner keys.
  const mixed = separateKeys();
  mixed.roles.treasury = { policy: "2-of-3", account: kp(3), signers: keys(30) };
  mixed.roles.sponsorHot = { policy: "hot-with-owners", account: kp(5), signers: keys(40), hot: kp(50) };
  assertEquals(custodyErrors(parse(mixed)), []);
  // But a role's key can't be another role's account.
  mixed.roles.treasury.signers[0] = kp(1);
  assertStringIncludes(custodyErrors(parse(mixed)).join(), `treasury is signed by ${kp(1)}, which is the admin account`);
});
