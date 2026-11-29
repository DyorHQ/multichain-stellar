// Disperse (docs/DESIGN-stellar-native.md §3.3, §3.4): POST /v1/disperse/check answers what each recipient needs from
// the ledger, 200 entries a call; POST /v1/disperse plans the payouts as steps of 50 through the Disperse contract, the
// first built at once and judged by the verifier, the rest when the one before confirms; and what can't be paid is
// refused before anything is built. The routes answer from a seeded ledger (RPC's getLedgerEntries and
// simulateTransaction, Horizon's accounts): no network, no database. The verifier's rule for the call is judged by the
// shared vectors (verify.test.ts and StellarCoreTests).
import { Account, Address, Asset, Keypair, MuxedAccount, scValToNative, SorobanDataBuilder, StrKey, Transaction, TransactionBuilder, xdr } from "@stellar/stellar-sdk";
import { assert, assertEquals } from "jsr:@std/assert@1";
import { fakeSql, setTestEnv, USER } from "../fixtures/routes/harness.ts";

setTestEnv();

const C = (n: number) => StrKey.encodeContract(new Uint8Array(32).fill(n) as any);
const G = (n: number) => StrKey.encodeEd25519PublicKey(new Uint8Array(32).fill(n) as any);
const H = (n: number) => n.toString(16).padStart(2, "0").repeat(32);
const DISPERSE = C(9);

// testnet's v2 deployment with a Disperse, bundled before anything reads env.network.
const { BUNDLED_V2, DURATION_SETS_V2 } = await import("../../supabase/functions/_shared/deployments/index.ts");
(BUNDLED_V2 as Record<string, Record<string, unknown>>)["testnet-v2"] = {
  network: "testnet",
  deployment: "testnet",
  name: "testnet-v2",
  generation: 1,
  deployer: G(1),
  contracts: { execSoroswap: C(1), lpLocker: C(2), launchpadV2: C(4), disperse: DISPERSE },
  wasmHashes: { launchpadV2: H(1), launchTokenV2: H(2), execSoroswap: H(3), lpLocker: H(4), disperse: H(9) },
  venues: [{ id: 0, kind: "Soroswap", executor: C(1), feeFraction: 0, enabled: true }],
  quotes: {},
  aquarius: { enabled: false, reason: "--aquarius off" },
  durations: { set: "production", launch: DURATION_SETS_V2.production.launch },
  ttl: { threshold: 120_960, extend_to: 518_400 },
  deployLedger: 5_300_000,
  deployedAt: "2026-11-15T12:00:00.000Z",
};

const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { signJwt } = await import("../../supabase/functions/_shared/auth.ts");
const { handle } = await import("../../supabase/functions/lite/index.ts");
const { TESTNET, contractAllowlist, withDeploymentV2 } = await import("../../supabase/functions/_shared/networks.ts");
const { parseDeploymentV2 } = await import("../../supabase/functions/_shared/deployments/index.ts");
const { batchLabel, payoutVal } = await import("../../supabase/functions/_shared/disperse.ts");

const PASS = TESTNET.passphrase;
const XLM = TESTNET.assets.find((a) => a.id === "XLM")!;
const USDC = TESTNET.assets.find((a) => a.id === "USDC")!;
const USDC_ASSET = new Asset("USDC", USDC.classic!.split(":")[1]);
const ME = USER.publicKey();
const ONE = 10_000_000n;
/** Recipients: an account with USDC, one without it, one that doesn't exist, a contract that exists and one that doesn't. */
const TRUSTS = G(21);
const NO_TRUST = G(22);
const MISSING = G(23);
const CONTRACT = C(24);
const NO_CONTRACT = C(25);

// ------------------------------------------------------------------------------------------------ the seeded ledger

const ledger = {
  /** Accounts on the ledger, with their XLM in stroops. */
  accounts: new Map<string, bigint>(),
  /** Accounts with a USDC trustline, with its balance. */
  usdc: new Map<string, bigint>(),
  contracts: new Set<string>(),
  /** Each getLedgerEntries call's number of keys. */
  reads: [] as number[],
  simulations: 0,
};

/** The ledger as every test starts: `me` with 10,000 XLM and 500 USDC, and the recipients above. */
function seed(me = ME): void {
  ledger.accounts = new Map([[me, 10_000n * ONE], [TRUSTS, 5n * ONE], [NO_TRUST, 5n * ONE]]);
  ledger.usdc = new Map([[me, 500n * ONE], [TRUSTS, 0n]]);
  ledger.contracts = new Set([CONTRACT]);
  ledger.reads = [];
  ledger.simulations = 0;
}

