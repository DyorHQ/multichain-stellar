// The launchpad (docs/DESIGN-stellar-parity.md §6.9, §6.11, §6.13, §12.5):
// - decoding of the launchpad's events, from events recorded on testnet on 2026-10-13 (ECAT's launch, a buy, a sell,
//   its graduation and its creator's claim): launch, trade, graduate and claim_creator;
// - what the indexer adds to a launch: listed (only on DyorHQ's own metadata, never a smoke launch, and never listed
//   again once unlisted), look_alike, metadata joined by URI (only what its creator wrote for its name and ticker, or
//   an image its creator uploaded, unless that image was rejected against its upload ticket or never stored; that
//   image is shown only once it is verified, never while its upload is still to come or Storage can't check it; the
//   row of a launch on its creator's own picture is written under the upload's lock, its ticket read again in the
//   row's transaction, so a picture given up since its check is recorded unlisted and with no image);
// - the launchpad's own refusals get their stable codes, from simulation errors recorded on testnet: a failure further
//   down (a missing account) and another contract's get none;
// - economics are read live from the contracts (a fake RPC), kept 5 minutes, served from the last read when RPC fails,
//   and never carry the admin;
// - quotes give every fee apart and what a full curve leaves of a buy;
// - curve buys and sells act for the user and bind the client's minimum, as the verifier's call rules read them; the
//   graduation is the user's to call; only a creator claims;
// - create and metadata rules: the URI, links, the image's place, and the image checked against its upload ticket (a
//   file of another type or size, or not an image, is deleted and refused before any metadata is written; one given
//   up since its check is refused by the ticket's second read, under the upload's lock, in the insert's transaction);
// - positions: average cost basis and P&L over curve trades and pool swaps.
import { Address, Keypair, nativeToScVal, SorobanDataBuilder, Transaction, TransactionBuilder, xdr } from "@stellar/stellar-sdk";
import { assert, assertEquals, assertRejects } from "jsr:@std/assert@1";
import { fakeSql, type Row, setTestEnv, USER } from "../fixtures/routes/harness.ts";
import { PNG, storageObject, type StoredObject, TICKET } from "../fixtures/storage.ts";

setTestEnv();
const STORAGE = "https://example.supabase.co";
Deno.env.set("SUPABASE_URL", STORAGE);
Deno.env.set("SUPABASE_SERVICE_ROLE_KEY", "service-role-for-unit-tests");
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { TESTNET } = await import("../../supabase/functions/_shared/networks.ts");
const { ApiError } = await import("../../supabase/functions/_shared/http.ts");
const { native, sponsorAddress } = await import("../../supabase/functions/_shared/stellar.ts");
const { verifyTransaction } = await import("../../supabase/functions/_shared/verify.ts");
const lp = await import("../../supabase/functions/_shared/launchpad.ts");
const meta = await import("../../supabase/functions/_shared/launch_metadata.ts");
const { economics, forgetEconomics, ECONOMICS_TTL_MS } = await import("../../supabase/functions/_shared/economics.ts");
const h = await import("../../supabase/functions/lite-indexer/handlers/launchpad.ts");

const PAD = TESTNET.contracts.launchpad!;
/** Another contract than the launchpad. */
const OTHER = TESTNET.contracts.soroswapRouter;
const XLM = TESTNET.assets.find((a) => a.id === "XLM")!.contract;
const USDC = TESTNET.assets.find((a) => a.id === "USDC")!.contract;
const ECAT = "CBL376OVOTNZA25S3ZFHIQKPLQ3XFV5SLQTHUWZPF25W2354QY4B4ZZD";
const CREATOR = "GDABJYDYBMINC3AFSTMUB3LN2E3TCENU6UCCQ6IJLF55V76A7DZJOXHG";
const PAIR = "CDHZ5QEC3KLKU5BF65YXQ664UXND3Z66GW3WT7Y4JPXZOIOB3MGLLFIN";
const ME = USER.publicKey();
const ADMIN = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(9) as any).publicKey();
const TREASURY = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(8) as any).publicKey();

// ------------------------------------------------------------------------------------------------ recorded events

/** ECAT on testnet (launchpad CDZD53…, 2026-10-13): topics and value as RPC's getEvents gave them. */
const RECORDED = {
  launch: {
    id: "0022221709818023936-0000000001",
    ledger: 5173895,
    ledgerClosedAt: "2026-10-13T12:04:22Z",
    txHash: "38dbf5eab57efa558e1d70654f3dea0d980c7f8f5713db44c08fc161c513372c",
    topic: ["AAAADwAAAAZsYXVuY2gAAA==", "AAAAEgAAAAFXv/nVdNuQa7LeSnRBT1w3cteyXCZ6Wy8uu21vvIY4Hg==", "AAAAEgAAAAAAAAAAwBTgeAsQ0WwFlNlA7W3RNzERtPUEKHkJWXva/8D48pc="],
    value:
      "AAAAEQAAAAEAAAAJAAAADwAAAA9jcmVhdG9yX2ZlZV9icHMAAAAAAwAAAGQAAAAPAAAABWluZGV4AAAAAAAAAwAAAAEAAAAPAAAABG5hbWUAAAAOAAAAB0UyRSBDYXQAAAAADwAAAAdwaGFudG9tAAAAAAoAAAAAAAAAAAAAAASoF8gAAAAADwAAAAVxdW90ZQAAAAAAABIAAAAB15KLcsJwPM/q9+uf9O9NUEpVqLl5/JtFDqLIQrTRzmEAAAAPAAAABnN1cHBseQAAAAAACgAAAAAAAAAAACOG8m/BAAAAAAAPAAAABnN5bWJvbAAAAAAADgAAAARFQ0FUAAAADwAAAAl0aHJlc2hvbGQAAAAAAAAKAAAAAAAAAAAAAAAKEaLGMAAAAA8AAAADdXJpAAAAAA4AAAAA",
  },
  buy: {
    id: "0022221709818023936-0000000004",
    ledger: 5173895,
    ledgerClosedAt: "2026-10-13T12:04:22Z",
    txHash: "38dbf5eab57efa558e1d70654f3dea0d980c7f8f5713db44c08fc161c513372c",
    topic: ["AAAADwAAAAV0cmFkZQAAAA==", "AAAAEgAAAAFXv/nVdNuQa7LeSnRBT1w3cteyXCZ6Wy8uu21vvIY4Hg==", "AAAAEgAAAAAAAAAAwBTgeAsQ0WwFlNlA7W3RNzERtPUEKHkJWXva/8D48pc="],
    value:
      "AAAAEQAAAAEAAAAHAAAADwAAAARmZWVzAAAACgAAAAAAAAAAAAAAAAExLQAAAAAPAAAABmlzX2J1eQAAAAAAAAAAAAEAAAAPAAAADHF1b3RlX2Ftb3VudAAAAAoAAAAAAAAAAAAAAAA7msoAAAAADwAAAA1xdW90ZV9yZXNlcnZlAAAAAAAACgAAAAAAAAAAAAAABOKBZQAAAAAPAAAACnJlYWxfcXVvdGUAAAAAAAoAAAAAAAAAAAAAAAA6aZ0AAAAADwAAAAx0b2tlbl9hbW91bnQAAAAKAAAAAAAAAAAAAajV4RoZIgAAAA8AAAANdG9rZW5fcmVzZXJ2ZQAAAAAAAAoAAAAAAAAAAAAh3hyOpube",
  },
  sell: {
    id: "0022221718407925760-0000000002",
    ledger: 5173897,
    ledgerClosedAt: "2026-10-13T12:04:32Z",
    txHash: "ede968deccf383ce138d77f5037bf76b328eec51aa56c6ea413b9cad110576e1",
    topic: ["AAAADwAAAAV0cmFkZQAAAA==", "AAAAEgAAAAFXv/nVdNuQa7LeSnRBT1w3cteyXCZ6Wy8uu21vvIY4Hg==", "AAAAEgAAAAAAAAAAwBTgeAsQ0WwFlNlA7W3RNzERtPUEKHkJWXva/8D48pc="],
    value:
      "AAAAEQAAAAEAAAAHAAAADwAAAARmZWVzAAAACgAAAAAAAAAAAAAAAAAfOD4AAAAPAAAABmlzX2J1eQAAAAAAAAAAAAAAAAAPAAAADHF1b3RlX2Ftb3VudAAAAAoAAAAAAAAAAAAAAAAF+cP4AAAADwAAAA1xdW90ZV9yZXNlcnZlAAAAAAAACgAAAAAAAAAAAAAABNxoaMoAAAAPAAAACnJlYWxfcXVvdGUAAAAAAAoAAAAAAAAAAAAAAAA0UKDKAAAADwAAAAx0b2tlbl9hbW91bnQAAAAKAAAAAAAAAAAAACp7ybXPUAAAAA8AAAANdG9rZW5fcmVzZXJ2ZQAAAAAAAAoAAAAAAAAAAAAiCJhYXLYu",
  },
  graduate: {
    id: "0022221726997884928-0000000009",
    ledger: 5173899,
    ledgerClosedAt: "2026-10-13T12:04:42Z",
    txHash: "8b2217f72525fbf3a08af31cff3ef2aaa1f3ef2d170272f569dc510125b580bc",
    topic: ["AAAADwAAAAhncmFkdWF0ZQ==", "AAAAEgAAAAFXv/nVdNuQa7LeSnRBT1w3cteyXCZ6Wy8uu21vvIY4Hg=="],
    value:
      "AAAAEQAAAAEAAAAFAAAADwAAAAZidXJuZWQAAAAAAAoAAAAAAAAAAAADjX6kx/bfAAAADwAAAAlsaXF1aWRpdHkAAAAAAAAKAAAAAAAAAAAAAAjLeOUp0QAAAA8AAAAEcGFpcgAAABIAAAABz57AgtqWqnQl93F4e9yl2j3n3jW3af8cS++XIcHbDLUAAAAPAAAACnBvb2xfcXVvdGUAAAAAAAoAAAAAAAAAAAAAAAoRosYxAAAADwAAAAtwb29sX3Rva2VucwAAAAAKAAAAAAAAAAAAB66Uf9hs4Q==",
  },
  claim: {
    id: "0022221744177741824-0000000001",
    ledger: 5173903,
    ledgerClosedAt: "2026-10-13T12:05:02Z",
    txHash: "eb1dbac56842d100f4606628b00e1c2ec98cfbc2af3caa27b3084f96d0106a4b",
    topic: ["AAAADwAAAA1jbGFpbV9jcmVhdG9yAAAA", "AAAAEgAAAAFXv/nVdNuQa7LeSnRBT1w3cteyXCZ6Wy8uu21vvIY4Hg==", "AAAAEgAAAAAAAAAAwBTgeAsQ0WwFlNlA7W3RNzERtPUEKHkJWXva/8D48pc="],
    value: "AAAAEQAAAAEAAAABAAAADwAAAAZhbW91bnQAAAAAAAoAAAAAAAAAAAAAAAAno253",
  },
};

