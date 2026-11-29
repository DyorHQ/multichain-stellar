// Friendbot's test XLM is one claim per Stellar address, ever (docs/DESIGN-stellar-parity.md §1.1 decision 7, §4.1,
// §6.4): the truth table. A new account's activation by Friendbot is its claim, logged as a faucet row; a second
// activate call funds nothing; an account that existed before claims once through POST /v1/account/faucet, then 429
// faucet_used; two claims at once claim once; a merge the network refused leaves the claim to make. A Friendbot round,
// which holds the address's lock, ends within FRIENDBOT_ROUND_MS (about half of lite_api's 60 s statement_timeout,
// which a second tap's wait on that lock would otherwise run into): Friendbot's request and Horizon's reads carry a
// time limit, the RPC's account reads and the account checks stop at the round's end, and a round cut off, or Friendbot
// unreachable, answers 504 friendbot_slow or 502 friendbot_failed, never a 500, with nothing claimed. GET /v1/account
// answers firstFunding.faucet {amount, claimed} to the owner, and claimed null in the public view. Friendbot, Horizon,
// RPC and the database are stand-ins that keep their own ledger.
import { Keypair, StrKey, Transaction, TransactionBuilder, xdr } from "@stellar/stellar-sdk";
import { assert, assertEquals } from "jsr:@std/assert@1";
import { fakeSql, setTestEnv } from "../fixtures/routes/harness.ts";

setTestEnv();
// A testnet stack that activates through Friendbot, as testnet did by default before DyorHQ sponsored every account's
// setup (docs/DESIGN-stellar-native.md §2.3): Friendbot's activation is then the address's one claim.
Deno.env.set("LITE_ACTIVATION", "friendbot");
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { signJwt } = await import("../../supabase/functions/_shared/auth.ts");
const { handle } = await import("../../supabase/functions/lite/index.ts");
const { TESTNET } = await import("../../supabase/functions/_shared/networks.ts");
const { FRIENDBOT_ROUND_MS, friendbotFund, testnetFaucet } = await import("../../supabase/functions/_shared/account.ts");
const { ApiError } = await import("../../supabase/functions/_shared/http.ts");

const PASS = TESTNET.passphrase;
const GRANT = 100_000_000_000n; // Friendbot's 10,000 XLM, in stroops
const FRIENDBOT_HASH = "f0".repeat(32);
const CREATION_HASH = "c1".repeat(32);

// ------------------------------------------------------------------------------------------------ the world

/** The ledger: each account's XLM, in stroops. */
const ledger = new Map<string, bigint>();
/** Whom Friendbot was asked to fund, in order. */
let friendbotAsked: string[] = [];
/** How Friendbot answers a funding: Horizon's whole transaction record, its hash alone, or text that isn't either. */
let friendbotAnswers: "record" | "hash" | "text" = "record";
/** Friendbot down: it answers every funding with a 502 and funds nothing. */
let friendbotDown = false;
/** Friendbot unreachable: "hangs" never answers (until the request's own time limit cuts it off), "timeout" fails as
 *  a request cut off by its time limit does, "network" as one that never connected. */
let friendbotFails: "hangs" | "timeout" | "network" | null = null;
/** Horizon never answers a read of a transaction (until the request's own time limit cuts it off). */
let horizonHangs = false;
/** Whether each request to Friendbot and to Horizon's transactions carried a time limit (an AbortSignal). */
let limited: { host: string; signal: boolean }[] = [];
/** Which reads of an account on RPC never answer, by the account and how many times RPC has been asked for it (this
 *  read included): such a read waits until the test ends it (endHangs). */
let rpcAccountHangs: ((address: string, nth: number) => boolean) | null = null;
/** RPC doesn't list an account Friendbot funded: the ledger it reads is behind. */
let rpcLags = false;
/** How many times RPC was asked for each account. */
const accountReads = new Map<string, number>();
/** The reads left waiting, each ended by endHangs: a read nothing ended answers "no such account" after 5 s, so a
 *  round that doesn't stop at its limit still ends, late. */
const hanging: { timer: ReturnType<typeof setTimeout> | undefined; answer: () => void }[] = [];
function endHangs() {
  for (const h of hanging.splice(0)) {
    clearTimeout(h.timer);
    h.answer();
  }
}
/** How many more times Horizon answers an account's transactions without them: it lists a ledger's transactions a
 *  few seconds after RPC shows what they did. */