function entryFor(key: xdr.LedgerKey): xdr.LedgerEntryData | null {
  switch (key.switch()) {
    case xdr.LedgerEntryType.account(): {
      const id = StrKey.encodeEd25519PublicKey(key.account().accountId().ed25519());
      const balance = ledger.accounts.get(id);
      if (balance === undefined) return null;
      return xdr.LedgerEntryData.account(
        new xdr.AccountEntry({
          accountId: key.account().accountId(),
          balance: xdr.Int64.fromString(balance.toString()),
          seqNum: xdr.Int64.fromString("22096910953218050"),
          numSubEntries: 1,
          inflationDest: null,
          flags: 0,
          homeDomain: "",
          thresholds: Buffer.from([1, 0, 0, 0]),
          signers: [],
          ext: new xdr.AccountEntryExt(0),
        }),
      );
    }
    case xdr.LedgerEntryType.trustline(): {
      const t = key.trustLine();
      const id = StrKey.encodeEd25519PublicKey(t.accountId().ed25519());
      const balance = ledger.usdc.get(id);
      if (balance === undefined || t.asset().toXDR("base64") !== USDC_ASSET.toTrustLineXDRObject().toXDR("base64")) return null;
      return xdr.LedgerEntryData.trustline(
        new xdr.TrustLineEntry({
          accountId: t.accountId(),
          asset: t.asset(),
          balance: xdr.Int64.fromString(balance.toString()),
          limit: xdr.Int64.fromString("9223372036854775807"),
          flags: 1,
          ext: new xdr.TrustLineEntryExt(0),
        }),
      );
    }
    case xdr.LedgerEntryType.contractData(): {
      const d = key.contractData();
      if (!ledger.contracts.has(Address.fromScAddress(d.contract()).toString())) return null;
      return xdr.LedgerEntryData.contractData(
        new xdr.ContractDataEntry({
          ext: new xdr.ExtensionPoint(0),
          contract: d.contract(),
          key: d.key(),
          durability: d.durability(),
          val: xdr.ScVal.scvContractInstance(new xdr.ScContractInstance({ executable: xdr.ContractExecutable.contractExecutableStellarAsset(), storage: null })),
        }),
      );
    }
    default:
      return null;
  }
}

function getLedgerEntries(params: { keys: string[] }) {
  ledger.reads.push(params.keys.length);
  assert(params.keys.length <= 200, "getLedgerEntries takes at most 200 keys");
  const entries = params.keys.flatMap((k) => {
    const data = entryFor(xdr.LedgerKey.fromXDR(k, "base64"));
    return data ? [{ key: k, xdr: data.toXDR("base64"), lastModifiedLedgerSeq: 1 }] : [];
  });
  return { entries, latestLedger: 1 };
}

/** The simulation of disperse(from, token, payouts): the call's own authorization with one transfer per payout beneath
 *  it, as the network records it, and the total as the return value. */
function simulate(params: { transaction: string }) {
  ledger.simulations += 1;
  const tx = TransactionBuilder.fromXDR(params.transaction, PASS) as Transaction;
  const call = (tx.operations[0] as any).func.invokeContract() as xdr.InvokeContractArgs;
  const [from, token, list] = call.args();
  const transfers = list.vec()!.map((p) => {
    const fields = new Map(p.map()!.map((e) => [e.key().sym().toString(), e.val()]));
    return new xdr.SorobanAuthorizedInvocation({
      function: xdr.SorobanAuthorizedFunction.sorobanAuthorizedFunctionTypeContractFn(
        new xdr.InvokeContractArgs({ contractAddress: token.address(), functionName: "transfer", args: [from, fields.get("to")!, fields.get("amount")!] }),
      ),
      subInvocations: [],
    });
  });
  const auth = new xdr.SorobanAuthorizationEntry({
    credentials: xdr.SorobanCredentials.sorobanCredentialsSourceAccount(),
    rootInvocation: new xdr.SorobanAuthorizedInvocation({ function: xdr.SorobanAuthorizedFunction.sorobanAuthorizedFunctionTypeContractFn(call), subInvocations: transfers }),
  });
  return {
    latestLedger: 1,
    minResourceFee: "150000",
    transactionData: new SorobanDataBuilder().setResources(8_000_000, 2_000, 4_000).setResourceFee(150_000).build().toXDR("base64"),
    results: [{ auth: [auth.toXDR("base64")], xdr: xdr.ScVal.scvVoid().toXDR("base64") }],
    events: [],
  };
}

function horizonAccount(address: string): Record<string, unknown> | null {
  const xlm = ledger.accounts.get(address);
  if (xlm === undefined) return null;
  const amount = (n: bigint) => `${n / ONE}.${(n % ONE).toString().padStart(7, "0")}`;
  const usdc = ledger.usdc.get(address);
  const lines = usdc === undefined ? [] : [{ balance: amount(usdc), limit: "922337203685.4775807", selling_liabilities: "0.0000000", asset_type: "credit_alphanum4", asset_code: "USDC", asset_issuer: USDC_ASSET.getIssuer() }];
  return {
    id: address,
    account_id: address,
    sequence: "22096910953218050",
    subentry_count: lines.length,
    num_sponsoring: 0,
    num_sponsored: 0,
    signers: [],
    balances: [...lines, { balance: amount(xlm), buying_liabilities: "0.0000000", selling_liabilities: "0.0000000", asset_type: "native" }],
  };
}

globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
  const req = input instanceof Request ? input : new Request(String(input), init);
  const url = new URL(req.url);
  if (url.host === "horizon-testnet.stellar.org" && url.pathname.startsWith("/accounts/")) {
    const a = horizonAccount(url.pathname.split("/")[2]);
    return a ? Response.json(a) : Response.json({ title: "Resource Missing", status: 404 }, { status: 404 });
  }
  if (url.host === "horizon-testnet.stellar.org" && url.pathname === "/ledgers") {
    return Response.json({ _embedded: { records: [{ base_reserve_in_stroops: 5_000_000, base_fee_in_stroops: 100 }] }, _links: {} });
  }
  if (url.host === "soroban-testnet.stellar.org") {
    const body = await req.json();
    const result = body.method === "simulateTransaction"
      ? simulate(body.params)
      : body.method === "getFeeStats"
      ? { sorobanInclusionFee: { p90: "150" }, inclusionFee: { p90: "100" }, latestLedger: 1 }
      : body.method === "getLedgerEntries"
      ? getLedgerEntries(body.params)
      : null;
    return Response.json({ jsonrpc: "2.0", id: body.id, result });
  }
  return new Response("offline", { status: 503 });
}) as typeof fetch;

replaceSql(fakeSql((q) => {
  if (q === "select 1 from lite.testers where address = ? and revoked_at is null") return [{ "?column?": 1 }];
  if (q.startsWith("select step_kind, percentile_disc(0.9)")) return [];
  if (q.startsWith("select token, symbol, name from lite.launches where token = ?")) return [];
  if (q.startsWith("select token from lite.launches where token = any(")) return [];
  if (q.startsWith("insert into lite.plans")) return [{ id: "3f1c2a9e-0000-4000-8000-00000000d15b", expires_at: new Date(Date.now() + 1_800_000) }];
  throw new Error(`unexpected query: ${q}`);
}));

const session = (address: string) => signJwt({ sub: address, net: "testnet", aud: "dyorhq-lite", iss: "dyorhq-lite", exp: 4_102_444_800, iat: 1_760_400_000 });
const token = await session(ME);
/** Other signed-in accounts: the routes limit each account's requests a minute, so the longer tests use their own. */
const SECOND = G(31);
const THIRD = G(32);
const tokens: Record<string, string> = { [ME]: token, [SECOND]: await session(SECOND), [THIRD]: await session(THIRD) };

/** A request from `who` (an account above), or from nobody (null). */
async function post(path: string, body: unknown, who: string | null = ME) {
  const res = await handle(
    new Request(`http://127.0.0.1/functions/v1/lite/v1${path}`, {
      method: "POST",
      headers: { ...(who ? { authorization: `Bearer ${tokens[who]}` } : {}), "x-forwarded-for": "198.51.100.77" },
      body: JSON.stringify(body),
    }),
  );
  const text = await res.text();
  return { status: res.status, body: JSON.parse(text), text };
}

const refused = (a: { status: number; body: any }) => [a.status, a.body.error?.code];
const fixture = async (name: string) => JSON.parse(await Deno.readTextFile(new URL(`../fixtures/api/${name}.json`, import.meta.url)));
const RECORD = Deno.env.get("FIXTURES_RECORD") === "1";

/** `got` equals the API fixture `name`; FIXTURES_RECORD=1 writes it instead. */
async function matches(name: string, got: unknown): Promise<void> {
  if (RECORD) return await Deno.writeTextFile(new URL(`../fixtures/api/${name}.json`, import.meta.url), JSON.stringify(got, null, 2) + "\n");
  assertEquals(got, await fixture(name), name);
}

/** What a built step's transaction says. */
function said(step: { xdr: string }) {
  const tx = TransactionBuilder.fromXDR(step.xdr, PASS) as Transaction;
  const op = tx.operations[0] as any;
  const call = op.func.invokeContract() as xdr.InvokeContractArgs;
  const [from, asset, list] = call.args();
  return {
    tx,
    source: tx.source,
    operations: tx.operations.length,
    contract: Address.fromScAddress(call.contractAddress()).toString(),
    fn: call.functionName().toString(),
    from: Address.fromScVal(from).toString(),
    token: Address.fromScVal(asset).toString(),
    payouts: list.vec()!.map((p) => {
      const entries = p.map()!;
      assertEquals(entries.map((e) => e.key().sym().toString()), ["amount", "to"], "a Payout's fields, by name in order");
      return { to: Address.fromScVal(entries[1].val()).toString(), amount: scValToNative(entries[0].val()).toString() };
    }),
    authorized: (op.auth as xdr.SorobanAuthorizationEntry[]).map((e) => e.rootInvocation().subInvocations().length),
  };
}

