// The sponsor signing service (backend/sponsor-signer): its settings and their defaults (in step with the API's own
// limits), the three shapes it signs and what it refuses, its daily ledger, its records check and its HTTP side.
import {
  Account,
  Address,
  Asset,
  FeeBumpTransaction,
  Keypair,
  Memo,
  Networks,
  Operation,
  StrKey,
  Transaction,
  TransactionBuilder,
  xdr,
} from "@stellar/stellar-sdk";
import { assert, assertEquals, assertRejects, assertThrows } from "jsr:@std/assert@1";
import { setTestEnv, SIGNER_TOKEN } from "../fixtures/routes/harness.ts";
import { DEFAULTS, loadConfig, type SignerConfig } from "../../sponsor-signer/config.ts";
import { Ledger, utcDay } from "../../sponsor-signer/ledger.ts";
import { checkRecords, type RecordQuery, recordProblem, type RecordRow } from "../../sponsor-signer/records.ts";
import { createHandler } from "../../sponsor-signer/service.ts";
// The entry point too, so this run type-checks it (it starts nothing when imported).
import "../../sponsor-signer/main.ts";
import { checkRequest, readRequest, Refusal, sign } from "../../sponsor-signer/templates.ts";
import {
  requestIsSigned,
  requestSignature,
  SIGN_PATH,
  SIGNATURE_HEADER,
  type SignRequest,
  TIMESTAMP_HEADER,
} from "../../supabase/functions/_shared/sponsor_protocol.ts";

setTestEnv();
const { MAINNET, TESTNET } = await import("../../supabase/functions/_shared/networks.ts");
const { env } = await import("../../supabase/functions/_shared/env.ts");

const seeded = (n: number) => Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(n) as never);
const HOT = seeded(41);
const USER = seeded(42);
const STRANGER = seeded(43);
const ROUTER = StrKey.encodeContract(new Uint8Array(32).fill(9) as never);
const OTHER_CONTRACT = StrKey.encodeContract(new Uint8Array(32).fill(10) as never);
const PLAN = "11111111-2222-4333-8444-555555555555";
const SPONSORSHIP = "66666666-7777-4888-9999-aaaaaaaaaaaa";

function config(extra: Record<string, string> = {}): SignerConfig {
  const vars: Record<string, string> = {
    SIGNER_NETWORK: "testnet",
    SIGNER_TOKEN,
    SIGNER_SECRET: HOT.secret(),
    SIGNER_STARTER_CONTRACTS: ROUTER,
    ...extra,
  };
  return loadConfig((n) => vars[n]);
}

const CFG = config();
const USDC = new Asset(CFG.usdc.code, CFG.usdc.issuer);
const nowS = () => Math.floor(Date.now() / 1000);

type Build = (b: TransactionBuilder) => TransactionBuilder;

function userTx(build: Build, opts: { fee?: string; timeout?: number; memo?: Memo; signer?: Keypair; passphrase?: string } = {}): Transaction {
  const b = new TransactionBuilder(new Account(USER.publicKey(), "77"), { fee: opts.fee ?? "0", networkPassphrase: opts.passphrase ?? CFG.passphrase });
  if (opts.memo) b.addMemo(opts.memo);
  const tx = build(b).setTimeout(opts.timeout ?? 600).build();
  tx.sign(opts.signer ?? USER);
  return tx;
}

function setupTx(build?: Build, opts: { fee?: string; signer?: Keypair; timeout?: number } = {}): Transaction {
  const b = new TransactionBuilder(new Account(HOT.publicKey(), "900"), { fee: opts.fee ?? "25000", networkPassphrase: CFG.passphrase });
  const tx = (build ?? ((x) =>
    x.addOperation(Operation.beginSponsoringFutureReserves({ sponsoredId: USER.publicKey(), source: HOT.publicKey() }))
      .addOperation(Operation.createAccount({ destination: USER.publicKey(), startingBalance: "0", source: HOT.publicKey() }))
      .addOperation(Operation.changeTrust({ asset: USDC, source: USER.publicKey() }))
      .addOperation(Operation.endSponsoringFutureReserves({ source: USER.publicKey() }))))(b).setTimeout(opts.timeout ?? 600).build();
  tx.sign(opts.signer ?? USER);
  return tx;
}

const trustlineOps: Build = (b) =>
  b.addOperation(Operation.beginSponsoringFutureReserves({ sponsoredId: USER.publicKey(), source: HOT.publicKey() }))
    .addOperation(Operation.changeTrust({ asset: USDC }))
    .addOperation(Operation.endSponsoringFutureReserves({}));