/** A recorded event as main_events.ts hands it to the handler. */
function contractEvent(r: { id: string; ledger: number; ledgerClosedAt: string; txHash: string; topic: string[]; value: string }) {
  const topics = r.topic.map((t) => native(xdr.ScVal.fromXDR(t, "base64")));
  return { raw: { id: r.id, ledger: r.ledger, txHash: r.txHash }, kind: String(topics[0]), topics, data: native(xdr.ScVal.fromXDR(r.value, "base64")), ts: new Date(r.ledgerClosedAt) };
}

/** Simulation errors recorded on testnet, as the API keeps them (detail.raw: the first 600 characters). */
const errorLog = (code: number, data: string) =>
  `HostError: Error(Contract, #${code})\n\nEvent log (newest first):\n   0: [Diagnostic Event] contract:${PAD}, topics:[error, Error(Contract, #${code})], data:"escalating error to VM trap from failed host function call: fail_with_error"\n   1: [Diagnostic Event] contract:${PAD}, topics:[error, Error(Contract, #${code})], data:${data}\n   2: [Diagnostic Event] topics:[fn_call, ${PAD}, buy], data:[GBDWDUE33LK4FO4EPLRXQBEXN6HH2NUXW7XHTNV52OHWO`;
const RECORDED_ERRORS = {
  slippage: errorLog(10, `["failing with contract error", 10]`),
  closed: errorLog(8, `["failing with contract error", 8]`),
  nothing: errorLog(16, `["failing with contract error", 16]`),
  disabled: errorLog(2, `["failing with contract error", 2]`),
  unknown: errorLog(7, `["failing with contract error", 7]`),
  // A buy by an account that doesn't exist: the XLM contract fails (#6 there), the launchpad only passes it on.
  noAccount:
    `HostError: Error(Contract, #6)\n\nEvent log (newest first):\n   0: [Diagnostic Event] contract:${PAD}, topics:[error, Error(Contract, #6)], data:"escalating error to VM trap from failed host function call: call"\n   1: [Diagnostic Event] contract:${PAD}, topics:[error, Error(Contract, #6)], data:["contract call failed", transfer, [GBDWDUE33LK4FO4EPLRXQBEXN6HH2NUXW7XHTNV52OHWOCZBP274RAHC, ${PAD}, 10000000]]\n   2: [Failed Diagnostic Event (not emitted)`,
};

// ------------------------------------------------------------------------------------------------ a fake RPC and storage

const i128 = (n: bigint) => nativeToScVal(n, { type: "i128" });
const u32 = (n: number) => nativeToScVal(n, { type: "u32" });
const addr = (a: string) => new Address(a).toScVal();
const struct = (fields: Record<string, xdr.ScVal>) =>
  xdr.ScVal.scvMap(Object.keys(fields).sort().map((k) => new xdr.ScMapEntry({ key: xdr.ScVal.scvSymbol(k), val: fields[k] })));

type Answer = xdr.ScVal | { error: string };
/** How the fake RPC answers a contract call; every call is counted in `calls`. */
let answer: (contract: string, fn: string, args: xdr.ScVal[]) => Answer = () => ({ error: "HostError: Error(Contract, #1)" });
let calls: string[] = [];
let rpcDown = false;
/** What the fake storage was given. */
const stored: { path: string; type: string | null; body: string }[] = [];
/** What the fake storage holds for reads, by path (uploads), and the paths it was asked to delete. */
const objects = new Map<string, StoredObject>();
const deleted: string[] = [];
let storageDown = false;
/** Storage reads, but refuses every delete. */
let deleteDown = false;

function simulate(transaction: string) {
  const tx = TransactionBuilder.fromXDR(transaction, TESTNET.passphrase) as Transaction;
  const call = (tx.operations[0] as any).func.invokeContract();
  const contract = Address.fromScAddress(call.contractAddress()).toString();
  const fn = call.functionName().toString();
  calls.push(`${fn}@${contract.slice(0, 6)}`);
  const a = answer(contract, fn, call.args());
  if (!(a instanceof xdr.ScVal)) return { latestLedger: 1, error: a.error };
  return {
    latestLedger: 1,
    minResourceFee: "1000",
    transactionData: new SorobanDataBuilder().setResources(1_000_000, 1_000, 1_000).setResourceFee(1_000).build().toXDR("base64"),
    results: [{ auth: [], xdr: a.toXDR("base64") }],
    events: [],
  };
}

function accountEntry(address: string) {
  const id = Keypair.fromPublicKey(address).xdrAccountId();
  const key = xdr.LedgerKey.account(new xdr.LedgerKeyAccount({ accountId: id }));
  const val = xdr.LedgerEntryData.account(new xdr.AccountEntry({
    accountId: id,
    balance: xdr.Int64.fromString("100000000000"),
    seqNum: xdr.Int64.fromString("22096910953218050"),
    numSubEntries: 1,
    inflationDest: null,
    flags: 0,
    homeDomain: "",
    thresholds: Buffer.from([1, 0, 0, 0]),
    signers: [],
    ext: new xdr.AccountEntryExt(0),
  }));
  return { entries: [{ key: key.toXDR("base64"), xdr: val.toXDR("base64"), lastModifiedLedgerSeq: 1 }], latestLedger: 1 };
}

globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
  const req = input instanceof Request ? input : new Request(String(input), init);
  const url = new URL(req.url);
  if (url.host === "soroban-testnet.stellar.org") {
    if (rpcDown) return new Response("unavailable", { status: 503 });
    const body = await req.json();
    const result = body.method === "simulateTransaction"
      ? simulate(body.params.transaction)
      : body.method === "getLedgerEntries"
      ? accountEntry(ME)
      : null;
    return Response.json({ jsonrpc: "2.0", id: body.id, result });
  }
  if (url.origin === STORAGE && url.pathname.startsWith("/storage/v1/object/lite-media/")) {
    const path = url.pathname.slice("/storage/v1/object/lite-media/".length);
    if (storageDown) return new Response("unavailable", { status: 500 });
    if (req.method === "GET") return storageObject(objects.get(path), req.headers.get("range"));
    if (req.method === "DELETE") {
      if (deleteDown) return new Response("unavailable", { status: 500 });
      deleted.push(path);
      objects.delete(path);
      return Response.json({ message: "Successfully deleted" });
    }
    stored.push({ path, type: req.headers.get("content-type"), body: await req.text() });
    return Response.json({ Key: url.pathname });
  }
  return new Response("offline", { status: 503 });
}) as typeof fetch;

/** The database: answers by query, and remembers every write. `respond` also hears whether the statement was sent in a
 *  transaction, through the `tx` sql.begin hands its callback, or outside one; `onTransaction` hears each begin and
 *  its commit or rollback, in order with the statements. */
let respond: (q: string, p: unknown[], inTransaction: boolean) => Row[] = () => [];
let onTransaction: (step: "begin" | "commit" | "rollback") => void = () => {};
const writes: [string, unknown[]][] = [];
const answerer = (inTransaction: boolean) => (q: string, p: unknown[]) => {
  if (/^(insert|update|delete)/.test(q)) writes.push([q, p]);
  return respond(q, p, inTransaction);
};
const txDatabase = fakeSql(answerer(true));
const database = fakeSql(answerer(false));
// A transaction, as postgres.js runs one: its own `tx` for the statements inside it, then a commit, or a rollback when
// it fails.
(database as unknown as { begin: (fn: (tx: unknown) => Promise<unknown>) => Promise<unknown> }).begin = async (fn) => {
  onTransaction("begin");
  try {
    const out = await fn(txDatabase);
    onTransaction("commit");
    return out;
  } catch (err) {
    onTransaction("rollback");
    throw err;
  }
};
replaceSql(database);
/** How a test's steps name a statement sent outside a transaction. */
const outside = (tx: boolean) => (tx ? "" : " (outside a transaction)");
const LOCK = "select pg_advisory_xact_lock(hashtextextended(?, 0))";
const UPLOAD_STATUS = "select status from lite.media_uploads where path = ?";

const LAUNCH_OF_ECAT = (q: string) => (q === "select l.quote, l.symbol, l.creator from lite.launches l where l.token = ? and l.launch_index is not null" ? [{ quote: XLM, symbol: "ECAT", creator: CREATOR }] : null);

// ------------------------------------------------------------------------------------------------ decoding

Deno.test("decode: launch, from ECAT's recorded event", () => {
  assertEquals(h.decodeLaunch(contractEvent(RECORDED.launch)), {
    token: ECAT,
    creator: CREATOR,
    quote: XLM,
    name: "E2E Cat",
    symbol: "ECAT",
    uri: "",
    index: 1,
    supply: 10_000_000_000_000_000n,
    phantom: 20_000_000_000n,
    threshold: 43_245_553_200n,
    creatorFeeBps: 100,
  });
});

Deno.test("decode: trade, a buy and a sell, priced at the curve's reserves after it", () => {
  const buy = h.decodeTrade(contractEvent(RECORDED.buy));
  assertEquals(buy, {
    token: ECAT,
    trader: CREATOR,
    side: "buy",
    quoteAmount: 1_000_000_000n,
    tokenAmount: 467_111_534_795_042n,
    fees: 20_000_000n,
    quoteReserve: 20_980_000_000n,
    tokenReserve: 9_532_888_465_204_958n,
    realQuote: 980_000_000n,
    price: lp.ratio(20_980_000_000n, 9_532_888_465_204_958n),
  });
  assertEquals(buy.price, "0.000002200801999999");
  const sell = h.decodeTrade(contractEvent(RECORDED.sell));
  assertEquals([sell.side, sell.quoteAmount, sell.tokenAmount, sell.fees, sell.realQuote], ["sell", 100_254_712n, 46_711_153_479_504n, 2_046_014n, 877_699_274n]);
});

