// Tests for custody-check.ts against accounts held in memory: a file of placeholders fails, a complete file passes only
// when every account reads back as its policy says, and nothing is ever signed or sent (the context can only read).
import { assertEquals, assertStringIncludes } from "jsr:@std/assert@1";
import { Buffer } from "node:buffer";
import { Keypair } from "@stellar/stellar-sdk";
import { type CustodyCtx, main } from "./custody-check.ts";
import { afterSetup, type MultisigSpec } from "./lib/multisig.ts";
import { recordingIo } from "./lib/owner-files.ts";
import type { AccountInfo } from "./lib/preflight-v2.ts";

const repo = new URL("../../", import.meta.url).pathname;
const USDC_TESTNET = "USDC:GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5";
const kp = (n: number) => Keypair.fromRawEd25519Seed(Buffer.alloc(32, n)).publicKey();
const keys = (from: number) => [kp(from), kp(from + 1), kp(from + 2)];
const ROLES = { admin: kp(1), guardian: kp(2), treasury: kp(3) };
const SIGNERS = { admin: keys(10), guardian: keys(20), treasury: keys(30) };

const plain = (id: string): AccountInfo => ({ id, sequence: "1", xlm: 100_0000000n, trustlines: [], signers: [{ key: id, weight: 1 }], thresholds: { low: 0, med: 0, high: 0 } });

/** The testnet accounts as they are once the owner has converted all three. */
function converted(): Map<string, AccountInfo> {
  const m = new Map<string, AccountInfo>();
  for (const role of ["admin", "guardian", "treasury"] as const) {
    const spec: MultisigSpec = { policy: "2-of-3", account: ROLES[role], signers: SIGNERS[role] };
    m.set(ROLES[role], afterSetup(plain(ROLES[role]), spec));
  }
  m.get(ROLES.treasury)!.trustlines.push({ asset: USDC_TESTNET, balance: 0n, authorized: true });
  return m;
}

async function run(args: string[], accounts: Map<string, AccountInfo>) {
  const io = recordingIo();
  const reads: string[] = [];
  const ctx: CustodyCtx = {
    io,
    root: repo,
    account: (network, id) => {
      reads.push(`${network} ${id}`);
      return Promise.resolve(accounts.has(id) ? structuredClone(accounts.get(id)!) : null);
    },
  };
  const code = await main(args, ctx);
  return { code, out: [...io.stdout, ...io.stderr].join("\n"), reads };
}

async function completeFile(mutate?: (f: any) => void): Promise<string> {
  const f: any = {
    format: "dyorhq-custody/1",
    network: "testnet",
    roles: Object.fromEntries((["admin", "guardian", "treasury"] as const).map((r) => [r, { policy: "2-of-3", account: ROLES[r], signers: SIGNERS[r] }])),
  };
  mutate?.(f);
  const path = await Deno.makeTempFile({ suffix: ".json" });
  await Deno.writeTextFile(path, JSON.stringify(f));
  return path;
}

Deno.test("custody-check: testnet's file is placeholders, so it fails and reads no account", async () => {
  const r = await run(["--network", "testnet"], new Map());
  assertEquals(r.code, 1, r.out);
  assertStringIncludes(r.out, "✗ admin.account is filled in: still a placeholder: waiting for the owner's account details");
  assertStringIncludes(r.out, "✓ the roles keep the rules between them");
  assertStringIncludes(r.out, "✗ Not ready");
  assertEquals(r.reads, []);
});

Deno.test("custody-check: mainnet's file has the owner's five accounts, no placeholder left; it reads exactly those five", async () => {
  const owner = [
    "GCNORDLUEAMRREWXV35ZF2LZC22SOTTF45V334DCVB5GPT5LVD37LSBK",
    "GA2AYDEI3CM6NNHDXUSM3XU3OPMTSJHYLMFSS7RMW2H66YIW7N5A62O2",
    "GDHIVVDS3R6PLVTXESN2MUAG4XUQWPTVP2LC63PX6ASEEND2J3LO2UXE",
    "GA4VRJU4MMLHFNS3VIYGDRPLKOHG5HXWCNN2RSNWUTDOZXARV3AWWV5U",
    "GA6UYY5UHSDBINVDE2S2SAWQEVNGWTMTGBMXXRX2Z6UZBUMEWEGYJWVK",
  ];
  const m = await run(["--network", "mainnet"], new Map());
  assertEquals(m.code, 1, m.out);
  assertEquals(m.out.includes("still a placeholder"), false, m.out);
  assertStringIncludes(m.out, "✓ the roles keep the rules between them");
  assertStringIncludes(m.out, "✗ admin account exists");
  assertEquals(m.reads.sort(), owner.map((id) => `mainnet ${id}`).sort());
});