let horizonLag = 0;
/** What RPC answers a sendTransaction with. */
let sendAnswer: "PENDING" | "ERROR" = "PENDING";
const sent: Transaction[] = [];

interface LogRow {
  hash: string;
  address: string;
  kind: string;
  intent: Record<string, unknown>;
  status: string;
  ledger: number | null;
  max_fee: string;
  fee_charged: string | null;
  fee_payer: string;
  section: string;
}
let txLog: LogRow[] = [];

function reset() {
  ledger.clear();
  friendbotAsked = [];
  friendbotAnswers = "record";
  friendbotDown = false;
  friendbotFails = null;
  horizonHangs = false;
  limited = [];
  endHangs();
  rpcAccountHangs = null;
  rpcLags = false;
  accountReads.clear();
  horizonLag = 0;
  sendAnswer = "PENDING";
  sent.length = 0;
  txLog = [];
}

const horizonAccount = (address: string) => ({
  id: address,
  account_id: address,
  sequence: "22096910953218050",
  subentry_count: 0,
  num_sponsoring: 0,
  num_sponsored: 0,
  signers: [],
  balances: [{ balance: (Number(ledger.get(address)!) / 1e7).toFixed(7), buying_liabilities: "0.0000000", selling_liabilities: "0.0000000", asset_type: "native" }],
});

/** Horizon's record of a transaction, as Friendbot answers it and Horizon lists an account's. */
const txRecord = (hash: string) => ({ id: hash, hash, successful: true, ledger: 5_400_000, max_fee: "100000", fee_charged: "100", envelope_xdr: "AAAA" });

/** The accounts a getLedgerEntries call asks for. */
const accountsAsked = (keys: string[]) =>
  keys.flatMap((k) => {
    const key = xdr.LedgerKey.fromXDR(k, "base64");
    return key.switch().name === "account" ? [StrKey.encodeEd25519PublicKey(key.account().accountId().ed25519())] : [];
  });

function accountEntries(keys: string[]) {
  const entries = keys.flatMap((k) => {
    const key = xdr.LedgerKey.fromXDR(k, "base64");
    if (key.switch().name !== "account") return [];
    const address = StrKey.encodeEd25519PublicKey(key.account().accountId().ed25519());
    const balance = rpcLags ? undefined : ledger.get(address);
    if (balance === undefined) return [];
    const val = xdr.LedgerEntryData.account(new xdr.AccountEntry({
      accountId: key.account().accountId(),
      balance: xdr.Int64.fromString(balance.toString()),
      seqNum: xdr.Int64.fromString("22096910953218050"),
      numSubEntries: 0,
      inflationDest: null,
      flags: 0,
      homeDomain: "",
      thresholds: Buffer.from([1, 0, 0, 0]),
      signers: [],
      ext: new xdr.AccountEntryExt(0),
    }));
    return [{ key: k, xdr: val.toXDR("base64"), lastModifiedLedgerSeq: 1 }];
  });
  return { entries, latestLedger: 5_400_000 };
}

function rpc(method: string, params: any) {
  switch (method) {
    case "getLedgerEntries":
      return accountEntries(params.keys);
    case "getFeeStats":
      return { sorobanInclusionFee: { p90: "150" }, inclusionFee: { p90: "100" }, latestLedger: 5_400_000 };
    case "sendTransaction": {
      const tx = TransactionBuilder.fromXDR(params.transaction, PASS) as Transaction;
      sent.push(tx);
      const hash = tx.hash().toString("hex");
      if (sendAnswer === "ERROR") {
        const result = new xdr.TransactionResult({ feeCharged: xdr.Int64.fromString("100"), result: xdr.TransactionResultResult.txBadSeq(), ext: new xdr.TransactionResultExt(0) });
        return { status: "ERROR", hash, errorResultXdr: result.toXDR("base64"), latestLedger: 5_400_000, latestLedgerCloseTime: "0" };
      }
      // The merge: the temporary account's XLM goes to its destination, and the temporary account is gone.
      const op = tx.operations[0] as any;
      if (op.type === "accountMerge") {
        ledger.set(op.destination, ledger.get(op.destination)! + ledger.get(tx.source)!);
        ledger.delete(tx.source);
      }
      return { status: "PENDING", hash, latestLedger: 5_400_000, latestLedgerCloseTime: "0" };
    }
    case "getTransaction": {
      const result = new xdr.TransactionResult({ feeCharged: xdr.Int64.fromString("100"), result: xdr.TransactionResultResult.txSuccess([]), ext: new xdr.TransactionResultExt(0) });
      const meta = new xdr.TransactionMeta(3, new xdr.TransactionMetaV3({ ext: new xdr.ExtensionPoint(0), txChangesBefore: [], operations: [], txChangesAfter: [], sorobanMeta: null }));
      return {
        status: "SUCCESS", latestLedger: 5_400_001, latestLedgerCloseTime: "0", oldestLedger: 1, oldestLedgerCloseTime: "0", ledger: 5_400_001, createdAt: "0",
        applicationOrder: 1, feeBump: false, envelopeXdr: sent.at(-1)!.toEnvelope().toXDR("base64"), resultXdr: result.toXDR("base64"), resultMetaXdr: meta.toXDR("base64"),
      };
    }
  }
  throw new Error(`unexpected RPC ${method}`);
}