Deno.test("decode: graduate, the pool's opening reserves priced at the curve's final price; claim_creator", () => {
  const g = h.decodeGraduate(contractEvent(RECORDED.graduate));
  assertEquals(g, {
    token: ECAT,
    pair: PAIR,
    poolTokens: 2_162_277_660_257_505n,
    poolQuote: 43_245_553_201n,
    liquidity: 9_669_999_667_665n,
    burned: 1_000_000_000_095_967n,
    price: lp.ratio(43_245_553_201n, 2_162_277_660_257_505n),
  });
  // The curve's last trade left the same price: the pool opens where the curve ended.
  const last = 63_245_553_201n * 10n ** 18n / 3_162_277_660_353_472n;
  assert(lp.scaled(g.price) - last <= 10n ** 10n, `${g.price} against the curve's ${lp.decimalText(last)}`);
  assertEquals(h.decodeClaim(contractEvent(RECORDED.claim)), { token: ECAT, creator: CREATOR, amount: 665_022_071n });
});

Deno.test("recording a launch: listed on its own metadata unless the deployment made it as a smoke test, look_alike, the metadata by URI, its token watched", async () => {
  const uri = `${STORAGE}/storage/v1/object/public/lite-media/launches/${CREATOR}/aef9135a-6c53-435a-a2e4-5bb339faa0e1.json`;
  const written = { address: CREATOR, name: "E2E Cat", symbol: "ECAT", image: `${STORAGE}/storage/v1/object/public/lite-media/uploads/${CREATOR}/b4.png`, description: "A cat.", links: { website: "https://ecat.dyorhq.fun" } };
  respond = (q, p) => (q === "select address, name, symbol, image, description, links from lite.launch_metadata where uri = ?" && p[0] === uri ? [written] : []);
  const ecat = { token: ECAT, creator: CREATOR, name: "E2E Cat", symbol: "ECAT", uri };
  const smoke = { ...TESTNET, deployment: { ...TESTNET.deployment!, smoke: { launches: [ECAT] } } };
  assertEquals(await h.launchFacts(ecat, smoke), {
    listed: false,
    lookAlike: false,
    image: `${STORAGE}/storage/v1/object/public/lite-media/uploads/${CREATOR}/b4.png`,
    imageUnknown: false,
    description: "A cat.",
    links: { website: "https://ecat.dyorhq.fun", x: null, telegram: null },
    // On metadata, not on an upload of the creator's: its row is written under no upload's lock.
    upload: null,
  });
  assertEquals((await h.launchFacts(ecat, TESTNET)).listed, true);
  assertEquals((await h.launchFacts({ ...ecat, symbol: "U5DC", uri: "" }, TESTNET)).lookAlike, true);
  // Create's rule, for a launch made on the contract directly too: someone else's metadata, or the creator's for
  // another name or ticker, shows nothing.
  const none = { image: null, description: null, links: null };
  const facts = async (launch: typeof ecat) => {
    const f = await h.launchFacts(launch, TESTNET);
    return { image: f.image, description: f.description, links: f.links };
  };
  assertEquals(await facts({ ...ecat, creator: ME }), none);
  assertEquals(await facts({ ...ecat, name: "Another Cat" }), none);
  assertEquals(await facts({ ...ecat, symbol: "ECAT2" }), none);
  // An older app put the uploaded image itself in the URI: that is the image, when the creator uploaded it.
  const image = `${STORAGE}/storage/v1/object/public/lite-media/uploads/${CREATOR}/c1.jpg`;
  respond = () => [];
  const notOwn = { own: false, ...none, imageUnknown: false };
  assertEquals(await meta.metadataFor(image, ecat), { own: true, image, description: null, links: null, imageUnknown: false });
  assertEquals(await meta.metadataFor(image, { ...ecat, creator: ME }), notOwn);
  assertEquals(await meta.metadataFor(`${STORAGE}/storage/v1/object/public/lite-media/uploads/${ME}/../${CREATOR}/c1.jpg`, { ...ecat, creator: ME }), notOwn);
  assertEquals(await meta.metadataFor("https://elsewhere.example/cat.png", ecat), notOwn);
  // The picture is checked against its upload ticket: no ticket (an upload from before tickets) is the creator's own,
  // as above, and so is one that fits; one rejected, or with nothing stored before its upload URL expired, isn't.
  const picturePath = `uploads/${CREATOR}/c1.jpg`;
  const ticketed = (status: string, expired = false) => (q: string, p: unknown[]) =>
    q === TICKET && p[1] === picturePath ? [{ content_type: "image/jpeg", bytes: 1000, status, expired }] : [];
  for (const status of ["rejected", "missing"]) {
    respond = ticketed(status);
    assertEquals(await meta.metadataFor(image, ecat), notOwn, status);
  }
  respond = ticketed("verified");
  assertEquals(await meta.metadataFor(image, ecat), { own: true, image, description: null, links: null, imageUnknown: false });
  // An issued ticket with nothing stored yet: its upload URL may still store the picture, so the launch stays its
  // creator's own (an unlisting is for good; the take-up asks again), with no image until one is stored and verified.
  // Once that URL has expired, it isn't its creator's own.
  objects.delete(picturePath);
  respond = ticketed("issued");
  assertEquals(await meta.metadataFor(image, ecat), { own: true, image: null, description: null, links: null, imageUnknown: false });
  respond = ticketed("issued", true);
  assertEquals(await meta.metadataFor(image, ecat), notOwn);
  // An issued ticket whose stored file isn't a JPEG: deleted, and not the creator's own.
  const notJpeg = { type: "image/jpeg", bytes: new TextEncoder().encode("<!DOCTYPE html><p>Not a picture.</p>") };
  respond = ticketed("issued");
  objects.set(picturePath, notJpeg);
  deleted.length = 0;
  assertEquals(await meta.metadataFor(image, ecat), notOwn);
  assertEquals(deleted, [picturePath]);
  // The same when Storage refuses the delete: rejected all the same (the media job deletes it later), never "can't
  // tell", which would keep the launch listed on the file just rejected.
  objects.set(picturePath, notJpeg);
  deleteDown = true;
  try {
    assertEquals(await meta.metadataFor(image, ecat), notOwn);
  } finally {
    deleteDown = false;
  }
  objects.delete(picturePath);
  respond = () => [];

  // The handler: the row (terms from get_launch), then the token watched from the launch's ledger.
  answer = (contract, fn) => (contract === PAD && fn === "get_launch" ? struct({ fee_bps: u32(100), protocol_share_bps: u32(5000) }) : { error: "HostError: Error(Contract, #1)" });
  writes.length = 0;
  await h.launchpadEvent(contractEvent(RECORDED.launch));
  const [insert, watch] = writes;
  assert(insert[0].startsWith("insert into lite.launches"), insert[0]);
  assertEquals(insert[1].slice(0, 6), [ECAT, CREATOR, XLM, "E2E Cat", "ECAT", ""]);
  // ECAT's launch carries no metadata (its URI is empty): recorded, never listed; a row read again keeps an unlisting.
  assertEquals(insert[1].slice(15, 19), [100, 5000, false, false]);
  assert(insert[0].includes("on conflict (token) do update set listed = lite.launches.listed and excluded.listed,"), insert[0]);
  assertEquals([watch[0].startsWith("insert into lite.watch_contracts"), watch[1]], [true, [ECAT, "token", ECAT, 5173895]]);
  // Fee terms that can't be read are left for the watch job, never the event unrecorded.
  answer = () => ({ error: "HostError: Error(Contract, #1)" });
  writes.length = 0;
  await h.launchpadEvent(contractEvent(RECORDED.launch));
  assertEquals(writes[0][1].slice(15, 17), [null, null]);
});

Deno.test("listed only on DyorHQ's own metadata: a launch whose URI is another stack's, elsewhere or empty never is", async () => {
  const own = `${STORAGE}/storage/v1/object/public/lite-media/launches/${CREATOR}/aef9135a-6c53-435a-a2e4-5bb339faa0e1.json`;
  const local = `http://127.0.0.1:7550/lite/v1/local-media/lite-media/launches/${CREATOR}/0b5c2a1e-4f7d-4c1a-9e2b-6d8f3a7c5e10.json`;
  const ecat = { token: ECAT, creator: CREATOR, name: "E2E Cat", symbol: "ECAT", uri: own };
  // The metadata the API recorded: the bucket's, and a local stack's in that stack's own database.
  respond = (q, p) =>
    q === "select address, name, symbol, image, description, links from lite.launch_metadata where uri = ?" && (p[0] === own || p[0] === local)
      ? [{ address: CREATOR, name: "E2E Cat", symbol: "ECAT", image: null, description: null, links: {} }]
      : [];
  const listed = async (uri: string) => (await h.launchFacts({ ...ecat, uri }, TESTNET)).listed;
  assertEquals(await listed(own), true, "the metadata the API wrote, on this deployment's bucket");
  assertEquals(await listed(`${STORAGE}/storage/v1/object/public/lite-media/uploads/${CREATOR}/c1.jpg`), true, "an older app's image, uploaded here");
  // The test coins on the live board (2026-10-19): launched from agents' local stacks against the shared testnet
  // contracts, their metadata and picture on 127.0.0.1, or none at all (even with the metadata recorded, off the base).
  assertEquals(await listed(local), false);
  assertEquals(await listed(`http://127.0.0.1:21409/storage/v1/object/public/lite-media/launches/${CREATOR}/x.json`), false);
  assertEquals(await listed(""), false);
  assertEquals(await listed("https://elsewhere.example/storage/v1/object/public/lite-media/launches/x.json"), false);
  assertEquals(await listed(`https://example.supabase.co.evil.example/storage/v1/object/public/lite-media/launches/${CREATOR}/x.json`), false);
  // A local stack's own launches are on its own media base (its stand-in under LITE_PUBLIC_BASE): listed there.
  const dir = await Deno.makeTempDir();
  Deno.env.set("LITE_LOCAL_STORAGE_DIR", dir);
  Deno.env.set("LITE_PUBLIC_BASE", "http://127.0.0.1:7550/lite");
  try {
    assertEquals(await listed(local), true);
    assertEquals(await listed(`http://127.0.0.1:7540/lite/v1/local-media/lite-media/launches/${CREATOR}/0b5c2a1e-4f7d-4c1a-9e2b-6d8f3a7c5e10.json`), false, "another stack's");
    assertEquals(await listed(own), false, "the bucket isn't a local stack's media");
  } finally {
    Deno.env.delete("LITE_LOCAL_STORAGE_DIR");
    Deno.env.delete("LITE_PUBLIC_BASE");
    await Deno.remove(dir, { recursive: true });
  }
  // With no media base (no storage configured), nothing is DyorHQ's own.
  Deno.env.delete("SUPABASE_URL");
  try {
    assertEquals(await listed(own), false);
  } finally {
    Deno.env.set("SUPABASE_URL", STORAGE);
  }
});