Deno.test("custody-check: a complete file passes when every account reads back as its policy, and only then", async () => {
  const file = await completeFile();
  try {
    const ok = await run(["--network", "testnet", "--file", file], converted());
    assertEquals(ok.code, 0, ok.out);
    assertStringIncludes(ok.out, "✓ admin: no key acts alone");
    assertStringIncludes(ok.out, "✓ treasury trusts USDC (the Soroswap partner payout)");
    assertStringIncludes(ok.out, "Every role is in place.");
    assertEquals(ok.reads.length, 3);

    // The guardian is still a plain single-key account.
    const half = converted();
    half.set(ROLES.guardian, plain(ROLES.guardian));
    const r = await run(["--network", "testnet", "--file", file], half);
    assertEquals(r.code, 1);
    assertStringIncludes(r.out, "✗ guardian master key is weight 0: master weight 1");
    // No USDC trustline on the treasury.
    const noLine = converted();
    noLine.get(ROLES.treasury)!.trustlines = [];
    assertStringIncludes((await run(["--network", "testnet", "--file", file], noLine)).out, `✗ treasury trusts USDC (the Soroswap partner payout): ${ROLES.treasury} has no USDC trustline`);
    // An account that doesn't exist.
    const gone = converted();
    gone.delete(ROLES.admin);
    assertStringIncludes((await run(["--network", "testnet", "--file", file], gone)).out, "✗ admin account exists");
  } finally {
    await Deno.remove(file);
  }
});

Deno.test("custody-check: a broken rule between roles fails even when every account is right", async () => {
  const file = await completeFile((f) => (f.roles.guardian.signers = [SIGNERS.admin[0], kp(21), kp(22)]));
  try {
    const accounts = converted();
    const g = accounts.get(ROLES.guardian)!;
    g.signers = g.signers.map((s) => s.key === kp(20) ? { ...s, key: SIGNERS.admin[0] } : s);
    const r = await run(["--network", "testnet", "--file", file], accounts);
    assertEquals(r.code, 1);
    assertStringIncludes(r.out, `the guardian shares ${SIGNERS.admin[0]} with the admin`);
  } finally {
    await Deno.remove(file);
  }
});

Deno.test("custody-check: refuses a missing network, an unknown argument and a file for the other network", async () => {
  assertEquals((await run([], new Map())).code, 1);
  assertStringIncludes((await run(["--network", "mainnet", "--sign"], new Map())).out, "unknown argument --sign");
  const file = await completeFile();
  try {
    assertStringIncludes((await run(["--network", "mainnet", "--file", file], new Map())).out, "it is for testnet, not mainnet");
  } finally {
    await Deno.remove(file);
  }
});

Deno.test("custody-check: a separate single-key account per function passes when each is a plain single key, and fails when one has another signer", async () => {
  const file = await completeFile((f) => {
    for (const r of ["admin", "guardian", "treasury"]) f.roles[r] = { policy: "single-key", account: f.roles[r].account, signers: [] };
  });
  try {
    const accounts = new Map(Object.values(ROLES).map((id) => [id, plain(id)]));
    accounts.get(ROLES.treasury)!.trustlines.push({ asset: USDC_TESTNET, balance: 0n, authorized: true });
    const ok = await run(["--network", "testnet", "--file", file], accounts);
    assertEquals(ok.code, 0, ok.out);
    assertStringIncludes(ok.out, "✓ admin has no other signer");
    accounts.get(ROLES.admin)!.signers.push({ key: kp(99), weight: 1 });
    const r = await run(["--network", "testnet", "--file", file], accounts);
    assertEquals(r.code, 1);
    assertStringIncludes(r.out, `✗ admin has no other signer: also signed by ${kp(99)} (weight 1)`);
  } finally {
    await Deno.remove(file);
  }
});