const sdexStarter: Build = (b) =>
  b.addOperation(Operation.pathPaymentStrictSend({
    sendAsset: USDC,
    sendAmount: "2",
    destination: USER.publicKey(),
    destAsset: Asset.native(),
    destMin: "1",
    path: [],
  }));

function routerStarter(contract: string, authBy?: string): Build {
  const auth = authBy
    ? [
      new xdr.SorobanAuthorizationEntry({
        credentials: xdr.SorobanCredentials.sorobanCredentialsAddress(
          new xdr.SorobanAddressCredentials({
            address: new Address(authBy).toScAddress(),
            nonce: xdr.Int64.fromString("1"),
            signatureExpirationLedger: 0,
            signature: xdr.ScVal.scvVoid(),
          }),
        ),
        rootInvocation: new xdr.SorobanAuthorizedInvocation({
          function: xdr.SorobanAuthorizedFunction.sorobanAuthorizedFunctionTypeContractFn(
            new xdr.InvokeContractArgs({ contractAddress: new Address(contract).toScAddress(), functionName: "swap", args: [] }),
          ),
          subInvocations: [],
        }),
      }),
    ]
    : [];
  return (b) => b.addOperation(Operation.invokeContractFunction({ contract, function: "swap", args: [], auth }));
}

function request(kind: SignRequest["kind"], tx: Transaction, extra: Partial<SignRequest> = {}): SignRequest {
  return {
    network: "testnet",
    kind,
    envelope: tx.toEnvelope().toXDR("base64"),
    ...(kind === "activate" ? {} : { feeRate: "100" }),
    maxFee: kind === "activate" ? "100000" : kind === "starter" ? "1000000" : "6000000",
    user: USER.publicKey(),
    planId: PLAN,
    stepId: "step-1",
    sponsorship: SPONSORSHIP,
    ...extra,
  };
}

function refusedWith(code: string, fn: () => unknown) {
  const err = assertThrows(fn, Refusal);
  assertEquals((err as Refusal).code, code, (err as Refusal).message);
}

function signedBy(tx: Transaction | FeeBumpTransaction, kp: Keypair): boolean {
  const hash = tx.hash();
  return tx.signatures.some((s) => kp.verify(hash, s.signature()));
}

// --- Settings --------------------------------------------------------------------------------------------------------

Deno.test("the service's defaults are the API's own limits, per network", () => {
  const nets = { testnet: TESTNET, mainnet: MAINNET };
  const saved = Deno.env.get("LITE_NETWORK");
  try {
    for (const name of ["testnet", "mainnet"] as const) {
      const net = nets[name];
      const d = DEFAULTS[name];
      assertEquals(d.usdc, net.assets.find((a) => a.id === "USDC")!.classic, `${name} USDC`);
      assertEquals(d.maxFee.activate, net.feePolicy.activationMaxFee, `${name} activate cap`);
      assertEquals(d.maxFee.setup_trustline, net.feePolicy.maxFee, `${name} setup trustline cap`);
      assertEquals(d.maxFee.starter, net.feePolicy.starterInnerFeeMax, `${name} starter cap`);
      assertEquals(d.baseReserve, net.feePolicy.baseReserve, `${name} base reserve`);
      Deno.env.set("LITE_NETWORK", name);
      assertEquals(d.setupsPerDay, env.sponsorActivationsPerDay, `${name} setups per day`);
      assertEquals(d.startersPerDay, env.sponsorStartersPerDay, `${name} starters per day`);
      assertEquals(d.dailyStroops, env.sponsorDailyCeiling, `${name} daily ceiling`);
    }
  } finally {
    if (saved === undefined) Deno.env.delete("LITE_NETWORK");
    else Deno.env.set("LITE_NETWORK", saved);
  }
});