Deno.test("listed only on its creator's own metadata for its name and ticker: a launch with another's DyorHQ metadata or picture never is", async () => {
  const base = `${STORAGE}/storage/v1/object/public/lite-media/`;
  const vhv = `${base}launches/${CREATOR}/aef9135a-6c53-435a-a2e4-5bb339faa0e1.json`;
  const picture = `${base}uploads/${CREATOR}/b4e32bb4-0296-4ba8-a4c8-9ebd74f07d5e.png`;
  respond = (q, p) =>
    q === "select address, name, symbol, image, description, links from lite.launch_metadata where uri = ?" && p[0] === vhv
      ? [{ address: CREATOR, name: "Gig", symbol: "VHV", image: picture, description: null, links: {} }]
      : [];
  const shown = async (launch: { creator: string; name: string; symbol: string; uri: string }) => {
    const f = await h.launchFacts({ token: ECAT, ...launch }, TESTNET);
    return { listed: f.listed, image: f.image };
  };
  assertEquals(await shown({ creator: CREATOR, name: "Gig", symbol: "VHV", uri: vhv }), { listed: true, image: picture }, "the creator's own");
  // A launch made on the shared launchpad directly, carrying a URI the board serves (GET /v1/launches): the row with no
  // picture the owner saw, were it listed.
  assertEquals(await shown({ creator: ME, name: "Not VHV", symbol: "NOTVHV", uri: vhv }), { listed: false, image: null }, "a stranger's");
  assertEquals(await shown({ creator: ME, name: "Gig", symbol: "VHV", uri: vhv }), { listed: false, image: null }, "a stranger's, same name and ticker");
  assertEquals(await shown({ creator: CREATOR, name: "Gig 2", symbol: "VHV", uri: vhv }), { listed: false, image: null }, "the creator's, another name");
  assertEquals(await shown({ creator: CREATOR, name: "Gig", symbol: "VHV2", uri: vhv }), { listed: false, image: null }, "the creator's, another ticker");
  // Someone else's uploaded picture as the URI, and a file on the bucket the API recorded no metadata for.
  assertEquals(await shown({ creator: ME, name: "Not VHV", symbol: "NOTVHV", uri: picture }), { listed: false, image: null });
  assertEquals(await shown({ creator: CREATOR, name: "Gig", symbol: "VHV", uri: `${base}launches/${CREATOR}/0b5c2a1e-4f7d-4c1a-9e2b-6d8f3a7c5e10.json` }), { listed: false, image: null });
  // The creator's own picture as the URI (an older app's launch): listed, with it.
  assertEquals(await shown({ creator: CREATOR, name: "Gig", symbol: "VHV", uri: picture }), { listed: true, image: picture });
});

Deno.test("a launch whose URI is its creator's own picture is listed with no image until that picture is verified against its ticket: none while nothing is stored yet or Storage can't check it, the picture once it fits, and never one rejected", async () => {
  const base = `${STORAGE}/storage/v1/object/public/lite-media/`;
  const [fits, page] = [`uploads/${CREATOR}/d1ce0000-0296-4ba8-a4c8-9ebd74f07d5e.png`, `uploads/${CREATOR}/d1ce0001-0296-4ba8-a4c8-9ebd74f07d5e.png`];
  // Each ticket as the database holds it, issued and not yet expired: the check's own writes move it on, as Postgres
  // would.
  const tickets = new Map<string, Row>([fits, page].map((path) => [path, { content_type: "image/png", bytes: PNG.length, status: "issued", expired: false }]));
  respond = (q, p) => {
    const ticket = tickets.get(String(p.at(-1)));
    if (ticket && q.startsWith("update lite.media_uploads set status = 'verified'")) ticket.status = "verified";
    if (ticket && q.startsWith("update lite.media_uploads set status = 'rejected'")) ticket.status = "rejected";
    return q === TICKET && ticket ? [ticket] : [];
  };
  const launchOn = (path: string) => ({ token: ECAT, creator: CREATOR, name: "Gig", symbol: "VHV", uri: `${base}${path}` });
  const shown = async (path: string) => {
    const f = await h.launchFacts(launchOn(path), TESTNET);
    return { listed: f.listed, image: f.image };
  };
  objects.delete(fits);
  objects.delete(page);
  deleted.length = 0;
  try {
    // Made on the contract directly before anything was uploaded: listed, but with no image, so a file stored there
    // later is never on the board before it is checked.
    assertEquals(await shown(fits), { listed: true, image: null }, "nothing stored yet");
    assertEquals(await meta.metadataFor(`${base}${fits}`, launchOn(fits)), { own: true, image: null, description: null, links: null, imageUnknown: false });
    // Storage can't answer: the same, and the ticket isn't marked; the answer says the picture's check is unknown, so a
    // launch already showing it keeps it (the take-up, watch.test.ts).
    storageDown = true;
    writes.length = 0;
    try {
      assertEquals(await shown(fits), { listed: true, image: null }, "Storage can't check it");
      assertEquals(await meta.metadataFor(`${base}${fits}`, launchOn(fits)), { own: true, image: null, description: null, links: null, imageUnknown: true });
      assertEquals((await h.launchFacts(launchOn(fits), TESTNET)).imageUnknown, true);
    } finally {
      storageDown = false;
    }
    assert(!writes.some(([q]) => q.startsWith("update lite.media_uploads set status")), "nothing marked without an answer");
    assertEquals(tickets.get(fits)!.status, "issued");
    // The picture lands and fits its ticket: the next check verifies it, and from then on the launch shows it. The check
    // that verifies it sets it on the listed launch made on it that shows none yet (media.ts settle), so a launch
    // recorded before the verification gets it too, whichever check that was.
    const setsImage = "update lite.launches set image_url = ?, updated_at = now() where uri = ? and creator = ? and listed and image_url is null";
    objects.set(fits, { type: "image/png", bytes: PNG });
    writes.length = 0;
    assertEquals(await shown(fits), { listed: true, image: `${base}${fits}` }, "verified");
    assertEquals(tickets.get(fits)!.status, "verified");
    assertEquals(writes.filter(([q]) => q === setsImage), [[setsImage, [`${base}${fits}`, `${base}${fits}`, CREATOR]]], "set once, as it is verified");
    writes.length = 0;
    assertEquals(await shown(fits), { listed: true, image: `${base}${fits}` }, "verified, read again");
    assertEquals(writes, [], "nothing is written for a picture already verified");
    assertEquals(deleted, []);
    // Another launch, listed while its upload was still to come, then a page stored there as a PNG: rejected, deleted,
    // taken off any launch, never set on one, and the launch is neither listed nor shown with it.
    assertEquals(await shown(page), { listed: true, image: null }, "nothing stored yet");
    objects.set(page, { type: "image/png", bytes: new TextEncoder().encode("<!DOCTYPE html><p>Not a picture.</p>") });
    writes.length = 0;
    assertEquals(await shown(page), { listed: false, image: null }, "rejected");
    assertEquals([tickets.get(page)!.status, deleted], ["rejected", [page]]);
    assert(!writes.some(([q]) => q === setsImage), "a rejected picture is never set on a launch");
    assert(writes.some(([q, p]) => q === "update lite.launches set image_url = null where image_url = ?" && p[0] === `${base}${page}`), "taken off any launch");
    assertEquals(await shown(page), { listed: false, image: null }, "rejected, read again");
  } finally {
    objects.delete(fits);
    objects.delete(page);
    respond = () => [];
  }
});

Deno.test("a launch's event read again while its picture's check can't be read keeps the picture its row shows; read again with an answer, the row takes the answer's image", async () => {
  const base = `${STORAGE}/storage/v1/object/public/lite-media/`;
  const picture = `uploads/${CREATOR}/d1ce0002-0296-4ba8-a4c8-9ebd74f07d5e.png`;
  // ECAT's launch event, as if its creator had made it on the contract directly with the picture as its URI.
  const recorded = contractEvent(RECORDED.launch);
  const event = { ...recorded, data: { ...recorded.data, uri: `${base}${picture}` } };
  const ticket = { content_type: "image/png", bytes: PNG.length, status: "issued", expired: false };
  respond = (q, p) => {
    if (q.startsWith("update lite.media_uploads set status = 'verified'") && p.at(-1) === picture) ticket.status = "verified";
    return q === TICKET && p[1] === picture ? [ticket] : [];
  };
  answer = (contract, fn) => (contract === PAD && fn === "get_launch" ? struct({ fee_bps: u32(100), protocol_share_bps: u32(5000) }) : { error: "HostError: Error(Contract, #1)" });
  const KEEP = "image_url = case when ?::boolean then lite.launches.image_url else excluded.image_url end";
  /** The image the row shows after the insert, as Postgres runs it on a row read again that showed `before`: the
   *  conflict clause keeps it when its parameter (the launch's imageUnknown, the insert's last one) is true. */
  const after = (insert: [string, unknown[]], before: string | null) => {
    assert(insert[0].includes(`look_alike = excluded.look_alike, ${KEEP}, description = excluded.description`), insert[0]);
    return insert[1].at(-1) === true ? before : insert[1][19] as string | null;
  };
  objects.set(picture, { type: "image/png", bytes: PNG });
  try {
    // Storage down: the picture's check can't be read, so the event's facts give no image and say so; the row read
    // again keeps the verified picture it shows.
    storageDown = true;
    writes.length = 0;
    try {
      await h.launchpadEvent(event);
    } finally {
      storageDown = false;
    }
    const down = writes.find(([q]) => q.startsWith("insert into lite.launches")) as [string, unknown[]];
    assertEquals([down[1][17], down[1][19], down[1].at(-1)], [true, null, true], "listed, no image read, the check unknown");
    assertEquals(after(down, `${base}${picture}`), `${base}${picture}`, "the picture it showed stays");
    // Storage back: the check verifies the picture, the facts give it, and the row takes it.
    writes.length = 0;
    await h.launchpadEvent(event);
    const up = writes.find(([q]) => q.startsWith("insert into lite.launches")) as [string, unknown[]];
    assertEquals([up[1][19], up[1].at(-1)], [`${base}${picture}`, false]);
    assertEquals(after(up, null), `${base}${picture}`);
  } finally {
    objects.delete(picture);
    respond = () => [];
  }
});