// ------------------------------------------------------------------------------------------------ the deployment

Deno.test("a deployment's Disperse is a contract the app may call, under its own role; one without it has none", () => {
  const raw = (BUNDLED_V2 as Record<string, Record<string, unknown>>)["testnet-v2"];
  const withIt = withDeploymentV2(TESTNET, parseDeploymentV2("testnet-v2", raw));
  assertEquals([withIt.contracts.disperse, contractAllowlist(withIt).disperse], [DISPERSE, [DISPERSE]]);
  const { disperse: _d, ...contracts } = raw.contracts as Record<string, string>;
  const { disperse: _h, ...wasmHashes } = raw.wasmHashes as Record<string, string>;
  const without = withDeploymentV2(TESTNET, parseDeploymentV2("testnet-v2", { ...raw, contracts, wasmHashes }));
  assertEquals([without.contracts.disperse, contractAllowlist(without).disperse], [null, []]);
  assertEquals(contractAllowlist(TESTNET).disperse, []);
});

Deno.test("a network without Disperse answers 503 not_deployed, in the words the phone shows", async () => {
  const { assertThrows } = await import("jsr:@std/assert@1");
  const { ApiError } = await import("../../supabase/functions/_shared/http.ts");
  const { disperseContract } = await import("../../supabase/functions/_shared/disperse.ts");
  const { MAINNET } = await import("../../supabase/functions/_shared/networks.ts");
  for (const net of [TESTNET, MAINNET]) {
    const e = assertThrows(() => disperseContract(net), ApiError);
    assertEquals([e.status, e.code, e.message], [503, "not_deployed", "Disperse isn't available on this network yet."]);
  }
});

Deno.test("a deployment that names a Disperse records its WASM hash, and only then", async () => {
  const raw = (BUNDLED_V2 as Record<string, Record<string, unknown>>)["testnet-v2"];
  const { assertThrows } = await import("jsr:@std/assert@1");
  const { disperse: _h, ...noHash } = raw.wasmHashes as Record<string, string>;
  assertThrows(() => parseDeploymentV2("testnet-v2", { ...raw, wasmHashes: noHash }), Error, "wasmHashes.disperse must be a sha256 in hex");
  const { disperse: _d, ...noContract } = raw.contracts as Record<string, string>;
  assertThrows(() => parseDeploymentV2("testnet-v2", { ...raw, contracts: noContract }), Error, "wasmHashes: unexpected disperse");
  assertThrows(() => parseDeploymentV2("testnet-v2", { ...raw, contracts: { ...(raw.contracts as object), disperse: "GABC" } }), Error, "contracts.disperse must be a contract id");
});

// ------------------------------------------------------------------------------------------------ the pieces

Deno.test("a payout is the contract's struct: a map of amount (i128) and to (an address), by name in order", () => {
  const v = payoutVal({ to: TRUSTS, amount: 1_250_000n });
  const entries = v.map()!;
  assertEquals(entries.map((e) => e.key().sym().toString()), ["amount", "to"]);
  assertEquals(entries[0].val().switch().name, "scvI128");
  assertEquals([scValToNative(entries[0].val()), Address.fromScVal(entries[1].val()).toString()], [1_250_000n, TRUSTS]);
  assertEquals(Address.fromScVal(payoutVal({ to: CONTRACT, amount: "7" }).map()![1].val()).toString(), CONTRACT);
});

Deno.test("a step's label says how many it pays, and which batch it is when there are several", () => {
  assertEquals(batchLabel(1, 1, 1), "Send to 1 recipient");
  assertEquals(batchLabel(4, 1, 1), "Send to 4 recipients");
  assertEquals([batchLabel(50, 1, 3), batchLabel(50, 2, 3), batchLabel(20, 3, 3)], ["Send to 50 recipients (1 of 3)", "Send to 50 recipients (2 of 3)", "Send to 20 recipients (3 of 3)"]);
});

// ------------------------------------------------------------------------------------------------ the check

Deno.test("POST /v1/disperse/check is disperse-check.json: each address as the ledger has it, in the order asked", async () => {
  seed();
  const recipients = [TRUSTS, NO_TRUST, MISSING, CONTRACT, NO_CONTRACT, ME, TRUSTS];
  const usdc = await post("/disperse/check", { asset: "USDC", recipients });
  assertEquals(usdc.status, 200, usdc.text);
  await matches("disperse-check", usdc.body);
  assertEquals(usdc.body.recipients.map((r: any) => [r.address, r.kind, r.exists, r.trusts]), [
    [TRUSTS, "account", true, true],
    [NO_TRUST, "account", true, false],
    [MISSING, "account", false, false],
    [CONTRACT, "contract", true, null],
    [NO_CONTRACT, "contract", false, null],
    [ME, "account", true, true],
    [TRUSTS, "account", true, true],
  ]);
  // One read for all of it: an account and a trustline per distinct account, an instance per contract.
  assertEquals(ledger.reads, [10]);
  // XLM and a contract token need no trustline.
  const xlm = await post("/disperse/check", { asset: "XLM", recipients });
  assertEquals(xlm.body.recipients.map((r: any) => r.trusts), [null, null, null, null, null, null, null]);
  assertEquals(xlm.body.asset, "XLM");
});