Deno.test("the settings are checked, and no refusal quotes a secret", () => {
  const base = { SIGNER_NETWORK: "testnet", SIGNER_TOKEN, SIGNER_SECRET: HOT.secret() };
  const load = (extra: Record<string, string | undefined>) => {
    const vars: Record<string, string | undefined> = { ...base, ...extra };
    return loadConfig((n) => vars[n]);
  };
  const cfg = load({});
  assertEquals(cfg.network, "testnet");
  assertEquals(cfg.passphrase, Networks.TESTNET);
  assertEquals(cfg.key.publicKey(), HOT.publicKey());
  assertEquals(cfg.dbUrl, null);
  assertEquals(cfg.starterContracts.size, 0);
  assertEquals(cfg.maxValiditySec, 900);
  assertEquals(cfg.port, 8788);
  const refusals: Record<string, Record<string, string | undefined>> = {
    "SIGNER_NETWORK is testnet or mainnet": { SIGNER_NETWORK: "futurenet" },
    "SIGNER_TOKEN must be at least 32 characters": { SIGNER_TOKEN: "short-token" },
    "SIGNER_SECRET is not set": { SIGNER_SECRET: undefined },
    "SIGNER_SECRET is not a Stellar secret key": { SIGNER_SECRET: HOT.publicKey() },
    "SIGNER_SECRET is not the key of SIGNER_PUBLIC_KEY": { SIGNER_PUBLIC_KEY: STRANGER.publicKey() },
    "SIGNER_USDC must be CODE:ISSUER": { SIGNER_USDC: "USDC" },
    "SIGNER_STARTER_CONTRACTS must list contract ids (C...)": { SIGNER_STARTER_CONTRACTS: USER.publicKey() },
    "SIGNER_DB_URL is not set": { SIGNER_NETWORK: "mainnet" },
    "SIGNER_DB_URL must be a postgres URL": { SIGNER_DB_URL: "https://db.example" },
    "SIGNER_SETUPS_PER_DAY must be a whole number": { SIGNER_SETUPS_PER_DAY: "-1" },
    "SIGNER_MAX_FEE_STARTER must be a whole number of stroops": { SIGNER_MAX_FEE_STARTER: "1e6" },
  };
  for (const [message, extra] of Object.entries(refusals)) {
    const err = assertThrows(() => load(extra), Error);
    assert(err.message.startsWith(message), `${message}: got ${err.message}`);
    assert(!err.message.includes(HOT.secret()) && !err.message.includes(SIGNER_TOKEN), "a refusal quoted a secret");
  }
  const mainnet = load({ SIGNER_NETWORK: "mainnet", SIGNER_DB_URL: "postgresql://lite_sponsor_signer@db.example/postgres", SIGNER_PUBLIC_KEY: HOT.publicKey() });
  assertEquals(mainnet.passphrase, Networks.PUBLIC);
  assertEquals(mainnet.setupsPerDay, 200);
  assertEquals(mainnet.usdc.issuer, "GA5ZSEJYB37JRC5AVCIA5MOP4RHTM335X2KGX3IHOJAPP5RE34K4KZVN");
  const tuned = load({ SIGNER_MAX_FEE_STARTER: "500000", SIGNER_STARTERS_PER_DAY: "3", SIGNER_STARTER_CONTRACTS: `${ROUTER}, ${OTHER_CONTRACT}` });
  assertEquals(tuned.maxFee.starter, 500_000n);
  assertEquals(tuned.maxFee.activate, 100_000n);
  assertEquals(tuned.startersPerDay, 3);
  assertEquals([...tuned.starterContracts], [ROUTER, OTHER_CONTRACT]);
});

// --- The three shapes ------------------------------------------------------------------------------------------------

Deno.test("an account's setup is signed as it came, its fee and three reserves counted", () => {
  const tx = setupTx();
  const c = checkRequest(request("activate", tx), CFG, nowS());
  assertEquals(c.kind, "activate");
  assertEquals(c.fee, 100_000n);
  assertEquals(c.reserves, 15_000_000n);
  assertEquals(c.stepHash, tx.hash().toString("hex"));
  const out = TransactionBuilder.fromXDR(sign(c, CFG), CFG.passphrase) as Transaction;
  assert(!(out instanceof FeeBumpTransaction));
  assertEquals(out.hash().toString("hex"), c.stepHash);
  assert(signedBy(out, HOT) && signedBy(out, USER));
});