Deno.test("a launch on its creator's own picture is recorded under the upload's lock, its ticket read again in the row's transaction: a picture marked rejected since its check (given up as its owner's profile photo) is recorded unlisted and with no image", async () => {
  const base = `${STORAGE}/storage/v1/object/public/lite-media/`;
  const picture = `uploads/${CREATOR}/d1ce0003-0296-4ba8-a4c8-9ebd74f07d5e.png`;
  // ECAT's launch event, as if its creator had made it on the contract directly with the picture as its URI. The check
  // (launchFacts, before the transaction) reads the ticket verified; the read under the lock reads `status`, as if
  // deleteOwnUpload had marked it in between, finding no launch row yet.
  const recorded = contractEvent(RECORDED.launch);
  const event = { ...recorded, data: { ...recorded.data, uri: `${base}${picture}` } };
  let status = "rejected";
  const steps: string[] = [];
  respond = (q, p, tx) => {
    if (q === TICKET && p[1] === picture) return [{ content_type: "image/png", bytes: PNG.length, status: "verified", expired: false }];
    if (q === LOCK) {
      steps.push(`lock ${p[0]}${outside(tx)}`);
      return [{}];
    }
    if (q === UPLOAD_STATUS && p[0] === picture) {
      steps.push(`status ${status}${outside(tx)}`);
      return [{ status }];
    }
    if (q.startsWith("insert into lite.launches")) steps.push(`insert${outside(tx)}`);
    if (q.startsWith("insert into lite.watch_contracts")) steps.push(`watch${outside(tx)}`);
    return [];
  };
  onTransaction = (step) => steps.push(step);
  answer = (contract, fn) => (contract === PAD && fn === "get_launch" ? struct({ fee_bps: u32(100), protocol_share_bps: u32(5000) }) : { error: "HostError: Error(Contract, #1)" });
  const insertOf = () => writes.find(([q]) => q.startsWith("insert into lite.launches")) as [string, unknown[]];
  try {
    writes.length = 0;
    await h.launchpadEvent(event);
    // The lock, the read and the row, in one transaction: rejected by then, so the launch is recorded as a launch on a
    // rejected picture is (metadataFor), not listed and with no image, and a row read again keeps none either.
    assertEquals(steps, ["begin", `lock upload:${picture}`, "status rejected", "insert", "watch", "commit"]);
    const refused = insertOf();
    assertEquals([refused[1][5], refused[1][17], refused[1][19], refused[1].at(-1)], [`${base}${picture}`, false, null, false]);
    // Still verified: listed with its picture, written the same way, after the read under the lock.
    status = "verified";
    steps.length = 0;
    writes.length = 0;
    await h.launchpadEvent(event);
    assertEquals(steps, ["begin", `lock upload:${picture}`, "status verified", "insert", "watch", "commit"]);
    const shown = insertOf();
    assertEquals([shown[1][17], shown[1][19], shown[1].at(-1)], [true, `${base}${picture}`, false]);
    // A launch on no upload of its creator's (ECAT's own event: no URI) takes no lock.
    steps.length = 0;
    await h.launchpadEvent(contractEvent(RECORDED.launch));
    assertEquals(steps, ["begin", "insert", "watch", "commit"]);
  } finally {
    respond = () => [];
    onTransaction = () => {};
  }
});

Deno.test("recording a trade, a graduation and a claim: each once, by event id", async () => {
  respond = (q) => (q.startsWith("insert into lite.launch_trades") || q.startsWith("insert into lite.creator_claims") ? [{ event_id: "x" }] : []);
  writes.length = 0;
  await h.launchpadEvent(contractEvent(RECORDED.buy));
  assertEquals(writes.map(([q]) => q.split(" ").slice(0, 3).join(" ")), ["insert into lite.launch_trades", "update lite.launches set"]);
  assert(writes[1][0].includes("last_trade_at = greatest(last_trade_at, ?)"));
  // Read again: the trade is already there, the launch isn't moved twice.
  respond = () => [];
  writes.length = 0;
  await h.launchpadEvent(contractEvent(RECORDED.buy));
  assertEquals(writes.length, 1);
  // The graduation reads the pair's token_0 once, and watches the pair.
  answer = (contract, fn) => (contract === PAIR && fn === "token_0" ? addr(ECAT) : { error: "HostError: Error(Contract, #1)" });
  writes.length = 0;
  await h.launchpadEvent(contractEvent(RECORDED.graduate));
  assert(writes[0][0].startsWith("update lite.launches set graduated = true"));
  assert(writes[0][1].includes(true), "token_0 is the launch token");
  assertEquals(writes[1][1], [PAIR, "pair", ECAT, 5173899]);
  respond = (q) => (q.startsWith("insert into lite.creator_claims") ? [{ event_id: "x" }] : []);
  writes.length = 0;
  await h.launchpadEvent(contractEvent(RECORDED.claim));
  assertEquals(writes[1][1], ["665022071", ECAT]);
});

// ------------------------------------------------------------------------------------------------ refusals

Deno.test("refusals: the launchpad's own errors get their stable codes, a failure further down none", () => {
  assertEquals(lp.launchRefusal(RECORDED_ERRORS.slippage, PAD), "launch.slippage");
  assertEquals(lp.launchRefusal(RECORDED_ERRORS.closed, PAD), "launch.closed");
  assertEquals(lp.launchRefusal(RECORDED_ERRORS.nothing, PAD), "launch.nothing_to_claim");
  assertEquals(lp.launchRefusal(RECORDED_ERRORS.disabled, PAD), "launch.disabled");
  assertEquals([lp.launchRefusal(RECORDED_ERRORS.unknown, PAD), lp.launchpadError(RECORDED_ERRORS.unknown, PAD)], [null, 7]);
  assertEquals([lp.launchRefusal(RECORDED_ERRORS.noAccount, PAD), lp.launchpadError(RECORDED_ERRORS.noAccount, PAD)], [null, null]);
  // Another contract's refusal, whatever its number.
  assertEquals(lp.launchRefusal(RECORDED_ERRORS.slippage.replaceAll(PAD, OTHER), PAD), null);
});

Deno.test("refusals reach the client as simulation_failed with the contract's code (error-contract.json's shape)", async () => {
  answer = (contract, fn) => (contract === PAD && fn === "quote_buy" ? { error: RECORDED_ERRORS.closed } : { error: "HostError: Error(Contract, #1)" });
  const err = await lp.quoteTrade(ME, ECAT, "buy", 10_000_000n).catch((e) => e);
  assert(err instanceof ApiError);
  assertEquals([err.status, err.code, err.message, err.detail], [422, "simulation_failed", "This curve isn't taking trades now.", { contractCode: "launch.closed", raw: RECORDED_ERRORS.closed }]);
  // A sell quote on a curve that no longer trades is refused the same way, without asking for the quote.
  lp.forgetLaunchReads();
  answer = (contract, fn) => (contract === PAD && fn === "get_curve" ? struct({ completed: xdr.ScVal.scvBool(true), graduated: xdr.ScVal.scvBool(true), creator_fees: i128(0n) }) : { error: "x" });
  calls = [];
  const sell = await lp.quoteTrade(ME, ECAT, "sell", 10_000_000n).catch((e) => e);
  assertEquals([sell.code, sell.detail.contractCode, calls], ["simulation_failed", "launch.closed", [`get_curve@${PAD.slice(0, 6)}`]]);
  // Anything else keeps the simulation's own message.
  answer = () => ({ error: RECORDED_ERRORS.noAccount });
  const other = await lp.quoteTrade(ME, ECAT, "buy", 10_000_000n).catch((e) => e);
  assertEquals([other.code, other.detail.contractCode], ["simulation_failed", undefined]);
});

// ------------------------------------------------------------------------------------------------ quotes

Deno.test("quotes: every fee apart, and what a full curve leaves of a buy (refund)", async () => {
  const buyQuote = (used: bigint) => struct({ used: i128(used), net: i128(used - 2_000_000n), base_fee: i128(1_000_000n), creator_fee: i128(1_000_000n), snipe_fee: i128(0n), tokens_out: i128(42n) });
  answer = (_c, fn, args) => (fn === "quote_buy" ? buyQuote(BigInt(native(args[2]))) : { error: "x" });
  assertEquals(await lp.quoteTrade(ME, ECAT, "buy", 100_000_000n), {
    side: "buy",
    used: "100000000",
    tokensOut: "42",
    fees: "2000000",
    snipeFee: "0",
    baseFee: "1000000",
    creatorFee: "1000000",
    refund: "0",
  });
  // The curve fills at 60 of the 100: 40 never leave the wallet.
  answer = (_c, fn) => (fn === "quote_buy" ? buyQuote(60_000_000n) : { error: "x" });
  assertEquals((await lp.quoteTrade(ME, ECAT, "buy", 100_000_000n)).refund, "40000000");
  lp.forgetLaunchReads();
  answer = (_c, fn) =>
    fn === "get_curve"
      ? struct({ completed: xdr.ScVal.scvBool(false), graduated: xdr.ScVal.scvBool(false), creator_fees: i128(0n) })
      : fn === "quote_sell"
      ? struct({ gross: i128(100_000_000n), base_fee: i128(1_000_000n), creator_fee: i128(1_000_000n), quote_out: i128(98_000_000n) })
      : { error: "x" };
  assertEquals(await lp.quoteTrade(ME, ECAT, "sell", 10n ** 12n), { side: "sell", quoteOut: "98000000", fees: "2000000", baseFee: "1000000", creatorFee: "1000000" });
});

// ------------------------------------------------------------------------------------------------ economics

function economicsAnswers(contract: string, fn: string, args: xdr.ScVal[]): Answer {
  const quote = args[0] ? Address.fromScVal(args[0]).toString() : null;
  if (contract === PAD && fn === "config") {
    return struct({
      admin: addr(ADMIN),
      treasury: addr(TREASURY),
      token_wasm_hash: xdr.ScVal.scvBytes(Buffer.alloc(32, 1)),
      soroswap_factory: addr(TESTNET.contracts.soroswapFactory),
      supply: i128(10_000_000_000_000_000n),
      fee_bps: u32(100),
      protocol_share_bps: u32(5000),
      max_creator_fee_bps: u32(1000),
      snipe_schedule: xdr.ScVal.scvVec([u32(9800), u32(2500), u32(300), u32(30)]),
      launches_enabled: xdr.ScVal.scvBool(true),
    });
  }
  if (contract === PAD && fn === "quote_economics") {
    if (quote === XLM) return struct({ phantom: i128(20_000_000_000n), threshold: i128(43_245_553_200n), enabled: xdr.ScVal.scvBool(true) });
    return xdr.ScVal.scvVoid();
  }
  return { error: "HostError: Error(Contract, #1)" };
}