Deno.test("the check reads 100 addresses, an account and a trustline each, 200 entries a call", async () => {
  seed();
  const recipients = Array.from({ length: 100 }, (_, i) => Keypair.fromRawEd25519Seed(Buffer.alloc(32, 0).fill(i % 251, 0, 1).fill(Math.floor(i / 251) + 1, 1, 2) as any).publicKey());
  assertEquals(new Set(recipients).size, 100);
  const a = await post("/disperse/check", { asset: "USDC", recipients });
  assertEquals([a.status, a.body.recipients.length], [200, 100]);
  assertEquals(ledger.reads.sort(), [200]);
  assert(a.body.recipients.every((r: any) => r.kind === "account" && r.exists === false && r.trusts === false));
});

Deno.test("the check refuses what isn't a list of addresses, an M… address, and more than 100", async () => {
  seed();
  const muxed = new MuxedAccount(new Account(TRUSTS, "0"), "7").accountId();
  assertEquals(refused(await post("/disperse/check", { asset: "XLM", recipients: [TRUSTS, muxed] })), [400, "muxed_unsupported"]);
  assertEquals(refused(await post("/disperse/check", { asset: "XLM", recipients: [TRUSTS, "GABC"] })), [400, "bad_address"]);
  assertEquals(refused(await post("/disperse/check", { asset: "XLM", recipients: [7] })), [400, "bad_address"]);
  assertEquals(refused(await post("/disperse/check", { asset: "XLM", recipients: [] })), [400, "bad_payouts"]);
  assertEquals(refused(await post("/disperse/check", { asset: "XLM", recipients: "GABC" })), [400, "bad_payouts"]);
  assertEquals(refused(await post("/disperse/check", { asset: "XLM" })), [400, "bad_payouts"]);
  assertEquals(refused(await post("/disperse/check", { asset: "XLM", recipients: Array.from({ length: 101 }, () => TRUSTS) })), [400, "too_many_payouts"]);
  // One address is a check like any other: the least a dispersal pays is the plan's to enforce.
  assertEquals((await post("/disperse/check", { asset: "XLM", recipients: [TRUSTS] })).status, 200);
  ledger.reads = [];
  assertEquals(refused(await post("/disperse/check", { recipients: [TRUSTS] })), [400, "bad_arg"]);
  assertEquals(refused(await post("/disperse/check", { asset: "NOPE", recipients: [TRUSTS] })), [400, "unsupported_asset"]);
  assertEquals(ledger.reads, [], "nothing is read for a request that is refused");
  assertEquals(refused(await post("/disperse/check", { asset: "XLM", recipients: [TRUSTS] }, null)), [401, "unauthorized"]);
});

// ------------------------------------------------------------------------------------------------ the plan

Deno.test("POST /v1/disperse is plan-disperse.json: one step for 3 payouts, bound to them, its network fee the user's", async () => {
  seed();
  const payouts = [{ to: TRUSTS, amount: "125000000" }, { to: CONTRACT, amount: "30000000" }, { to: TRUSTS, amount: "5000000" }];
  const a = await post("/disperse", { asset: "USDC", payouts });
  assertEquals(a.status, 200, a.text);
  const step = a.body.steps[0];
  assertEquals([a.body.kind, a.body.steps.length, step.label, step.status, step.stepKind, step.feePayer, step.sponsorReason, step.reserveDelta], [
    "disperse", 1, "Send to 3 recipients", "built", "disperse", "user", null, 0,
  ]);
  assertEquals(step.intent, {
    kind: "disperse",
    summary: "Send 16 USDC to 3 recipients",
    spend: { [USDC.contract]: "160000000" },
    calls: [{ contract: DISPERSE, fn: "disperse" }],
    payouts,
    display: { asset: "USDC", total: "16", count: 3, batch: 1, batches: 1 },
  });
  const tx = said(step);
  assertEquals([tx.source, tx.operations, tx.contract, tx.fn, tx.from, tx.token], [ME, 1, DISPERSE, "disperse", ME, USDC.contract]);
  assertEquals(tx.payouts, payouts, "the call pays the payouts asked for, in order (the same recipient twice is paid twice)");
  assertEquals(tx.authorized, [3], "one authorization: the call, with a transfer per payout");
  // The user pays a dispersal's network fee, as every step's but a setup's and a starter swap's
  // (DESIGN-stellar-native §2.4): its own fee, under the cap, is what the plan says it costs.
  assert(BigInt(tx.tx.fee) > 0n, "a fee of the user's own");
  assertEquals([step.maxFee, a.body.fees.userMax, a.body.fees.sponsored, a.body.fees.newReserves], [tx.tx.fee, tx.tx.fee, false, 0]);
  // The fixture is this plan as recorded; its envelope is built afresh here, so the two are compared by what they say.
  const steady = ({ planId: _p, expiresAt: _e, fees: _f, steps, ...plan }: any) => ({ ...plan, steps: steps.map(({ xdr: _x, hash: _h, builtAt: _b, maxFee: _m, ...s }: any) => s) });
  if (RECORD) await matches("plan-disperse", a.body);
  const expected = await fixture("plan-disperse");
  assertEquals(steady(a.body), steady(expected));
  assertEquals(said(a.body.steps[0]).payouts, said(expected.steps[0]).payouts);
});