/** A request that never answers: it fails only when its AbortSignal fires, with the signal's reason, as fetch does. */
function hang(signal: AbortSignal | null | undefined): Promise<Response> {
  return new Promise((_, reject) => signal?.addEventListener("abort", () => reject(signal.reason)));
}

globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
  const req = input instanceof Request ? input : new Request(String(input), init);
  const url = new URL(req.url);
  if (url.host === "friendbot.stellar.org" || (url.host === "horizon-testnet.stellar.org" && url.pathname.includes("transactions"))) {
    limited.push({ host: url.host, signal: init?.signal instanceof AbortSignal });
  }
  if (url.host === "friendbot.stellar.org") {
    const address = url.searchParams.get("addr")!;
    friendbotAsked.push(address);
    if (friendbotFails === "hangs") return await hang(init?.signal);
    if (friendbotFails === "timeout") throw new DOMException("Signal timed out.", "TimeoutError");
    if (friendbotFails === "network") throw new TypeError("error sending request: connection refused");
    if (friendbotDown) return new Response("Bad Gateway", { status: 502 });
    if (ledger.has(address)) return Response.json({ detail: "createAccountAlreadyExist" }, { status: 400 });
    ledger.set(address, GRANT);
    if (friendbotAnswers === "record") return Response.json(txRecord(FRIENDBOT_HASH));
    return friendbotAnswers === "hash" ? Response.json({ hash: FRIENDBOT_HASH, successful: true }) : new Response("funded");
  }
  if (url.host === "horizon-testnet.stellar.org") {
    const [, root, address, sub] = url.pathname.split("/");
    if (horizonHangs && (root === "transactions" || sub === "transactions")) return await hang(init?.signal);
    if (root === "accounts" && sub === "transactions") {
      const listed = ledger.has(address) && horizonLag-- <= 0;
      return Response.json({ _embedded: { records: listed ? [txRecord(CREATION_HASH)] : [] }, _links: {} });
    }
    if (root === "transactions") return Response.json(txRecord(address));
    if (root === "accounts") {
      return ledger.has(address) ? Response.json(horizonAccount(address)) : Response.json({ title: "Resource Missing", status: 404 }, { status: 404 });
    }
    if (root === "ledgers") return Response.json({ _embedded: { records: [{ base_reserve_in_stroops: 5_000_000, base_fee_in_stroops: 100 }] }, _links: {} });
  }
  if (url.host === "soroban-testnet.stellar.org") {
    const body = await req.json();
    if (body.method === "getLedgerEntries") {
      const asked = accountsAsked(body.params.keys);
      for (const a of asked) accountReads.set(a, (accountReads.get(a) ?? 0) + 1);
      if (asked.some((a) => rpcAccountHangs?.(a, accountReads.get(a)!))) {
        const none = () => Response.json({ jsonrpc: "2.0", id: body.id, result: { entries: [], latestLedger: 5_400_000 } });
        return await new Promise<Response>((resolve) => {
          const h: (typeof hanging)[number] = { timer: undefined, answer: () => resolve(none()) };
          h.timer = setTimeout(() => {
            hanging.splice(hanging.indexOf(h), 1);
            h.answer();
          }, 5_000);
          hanging.push(h);
        });
      }
    }
    return Response.json({ jsonrpc: "2.0", id: body.id, result: rpc(body.method, body.params) });
  }
  return new Response("offline", { status: 503 });
}) as typeof fetch;