Deno.test("a setup is refused when it is anything but the setup", () => {
  const begin = Operation.beginSponsoringFutureReserves({ sponsoredId: USER.publicKey(), source: HOT.publicKey() });
  const create = (o: { destination?: string; startingBalance?: string } = {}) =>
    Operation.createAccount({ destination: o.destination ?? USER.publicKey(), startingBalance: o.startingBalance ?? "0", source: HOT.publicKey() });
  const trust = (asset = USDC) => Operation.changeTrust({ asset, source: USER.publicKey() });
  const end = Operation.endSponsoringFutureReserves({ source: USER.publicKey() });
  const ops = (...list: xdr.Operation[]): Build => (b) => list.reduce((x, op) => x.addOperation(op), b);
  const cases: [string, Transaction][] = [
    ["not_a_setup", setupTx(ops(begin, create({ startingBalance: "5" }), trust(), end))],
    ["not_a_setup", setupTx(ops(begin, create({ destination: STRANGER.publicKey() }), trust(), end))],
    ["not_a_setup", setupTx(ops(begin, create(), trust(new Asset("USDC", STRANGER.publicKey())), end))],
    ["not_a_setup", setupTx(ops(begin, create(), trust(), end, Operation.payment({ destination: STRANGER.publicKey(), asset: Asset.native(), amount: "1", source: HOT.publicKey() })))],
    ["not_a_setup", setupTx(ops(Operation.beginSponsoringFutureReserves({ sponsoredId: STRANGER.publicKey(), source: HOT.publicKey() }), create(), trust(), end))],
    ["not_a_setup", setupTx(ops(begin, create(), trust(), Operation.endSponsoringFutureReserves({ source: HOT.publicKey() })))],
    ["fee_too_high", setupTx(undefined, { fee: "25001" })],
    ["unsigned", setupTx(undefined, { signer: STRANGER })],
    ["bad_request", setupTx(undefined, { timeout: 3600 })],
  ];
  for (const [code, tx] of cases) refusedWith(code, () => checkRequest(request("activate", tx), CFG, nowS()));
  // The user's own transaction is no setup, and the API's cap binds below the service's.
  refusedWith("not_a_setup", () => checkRequest(request("activate", userTx(trustlineOps, { fee: "100" })), CFG, nowS()));
  refusedWith("fee_too_high", () => checkRequest(request("activate", setupTx(), { maxFee: "99999" }), CFG, nowS()));
});

Deno.test("a setup trustline is fee-bumped by the sponsor, its sponsoring operation signed", () => {
  const tx = userTx(trustlineOps);
  const c = checkRequest(request("setup_trustline", tx, { feeRate: "250" }), CFG, nowS());
  assertEquals(c.rate, 250n);
  assertEquals(c.fee, 1_000n);
  assertEquals(c.reserves, 5_000_000n);
  const out = TransactionBuilder.fromXDR(sign(c, CFG), CFG.passphrase) as FeeBumpTransaction;
  assert(out instanceof FeeBumpTransaction);
  assertEquals(out.feeSource, HOT.publicKey());
  assertEquals(out.fee, "1000");
  assertEquals(out.innerTransaction.hash().toString("hex"), c.stepHash);
  assert(signedBy(out, HOT));
  assert(signedBy(out.innerTransaction, HOT) && signedBy(out.innerTransaction, USER));
});

Deno.test("a setup trustline is refused when it is anything else", () => {
  const begin = Operation.beginSponsoringFutureReserves({ sponsoredId: USER.publicKey(), source: HOT.publicKey() });
  const cases: [string, Transaction, Partial<SignRequest>?][] = [
    ["bad_request", userTx(trustlineOps, { fee: "100" })],
    ["bad_request", userTx(trustlineOps, { memo: Memo.text("hi") })],
    ["not_a_setup", userTx((b) => b.addOperation(begin).addOperation(Operation.changeTrust({ asset: USDC })))],
    ["not_a_setup", userTx((b) => b.addOperation(begin).addOperation(Operation.changeTrust({ asset: USDC, source: STRANGER.publicKey() })).addOperation(Operation.endSponsoringFutureReserves({})))],
    ["fee_too_high", userTx(trustlineOps), { feeRate: "2000000" }],
    ["wrong_network", userTx(trustlineOps), { network: "mainnet" }],
    ["bad_request", userTx(trustlineOps), { user: HOT.publicKey() }],
    ["unsigned", userTx(trustlineOps), { user: STRANGER.publicKey() }],
  ];
  for (const [code, tx, extra] of cases) refusedWith(code, () => checkRequest(request("setup_trustline", tx, extra), CFG, nowS()));
  const late = userTx(trustlineOps, { timeout: 60 });
  refusedWith("expired", () => checkRequest(request("setup_trustline", late), CFG, nowS() + 120));
  const elsewhere = userTx(trustlineOps, { passphrase: Networks.PUBLIC });
  refusedWith("unsigned", () => checkRequest(request("setup_trustline", elsewhere), CFG, nowS()));
  // A fee-bump is never sent to be signed.
  const fb = TransactionBuilder.buildFeeBumpTransaction(USER, "200", userTx(trustlineOps), CFG.passphrase);
  refusedWith("bad_request", () => checkRequest({ ...request("setup_trustline", userTx(trustlineOps)), envelope: fb.toEnvelope().toXDR("base64") }, CFG, nowS()));
});