Deno.test("100 payouts of XLM are two steps of 50: the first built, the second built as the run reaches it, each at the user's fee", async () => {
  seed();
  // Every recipient is a new account: each payout creates one, so each is at least 1 XLM.
  const crowd = Array.from({ length: 100 }, (_, i) => ({ to: G(100 + i), amount: (ONE + BigInt(i)).toString() }));
  const a = await post("/disperse", { asset: "XLM", payouts: crowd });
  assertEquals(a.status, 200, a.text);
  assertEquals(a.body.steps.map((s: any) => [s.id, s.label, s.status, s.stepKind, s.feePayer]), [
    ["s1", "Send to 50 recipients (1 of 2)", "built", "disperse", "user"],
    ["s2", "Send to 50 recipients (2 of 2)", "pending", "disperse", "user"],
  ]);
  const first = a.body.steps[0];
  assertEquals(first.intent.payouts, crowd.slice(0, 50));
  assertEquals(first.intent.display, { asset: "XLM", total: "50.0001225", count: 50, batch: 1, batches: 2 });
  assertEquals(first.intent.spend, { [XLM.contract]: "500001225" });
  assertEquals(said(first).payouts, crowd.slice(0, 50));
  assertEquals(said(first).authorized, [50]);
  assert(a.body.steps[1].xdr === undefined && a.body.steps[1].intent === undefined, "a later batch is built when the one before it confirmed");
  // The built batch at its own fee, the later full one at its ceiling until it is built: testnet has no user fee
  // ceilings, so at twice its kind's estimate (the default 500,000), what the phone's Max keeps back for it.
  // (fees.test.ts covers a batch's share of its class's ceiling, the mainnet path.)
  const twice = (2n * 500_000n).toString();
  assertEquals([first.maxFee, a.body.steps[1].maxFee], [said(first).tx.fee, twice]);
  assertEquals([a.body.fees.userMax, a.body.fees.sponsored], [(BigInt(first.maxFee) + BigInt(twice)).toString(), false]);
  assertEquals(ledger.simulations, 1, "only the first batch is simulated");
});

Deno.test("a plan of one payout, made before a dispersal paid at least 2, is refused when its batch is built", async () => {
  seed();
  const { createPlan } = await import("../../supabase/functions/_shared/plans.ts");
  const { ApiError } = await import("../../supabase/functions/_shared/http.ts");
  const { assertRejects } = await import("jsr:@std/assert@1");
  const one = { kind: "disperse", asset: "XLM", payouts: [{ to: TRUSTS, amount: ONE.toString() }], batch: 1, batches: 1 };
  const e = await assertRejects(() => createPlan(ME, "disperse", [{ label: "Send to 1 recipient", spec: one }]), ApiError);
  assertEquals([e.status, e.code, e.detail], [422, "too_few_payouts", { min: 2 }]);
  // A plan's last batch of one, after a batch of 50, is built as any other.
  const last = { ...one, batch: 2, batches: 2 };
  const plan = await createPlan(ME, "disperse", [{ label: "Send to 1 recipient (2 of 2)", spec: last }]);
  assertEquals(plan.steps[0].intent?.payouts?.length, 1);
});