const claimRows = (address: string) => txLog.filter((r) => r.address === address && r.kind === "faucet" && r.status !== "failed");

/** The database: the tester list, tx_log's faucet rows, and the plans a trust step makes. A transaction holds its lock
 *  until it ends, as Postgres' advisory lock does: transactions run one after another. */
const sql = fakeSql((q, ps) => {
  if (q === "select 1 from lite.testers where address = ? and revoked_at is null") return [{ "?column?": 1 }];
  if (q === "select 1 from lite.tx_log where address = ? and kind = 'faucet' and status <> 'failed' limit 1") return claimRows(String(ps[0])).slice(0, 1).map(() => ({ "?column?": 1 }));
  if (q === "select pg_advisory_xact_lock(hashtextextended(?, 0))") {
    assert(/^lite\.faucet:G[A-Z2-7]{55}$/.test(String(ps[0])), String(ps[0]));
    return [{}];
  }
  if (q.startsWith("insert into lite.tx_log (hash, inner_hash, address, kind, intent, status, ledger, max_fee, fee_charged, fee_payer, section)")) {
    const [hash, inner, address, intent, status, ledgerSeq, maxFee, feeCharged] = ps as [string, string, string, Record<string, unknown>, string, number | null, string, string | null];
    assertEquals(inner, hash);
    assert(q.endsWith("on conflict do nothing"), q);
    if (!txLog.some((r) => r.hash === hash)) {
      txLog.push({ hash, address, kind: "faucet", intent, status, ledger: ledgerSeq, max_fee: maxFee, fee_charged: feeCharged, fee_payer: "external", section: "account" });
    }
    return [];
  }
  if (q === "update lite.tx_log set status = 'failed', updated_at = now() where hash = ?") {
    for (const r of txLog) if (r.hash === ps[0]) r.status = "failed";
    return [];
  }
  if (q.startsWith("update lite.tx_log set status = ?, ledger = ?, fee_charged = ?, updated_at = now() where hash = ?")) {
    for (const r of txLog) if (r.hash === ps[3]) Object.assign(r, { status: ps[0], ledger: ps[1], fee_charged: ps[2] });
    return [];
  }
  if (q.startsWith("select l.token, l.symbol, l.name, l.look_alike, coalesce(tb.balance, 0) as indexed from lite.launches l")) return [];
  if (q.startsWith("select step_kind, percentile_disc(0.9)")) return [];
  if (q.startsWith("insert into lite.plans")) return [{ id: crypto.randomUUID(), expires_at: new Date(Date.now() + 1_800_000) }];
  throw new Error(`unexpected query: ${q}`);
});
let held: Promise<unknown> = Promise.resolve();
(sql as any).begin = (fn: (tx: unknown) => unknown) => {
  const run = held.then(() => fn(sql));
  held = run.catch(() => {});
  return run;
};
replaceSql(sql);

const tokenFor = (address: string) => signJwt({ sub: address, net: "testnet", aud: "dyorhq-lite", iss: "dyorhq-lite", exp: 4_102_444_800, iat: 1_760_400_000 });

async function ask(method: string, path: string, token: string | null) {
  const res = await handle(new Request(`http://127.0.0.1/functions/v1/lite/v1${path}`, {
    method,
    headers: { ...(token ? { authorization: `Bearer ${token}` } : {}), "x-forwarded-for": "198.51.100.41" },
    body: method === "POST" ? "{}" : undefined,
  }));
  const text = await res.text();
  return { status: res.status, body: JSON.parse(text) };
}

const faucetOf = async (address: string) => (await ask("GET", "/account", await tokenFor(address))).body.firstFunding.faucet;

// ------------------------------------------------------------------------------------------------ the truth table

