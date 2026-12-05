// How the API has the sponsor sign (_shared/sponsor_signer.ts): with the key here on testnet, exactly as before, or
// through the sponsor signing service (backend/sponsor-signer, run here in-process behind a fake fetch); either way,
// what comes back is checked before anything would be sent.
import { Account, Asset, FeeBumpTransaction, Keypair, Operation, Transaction, TransactionBuilder } from "@stellar/stellar-sdk";
import { assert, assertEquals, assertRejects } from "jsr:@std/assert@1";
import { setTestEnv, SIGNER_TOKEN, SPONSOR, USER } from "../fixtures/routes/harness.ts";
import { loadConfig } from "../../sponsor-signer/config.ts";
import { Ledger } from "../../sponsor-signer/ledger.ts";
import { createHandler } from "../../sponsor-signer/service.ts";

setTestEnv();
const { sponsorSign, sponsoredProblem } = await import("../../supabase/functions/_shared/sponsor_signer.ts");
const { ApiError } = await import("../../supabase/functions/_shared/http.ts");
const { TESTNET } = await import("../../supabase/functions/_shared/networks.ts");
type Sponsoring = Parameters<typeof sponsorSign>[0];

const PASS = TESTNET.passphrase;
const STRANGER = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(44) as never);
const USDC_SPEC = TESTNET.assets.find((a) => a.id === "USDC")!.classic!.split(":");
const USDC = new Asset(USDC_SPEC[0], USDC_SPEC[1]);
const SIGNER_URL = "https://sponsor-signer.test";
const PLAN = "11111111-2222-4333-8444-555555555555";
const SPONSORSHIP = "66666666-7777-4888-9999-aaaaaaaaaaaa";

function setup(): Transaction {
  const tx = new TransactionBuilder(new Account(SPONSOR.publicKey(), "900"), { fee: "25000", networkPassphrase: PASS })
    .addOperation(Operation.beginSponsoringFutureReserves({ sponsoredId: USER.publicKey(), source: SPONSOR.publicKey() }))
    .addOperation(Operation.createAccount({ destination: USER.publicKey(), startingBalance: "0", source: SPONSOR.publicKey() }))
    .addOperation(Operation.changeTrust({ asset: USDC, source: USER.publicKey() }))
    .addOperation(Operation.endSponsoringFutureReserves({ source: USER.publicKey() }))
    .setTimeout(600)
    .build();
  tx.sign(USER);
  return tx;
}

function trustline(): Transaction {
  const tx = new TransactionBuilder(new Account(USER.publicKey(), "77"), { fee: "0", networkPassphrase: PASS })
    .addOperation(Operation.beginSponsoringFutureReserves({ sponsoredId: USER.publicKey(), source: SPONSOR.publicKey() }))
    .addOperation(Operation.changeTrust({ asset: USDC }))
    .addOperation(Operation.endSponsoringFutureReserves({}))
    .setTimeout(600)
    .build();
  tx.sign(USER);
  return tx;
}

function starter(): Transaction {
  const tx = new TransactionBuilder(new Account(USER.publicKey(), "78"), { fee: "0", networkPassphrase: PASS })
    .addOperation(Operation.pathPaymentStrictSend({ sendAsset: USDC, sendAmount: "2", destination: USER.publicKey(), destAsset: Asset.native(), destMin: "1", path: [] }))
    .setTimeout(600)
    .build();
  tx.sign(USER);
  return tx;
}

function sponsoring(kind: Sponsoring["kind"], tx: Transaction, extra: Partial<Sponsoring> = {}): Sponsoring {
  const maxFee = kind === "activate" ? 100_000n : kind === "starter" ? 1_000_000n : 6_000_000n;
  return { kind, tx, bid: kind === "activate" ? 0n : 100n, maxFee, user: USER.publicKey(), planId: PLAN, stepId: "step-1", sponsorship: SPONSORSHIP, ...extra };
}

const copy = (tx: Transaction) => TransactionBuilder.fromXDR(tx.toEnvelope().toXDR("base64"), PASS) as Transaction;
const signed = (tx: Transaction | FeeBumpTransaction, kp: Keypair) => tx.signatures.some((s) => kp.verify(tx.hash(), s.signature()));

function useRemote() {
  Deno.env.delete("SPONSOR_SECRET");
  Deno.env.set("SPONSOR_SIGNER_URL", SIGNER_URL);
  Deno.env.set("SPONSOR_SIGNER_TOKEN", SIGNER_TOKEN);
  Deno.env.set("SPONSOR_PUBLIC_KEY", SPONSOR.publicKey());
}