Deno.test("a dispersal pays 2 to 100 recipients: one is too few, 101 too many", async () => {
  seed(SECOND);
  const pay = (n: number) => Array.from({ length: n }, (_, i) => ({ to: G(100 + i), amount: ONE.toString() }));
  const one = await post("/disperse", { asset: "XLM", payouts: pay(1) }, SECOND);
  assertEquals([...refused(one), one.body.error.detail], [422, "too_few_payouts", { min: 2 }]);
  assertEquals(one.body.error.message, "A dispersal pays at least 2 recipients.");
  assertEquals([ledger.reads, ledger.simulations], [[], 0], "refused before the ledger is read or anything is built");
  assertEquals((await post("/disperse", { asset: "XLM", payouts: pay(2) }, SECOND)).body.steps.length, 1);
  assertEquals((await post("/disperse", { asset: "XLM", payouts: pay(100) }, SECOND)).body.steps.length, 2);
  const many = await post("/disperse", { asset: "XLM", payouts: pay(101) }, SECOND);
  assertEquals([...refused(many), many.body.error.detail], [400, "too_many_payouts", { max: 100 }]);
  assertEquals([TESTNET.limits.disperseMin, TESTNET.limits.disperseMax], [2, 100]);
});

Deno.test("a dispersal may pay the user's own address", async () => {
  seed();
  const a = await post("/disperse", { asset: "XLM", payouts: [{ to: ME, amount: "1" }, { to: G(24), amount: ONE.toString() }] });
  assertEquals([a.status, a.body.steps?.[0].label], [200, "Send to 2 recipients"]);
});

// Fails before the fix: the server built a dispersal paying a contract that doesn't exist, the token's own contract or
// Disperse itself, and whatever went there was lost for good.
Deno.test("a dispersal never pays a contract that doesn't exist, the token's own contract or Disperse itself", async () => {
  seed();
  const pay = (to: string, amount: string) => ({ to, amount });
  const missing = await post("/disperse", { asset: "XLM", payouts: [pay(ME, "1"), pay(NO_CONTRACT, "2")] });
  assertEquals(refused(missing), [409, "recipient_no_contract"]);
  assertEquals(missing.body.error.detail.recipients, [NO_CONTRACT]);
  const itself = await post("/disperse", { asset: "XLM", payouts: [pay(ME, "1"), pay(DISPERSE, "2")] });
  assertEquals(refused(itself), [400, "recipient_lost"]);
  assertEquals(itself.body.error.detail.recipients, [DISPERSE]);
  const token = await post("/disperse", { asset: "XLM", payouts: [pay(ME, "1"), pay(XLM.contract, "2")] });
  assertEquals(refused(token), [400, "recipient_lost"]);
  assertEquals(token.body.error.message, "XLM sent to the token's own contract or to Disperse itself can never come back. Remove that recipient.");
});

Deno.test("refused before anything is built: what a recipient can't receive, named with the recipients", async () => {
  seed();
  const pay = (to: string, amount: bigint | string) => ({ to, amount: amount.toString() });
  // XLM under 1 XLM to an account that doesn't exist; the account's first payout creates it, later ones may be small.
  const small = await post("/disperse", { asset: "XLM", payouts: [pay(TRUSTS, 1n), pay(MISSING, ONE - 1n), pay(G(24), ONE / 2n)] });
  assertEquals(refused(small), [400, "too_small"]);
  assertEquals(small.body.error.detail, { asset: "XLM", assetCode: "XLM", recipients: [MISSING, G(24)], count: 2 });
  assertEquals(small.body.error.message, "Some recipients don't have an account yet. A new account needs at least 1 XLM.");
  const created = await post("/disperse", { asset: "XLM", payouts: [pay(MISSING, ONE), pay(MISSING, 1n)] });
  assertEquals(created.status, 200, created.text);
  assertEquals(refused(await post("/disperse", { asset: "XLM", payouts: [pay(MISSING, 1n), pay(MISSING, ONE)] })), [400, "too_small"]);
  // A classic asset to an account that doesn't exist, or without its trustline. A contract needs neither.
  const missing = await post("/disperse", { asset: "USDC", payouts: [pay(TRUSTS, 5n), pay(MISSING, 5n), pay(NO_TRUST, 5n)] });
  assertEquals(refused(missing), [409, "recipient_missing"]);
  assertEquals(missing.body.error.detail, { asset: "USDC", assetCode: "USDC", recipients: [MISSING], count: 1 });
  assertEquals(missing.body.error.message, "A recipient doesn't have an account yet, so it can't receive USDC.");
  const noTrust = await post("/disperse", { asset: "USDC", payouts: [pay(NO_TRUST, 5n), pay(TRUSTS, 5n), pay(NO_TRUST, 6n)] });
  assertEquals(refused(noTrust), [409, "recipient_no_trust"]);
  assertEquals(noTrust.body.error.detail, { asset: "USDC", assetCode: "USDC", recipients: [NO_TRUST], count: 1 });
  assertEquals(noTrust.body.error.message, "A recipient hasn't enabled USDC, so it can't receive it.");
  // A contract that doesn't exist can't send anything back, whatever the asset.
  assertEquals(refused(await post("/disperse", { asset: "USDC", payouts: [pay(TRUSTS, 5n), pay(NO_CONTRACT, 5n)] })), [409, "recipient_no_contract"]);
  // An M… address, as in a send.
  const muxed = new MuxedAccount(new Account(TRUSTS, "0"), "7").accountId();
  assertEquals(refused(await post("/disperse", { asset: "XLM", payouts: [pay(TRUSTS, ONE), pay(muxed, ONE)] })), [400, "muxed_unsupported"]);
  assertEquals(refused(await post("/disperse", { asset: "XLM", payouts: [pay(TRUSTS, ONE), pay("nope", ONE)] })), [400, "bad_address"]);
  assertEquals(ledger.simulations, 1, "only the plan that was answered was built");
});