Deno.test("economics: read live from the launchpad, terms as they are (a quote without terms left out), never the admin", async () => {
  forgetEconomics();
  answer = economicsAnswers;
  calls = [];
  const e = await economics(TESTNET, 1_000_000);
  assertEquals(e, {
    launchpad: {
      contract: PAD,
      launchesEnabled: true,
      supply: "10000000000000000",
      feeBps: 100,
      protocolShareBps: 5000,
      maxCreatorFeeBps: 1000,
      snipeSchedule: [9800, 2500, 300, 30],
      quotes: [{ asset: "XLM", contract: XLM, phantom: "20000000000", threshold: "43245553200", enabled: true }],
    },
  });
  assertEquals(calls.length, 3);
  const text = JSON.stringify(e);
  assert(!text.includes("admin") && !text.includes(ADMIN), "the admin is never served");
  assert(!JSON.stringify(e.launchpad).includes(TREASURY), "the launchpad's treasury isn't served");
});

Deno.test("economics: kept 5 minutes; when RPC fails, the last read is served, and without one 502 rpc_unavailable", async () => {
  forgetEconomics();
  answer = economicsAnswers;
  calls = [];
  const first = await economics(TESTNET, 1_000_000);
  await economics(TESTNET, 1_000_000 + ECONOMICS_TTL_MS - 1);
  assertEquals(calls.length, 3, "read once in 5 minutes");
  await economics(TESTNET, 1_000_000 + ECONOMICS_TTL_MS);
  assertEquals(calls.length, 6, "read again after 5 minutes");
  rpcDown = true;
  try {
    assertEquals(await economics(TESTNET, 1_000_000 + 3 * ECONOMICS_TTL_MS), first);
    forgetEconomics();
    const err = await economics(TESTNET, 1_000_000).catch((e) => e);
    assertEquals([err.status, err.code], [502, "rpc_unavailable"]);
  } finally {
    rpcDown = false;
  }
  // Where nothing is deployed, nothing is read.
  forgetEconomics();
  calls = [];
  const none = { ...TESTNET, contracts: { ...TESTNET.contracts, launchpad: null } };
  assertEquals([await economics(none, 1_000_000), calls], [{ launchpad: null }, []]);
});

// ------------------------------------------------------------------------------------------------ plans

/** The verifier's context for a launch step, as the phone checks it (the launch token allowed). */
const verifyCtx = (token: string) => ({
  user: ME,
  sponsor: sponsorAddress(),
  passphrase: TESTNET.passphrase,
  allowedContracts: new Set([...Object.values({ pad: PAD }), XLM, USDC, token]),
});

Deno.test("buy and sell act for the user and bind the client's minimum where the verifier's call rules read it", async () => {
  respond = (q) => LAUNCH_OF_ECAT(q) ?? [];
  answer = (contract, fn) => (contract === PAD && (fn === "buy" || fn === "sell") ? i128(1n) : { error: "x" });
  const buy = await lp.launchBuyStep(ME, { kind: "launch_buy", token: ECAT, amount: "500000000", minOut: "11880000000000" });
  assertEquals([buy.intent.spend, buy.intent.receive], [{ [XLM]: "500000000" }, { [ECAT]: "11880000000000" }]);
  assertEquals(buy.intent.display, { token: ECAT, symbol: "ECAT", quote: "XLM", amount: "500000000", minOut: "11880000000000" });
  verifyTransaction(buy.tx, buy.intent, verifyCtx(ECAT));
  const args = (buy.tx.operations[0] as any).func.invokeContract().args().map(native);
  assertEquals(args, [ME, ECAT, 500_000_000n, 11_880_000_000_000n]);
  // A receive the call doesn't honour is refused.
  assertRejectsVerify(buy.tx, { ...buy.intent, receive: { [ECAT]: "11880000000001" } }, ECAT, "the minimum received is lower than quoted");

  const sell = await lp.launchSellStep(ME, { kind: "launch_sell", token: ECAT, amount: "1000000000000", minOut: "49000000" });
  assertEquals([sell.intent.spend, sell.intent.receive], [{ [ECAT]: "1000000000000" }, { [XLM]: "49000000" }]);
  verifyTransaction(sell.tx, sell.intent, verifyCtx(ECAT));
  assertEquals((sell.tx.operations[0] as any).func.invokeContract().args().map(native), [ME, ECAT, 1_000_000_000_000n, 49_000_000n]);
});

function assertRejectsVerify(tx: Transaction, intent: any, token: string, message: string) {
  try {
    verifyTransaction(tx, intent, verifyCtx(token));
  } catch (err) {
    assertEquals((err as Error).message, message);
    return;
  }
  throw new Error("verified");
}

Deno.test("create acts for the creator; graduation is any user's to call; claims are per launch, the creator's only", async () => {
  respond = (q) => LAUNCH_OF_ECAT(q) ?? [];
  answer = (contract, fn) => (contract === PAD && ["launch", "graduate", "claim_creator_fees", "get_curve"].includes(fn) ? (fn === "get_curve" ? struct({ creator_fees: i128(3_900_000n) }) : i128(1n)) : { error: "x" });
  const create = await lp.launchCreateStep(ME, { kind: "launch_create", quote: XLM, name: "E2E Cat", symbol: "ECAT", uri: "", creatorFeeBps: 100, initialBuy: "100000000", minOut: "0" });
  // A new v1 launch passes v1's rules only while v2 isn't pinned; once it is, new launches are v2's.
  verifyTransaction(create.tx, create.intent, { ...verifyCtx(ECAT), v2: null });
  assertRejectsVerify(create.tx, create.intent, ECAT, "this generation no longer takes new launches");
  assertEquals([create.intent.spend, (create.tx.operations[0] as any).func.invokeContract().args().map(native)[0]], [{ [XLM]: "100000000" }, ME]);
  const grad = await lp.launchGraduateStep(ME, { kind: "launch_graduate", token: ECAT });
  verifyTransaction(grad.tx, grad.intent, verifyCtx(ECAT));
  assertEquals([grad.intent.kind, grad.intent.spend, (grad.tx.operations[0] as any).func.invokeContract().args().map(native)], ["launch_graduate", {}, [ECAT]]);
  lp.forgetLaunchReads();
  const claim = await lp.launchClaimStep(CREATOR, { kind: "launch_claim", token: ECAT });
  assertEquals(claim.intent.display, { token: ECAT, symbol: "ECAT", quote: "XLM", amount: "3900000", to: CREATOR });

  // Only the coin's creator builds a claim.
  const notCreator = await lp.buildLaunch(ME, { action: "claim", token: ECAT }).catch((e) => e);
  assertEquals([notCreator.status, notCreator.code], [400, "bad_arg"]);
  // Claim all with nothing waiting: the contract's own answer.
  lp.forgetLaunchReads();
  respond = (q) => (q.startsWith("select l.token, l.symbol from lite.launches l where l.creator = ? and l.launch_index is not null") ? [{ token: ECAT, symbol: "ECAT" }] : []);
  answer = (_c, fn) => (fn === "get_curve" ? struct({ creator_fees: i128(0n) }) : { error: "x" });
  const nothing = await lp.buildLaunch(CREATOR, { action: "claim" }).catch((e) => e);
  assertEquals([nothing.status, nothing.code, nothing.detail.contractCode], [422, "simulation_failed", "launch.nothing_to_claim"]);
});

Deno.test("create's rules: a URI this creator's metadata wrote for this name and ticker, a ticker that doesn't look reserved", async () => {
  const uri = `${STORAGE}/storage/v1/object/public/lite-media/launches/${ME}/aef9135a.json`;
  respond = (q, p) => (q === "select address, name, symbol from lite.launch_metadata where uri = ?" && p[0] === uri ? [{ address: ME, name: "E2E Cat", symbol: "ECAT" }] : []);
  const refused = async (input: Record<string, unknown>, user = ME) => {
    const err = await lp.buildLaunch(user, { action: "create", quote: "XLM", name: "E2E Cat", symbol: "ECAT", ...input } as any).catch((e) => e);
    assert(err instanceof ApiError, String(err));
    return [err.status, err.code];
  };
  assertEquals(await refused({ uri }, CREATOR), [400, "bad_uri"]);
  assertEquals(await refused({ uri, name: "Another Cat" }), [400, "bad_uri"]);
  assertEquals(await refused({ uri: `${STORAGE}/storage/v1/object/public/lite-media/uploads/${ME}/b4.png` }), [400, "bad_uri"]);
  assertEquals(await refused({ symbol: "U5DC" }), [400, "look_alike_symbol"]);
  assertEquals(await refused({ symbol: "E" }), [422, "bad_symbol"]);
  assertEquals(await refused({ name: "🐱".repeat(9) }), [400, "bad_name"]);
  assertEquals(await refused({ name: "E2E\u202eCat" }), [400, "bad_name"]);
  // Create composes the name as metadata did (launchName): "Cafe" and a combining accent is the "Café" recorded.
  const cafe = `${STORAGE}/storage/v1/object/public/lite-media/launches/${ME}/cafe.json`;
  respond = (q, p) =>
    q === "select address, name, symbol from lite.launch_metadata where uri = ?"
      ? p[0] === uri ? [{ address: ME, name: "E2E Cat", symbol: "ECAT" }] : p[0] === cafe ? [{ address: ME, name: "Café", symbol: "ECAT" }] : []
      : [];
  // Past the URI check, so on to the simulation, which this test's RPC refuses; another name is refused there.
  assertEquals(await refused({ uri: cafe, name: "Cafe\u0301" }), [422, "simulation_failed"]);
  assertEquals(await refused({ uri: cafe, name: "Cafe" }), [400, "bad_uri"]);
  assertEquals(await refused({ creatorFeeBps: 1001 }), [400, "bad_fee"]);
  assertEquals(await refused({ quote: "BUSDC" }), [400, "bad_quote"]);
  assertEquals(await refused({ amount: "1.5" }), [400, "bad_amount"]);
  // Buy and sell need the client's minimum.
  const noMin = await lp.buildLaunch(ME, { action: "buy", token: ECAT, amount: "1000" }).catch((e) => e);
  assertEquals([noMin.status, noMin.code], [400, "bad_amount"]);
});