Deno.test("a new account: Friendbot's activation is its claim, logged as its faucet row; the faucet then refuses it", async () => {
  reset();
  const me = Keypair.random().publicKey();
  const token = await tokenFor(me);
  assertEquals(await faucetOf(me), { amount: "10000", claimed: false }, "nothing claimed before the account exists");

  const act = await ask("POST", "/account/activate", token);
  assertEquals([act.status, act.body.kind], [200, "trust"], "after Friendbot, USDC is a trust plan the user pays for");
  assertEquals(friendbotAsked, [me]);
  assertEquals(ledger.get(me), GRANT);
  assertEquals(txLog, [{
    hash: FRIENDBOT_HASH,
    address: me,
    kind: "faucet",
    intent: { kind: "faucet", summary: "Funded with Friendbot", spend: {}, display: { amount: "10000" } },
    status: "success",
    ledger: 5_400_000,
    max_fee: "100000",
    fee_charged: "100",
    fee_payer: "external",
    section: "account",
  }]);
  assertEquals(await faucetOf(me), { amount: "10000", claimed: true });

  const again = await ask("POST", "/account/faucet", token);
  assertEquals([again.status, again.body.error], [429, { code: "faucet_used", message: "You already claimed your test XLM.", detail: null }]);
  assertEquals([friendbotAsked.length, sent.length, ledger.get(me)], [1, 0, GRANT], "nothing asked of Friendbot, nothing sent");
});

Deno.test("a second activate call: the account exists, so Friendbot funds nothing more and the claim stays one", async () => {
  reset();
  const me = Keypair.random().publicKey();
  const token = await tokenFor(me);
  await ask("POST", "/account/activate", token);
  const second = await ask("POST", "/account/activate", token);
  assertEquals([second.status, second.body.kind], [200, "trust"]);
  assertEquals([friendbotAsked, txLog.length, ledger.get(me)], [[me], 1, GRANT]);
  assertEquals((await ask("POST", "/account/faucet", token)).body.error.code, "faucet_used");
});

Deno.test("Friendbot's answer with the hash alone: Horizon's record of that transaction gives its ledger and fees", async () => {
  reset();
  friendbotAnswers = "hash";
  const me = Keypair.random().publicKey();
  await ask("POST", "/account/activate", await tokenFor(me));
  assertEquals(txLog.map((r) => [r.hash, r.status, r.ledger, r.max_fee, r.fee_charged]), [[FRIENDBOT_HASH, "success", 5_400_000, "100000", "100"]]);
});

Deno.test("Friendbot's answer without its transaction: the account's first transaction on Horizon is the claim", async () => {
  reset();
  friendbotAnswers = "text";
  const me = Keypair.random().publicKey();
  await ask("POST", "/account/activate", await tokenFor(me));
  assertEquals(txLog.map((r) => [r.hash, r.address, r.status, r.fee_payer]), [[CREATION_HASH, me, "success", "external"]]);
  assertEquals(await faucetOf(me), { amount: "10000", claimed: true });
});

Deno.test("Horizon listing Friendbot's transaction late: it is asked again, and the claim is still logged", async () => {
  reset();
  friendbotAnswers = "text";
  horizonLag = 2;
  const me = Keypair.random().publicKey();
  const act = await ask("POST", "/account/activate", await tokenFor(me));
  assertEquals([act.status, act.body.kind], [200, "trust"]);
  assertEquals(txLog.map((r) => [r.hash, r.address, r.status]), [[CREATION_HASH, me, "success"]]);
  assertEquals(await faucetOf(me), { amount: "10000", claimed: true });
});

Deno.test("a funding nothing names: the activation is refused (504 friendbot_slow), never answered as if nothing was funded", async () => {
  reset();
  friendbotAnswers = "text";
  horizonLag = Infinity;
  const me = Keypair.random().publicKey();
  const act = await ask("POST", "/account/activate", await tokenFor(me));
  assertEquals([act.status, act.body.error.code], [504, "friendbot_slow"]);
  assertEquals([friendbotAsked, ledger.get(me)], [[me], GRANT]);
});