function useLocal() {
  for (const n of ["SPONSOR_SIGNER_URL", "SPONSOR_SIGNER_TOKEN", "SPONSOR_PUBLIC_KEY"]) Deno.env.delete(n);
  Deno.env.set("SPONSOR_SECRET", SPONSOR.secret());
}

async function expectCantSign(p: Promise<unknown>, reason: string) {
  const err = await assertRejects(() => p, ApiError);
  assertEquals([err.status, err.code, err.detail], [429, "sponsor_limit", { signer: reason }]);
}

const realFetch = globalThis.fetch;

Deno.test("with the key here (testnet), the sponsor signs as it always did", async () => {
  useLocal();
  const s = setup();
  const out = await sponsorSign(sponsoring("activate", s)) as Transaction;
  assert(!(out instanceof FeeBumpTransaction));
  assert(signed(out, SPONSOR) && signed(out, USER));

  const t = trustline();
  const fb = await sponsorSign(sponsoring("setup_trustline", t)) as FeeBumpTransaction;
  assertEquals(fb.feeSource, SPONSOR.publicKey());
  assertEquals(fb.fee, "400");
  assert(signed(fb, SPONSOR) && signed(fb.innerTransaction, SPONSOR));

  const sw = await sponsorSign(sponsoring("starter", starter())) as FeeBumpTransaction;
  assertEquals(sw.fee, "200");
  assert(signed(sw, SPONSOR) && !signed(sw.innerTransaction, SPONSOR));

  const high = await assertRejects(() => sponsorSign(sponsoring("starter", starter(), { maxFee: 199n })), ApiError);
  assertEquals([high.status, high.code], [422, "fee_too_high"]);
});

Deno.test("through the signing service, each kind comes back signed and checked", async () => {
  useRemote();
  const dir = await Deno.makeTempDir();
  const vars: Record<string, string> = { SIGNER_NETWORK: "testnet", SIGNER_TOKEN, SIGNER_SECRET: SPONSOR.secret() };
  const cfg = loadConfig((n) => vars[n]);
  const handle = createHandler({ cfg, ledger: await Ledger.open(`${dir}/state.json`, cfg), records: null, log: () => {} });
  const calls: Request[] = [];
  globalThis.fetch = ((input: string | URL | Request, init?: RequestInit) => {
    const req = new Request(input, init);
    calls.push(req.clone());
    if (!req.url.startsWith(SIGNER_URL)) throw new Error(`unexpected fetch ${req.url}`);
    return handle(req);
  }) as typeof fetch;
  try {
    const s = setup();
    const out = await sponsorSign(sponsoring("activate", s)) as Transaction;
    assertEquals(out.hash().toString("hex"), s.hash().toString("hex"));
    assert(signed(out, SPONSOR));
    const first = calls[0];
    assertEquals(first.url, `${SIGNER_URL}/v1/sign`);
    assertEquals(first.method, "POST");
    const body = await first.json();
    assertEquals(body.kind, "activate");
    assertEquals(body.sponsorship, SPONSORSHIP);
    assert(!JSON.stringify(body).includes(SIGNER_TOKEN));

    const t = trustline();
    const fb = await sponsorSign(sponsoring("setup_trustline", t)) as FeeBumpTransaction;
    assertEquals(fb.innerTransaction.hash().toString("hex"), t.hash().toString("hex"));
    assert(signed(fb, SPONSOR) && signed(fb.innerTransaction, SPONSOR));

    const sw = await sponsorSign(sponsoring("starter", starter())) as FeeBumpTransaction;
    assertEquals(sw.feeSource, SPONSOR.publicKey());

    // Above the cap, the service isn't asked.
    const before = calls.length;
    const high = await assertRejects(() => sponsorSign(sponsoring("starter", starter(), { maxFee: 199n })), ApiError);
    assertEquals(high.code, "fee_too_high");
    assertEquals(calls.length, before);
  } finally {
    globalThis.fetch = realFetch;
    await Deno.remove(dir, { recursive: true });
    useLocal();
  }
});