Deno.test("the phone's Create refuses under the ticker the reserved tickers create refuses, with the server's list and fold", async () => {
  // The metadata a launch writes before its plan refuses them (look_alike_symbol), and the preview doesn't look: the form
  // says it first, from its own copy (StellarCreateLaunchView.reservedTickers and .tickerFold), never after Review.
  const swift = await Deno.readTextFile(new URL("../../../app/ios/DyorHQ/Lite/Launch/StellarCreateLaunchView.swift", import.meta.url));
  const list = /static let reservedTickers = \[([^\]]*)\]/.exec(swift);
  assert(list, "StellarCreateLaunchView.reservedTickers");
  assertEquals([...list[1].matchAll(/"([A-Z0-9]+)"/g)].map((m) => m[1]), TESTNET.reservedSymbols);
  const fold = /static let tickerFold: \[Character: Character\] = \[([^\]]*)\]/.exec(swift);
  assert(fold, "StellarCreateLaunchView.tickerFold");
  const { foldSymbol } = await import("../../supabase/functions/_shared/symbols.ts");
  const pairs = [...fold[1].matchAll(/"([A-Z0-9])": "([A-Z])"/g)].map((m) => [m[1], m[2]]);
  // Every character a ticker may hold (A–Z, 0–9) folds on the phone as it does here.
  for (const c of "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789") assertEquals(pairs.find(([from]) => from === c)?.[1] ?? c, foldSymbol(c), c);
});

// ------------------------------------------------------------------------------------------------ metadata

Deno.test("a v1 ticker is 2-10 ASCII letters or digits, refused first (422 bad_symbol): Soroswap reads the symbol as UTF-8", async () => {
  respond = () => [];
  const refused = async (symbol: unknown, input: Record<string, unknown> = {}) => {
    const err = await lp.buildLaunch(ME, { action: "create", quote: "XLM", name: "E2E Cat", symbol, ...input } as any).catch((e) => e);
    assert(err instanceof ApiError, String(err));
    return [err.status, err.code, err.message];
  };
  const SAID = [422, "bad_symbol", "Use 2 to 10 letters or digits for the symbol."];
  // Too short or long, punctuation, spaces inside, and letters outside ASCII, even those whose upper case is ASCII
  // ("ß" is "SS", the dotless "ı" is "I").
  for (const symbol of ["E", "ABCDEFGHIJK", "EC-AT", "EC AT", "ÉCAT", "ßCAT", "ıCAT", "ＥＣＡＴ", "🐱CAT", "", undefined, 7]) {
    assertEquals(await refused(symbol), SAID, String(symbol));
  }
  // Before anything else: a name, fee or quote that would be refused too isn't what is said.
  assertEquals(await refused("ÉCAT", { name: "", creatorFeeBps: 5_000, quote: "BUSDC" }), SAID);
  // Letters in either case and digits pass on to the rest of the rules (here: the ticker is upper-cased and allowed).
  assertEquals(lp.v1LaunchSymbol(" ecat2 "), "ecat2");
  assertEquals(lp.v1LaunchSymbol("AB"), "AB");
  assertEquals(lp.v1LaunchSymbol("ABCDEFGHIJ"), "ABCDEFGHIJ");
});

Deno.test("metadata: written as {name, symbol, description, image, links} under launches/<address>/, recorded by its URI, its picture checked against its ticket first", async () => {
  const image = `${STORAGE}/storage/v1/object/public/lite-media/uploads/${ME}/b4e32bb4.png`;
  const path = `uploads/${ME}/b4e32bb4.png`;
  respond = (q, p) => (q === TICKET && p[1] === path ? [{ content_type: "image/png", bytes: PNG.length, status: "issued", expired: false }] : []);
  objects.set(path, { type: "image/png", bytes: PNG });
  writes.length = 0;
  stored.length = 0;
  deleted.length = 0;
  const { uri } = await meta.writeLaunchMetadata(ME, {
    name: "E2E Cat",
    symbol: "ecat",
    description: "A cat that runs end-to-end tests.",
    imageUrl: image,
    website: "https://ecat.dyorhq.fun",
    x: "https://x.com/ecat",
  });
  assert(new RegExp(`^${STORAGE}/storage/v1/object/public/lite-media/launches/${ME}/[0-9a-f-]{36}\\.json$`).test(uri), uri);
  assertEquals(stored.length, 1);
  assertEquals([stored[0].type, JSON.parse(stored[0].body)], ["application/json", {
    name: "E2E Cat",
    symbol: "ECAT",
    description: "A cat that runs end-to-end tests.",
    image,
    links: { website: "https://ecat.dyorhq.fun/", x: "https://x.com/ecat", telegram: null },
  }]);
  // The picture fit its ticket: verified, with its stored size, and set on any listed launch made on the contract
  // directly with that picture as its URI that shows none yet (media.ts settle), before the metadata was recorded;
  // nothing deleted.
  assertEquals(writes.slice(0, 2), [
    ["update lite.media_uploads set status = 'verified', actual_bytes = ?, checked_at = now() where path = ? and status = 'issued'", [PNG.length, path]],
    ["update lite.launches set image_url = ?, updated_at = now() where uri = ? and creator = ? and listed and image_url is null", [image, image, ME]],
  ]);
  assert(writes[2][0].startsWith("insert into lite.launch_metadata"), writes[2][0]);
  assertEquals(writes[2][1].slice(0, 6), [uri, ME, "E2E Cat", "ECAT", "A cat that runs end-to-end tests.", image]);
  assertEquals(deleted, []);
});

Deno.test("metadata refuses a picture that isn't what its ticket said, and deletes it before anything uses it", async () => {
  const path = `uploads/${ME}/c0ffee00-0296-4ba8-a4c8-9ebd74f07d5e.png`;
  const image = `${STORAGE}/storage/v1/object/public/lite-media/${path}`;
  let ticket: Row | null = null;
  respond = (q, p) => (q === TICKET && p[1] === path && ticket ? [ticket] : []);
  const attempt = async (object: StoredObject | null, row: Row | null) => {
    ticket = row;
    objects.delete(path);
    if (object) objects.set(path, object);
    writes.length = 0;
    stored.length = 0;
    deleted.length = 0;
    const err = await meta.writeLaunchMetadata(ME, { name: "E2E Cat", symbol: "ECAT", imageUrl: image }).catch((e) => e);
    assert(err instanceof ApiError, String(err));
    return [err.status, err.code];
  };
  const issued = { content_type: "image/png", bytes: PNG.length, status: "issued", expired: false };
  const text = (t: string) => new TextEncoder().encode(t);
  const wrong: [string, StoredObject][] = [
    ["more bytes than the ticket's", { type: "image/png", bytes: PNG, size: 30_000_000 }],
    ["an HTML page sent as a PNG", { type: "image/png", bytes: text("<html><body><p>Not a picture.</p></body></html>") }],
    ["an SVG sent as a PNG", { type: "image/png", bytes: text('<svg xmlns="http://www.w3.org/2000/svg"><circle r="1"/></svg>') }],
    ["a PNG stored as JSON", { type: "application/json", bytes: PNG }],
  ];
  for (const [what, object] of wrong) {
    assertEquals(await attempt(object, issued), [400, "bad_media"], what);
    assertEquals(stored.length, 0, `${what}: no metadata written`);
    assertEquals(deleted, [path], `${what}: deleted`);
    const rejected = writes.find(([q]) => q.startsWith("update lite.media_uploads set status = 'rejected'"));
    assertEquals(rejected?.[1], [object.size ?? object.bytes.length, path], what);
    assert(!writes.some(([q]) => q.startsWith("insert into lite.launch_metadata")), `${what}: nothing recorded`);
  }
  // Refused by the same answer when Storage refuses the delete: the picture is rejected all the same.
  deleteDown = true;
  try {
    assertEquals(await attempt({ type: "image/png", bytes: PNG, size: 30_000_000 }, issued), [400, "bad_media"], "delete refused");
    assertEquals(stored.length, 0, "delete refused: no metadata written");
  } finally {
    deleteDown = false;
  }
  // Without a ticket, or with one already rejected or never stored: refused, without asking Storage to delete anything.
  for (const row of [null, { ...issued, status: "rejected" }, { ...issued, status: "missing" }]) {
    assertEquals(await attempt({ type: "image/png", bytes: PNG }, row), [400, "bad_media"], JSON.stringify(row));
    assertEquals([stored.length, deleted.length], [0, 0]);
  }
  // Nothing uploaded yet under a ticket still open: refused, nothing deleted, and the ticket stays open.
  assertEquals(await attempt(null, issued), [400, "bad_media"], "nothing uploaded yet");
  assertEquals([stored.length, deleted.length], [0, 0]);
  assert(!writes.some(([q]) => q.includes("set status")), "the ticket stays open");
  // Storage can't answer: 502, nothing deleted, nothing marked.
  storageDown = true;
  try {
    assertEquals(await attempt({ type: "image/png", bytes: PNG }, issued), [502, "storage_error"]);
    assertEquals([stored.length, deleted.length, writes.length], [0, 0, 0]);
  } finally {
    storageDown = false;
  }
  objects.delete(path);
  respond = () => [];
});

Deno.test("metadata with a picture is recorded under the upload's lock, its ticket read once more first: a picture marked rejected since its check (given up as its owner's profile photo) is 400 bad_media, and nothing is recorded", async () => {
  const path = `uploads/${ME}/5e1f0a11-0296-4ba8-a4c8-9ebd74f07d5e.png`;
  const image = `${STORAGE}/storage/v1/object/public/lite-media/${path}`;
  // The check reads the ticket verified; the second read, under the lock, reads `status`. Each step names a statement
  // sent outside a transaction, and the transaction's begin and its commit or rollback are steps too, so the lock, the
  // read and the insert are seen to share one transaction.
  let status = "rejected";
  const steps: string[] = [];
  respond = (q, p, tx) => {
    if (q === TICKET && p[1] === path) return [{ content_type: "image/png", bytes: PNG.length, status: "verified", expired: false }];
    if (q === LOCK) {
      steps.push(`lock ${p[0]}${outside(tx)}`);
      return [{}];
    }
    if (q === UPLOAD_STATUS && p[0] === path) {
      steps.push(`status ${status}${outside(tx)}`);
      return [{ status }];
    }
    if (q.startsWith("insert into lite.launch_metadata")) steps.push(`insert${outside(tx)}`);
    return [];
  };
  onTransaction = (step) => steps.push(step);
  try {
    writes.length = 0;
    const err = await meta.writeLaunchMetadata(ME, { name: "E2E Cat", symbol: "ECAT", imageUrl: image }).catch((e) => e);
    assert(err instanceof ApiError, String(err));
    assertEquals([err.status, err.code], [400, "bad_media"]);
    assertEquals(steps, ["begin", `lock upload:${path}`, "status rejected", "rollback"]);
    assert(!writes.some(([q]) => q.startsWith("insert into lite.launch_metadata")), "nothing recorded");
    // Still verified: recorded, under the lock, after that read, all three between one begin and its commit.
    status = "verified";
    steps.length = 0;
    writes.length = 0;
    const { uri } = await meta.writeLaunchMetadata(ME, { name: "E2E Cat", symbol: "ECAT", imageUrl: image });
    assertEquals(steps, ["begin", `lock upload:${path}`, "status verified", "insert", "commit"]);
    assertEquals(writes[0][1].slice(0, 6), [uri, ME, "E2E Cat", "ECAT", null, image]);
    // No picture: no lock, and no transaction.
    steps.length = 0;
    await meta.writeLaunchMetadata(ME, { name: "E2E Cat", symbol: "ECAT" });
    assertEquals(steps, ["insert (outside a transaction)"]);
  } finally {
    respond = () => [];
    onTransaction = () => {};
  }
});

