// The asset search, GET /v1/assets?q= (lite/routes/assets.ts; docs/DESIGN-stellar-parity.md §6.6, §8.4): whatever form
// a person types or pastes finds its asset, through the API's router, in the public view of an account (?address=):
// - an address in any case: a pasted contract (a launch's, or any other token's), an issuer, or a CODE:G… whose issuer
//   was typed in small letters; a code keeps its case (`searchText`);
// - an issuer (G…): the registry's asset it issues, the account's trustlines from it, then what Horizon lists it as
//   issuing, the most held first, unverified; the search still answers when Horizon can't list them;
// - a launch with its phase (a coin on its curve trades on its Launch page, never in Swap);
// - a graduated Moment's coin, by its ticker, its Moment's name or title, or its address, with its Moment and whether
//   the account holds it; never a Moment still collecting (its coin doesn't exist yet), and only the main stack's.
import { Address, Asset, Keypair, nativeToScVal, SorobanDataBuilder, StrKey, Transaction, TransactionBuilder, xdr } from "@stellar/stellar-sdk";
import { assert, assertEquals } from "jsr:@std/assert@1";
import { fakeSql, type Row, setTestEnv, USER } from "../fixtures/routes/harness.ts";

setTestEnv();
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { env } = await import("../../supabase/functions/_shared/env.ts");
const { searchText, ISSUED_MAX } = await import("../../supabase/functions/lite/routes/assets.ts");
const { handle } = await import("../../supabase/functions/lite/index.ts");

const net = env.network;
const PASS = net.passphrase;
const ME = USER.publicKey();
const USDC = net.assets.find((a) => a.id === "USDC")!;
const CIRCLE = USDC.classic!.split(":")[1];
const C = (n: number) => StrKey.encodeContract(new Uint8Array(32).fill(n) as any);
/** An issuer outside the registry: the account holds its FOO; it issues BAR too, held by many more. */
const ISSUER = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(21) as any).publicKey();
const FOO = `FOO:${ISSUER}`;
const BAR = `BAR:${ISSUER}`;
/** A launch on its curve (held) and a graduated one. */
const CAT = C(31);
const GRAD = C(32);
/** Another SEP-41 token: not a launch, not a SAC. */
const WAVE = C(33);
/** Moments v2's main stack, a graduated Moment's NFT and coin, a Moment still collecting, and another stack's. */
const STACK = net.contracts.momentsV2!;
const NFT = C(41);
const COIN = C(42);

// ------------------------------------------------------------------------------------------------ the seeded world

const world = {
  /** Horizon answers /assets?asset_issuer=. */
  issuerListing: true,
  /** The SQL of the last Moment coin search, and its parameters. */
  momentQuery: null as [string, unknown[]] | null,
};

const LAUNCHES: Row[] = [
  { token: CAT, symbol: "CAT", name: "Curve Cat", look_alike: false, generation: 2, phase: "curve", completed: false, graduated: false },
  { token: GRAD, symbol: "GRAD", name: "Graduate", look_alike: false, generation: 2, phase: "graduated", completed: true, graduated: true },
];

/** lite.moments as the search's query would find them: the main stack's graduated, listed Moment with DyorHQ's metadata
 *  first, then one still collecting (no coin yet), one of another stack and one with no metadata. */
const MOMENTS: Row[] = [
  { contract: STACK, state: "graduated", coin: COIN, symbol: "QAHOST", name: "DyorHQ Hosted Moment", title: "Accra at dusk", nft: NFT, listed: true },
  { contract: STACK, state: "collecting", coin: null, symbol: "WAIT", name: "Still Collecting", title: "Waiting", nft: C(43), listed: true },
  { contract: C(44), state: "graduated", coin: C(45), symbol: "OLDSTK", name: "Another Stack", title: "Elsewhere", nft: C(46), listed: true },
  { contract: STACK, state: "graduated", coin: C(47), symbol: "BARE", name: "No Metadata", title: null, nft: C(48), listed: false },
];

/** What a `%text%` ilike pattern matches, as Postgres reads it (no escapes in these tests). */
const ilike = (value: unknown, pattern: unknown) => typeof value === "string" && value.toLowerCase().includes(String(pattern).slice(1, -1).toLowerCase());

replaceSql(fakeSql((q, ps) => {
  if (q.startsWith("select asset, home_domain, name, image from lite.asset_directory")) return [];
  if (q.startsWith("insert into lite.asset_directory")) return [];
  if (q.startsWith("select l.token, l.symbol, l.name, l.look_alike, l.generation, l.phase, l.completed, l.graduated from lite.launches l where l.listed")) {
    const [token, symbol, name] = ps as string[];
    return LAUNCHES.filter((l) => l.token === token || ilike(l.symbol, symbol) || ilike(l.name, name));
  }
  if (q === "select token from lite.token_balances where address = ? and balance > 0") return ps[0] === ME ? [{ token: CAT }] : [];
  if (q.startsWith("select m.coin, m.symbol, m.name, m.nft from lite.moments m")) {
    world.momentQuery = [q, ps];
    const [contract, coin, symbol, name, title] = ps;
    return MOMENTS.filter((m) =>
      m.contract === contract && m.listed && m.title !== null && m.state === "graduated" && m.coin !== null &&
      (m.coin === coin || ilike(m.symbol, symbol) || ilike(m.name, name) || ilike(m.title, title))
    );
  }
  if (q === "select coin from lite.moment_coin_balances where address = ? and balance > 0") return ps[0] === ME ? [{ coin: COIN }] : [];
  if (q === "select token, symbol, name from lite.launches where token = ?") return LAUNCHES.filter((l) => l.token === ps[0]);
  throw new Error(`unexpected query: ${q}`);
}));