Deno.test("refused before anything is built: amounts that aren't positive whole numbers, an empty or over-long list", async () => {
  seed(SECOND);
  for (const amount of ["0", "-1", "1.5", "", "1e3", 5, null, "9223372036854775808", "92233720368547758070"]) {
    assertEquals(refused(await post("/disperse", { asset: "XLM", payouts: [{ to: TRUSTS, amount: "1" }, { to: TRUSTS, amount }] }, SECOND)), [400, "bad_amount"], String(amount));
  }
  // Each amount fits, the total doesn't.
  const half = (2n ** 62n).toString();
  assertEquals(refused(await post("/disperse", { asset: "XLM", payouts: [{ to: TRUSTS, amount: half }, { to: TRUSTS, amount: half }] }, SECOND)), [400, "bad_amount"]);
  assertEquals(refused(await post("/disperse", { asset: "XLM", payouts: [] }, SECOND)), [400, "bad_payouts"]);
  assertEquals(refused(await post("/disperse", { asset: "XLM" }, SECOND)), [400, "bad_payouts"]);
  assertEquals(refused(await post("/disperse", { asset: "XLM", payouts: [{ to: TRUSTS, amount: "1" }, null] }, SECOND)), [400, "bad_address"]);
  const many = await post("/disperse", { asset: "XLM", payouts: Array.from({ length: 101 }, () => ({ to: TRUSTS, amount: "1" })) }, SECOND);
  assertEquals([...refused(many), many.body.error.detail], [400, "too_many_payouts", { max: 100 }]);
  assertEquals((await post("/disperse", { asset: "XLM", payouts: Array.from({ length: 100 }, () => ({ to: TRUSTS, amount: "1" })) }, SECOND)).body.steps.length, 2);
  assertEquals(refused(await post("/disperse", { asset: "XLM", payouts: [{ to: TRUSTS, amount: "1" }] }, null)), [401, "unauthorized"]);
});

Deno.test("refused before anything is built: a total above the balance, in the asset or in spendable XLM", async () => {
  seed(THIRD);
  const short = await post("/disperse", { asset: "USDC", payouts: [{ to: TRUSTS, amount: (300n * ONE).toString() }, { to: CONTRACT, amount: (200n * ONE + 1n).toString() }] }, THIRD);
  assertEquals(refused(short), [409, "not_enough_balance"]);
  assertEquals(short.body.error.detail, { asset: "USDC", assetCode: "USDC", need: "5000000001", balance: "5000000000" });
  assertEquals(short.body.error.message, "Not enough USDC. This sends 500.0000001 USDC in all.");
  assertEquals((await post("/disperse", { asset: "USDC", payouts: [{ to: TRUSTS, amount: (300n * ONE).toString() }, { to: CONTRACT, amount: (200n * ONE).toString() }] }, THIRD)).status, 200);
  // XLM counts every batch's payouts, its fees and the account's minimum balance: 10,000 XLM, 1.5 held back.
  const crowd = (each: bigint) => Array.from({ length: 100 }, () => ({ to: TRUSTS, amount: each.toString() }));
  assertEquals(refused(await post("/disperse", { asset: "XLM", payouts: crowd(100n * ONE) }, THIRD)), [409, "not_enough_xlm"]);
  assertEquals((await post("/disperse", { asset: "XLM", payouts: crowd(99n * ONE) }, THIRD)).status, 200);
  // A recipient that can't receive is refused first, whatever the balance: a contract that doesn't exist, paid more than
  // the account holds, is "recipient_no_contract", not "not_enough_balance".
  const lostAndShort = await post("/disperse", { asset: "USDC", payouts: [{ to: TRUSTS, amount: "1" }, { to: NO_CONTRACT, amount: (600n * ONE).toString() }] }, THIRD);
  assertEquals(refused(lostAndShort), [409, "recipient_no_contract"]);
  assertEquals(lostAndShort.body.error.detail.recipients, [NO_CONTRACT]);
  assertEquals(refused(await post("/disperse", { asset: "XLM", payouts: [{ to: TRUSTS, amount: "1" }, { to: NO_CONTRACT, amount: (20_000n * ONE).toString() }] }, THIRD)),
    [409, "recipient_no_contract"]);
  assertEquals(ledger.simulations, 3, "a dispersal the account can't pay for is built, checked and never stored");
});