Deno.test("an account that existed and never claimed: the faucet once (Friendbot's, merged in), then faucet_used", async () => {
  reset();
  const me = Keypair.random().publicKey();
  ledger.set(me, 50_000_000n);
  const token = await tokenFor(me);
  assertEquals(await faucetOf(me), { amount: "10000", claimed: false });

  const claim = await ask("POST", "/account/faucet", token);
  assertEquals(claim.status, 200);
  // Friendbot funded a temporary account, which merged into the user's and paid the fee.
  assertEquals(friendbotAsked.length, 1);
  assert(friendbotAsked[0] !== me);
  assertEquals(sent.length, 1);
  const op = sent[0].operations[0] as any;
  assertEquals([sent[0].source, op.type, op.destination, sent[0].fee], [friendbotAsked[0], "accountMerge", me, "1000"]);
  assertEquals(claim.body, { hash: sent[0].hash().toString("hex") });
  assertEquals(ledger.get(me), 50_000_000n + GRANT);
  assertEquals(txLog.map((r) => [r.hash, r.address, r.kind, r.status, r.ledger, r.max_fee, r.fee_charged, r.fee_payer, r.intent.summary]), [
    [claim.body.hash, me, "faucet", "success", 5_400_001, "1000", "100", "external", "Funded with Friendbot"],
  ]);
  assertEquals(await faucetOf(me), { amount: "10000", claimed: true });

  const again = await ask("POST", "/account/faucet", token);
  assertEquals([again.status, again.body.error.code], [429, "faucet_used"]);
  // Activation finds the account and funds nothing.
  await ask("POST", "/account/activate", token);
  assertEquals([friendbotAsked.length, sent.length, txLog.length], [1, 1, 1]);
});

Deno.test("an account that existed and never claimed: its activation is USDC's trust plan alone, and its claim stays the faucet's", async () => {
  reset();
  const me = Keypair.random().publicKey();
  ledger.set(me, 1_000_000_000n); // 100 XLM, no USDC
  const token = await tokenFor(me);

  // §4.3: an account that exists gets the user-paid trust plan if it needs one; Friendbot isn't asked, nothing is
  // claimed or sent, so neither Friendbot nor a merge can stand in the setup's way.
  const act = await ask("POST", "/account/activate", token);
  assertEquals([act.status, act.body.kind], [200, "trust"]);
  assertEquals([friendbotAsked.length, sent.length, claimRows(me).length], [0, 0, 0]);
  assertEquals(ledger.get(me), 1_000_000_000n);
  assertEquals(await faucetOf(me), { amount: "10000", claimed: false });

  // Decision 7: its one claim is POST /v1/account/faucet's.
  assertEquals((await ask("POST", "/account/faucet", token)).status, 200);
  assertEquals(await faucetOf(me), { amount: "10000", claimed: true });
});

Deno.test("an account that existed and holds XLM: a claim Friendbot or the network refused never stands in its activation's way", async () => {
  reset();
  const me = Keypair.random().publicKey();
  ledger.set(me, 1_000_000_000n); // 100 XLM, no USDC
  const token = await tokenFor(me);

  // Friendbot down: the setup's claim fails, and the activation that follows it is USDC's trust plan all the same.
  friendbotDown = true;
  const down = await ask("POST", "/account/faucet", token);
  assertEquals([down.status, down.body.error.code], [502, "friendbot_failed"]);
  const afterDown = await ask("POST", "/account/activate", token);
  assertEquals([afterDown.status, afterDown.body.kind], [200, "trust"]);

  // The merge refused: the claim fails with nothing sent, and the activation is still the trust plan.
  friendbotDown = false;
  sendAnswer = "ERROR";
  const refused = await ask("POST", "/account/faucet", token);
  assertEquals(refused.status, 422);
  const afterRefused = await ask("POST", "/account/activate", token);
  assertEquals([afterRefused.status, afterRefused.body.kind], [200, "trust"]);

  // Neither claim went through, so the address's one claim is still open, and the account kept its own XLM.
  assertEquals([claimRows(me).length, ledger.get(me)], [0, 1_000_000_000n]);
  assertEquals(await faucetOf(me), { amount: "10000", claimed: false });
});

Deno.test("two claims at once claim once: the second finds the first's row under the lock", async () => {
  reset();
  const me = Keypair.random().publicKey();
  ledger.set(me, 50_000_000n);
  const token = await tokenFor(me);
  const answers = await Promise.all([ask("POST", "/account/faucet", token), ask("POST", "/account/faucet", token)]);
  assertEquals(answers.map((a) => a.status).sort(), [200, 429]);
  assertEquals([sent.length, claimRows(me).length, ledger.get(me)], [1, 1, 50_000_000n + GRANT]);
  assertEquals(friendbotAsked.length, 1, "the claim is checked under the lock before Friendbot funds anything");
});