const line = (code: string, issuer: string, balance: string) => ({
  balance,
  limit: "922337203685.4775807",
  buying_liabilities: "0.0000000",
  selling_liabilities: "0.0000000",
  asset_type: code.length > 4 ? "credit_alphanum12" : "credit_alphanum4",
  asset_code: code,
  asset_issuer: issuer,
});

/** The account on Horizon: 100 XLM, 5 USDC and 3 FOO. */
const ACCOUNT = {
  id: ME,
  account_id: ME,
  sequence: "22096910953218050",
  subentry_count: 2,
  num_sponsoring: 0,
  num_sponsored: 0,
  signers: [],
  balances: [
    line("USDC", CIRCLE, "5.0000000"),
    line("FOO", ISSUER, "3.0000000"),
    { balance: "100.0000000", buying_liabilities: "0.0000000", selling_liabilities: "0.0000000", asset_type: "native" },
  ],
};

/** Horizon's /assets?asset_issuer= records: what each issuer issues, in Horizon's order (by code), with its holders. */
const ISSUED: Record<string, { code: string; holders: number }[]> = {
  [ISSUER]: [{ code: "BAR", holders: 900 }, { code: "FOO", holders: 3 }],
  [CIRCLE]: [{ code: "BTC", holders: 11 }, { code: "USDC", holders: 133 }],
};

const answer = (v: xdr.ScVal) => ({
  latestLedger: 1,
  minResourceFee: "1000",
  transactionData: new SorobanDataBuilder().setResources(1_000_000, 1_000, 1_000).setResourceFee(1_000).build().toXDR("base64"),
  results: [{ auth: [], xdr: v.toXDR("base64") }],
  events: [],
});

/** WAVE's symbol(), name() and decimals() (6, not a classic asset's 7); nothing else answers. */
function simulate(params: { transaction: string }) {
  const tx = TransactionBuilder.fromXDR(params.transaction, PASS) as Transaction;
  const call = (tx.operations[0] as any).func.invokeContract();
  const contract = Address.fromScAddress(call.contractAddress()).toString();
  const fn = call.functionName().toString();
  if (contract === WAVE && fn === "symbol") return answer(nativeToScVal("WAVE", { type: "string" }));
  if (contract === WAVE && fn === "name") return answer(nativeToScVal("Wave", { type: "string" }));
  if (contract === WAVE && fn === "decimals") return answer(nativeToScVal(6, { type: "u32" }));
  if (contract === WAVE && fn === "balance") return answer(nativeToScVal(0n, { type: "i128" }));
  return { latestLedger: 1, error: "HostError: Error(Contract, #1)" };
}

globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
  const req = input instanceof Request ? input : new Request(String(input), init);
  const url = new URL(req.url);
  if (url.host === "horizon-testnet.stellar.org" && url.pathname === `/accounts/${ME}`) return Response.json(ACCOUNT);
  if (url.host === "horizon-testnet.stellar.org" && url.pathname === "/assets") {
    const issuer = url.searchParams.get("asset_issuer") ?? "";
    // The directory's lookup of one asset (asset_code and asset_issuer): nothing published.
    if (url.searchParams.has("asset_code")) return Response.json({ _embedded: { records: [] }, _links: {} });
    if (!world.issuerListing) return new Response("down", { status: 503 });
    assertEquals(url.searchParams.get("limit"), String(ISSUED_MAX));
    const records = (ISSUED[issuer] ?? []).map((a) => ({
      asset_type: a.code.length > 4 ? "credit_alphanum12" : "credit_alphanum4",
      asset_code: a.code,
      asset_issuer: issuer,
      paging_token: `${a.code}_${issuer}_credit_alphanum4`,
      accounts: { authorized: a.holders, authorized_to_maintain_liabilities: 0, unauthorized: 0 },
      _links: { toml: { href: "" } },
    }));
    return Response.json({ _embedded: { records }, _links: { self: { href: url.href }, next: { href: url.href }, prev: { href: url.href } } });
  }
  if (url.host === "soroban-testnet.stellar.org") {
    const body = await req.json();
    return Response.json({ jsonrpc: "2.0", id: body.id, result: body.method === "simulateTransaction" ? simulate(body.params) : null });
  }
  return new Response("offline", { status: 503 });
}) as typeof fetch;

type Result = { id: string; kind: string; code: string; name: string | null; contract: string; classic: string | null; verified: boolean; held: boolean; phase?: string; nft?: string; decimals?: number };