Deno.test("metadata's rules: links https and to their own sites, at most 200 characters; the image this address uploaded; 500 characters of description; no control or invisible characters in the name or description", async () => {
  const refused = async (input: Record<string, unknown>) => {
    const err = await meta.writeLaunchMetadata(ME, { name: "E2E Cat", symbol: "ECAT", ...input }).catch((e) => e);
    assert(err instanceof ApiError, `${JSON.stringify(input)}: ${err}`);
    return [err.status, err.code];
  };
  for (
    const input of [
      { website: "http://ecat.dyorhq.fun" },
      { website: "https://user:pass@ecat.dyorhq.fun" },
      { website: `https://ecat.dyorhq.fun/${"a".repeat(200)}` },
      { website: "not a link" },
      { x: "https://twitter.example/ecat" },
      { x: "https://x.com" },
      { telegram: "https://telegram.me/ecat" },
      { description: "a".repeat(501) },
      // Characters that draw nothing or change how the text around them reads: a right-to-left override, a zero-width
      // space, a joiner between letters, a NUL, a tab, a C1 control, the line separator, a byte-order mark.
      { description: "Buy\u202enow" },
      { description: "a\u200bb" },
      { description: "a\u200db" },
      { description: "a\u0000b" },
      { description: "a\tb" },
      { description: "a\u0085b" },
      { description: "a\u2028b" },
      { description: "a\ufeffb" },
      // A joiner beside a line break joins nothing, even with emoji on both sides of the break.
      { description: "\ud83d\udc08\n\u200d\u2b1b" },
      { description: "\ud83d\udc08\u200d\n\u2b1b" },
      // Letters and marks that draw nothing: Hangul fillers, blank braille, the combining grapheme joiner; and a
      // variation selector that follows nothing it can vary (after a line break, a space, another selector or a Latin
      // letter).
      { description: "\u3164\u3164\u3164" },
      { description: "Buy\u3164now" },
      { description: "Buy\u115fnow" },
      { description: "Buy\u1160now" },
      { description: "Buy\uffa0now" },
      { description: "Buy now\ufe0f" },
      { description: "a\u2800b" },
      { description: "a\u034fb" },
      { description: "\u2764\n\ufe0f" },
      { description: "a \ufe0f" },
      { description: "\u2764\ufe0f\ufe0f" },
      // Default-ignorable code points (a Khmer inherent vowel, a reserved invisible operator, a reserved special), a
      // noncharacter and the Khitan filler; a style selector after a digit with no keycap; a selector after an ASCII
      // symbol, which has no registered form.
      { description: "\u17b4" },
      { description: "Buy\u17b5now" },
      { description: "a\u2065b" },
      { description: "a\uffffb" },
      { description: "a\ufff0b" },
      { description: "a\u{16fe4}b" },
      { description: "Buy 1\ufe0f now" },
      { description: "A+\ufe00B" },
      { description: "USD|\ufe01Coin" },
    ]
  ) assertEquals(await refused(input), [400, "bad_arg"], JSON.stringify(input));
  for (const name of ["E2E\u202eCat", "E2E\u200bCat", "E2E\nCat", "\u3164\u3164", "E2E\u2800Cat", "\ufe0fCat", "\u17b4", "Coin1\ufe0f", "A+\ufe00B"]) {
    assertEquals(await refused({ name }), [400, "bad_name"], JSON.stringify(name));
  }
  for (
    const imageUrl of [
      `${STORAGE}/storage/v1/object/public/lite-media/uploads/${CREATOR}/b4.png`,
      `${STORAGE}/storage/v1/object/public/lite-media/other/${ME}/b4.png`,
      `https://elsewhere.example/storage/v1/object/public/lite-media/uploads/${ME}/b4.png`,
      `${STORAGE}/storage/v1/object/public/lite-media/uploads/${ME}/b4.mp4`,
      // Under this address's folder by its prefix only: another's file, a folder below, a query.
      `${STORAGE}/storage/v1/object/public/lite-media/uploads/${ME}/../${CREATOR}/b4.png`,
      `${STORAGE}/storage/v1/object/public/lite-media/uploads/${ME}/%2e%2e/${CREATOR}/b4.png`,
      `${STORAGE}/storage/v1/object/public/lite-media/uploads/${ME}/x/b4.png`,
      `${STORAGE}/storage/v1/object/public/lite-media/uploads/${ME}/b4.png?x=.png`,
    ]
  ) assertEquals(await refused({ imageUrl }), [400, "bad_media"], imageUrl);
  assertEquals(await refused({ symbol: "XLM" }), [400, "look_alike_symbol"]);
  // Twitter and Telegram links on their own sites pass; blanks are none.
  stored.length = 0;
  await meta.writeLaunchMetadata(ME, { name: "E2E Cat", symbol: "ECAT", x: "https://twitter.com/ecat", telegram: "https://t.me/ecat", website: " ", description: "" });
  assertEquals(JSON.parse(stored[0].body).links, { website: null, x: "https://twitter.com/ecat", telegram: "https://t.me/ecat" });
  assertEquals(JSON.parse(stored[0].body).description, null);
  // A description keeps its line breaks, each stored as "\n" however the app wrote it, an emoji's joiners, a
  // variation selector right after what it varies (a red heart in its picture style, at the start of a line too, and
  // a keycap's), and an emoji newer than the runtime's Unicode (Unicode 17's U+1FAC8).
  stored.length = 0;
  await meta.writeLaunchMetadata(ME, { name: "E2E Cat", symbol: "ECAT", description: "Line one\r\nLine two\rLine three\n\n🐈\u200d⬛ inside\n\u2764\ufe0f 1\ufe0f\u20e3 \u{1fac8}" });
  assertEquals(JSON.parse(stored[0].body).description, "Line one\nLine two\nLine three\n\n🐈\u200d⬛ inside\n\u2764\ufe0f 1\ufe0f\u20e3 \u{1fac8}");
  // The name is composed (NFC) in the JSON and in the recorded row alike, the form create compares (checkLaunchUri).
  stored.length = 0;
  writes.length = 0;
  await meta.writeLaunchMetadata(ME, { name: "Cafe\u0301", symbol: "ECAT" });
  assertEquals(JSON.parse(stored[0].body).name, "Café");
  assert(writes[0][0].startsWith("insert into lite.launch_metadata"), writes[0][0]);
  assertEquals(writes[0][1][2], "Café");
});

Deno.test("the asset search's launches carry their image as the board's rows do (image_url, as the indexer recorded it), null without one", async () => {
  const image = `${STORAGE}/storage/v1/object/public/lite-media/uploads/${CREATOR}/b4e32bb4-0296-4ba8-a4c8-9ebd74f07d5e.png`;
  respond = (q) =>
    q.includes("from lite.launches l where l.listed")
      ? [{ token: ECAT, symbol: "ECAT", name: "E2E Cat", look_alike: false, image_url: image }, { token: PAIR, symbol: "ECAT2", name: "E2E Cat 2", look_alike: false, image_url: null }]
      : [];
  assertEquals((await lp.launchSearch("ECAT")).map((r) => [r.id, r.kind, r.image]), [[ECAT, "launch", image], [PAIR, "launch", null]]);
});

// ------------------------------------------------------------------------------------------------ positions and numbers

Deno.test("positions: average cost of what is still held; P&L = received − spent + what is held at today's price", () => {
  const price = lp.scaled("0.0000417");
  assertEquals(lp.positionOf([], 1n, price), null, "coins received by transfer have neither");
  const fills = [
    { side: "buy" as const, quote: 100_000_000n, tokens: 2_400_000_000_000n },
    { side: "sell" as const, quote: 97_200_000n, tokens: 2_400_000_000_000n },
    { side: "buy" as const, quote: 500_000_000n, tokens: 12_000_000_000_000n },
  ];
  assertEquals(lp.positionOf(fills, 12_000_000_000_000n, price), { costBasis: 500_000_000n, pnl: -2_400_000n });
  // Half the tokens sent away: half the cost basis, and only what is still held is valued.
  assertEquals(lp.positionOf(fills, 6_000_000_000_000n, price), { costBasis: 250_000_000n, pnl: -252_600_000n });
  // A sell takes its share of the cost.
  assertEquals(lp.positionOf([{ side: "buy", quote: 100n, tokens: 10n }, { side: "sell", quote: 70n, tokens: 4n }], 6n, 10n ** 18n * 10n), { costBasis: 60n, pnl: 30n });
});

Deno.test("numbers: exact quote prices from reserves, base units as decimals, amounts to read", () => {
  assertEquals(lp.ratio(250_000_000_000n, 10_000_000_000_000_000n), "0.000025");
  assertEquals(lp.ratio(1n, 3n), "0.333333333333333333");
  assertEquals(lp.decimalText(lp.scaled("41700.0000000")), "41700");
  assertEquals(lp.decimalText(lp.scaled("-0.0024")), "-0.0024");
  assertEquals(lp.decimalText(lp.scaled("41760.56338028169"), 7), "41760.5633802");
  assertEquals(lp.unitsText(21_000_000_000n), "2100");
  assertEquals(lp.unitsText(5n), "0.0000005");
  assertEquals(lp.amountText(12_000_000_000_000n), "1,200,000");
  assertEquals(lp.amountText(500_000_000n), "50");
  assertEquals(lp.amountText(-12_345_670_000n), "-1,234.567");
});

Deno.test("an unknown launch token: 404 from the launchpad's own UnknownLaunch, not a 422", async () => {
  respond = () => [];
  answer = (contract, fn) => (contract === PAD && fn === "get_launch" ? { error: RECORDED_ERRORS.unknown } : { error: "x" });
  await assertRejects(() => lp.buildLaunch(ME, { action: "graduate", token: XLM }), ApiError, "Launch not found.");
});