Deno.test("a faucet tap racing a Friendbot activation: the activation's claim is logged under the same lock, so the tap claims nothing", async () => {
  reset();
  friendbotAnswers = "text"; // Friendbot's answer names no transaction: activate looks it up on Horizon,
  horizonLag = 3; //            which lists it a few seconds late: the claim is logged only then.
  const me = Keypair.random().publicKey();
  const token = await tokenFor(me);
  const activation = ask("POST", "/account/activate", token);
  while (!ledger.has(me)) await new Promise((r) => setTimeout(r, 20)); // Friendbot has funded the account
  const faucet = await ask("POST", "/account/faucet", token);
  const act = await activation;
  assertEquals([act.status, act.body.kind], [200, "trust"]);
  assertEquals([faucet.status, faucet.body.error?.code], [429, "faucet_used"]);
  assertEquals(ledger.get(me), GRANT, "one Friendbot grant");
  assertEquals(claimRows(me).length, 1);
  assertEquals(friendbotAsked, [me], "no temporary account funded for the tap");
});

Deno.test("a Friendbot round holds the address's lock for well under lite_api's statement_timeout: 30 s at most, half of migration 21's 60 s", async () => {
  const migration = await Deno.readTextFile(new URL("../../supabase/migrations/20261121000021_lite_api_least_privilege.sql", import.meta.url));
  const timeout = /alter role lite_api set statement_timeout = '(\d+)s';/.exec(migration);
  assert(timeout, "migration 21 sets lite_api's statement_timeout");
  assertEquals(FRIENDBOT_ROUND_MS, 30_000);
  assert(FRIENDBOT_ROUND_MS * 2 <= Number(timeout[1]) * 1000, `${FRIENDBOT_ROUND_MS} ms against ${timeout[1]} s`);
});

Deno.test("a Friendbot that never answers, or a Horizon that never lists its transaction, ends the round at its time limit: 504 friendbot_slow, and every request carried that limit", async () => {
  // Friendbot hangs: its request is cut off when the round ends.
  reset();
  friendbotFails = "hangs";
  const started = Date.now();
  const slow = await friendbotFund(Keypair.random().publicKey(), Date.now() + 150).catch((e) => e);
  assert(slow instanceof ApiError, String(slow));
  assertEquals([slow.status, slow.code], [504, "friendbot_slow"]);
  assert(Date.now() - started < 2_000, `ended after ${Date.now() - started} ms`);
  assertEquals(limited, [{ host: "friendbot.stellar.org", signal: true }]);
  // Friendbot funds the account but names no transaction, and Horizon never answers a read of it: each read is cut off
  // within the round, and the round ends at its limit rather than after six slow reads.
  reset();
  friendbotAnswers = "text";
  horizonHangs = true;
  const again = Date.now();
  const unnamed = await friendbotFund(Keypair.random().publicKey(), Date.now() + 1_500).catch((e) => e);
  assert(unnamed instanceof ApiError, String(unnamed));
  assertEquals([unnamed.status, unnamed.code], [504, "friendbot_slow"]);
  assert(Date.now() - again < 4_000, `ended after ${Date.now() - again} ms`);
  assert(limited.length >= 2 && limited.every((l) => l.signal), JSON.stringify(limited));
});

Deno.test("an RPC account read that never answers ends the round at its time limit: in friendbotFund's account checks, and in the faucet's read of its temporary account after Friendbot funded it, with nothing claimed", async () => {
  // friendbotFund's account check hangs: 504 friendbot_slow once the round ends, not when the read would have.
  reset();
  rpcAccountHangs = () => true;
  try {
    const started = Date.now();
    const slow = await friendbotFund(Keypair.random().publicKey(), Date.now() + 300).catch((e) => e);
    assert(slow instanceof ApiError, String(slow));
    assertEquals([slow.status, slow.code], [504, "friendbot_slow"]);
    assert(Date.now() - started < 1_500, `ended after ${Date.now() - started} ms`);
  } finally {
    endHangs();
  }
  // The faucet: Friendbot funds the temporary account and friendbotFund sees it, then the faucet's own read of it
  // hangs. The round ends at its limit, before anything is claimed or sent.
  reset();
  const me = Keypair.random().publicKey();
  ledger.set(me, 50_000_000n);
  rpcAccountHangs = (address, nth) => address !== me && nth >= 2;
  try {
    const started = Date.now();
    const slow = await testnetFaucet(me, 600).catch((e) => e);
    assert(slow instanceof ApiError, String(slow));
    assertEquals([slow.status, slow.code], [504, "friendbot_slow"]);
    assert(Date.now() - started < 2_000, `ended after ${Date.now() - started} ms`);
    const temp = friendbotAsked[0];
    assertEquals([friendbotAsked.length, accountReads.get(temp)], [1, 2], "funded, seen once, then read again by the faucet");
    assertEquals([claimRows(me).length, sent.length], [0, 0], "nothing claimed, nothing sent");
  } finally {
    endHangs();
  }
  // The next tap goes through.
  rpcAccountHangs = null;
  assertEquals((await ask("POST", "/account/faucet", await tokenFor(me))).status, 200);
});