Deno.test("a starter swap into XLM is fee-bumped: an SDEX path payment, or an allowed router's call", () => {
  for (const build of [sdexStarter, routerStarter(ROUTER), routerStarter(ROUTER, USER.publicKey())]) {
    const c = checkRequest(request("starter", userTx(build)), CFG, nowS());
    assertEquals(c.fee, 200n);
    assertEquals(c.reserves, 0n);
    const out = TransactionBuilder.fromXDR(sign(c, CFG), CFG.passphrase) as FeeBumpTransaction;
    assertEquals(out.feeSource, HOT.publicKey());
    assert(signedBy(out, HOT));
    assert(!signedBy(out.innerTransaction, HOT), "the sponsor never signs the swap itself");
  }
});

Deno.test("a starter swap is refused when it pays someone else, buys something else or asks the sponsor", () => {
  const strictSend = (o: { destination?: string; destAsset?: Asset }) => (b: TransactionBuilder) =>
    b.addOperation(Operation.pathPaymentStrictSend({
      sendAsset: USDC,
      sendAmount: "2",
      destination: o.destination ?? USER.publicKey(),
      destAsset: o.destAsset ?? Asset.native(),
      destMin: "1",
      path: [],
    }));
  const cases: [string, Build][] = [
    ["not_a_starter", strictSend({ destination: STRANGER.publicKey() })],
    ["not_a_starter", strictSend({ destAsset: USDC })],
    ["not_a_starter", routerStarter(OTHER_CONTRACT)],
    ["not_a_starter", routerStarter(ROUTER, HOT.publicKey())],
    ["not_a_starter", (b) => b.addOperation(Operation.payment({ destination: STRANGER.publicKey(), asset: Asset.native(), amount: "1" }))],
    ["not_a_starter", (b) => sdexStarter(sdexStarter(b))],
  ];
  for (const [code, build] of cases) refusedWith(code, () => checkRequest(request("starter", userTx(build)), CFG, nowS()));
  // Without an allowed router, a starter swap is SDEX only.
  refusedWith("not_a_starter", () => checkRequest(request("starter", userTx(routerStarter(ROUTER))), config({ SIGNER_STARTER_CONTRACTS: "" }), nowS()));
  refusedWith("fee_too_high", () => checkRequest(request("starter", userTx(sdexStarter), { feeRate: "600000" }), CFG, nowS()));
});

Deno.test("a request's fields are read for shape before anything else", () => {
  const good = JSON.stringify(request("starter", userTx(sdexStarter)));
  assertEquals(readRequest(good).kind, "starter");
  refusedWith("bad_request", () => readRequest("not json"));
  refusedWith("bad_request", () => readRequest("[]"));
  for (
    const [k, v] of [["kind", "payout"], ["network", "futurenet"], ["user", "GABC"], ["planId", "x"], ["maxFee", "-1"], ["feeRate", undefined], [
      "sponsorship",
      "drop table",
    ]] as const
  ) {
    const body = { ...JSON.parse(good), [k]: v };
    refusedWith("bad_request", () => readRequest(JSON.stringify(body)));
  }
});

// --- The day's ledger ------------------------------------------------------------------------------------------------