Deno.test("when the signing service can't or won't sign, or answers anything else, nothing is sent", async () => {
  useRemote();
  const answer = (status: number, body: unknown) => {
    globalThis.fetch = (() => Promise.resolve(Response.json(body, { status }))) as typeof fetch;
  };
  try {
    globalThis.fetch = (() => Promise.reject(new TypeError("connection refused"))) as typeof fetch;
    await expectCantSign(sponsorSign(sponsoring("starter", starter())), "unreachable");

    answer(429, { error: "daily_starters", message: "Refused." });
    await expectCantSign(sponsorSign(sponsoring("starter", starter())), "daily_starters");

    answer(502, { error: "<b>no</b>" });
    await expectCantSign(sponsorSign(sponsoring("starter", starter())), "http_502");

    answer(200, { envelope: "not xdr" });
    await expectCantSign(sponsorSign(sponsoring("starter", starter())), "bad_answer");

    // A fee-bump of another transaction, signed by the sponsor.
    const other = starter();
    const elsewhere = TransactionBuilder.buildFeeBumpTransaction(SPONSOR, "100", trustline(), PASS);
    elsewhere.sign(SPONSOR);
    answer(200, { envelope: elsewhere.toEnvelope().toXDR("base64") });
    await expectCantSign(sponsorSign(sponsoring("starter", other)), "bad_answer");
  } finally {
    globalThis.fetch = realFetch;
    useLocal();
  }
});

Deno.test("what the sponsor sends is the user's very transaction, paid and signed by the sponsor within its cap", () => {
  const sp = SPONSOR.publicKey();
  // A setup.
  const s = setup();
  const good = copy(s);
  good.sign(SPONSOR);
  assertEquals(sponsoredProblem(sponsoring("activate", s), good, sp, PASS), null);
  assertEquals(sponsoredProblem(sponsoring("activate", s), copy(s), sp, PASS), "no valid signature of the sponsor's");
  const forged = copy(s);
  forged.sign(STRANGER);
  assertEquals(sponsoredProblem(sponsoring("activate", s), forged, sp, PASS), "no valid signature of the sponsor's");
  assertEquals(sponsoredProblem(sponsoring("activate", s, { maxFee: 99_999n }), good, sp, PASS), "the setup declares more than its cap");
  const another = setup();
  assertEquals(sponsoredProblem(sponsoring("activate", trustline()), good, sp, PASS), "not the setup the user signed");
  assertEquals(sponsoredProblem(sponsoring("activate", another), TransactionBuilder.buildFeeBumpTransaction(SPONSOR, "100", trustline(), PASS), sp, PASS), "a setup came back as a fee-bump");

  // A setup trustline.
  const t = trustline();
  const inner = copy(t);
  inner.sign(SPONSOR);
  const fb = TransactionBuilder.buildFeeBumpTransaction(SPONSOR, "100", inner, PASS);
  fb.sign(SPONSOR);
  assertEquals(sponsoredProblem(sponsoring("setup_trustline", t), fb, sp, PASS), null);
  assertEquals(sponsoredProblem(sponsoring("setup_trustline", t), inner, sp, PASS), "no fee-bump came back");
  assertEquals(sponsoredProblem(sponsoring("setup_trustline", t, { maxFee: 399n }), fb, sp, PASS), "the fee-bump declares more than its cap");
  const unsignedInner = TransactionBuilder.buildFeeBumpTransaction(SPONSOR, "100", copy(t), PASS);
  unsignedInner.sign(SPONSOR);
  assertEquals(sponsoredProblem(sponsoring("setup_trustline", t), unsignedInner, sp, PASS), "the trustline's sponsoring operation isn't signed by the sponsor");
  const paidByStranger = TransactionBuilder.buildFeeBumpTransaction(STRANGER, "100", inner, PASS);
  paidByStranger.sign(STRANGER);
  assertEquals(sponsoredProblem(sponsoring("setup_trustline", t), paidByStranger, sp, PASS), "the fee-bump isn't paid by the sponsor");

  // A starter swap.
  const w = starter();
  const wfb = TransactionBuilder.buildFeeBumpTransaction(SPONSOR, "100", copy(w), PASS);
  assertEquals(sponsoredProblem(sponsoring("starter", w), wfb, sp, PASS), "no valid signature of the sponsor's on the fee-bump");
  wfb.sign(SPONSOR);
  assertEquals(sponsoredProblem(sponsoring("starter", w), wfb, sp, PASS), null);
  assertEquals(sponsoredProblem(sponsoring("starter", w), wfb, sp, "Public Global Stellar Network ; September 2015"), "another network's transaction");
});