Deno.test("Friendbot answers but RPC never lists the account: the account checks stop when less than a second of the round is left, not after their 20 tries", async () => {
  reset();
  rpcLags = true;
  const address = Keypair.random().publicKey();
  const started = Date.now();
  const slow = await friendbotFund(address, Date.now() + 1_500).catch((e) => e);
  assert(slow instanceof ApiError, String(slow));
  assertEquals([slow.status, slow.code], [504, "friendbot_slow"]);
  assert(Date.now() - started < 2_500, `ended after ${Date.now() - started} ms`);
  assertEquals([friendbotAsked, accountReads.get(address)], [[address], 2], "checked at once and a second later, then stopped");
});

Deno.test("Friendbot cut off by the round's time limit, or unreachable, is the route's own refusal (504 friendbot_slow, 502 friendbot_failed), never a 500, with nothing claimed", async () => {
  for (const [fails, status, code] of [["timeout", 504, "friendbot_slow"], ["network", 502, "friendbot_failed"]] as const) {
    reset();
    const me = Keypair.random().publicKey();
    ledger.set(me, 50_000_000n);
    const token = await tokenFor(me);
    friendbotFails = fails;
    const tap = await ask("POST", "/account/faucet", token);
    assertEquals([tap.status, tap.body.error.code], [status, code], `the faucet, Friendbot ${fails}`);
    const newcomer = Keypair.random().publicKey();
    const act = await ask("POST", "/account/activate", await tokenFor(newcomer));
    assertEquals([act.status, act.body.error.code], [status, code], `a Friendbot activation, Friendbot ${fails}`);
    assertEquals([claimRows(me).length, claimRows(newcomer).length, sent.length], [0, 0, 0], "nothing claimed, nothing sent");
    // Friendbot back: the claim goes through.
    friendbotFails = null;
    assertEquals((await ask("POST", "/account/faucet", token)).status, 200);
  }
});

Deno.test("activation and the faucet are rate-limited per address", async () => {
  reset();
  const me = Keypair.random().publicKey();
  ledger.set(me, 50_000_000n);
  const token = await tokenFor(me);
  const taps = [];
  for (let i = 0; i < 4; i++) taps.push(await ask("POST", "/account/faucet", token));
  assertEquals(taps.map((t) => t.body.error?.code ?? t.status), [200, "faucet_used", "faucet_used", "rate_limited"]);
  const activations = [];
  for (let i = 0; i < 6; i++) activations.push((await ask("POST", "/account/activate", token)).status);
  assertEquals(activations, [200, 200, 200, 200, 200, 429]);
  assertEquals(friendbotAsked.length, 1);
});

Deno.test("a merge the network refused sent nothing: the claim is still to make, and the next one goes through", async () => {
  reset();
  const me = Keypair.random().publicKey();
  ledger.set(me, 50_000_000n);
  const token = await tokenFor(me);
  sendAnswer = "ERROR";
  const refused = await ask("POST", "/account/faucet", token);
  assert(refused.status >= 400 && refused.body.error.code !== "faucet_used", JSON.stringify(refused.body));
  assertEquals(txLog.map((r) => r.status), ["failed"]);
  assertEquals(await faucetOf(me), { amount: "10000", claimed: false });
  sendAnswer = "PENDING";
  assertEquals((await ask("POST", "/account/faucet", token)).status, 200);
  assertEquals(await faucetOf(me), { amount: "10000", claimed: true });
});

Deno.test("a viewer read: the public view says the faucet's amount and leaves its claim null", async () => {
  reset();
  const me = Keypair.random().publicKey();
  await ask("POST", "/account/activate", await tokenFor(me));
  const view = await ask("GET", `/account?address=${me}`, null);
  assertEquals([view.status, view.body.view, view.body.firstFunding.faucet], [200, "public", { amount: "10000", claimed: null }]);
});