Deno.test("the ledger counts each transaction once, keeps today's count across restarts and holds the daily limits", async () => {
  const dir = await Deno.makeTempDir();
  const path = `${dir}/state.json`;
  const limits = { setupsPerDay: 2, startersPerDay: 1, dailyStroops: 20_000_000n };
  const t0 = Date.UTC(2026, 11, 5, 10);
  try {
    const ledger = await Ledger.open(path, limits, t0);
    await ledger.commit({ kind: "activate", stepHash: "a1", fee: 100_000n, reserves: 15_000_000n }, t0);
    await ledger.commit({ kind: "activate", stepHash: "a1", fee: 100_000n, reserves: 15_000_000n }, t0);
    assertEquals(ledger.today(t0).setups, 1);
    await ledger.commit({ kind: "starter", stepHash: "s1", fee: 200n, reserves: 0n }, t0);
    const starters = await assertRejects(() => ledger.commit({ kind: "starter", stepHash: "s2", fee: 200n, reserves: 0n }, t0), Refusal);
    assertEquals((starters as Refusal).code, "daily_starters");
    const ceiling = await assertRejects(() => ledger.commit({ kind: "setup_trustline", stepHash: "t1", fee: 1000n, reserves: 5_000_000n }, t0), Refusal);
    assertEquals((ceiling as Refusal).code, "daily_ceiling");
    // Restarted the same day: the count is what was written.
    const again = await Ledger.open(path, limits, t0 + 60_000);
    assertEquals(again.today(t0 + 60_000), { day: utcDay(t0), setups: 1, starters: 1, stroops: "15100200", signed: ["a1", "s1"] });
    await again.commit({ kind: "setup_trustline", stepHash: "t2", fee: 1000n, reserves: 0n }, t0);
    const setups = await assertRejects(() => again.commit({ kind: "activate", stepHash: "a2", fee: 1n, reserves: 0n }, t0), Refusal);
    assertEquals((setups as Refusal).code, "daily_setups");
    // A new UTC day starts from nothing.
    const tomorrow = t0 + 24 * 3600_000;
    await again.commit({ kind: "starter", stepHash: "s2", fee: 200n, reserves: 0n }, tomorrow);
    assertEquals(again.today(tomorrow).starters, 1);
    assertEquals((await Ledger.open(path, limits, tomorrow)).today(tomorrow).signed, ["s2"]);
    // Concurrent commits are counted one at a time.
    const fresh = await Ledger.open(`${dir}/other.json`, { setupsPerDay: 1, startersPerDay: 9, dailyStroops: 10n ** 12n }, t0);
    const results = await Promise.allSettled(["x1", "x2", "x3"].map((h) => fresh.commit({ kind: "activate", stepHash: h, fee: 1n, reserves: 0n }, t0)));
    assertEquals(results.filter((r) => r.status === "fulfilled").length, 1);
    await Deno.writeTextFile(`${dir}/broken.json`, JSON.stringify({ day: "x" }));
    await assertRejects(() => Ledger.open(`${dir}/broken.json`, limits, t0), Error, "isn't a day's count");
  } finally {
    await Deno.remove(dir, { recursive: true });
  }
});

// --- The API's records -----------------------------------------------------------------------------------------------

Deno.test("a request is signed only when the API's records hold it", async () => {
  const q: RecordQuery = {
    kind: "setup_trustline",
    user: USER.publicKey(),
    planId: PLAN,
    stepId: "step-1",
    stepHash: "ab".repeat(16),
    sponsorship: SPONSORSHIP,
    fee: 1000n,
  };
  const row: RecordRow = { address: USER.publicKey(), kind: "activate", status: "reserved", fee_reserved: "6000000", recent: true, planned: true };
  assertEquals(recordProblem(q, row), null);
  assertEquals(recordProblem({ ...q, kind: "starter" }, { ...row, kind: "starter" }), null);
  const problems: [string, RecordRow | undefined][] = [
    ["no such sponsorship", undefined],
    ["the sponsorship is another account's", { ...row, address: STRANGER.publicKey() }],
    ["the sponsorship is of another kind", { ...row, kind: "starter" }],
    ["the sponsorship is confirmed", { ...row, status: "confirmed" }],
    ["the sponsorship is too old", { ...row, recent: false }],
    ["the sponsorship reserved less than the fee", { ...row, fee_reserved: "999" }],
    ["no plan step holds this transaction", { ...row, planned: false }],
  ];
  for (const [want, r] of problems) assertEquals(recordProblem(q, r), want);
  await checkRecords(() => Promise.resolve(null), q);
  const missing = await assertRejects(() => checkRecords(() => Promise.resolve("no such sponsorship"), q), Refusal);
  assertEquals([(missing as Refusal).code, (missing as Refusal).status], ["not_recorded", 403]);
  const down = await assertRejects(() => checkRecords(() => Promise.reject(new Error("connection refused")), q), Refusal);
  assertEquals([(down as Refusal).code, (down as Refusal).status], ["records_unavailable", 503]);
});

// --- HTTP ------------------------------------------------------------------------------------------------------------