async function search(q: string): Promise<Result[]> {
  const res = await handle(new Request(`http://127.0.0.1/functions/v1/lite/v1/assets?q=${encodeURIComponent(q)}&address=${ME}`));
  const body = await res.json();
  assertEquals([res.status, body.view], [200, "public"], q);
  return body.results;
}

const ids = (results: Result[]) => results.map((r) => r.id);

// ------------------------------------------------------------------------------------------------ what is typed

Deno.test("searchText: an address in capitals, whatever case it was pasted in; a code keeps its case", () => {
  assertEquals(searchText(`  ${CAT.toLowerCase()} `), CAT);
  assertEquals(searchText(ISSUER.toLowerCase()), ISSUER);
  assertEquals(searchText(`FOO:${ISSUER.toLowerCase()}`), FOO);
  assertEquals(searchText(`usdc:${CIRCLE.toLowerCase()}`), `usdc:${CIRCLE}`, "Stellar tells usdc and USDC apart");
  assertEquals(searchText(" Cat "), "Cat");
  assertEquals(searchText(`FOO:${ISSUER.slice(0, -1).toLowerCase()}a`), `FOO:${ISSUER.slice(0, -1).toLowerCase()}a`, "no valid issuer: as typed");
  assertEquals(searchText(CAT.slice(0, -1) + "A"), CAT.slice(0, -1) + "A", "a checksum that fails is no address");
});

Deno.test("a pasted contract in any case: a launch with its phase and the account's balance, any other token by its own name and decimals", async () => {
  assertEquals(await search(CAT.toLowerCase()), [
    { id: CAT, kind: "launch", code: "CAT", name: "Curve Cat", contract: CAT, classic: null, verified: true, phase: "curve", held: true },
  ]);
  assertEquals(await search(WAVE.toLowerCase()), [
    { id: WAVE, kind: "contract", code: "WAVE", name: "Wave", contract: WAVE, classic: null, verified: false, held: false, decimals: 6 },
  ]);
});

Deno.test("a launch carries its phase, by name or ticker: only a graduated one swaps", async () => {
  const found = await search("a");
  assertEquals(found.filter((r) => r.kind === "launch").map((r) => [r.id, r.phase, r.held]), [[CAT, "curve", true], [GRAD, "graduated", false]]);
});

// ------------------------------------------------------------------------------------------------ issuers

Deno.test("an issuer finds what it issues: the account's trustline first, then what Horizon lists, the most held first", async () => {
  const found = await search(ISSUER);
  assertEquals(found.map((r) => [r.id, r.kind, r.code, r.verified, r.held]), [[FOO, "classic", "FOO", false, true], [BAR, "classic", "BAR", false, false]]);
  assertEquals(found[1].contract, new Asset("BAR", ISSUER).contractId(PASS), "its contract is its SAC");
  assertEquals(await search(ISSUER.toLowerCase()), found, "in any case");
});

Deno.test("the registry's issuer: its listed asset first, never twice, then the others it issues, unverified", async () => {
  const found = await search(CIRCLE);
  assertEquals(found.map((r) => [r.id, r.kind, r.verified, r.held]), [["USDC", "registry", true, true], [`BTC:${CIRCLE}`, "classic", false, false]]);
});

Deno.test("an issuer Horizon can't list for now: the search still answers with what it knows", async () => {
  world.issuerListing = false;
  const warn = console.warn;
  console.warn = () => {};
  try {
    assertEquals(ids(await search(ISSUER)), [FOO], "the account's own trustline from it");
    assertEquals(ids(await search(CIRCLE)), ["USDC"]);
  } finally {
    console.warn = warn;
    world.issuerListing = true;
  }
});

Deno.test("CODE:G… with its issuer in small letters finds the asset; a code typed in another case is another asset", async () => {
  assertEquals(ids(await search(`FOO:${ISSUER.toLowerCase()}`)), [FOO]);
  assertEquals(ids(await search(`foo:${ISSUER}`)), [`foo:${ISSUER}`], "Stellar's foo isn't FOO");
  assertEquals(ids(await search(`USDC:${CIRCLE.toLowerCase()}`)), ["USDC"], "the registry's own");
});

// ------------------------------------------------------------------------------------------------ Moment coins

Deno.test("a graduated Moment's coin by its ticker, its Moment's name or title, or its address, with its Moment", async () => {
  const coin = { id: COIN, kind: "moment", code: "QAHOST", name: "DyorHQ Hosted Moment", contract: COIN, classic: null, verified: true, held: true, nft: NFT };
  for (const q of ["qahost", "Hosted", "dusk", COIN, COIN.toLowerCase()]) assertEquals(await search(q), [coin], q);
  // The query keeps to the main stack's listed, graduated Moments with DyorHQ's metadata.
  const [q, ps] = world.momentQuery!;
  assert(q.includes("m.generation = 2 and m.contract = ? and m.listed and m.title is not null and m.state = 'graduated' and m.coin is not null"), q);
  assertEquals(ps[0], STACK);
});

Deno.test("never a Moment still collecting (no coin yet), another stack's, or one without DyorHQ's metadata", async () => {
  for (const q of ["WAIT", "Still Collecting", "OLDSTK", "BARE"]) assertEquals(await search(q), [], q);
});