Deno.test("a request's token signature and moment are checked", async () => {
  const t = nowS();
  const sig = await requestSignature(SIGNER_TOKEN, t, "{}");
  assertEquals(sig.length, 64);
  assert(await requestIsSigned(SIGNER_TOKEN, String(t), sig, "{}", t));
  assert(await requestIsSigned(SIGNER_TOKEN, String(t), sig, "{}", t + 60));
  assert(!(await requestIsSigned(SIGNER_TOKEN, String(t), sig, "{}", t + 61)));
  assert(!(await requestIsSigned(SIGNER_TOKEN, String(t), sig, "{ }", t)));
  assert(!(await requestIsSigned("another-token-another-token-another", String(t), sig, "{}", t)));
  assert(!(await requestIsSigned(SIGNER_TOKEN, null, sig, "{}", t)));
  assert(!(await requestIsSigned(SIGNER_TOKEN, String(t), sig.toUpperCase(), "{}", t)));
});

Deno.test("the service answers a signed, recorded request within today's limits, and refuses the rest", async () => {
  const dir = await Deno.makeTempDir();
  try {
    const cfg = config({ SIGNER_SETUPS_PER_DAY: "1" });
    const ledger = await Ledger.open(`${dir}/state.json`, cfg);
    const asked: RecordQuery[] = [];
    let recorded = true;
    const logs: string[] = [];
    const handle = createHandler({
      cfg,
      ledger,
      records: (q) => {
        asked.push(q);
        return Promise.resolve(recorded ? null : "no such sponsorship");
      },
      log: (l) => logs.push(l),
    });
    const post = async (body: string, opts: { token?: string; at?: number } = {}) => {
      const t = opts.at ?? nowS();
      return await handle(
        new Request(`http://signer.test${SIGN_PATH}`, {
          method: "POST",
          headers: { [TIMESTAMP_HEADER]: String(t), [SIGNATURE_HEADER]: await requestSignature(opts.token ?? SIGNER_TOKEN, t, body) },
          body,
        }),
      );
    };

    const health = await handle(new Request("http://signer.test/v1/health"));
    assertEquals(await health.json(), { ok: true, network: "testnet", sponsor: HOT.publicKey() });
    assertEquals((await handle(new Request(`http://signer.test${SIGN_PATH}`))).status, 405);
    assertEquals((await handle(new Request("http://signer.test/v1/other", { method: "POST" }))).status, 404);

    const tx = userTx(trustlineOps);
    const body = JSON.stringify(request("setup_trustline", tx));
    assertEquals((await post(body, { token: "another-token-another-token-another" })).status, 401);
    assertEquals((await post(body, { at: nowS() - 120 })).status, 401);

    recorded = false;
    const unrecorded = await post(body);
    assertEquals([unrecorded.status, await unrecorded.json()], [403, { error: "not_recorded", message: "Refused." }]);
    assertEquals(ledger.today().setups, 0, "a refused request isn't counted");

    recorded = true;
    const ok = await post(body);
    assertEquals(ok.status, 200);
    assertEquals(ok.headers.get("cache-control"), "no-store");
    const { envelope } = await ok.json();
    const fb = TransactionBuilder.fromXDR(envelope, cfg.passphrase) as FeeBumpTransaction;
    assertEquals(fb.innerTransaction.hash().toString("hex"), tx.hash().toString("hex"));
    assertEquals(asked.at(-1), {
      kind: "setup_trustline",
      user: USER.publicKey(),
      planId: PLAN,
      stepId: "step-1",
      stepHash: tx.hash().toString("hex"),
      sponsorship: SPONSORSHIP,
      fee: 400n,
    });
    // The API retrying the same transaction gets it signed again, counted once.
    assertEquals((await post(body)).status, 200);
    assertEquals(ledger.today().setups, 1);
    // A second setup today goes over the limit.
    const over = await post(JSON.stringify(request("activate", setupTx())));
    assertEquals([over.status, (await over.json()).error], [429, "daily_setups"]);
    const wrong = await post(JSON.stringify(request("starter", userTx((b) => b.addOperation(Operation.payment({ destination: STRANGER.publicKey(), asset: Asset.native(), amount: "1" }))))));
    assertEquals([wrong.status, (await wrong.json()).error], [403, "not_a_starter"]);
    assertEquals((await post("x".repeat(70_000))).status, 413);
    assert(logs.every((l) => !l.includes(HOT.secret()) && !l.includes(SIGNER_TOKEN)), "a log line held a secret");
  } finally {
    await Deno.remove(dir, { recursive: true });
  }
});
