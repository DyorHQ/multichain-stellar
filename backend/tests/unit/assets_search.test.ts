// The asset search, GET /v1/assets?q= (lite/routes/assets.ts; docs/DESIGN-stellar-parity.md §6.6, §8.4): whatever form
// a person types or pastes finds its asset, through the API's router, in the public view of an account (?address=):
// - an address in any case: a pasted contract (a launch's, or any other token's), an issuer, or a CODE:G… whose issuer
//   was typed in small letters; a code keeps its case (`searchText`);
// - an issuer (G…): the registry's asset it issues, the account's trustlines from it, then what it issues with some in
//   circulation, the largest supply first, unverified, never a code only trustlines name (anyone can open one to any
//   code under any issuer): what Horizon lists it as issuing, read page by page, and what it names itself, its
//   stellar.toml's assets and those its first and latest operations name (a payment, a path payment, a claimable
//   balance, a SAC's mint), as many as the search lists, found however many codes nobody issued come first; an asset
//   named only between its first and latest operations isn't (others' payments to the issuer count among them), and
//   its CODE:G… finds it; the search still answers when Horizon can't list them; an exact CODE:G…, or a classic
//   asset's SAC, by the same rule;
// - a registry asset DyorHQ doesn't list (Blend's test USDC) says so, as its market row does;
// - a launch with its phase, its creator and its launchpad (a coin on its curve trades on its Launch page, never in
//   Swap);
// - a graduated Moment's coin, by its ticker, its Moment's name or title, its address or its Moment's, with its Moment,
//   its decimals, its creator, its Moment's picture and whether the account holds it, a look-alike ticker unverified;
//   never a Moment still collecting (its coin doesn't exist yet), and only the main stack's; found however many launches
//   match too.
import { Address, Asset, Keypair, nativeToScVal, SorobanDataBuilder, StrKey, Transaction, TransactionBuilder, xdr } from "@stellar/stellar-sdk";
import { assert, assertEquals } from "jsr:@std/assert@1";
import { fakeSql, type Row, setTestEnv, USER } from "../fixtures/routes/harness.ts";

setTestEnv();
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { env } = await import("../../supabase/functions/_shared/env.ts");
const { ownAssets, searchText, ISSUED_PAGE, ISSUED_PAGES, MAX_RESULTS } = await import("../../supabase/functions/lite/routes/assets.ts");
const { handle } = await import("../../supabase/functions/lite/index.ts");

const net = env.network;
const PASS = net.passphrase;
const ME = USER.publicKey();
const USDC = net.assets.find((a) => a.id === "USDC")!;
const CIRCLE = USDC.classic!.split(":")[1];
const C = (n: number) => StrKey.encodeContract(new Uint8Array(32).fill(n) as any);
/** An issuer outside the registry: the account holds its FOO; it issues BAR too, held by many more. */
const ISSUER = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(21) as any).publicKey();
/** An issuer whose one real asset, SRT, Horizon lists after a page and more of codes nobody issued. */
const CROWDED = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(22) as any).publicKey();
/** Issuers whose real assets come after more codes nobody issued than the search reads: one whose first operations
 *  paid them (no stellar.toml), one whose stellar.toml publishes its asset, one whose home domain isn't a host name, one
 *  whose stellar.toml publishes more assets the search's pages read than the search reads on their own before the one
 *  they didn't, one that issued its asset in a claimable balance, one that minted it through its SAC, one that issued
 *  it after its first operations, among its latest, and one whose only word of it is buried between those. */
const BURIED = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(23) as any).publicKey();
const PUBLISHED = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(26) as any).publicKey();
const ODD = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(27) as any).publicKey();
const HIDDEN = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(28) as any).publicKey();
const PROLIFIC = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(29) as any).publicKey();
const CLAIMED = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(30) as any).publicKey();
const MINTED = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(35) as any).publicKey();
const LATE = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(36) as any).publicKey();
/** An issuer whose stellar.toml publishes as many assets as the search lists, all past more codes nobody issued than
 *  the search reads. */
const ANCHOR = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(37) as any).publicKey();
/** Where PUBLISHED's and PROLIFIC's stellar.toml are served, as their accounts' home domains say. */
const TOML_HOST = "issuer.example.com";
const PROLIFIC_HOST = "prolific.example.com";
const ANCHOR_HOST = "anchor.example.com";
/** ANCHOR's assets, M00 to M29, M29 the most in circulation. */
const ANCHOR_ASSETS = Array.from({ length: MAX_RESULTS }, (_, i) => `M${String(i).padStart(2, "0")}`);
/** PROLIFIC's ten assets its first pages list, B0 to B9, B9 the most in circulation. */
const PROLIFIC_LISTED = Array.from({ length: 10 }, (_, i) => `B${i}`);
const FOO = `FOO:${ISSUER}`;
const BAR = `BAR:${ISSUER}`;
/** A launch on its curve (held) and a graduated one. */
const CAT = C(31);
const GRAD = C(32);
/** Another SEP-41 token: not a launch, not a SAC. */
const WAVE = C(33);
/** The SACs of BAR, which its issuer issued, and of AAA, which only trustlines name (anyone may deploy a SAC). */
const BAR_SAC = new Asset("BAR", ISSUER).contractId(PASS);
const AAA_SAC = new Asset("AAA", ISSUER).contractId(PASS);
/** Who launched the launches. */
const LAUNCHER = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(25) as any).publicKey();
/** Blend's test USDC, the registry's asset DyorHQ doesn't list. */
const BLEND = net.assets.find((a) => a.id === "BUSDC")!;
/** Moments v2's main stack, a graduated Moment's NFT and coin, a Moment still collecting, and another stack's. */
const STACK = net.contracts.momentsV2!;
const NFT = C(41);
const COIN = C(42);
/** A graduated Moment's coin whose ticker is the registry's USDC (the contract takes any 2 to 10 letters or digits), and
 *  the owner's SGDD. */
const FAKE_USDC = C(49);
const SGDD = C(51);
/** The account that published the Moments. */
const ARTIST = Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(24) as any).publicKey();

// ------------------------------------------------------------------------------------------------ the seeded world

const world = {
  /** Horizon answers what the search reads of an issuer: its listing in /assets, one asset's record, its account and its
   *  operations. */
  issuerListing: true,
  /** The pages of /assets?asset_issuer= asked for, by issuer. */
  issuerPages: {} as Record<string, number>,
  /** The issuers whose account or operations were asked for. */
  issuersNamed: new Set<string>(),
  /** Requests the fake servers were asked that the search should never make. An assertion inside fetch would only throw
   *  into the search's own catch (read as "Horizon is down"), so search() checks this instead. */
  wrongRequests: [] as string[],
  /** The SQL of the last Moment coin search, and its parameters. */
  momentQuery: null as [string, unknown[]] | null,
  /** Launches listed beside LAUNCHES, for one test. */
  moreLaunches: [] as Row[],
};

/** A launch on its curve, a graduated one, and one of the retired v1 launchpad's (no generation recorded). */
const LAUNCHES: Row[] = [
  { token: CAT, symbol: "CAT", name: "Curve Cat", look_alike: false, generation: 2, phase: "curve", completed: false, graduated: false, creator: LAUNCHER },
  { token: GRAD, symbol: "GRAD", name: "Graduate", look_alike: false, generation: 2, phase: "graduated", completed: true, graduated: true, creator: LAUNCHER },
  { token: C(34), symbol: "OLDCAT", name: "Retired Cat", look_alike: false, generation: null, phase: null, completed: true, graduated: true, creator: LAUNCHER },
];

/** Where the Moments' pictures are kept. */
const MEDIA = "https://example.supabase.co/storage/v1/object/public/lite-media/moments";

/** lite.moments as the search's query would find them: the main stack's graduated, listed Moment with DyorHQ's metadata
 *  (a photo) first, then one still collecting (no coin yet), one of another stack and one with no metadata; then a
 *  look-alike whose photo has no poster recorded, and a video's with its poster. */
const MOMENTS: Row[] = [
  {
    contract: STACK, state: "graduated", coin: COIN, symbol: "QAHOST", name: "DyorHQ Hosted Moment", title: "Accra at dusk", nft: NFT, listed: true,
    creator: ARTIST, media_type: "image", media_url: `${MEDIA}/dusk.jpg`, poster_url: `${MEDIA}/dusk.jpg`,
  },
  { contract: STACK, state: "collecting", coin: C(58), symbol: "WAIT", name: "Still Collecting", title: "Waiting", nft: C(43), listed: true, creator: ARTIST },
  { contract: STACK, state: "expired", coin: C(59), symbol: "GONE", name: "Ended Early", title: "Never graduated", nft: C(60), listed: true, creator: ARTIST },
  { contract: C(44), state: "graduated", coin: C(45), symbol: "OLDSTK", name: "Another Stack", title: "Elsewhere", nft: C(46), listed: true, creator: ARTIST },
  { contract: STACK, state: "graduated", coin: C(47), symbol: "BARE", name: "No Metadata", title: null, nft: C(48), listed: false, creator: ARTIST },
  {
    contract: STACK, state: "graduated", coin: FAKE_USDC, symbol: "USDC", name: "Circle Dollar", title: "Not Circle's", nft: C(50), listed: true,
    creator: ARTIST, media_type: "image", media_url: `${MEDIA}/usdc.png`, poster_url: null,
  },
  {
    contract: STACK, state: "graduated", coin: SGDD, symbol: "SGDD", name: "Ghana Moment", title: "Accra market", nft: C(52), listed: true,
    creator: ARTIST, media_type: "video", media_url: `${MEDIA}/market.mp4`, poster_url: `${MEDIA}/market-poster.jpg`,
  },
];

/** What a `%text%` ilike pattern matches, as Postgres reads it (no escapes in these tests). */
const ilike = (value: unknown, pattern: unknown) => typeof value === "string" && value.toLowerCase().includes(String(pattern).slice(1, -1).toLowerCase());

replaceSql(fakeSql((q, ps) => {
  if (q.startsWith("select asset, home_domain, name, image from lite.asset_directory")) return [];
  if (q.startsWith("insert into lite.asset_directory")) return [];
  if (q.startsWith("select l.token, l.symbol, l.name, l.look_alike, l.image_url, l.generation, l.phase, l.completed, l.graduated, l.creator from lite.launches l where l.listed")) {
    const [token, symbol, name] = ps as string[];
    // At most 30, as the query's limit says.
    return [...LAUNCHES, ...world.moreLaunches].filter((l) => l.token === token || ilike(l.symbol, symbol) || ilike(l.name, name)).slice(0, 30);
  }
  if (q === "select token from lite.token_balances where address = ? and balance > 0") return ps[0] === ME ? [{ token: CAT }] : [];
  if (q.startsWith("select m.coin, m.symbol, m.name, m.nft, m.creator, m.poster_url, m.media_url, m.media_type from lite.moments m")) {
    world.momentQuery = [q, ps];
    const [contract, coin, nft, symbol, name, title] = ps;
    // As the query reads: a search that doesn't keep to graduated Moments finds the others too.
    const graduatedOnly = q.includes("m.state = 'graduated'");
    return MOMENTS.filter((m) =>
      m.contract === contract && m.listed && m.title !== null && (!graduatedOnly || m.state === "graduated") && m.coin !== null &&
      (m.coin === coin || m.nft === nft || ilike(m.symbol, symbol) || ilike(m.name, name) || ilike(m.title, title))
    ).map((m) => ({ poster_url: null, media_url: null, media_type: null, ...m }));
  }
  if (q === "select coin from lite.moment_coin_balances where address = ? and balance > 0") return ps[0] === ME ? [{ coin: COIN }] : [];
  // The asset lookup (assets.ts resolveAsset) names any of the main stack's Moment coins, a predicted one included.
  if (q === "select symbol, name from lite.moments where coin = ? and generation = 2 and contract = ? limit 1") {
    return MOMENTS.filter((m) => m.coin === ps[0] && m.contract === ps[1]).map((m) => ({ symbol: m.symbol, name: m.name }));
  }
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

/** One of Horizon's /assets?asset_issuer= records: a code with its trustlines (`holders`) and what is in circulation,
 *  on trustlines and, when said, elsewhere. A code nobody issued has trustlines and nothing in circulation. */
type Issued = { code: string; holders: number; balance?: string; claimable?: string; pools?: string; contracts?: string; frozen?: string };

/** A page's worth and more of codes nobody issued, named to come before `real` in Horizon's order (by code). */
const junk = (count: number): Issued[] => Array.from({ length: count }, (_, i) => ({ code: `A${String(i).padStart(4, "0")}`, holders: 1 }));

/** What each issuer's records are, in Horizon's order (by code). Circle's testnet issuer lists codes it never issued
 *  (USDT, a small-letter usdc, BTC), each held by trustlines alone; the issuer outside the registry issues BAR on
 *  trustlines, CLAIM in claimable balances only, POOL in liquidity pools only, SOR in contracts only and ICE on frozen
 *  trustlines only, and nobody issued its AAA, though the most trustlines name it. */
const ISSUED: Record<string, Issued[]> = {
  [ISSUER]: [
    { code: "AAA", holders: 5000 },
    { code: "BAR", holders: 900, balance: "1000.0000000" },
    { code: "CLAIM", holders: 0, claimable: "0.0000002" },
    { code: "FOO", holders: 3, balance: "50.0000000" },
    { code: "ICE", holders: 1, frozen: "0.0000001" },
    { code: "POOL", holders: 0, pools: "0.0000004" },
    { code: "SOR", holders: 0, contracts: "0.0000003" },
  ],
  [CIRCLE]: [
    { code: "BTC", holders: 11 },
    { code: "USDC", holders: 111128, balance: "36954168137.4195318" },
    { code: "USDT", holders: 152 },
    { code: "usdc", holders: 21 },
  ],
  [CROWDED]: [...junk(ISSUED_PAGE + 50), { code: "SRT", holders: 2, balance: "10.0000000" }],
  [BURIED]: [...junk(ISSUED_PAGE * ISSUED_PAGES), { code: "PTH", holders: 1, balance: "5.0000000" }, { code: "SRT", holders: 2, balance: "10.0000000" }],
  [PUBLISHED]: [...junk(ISSUED_PAGE * ISSUED_PAGES), { code: "FAKE", holders: 4 }, { code: "SRT", holders: 2, claimable: "10.0000000" }],
  [ODD]: [...junk(ISSUED_PAGE * ISSUED_PAGES), { code: "SRT", holders: 2, claimable: "10.0000000" }],
  [HIDDEN]: [...junk(ISSUED_PAGE * ISSUED_PAGES), { code: "SRT", holders: 2, balance: "10.0000000" }],
  [CLAIMED]: [...junk(ISSUED_PAGE * ISSUED_PAGES), { code: "SRT", holders: 0, claimable: "10.0000000" }],
  [MINTED]: [...junk(ISSUED_PAGE * ISSUED_PAGES), { code: "SRT", holders: 0, contracts: "10.0000000" }],
  [LATE]: [...junk(ISSUED_PAGE * ISSUED_PAGES), { code: "SRT", holders: 2, balance: "10.0000000" }],
  [ANCHOR]: [...junk(ISSUED_PAGE * ISSUED_PAGES), ...ANCHOR_ASSETS.map((code, i) => ({ code, holders: 1, balance: `${i + 1}.0000000` }))],
  [PROLIFIC]: [
    ...junk(ISSUED_PAGE * ISSUED_PAGES - PROLIFIC_LISTED.length),
    ...PROLIFIC_LISTED.map((code, i) => ({ code, holders: 1, balance: `${i + 1}.0000000` })),
    { code: "SRT", holders: 2, balance: "1000.0000000" },
  ],
};

/** One of Horizon's payments records: `kind` "payment" moves `asset` (XLM when null); a path payment also moves `from`. */
const payment = (asset: string | null, from: string | null = null) => {
  const [code, issuer] = asset ? asset.split(":") : [null, null];
  const [fromCode, fromIssuer] = from ? from.split(":") : [null, null];
  return from
    ? { type: "path_payment_strict_send", asset_type: code ? "credit_alphanum4" : "native", asset_code: code ?? undefined, asset_issuer: issuer ?? undefined,
      source_asset_type: fromCode ? "credit_alphanum4" : "native", source_asset_code: fromCode ?? undefined, source_asset_issuer: fromIssuer ?? undefined }
    : { type: "payment", asset_type: code ? "credit_alphanum4" : "native", asset_code: code ?? undefined, asset_issuer: issuer ?? undefined };
};

/** One of Horizon's create_claimable_balance records: `asset` as Horizon writes it ("native" or "CODE:G…"). */
const claimable = (asset: string) => ({ type: "create_claimable_balance", asset, amount: "10.0000000", claimants: [] });

/** One of Horizon's invoke_host_function records whose contract call moved `asset` ("CODE:G…"): a SAC's mint. */
const minted = (asset: string) => {
  const [code, issuer] = asset.split(":");
  return {
    type: "invoke_host_function",
    function: "HostFunctionTypeHostFunctionTypeInvokeContract",
    asset_balance_changes: [{ asset_type: "credit_alphanum4", asset_code: code, asset_issuer: issuer, type: "mint", from: issuer, to: C(36), amount: "10.0000000" }],
  };
};

/** `count` payments of XLM others made to an issuer. */
const paidXlm = (count: number) => Array.from({ length: count }, () => payment(null));

/** Each issuer's whole history of operations it takes part in, oldest first, as Horizon lists /accounts/:id/operations
 *  (none for the others). BURIED paid out its SRT, then its PTH as a path payment's source, beside XLM and Circle's
 *  USDC, which aren't its own. CLAIMED put its SRT in a claimable balance beside one of XLM someone made out to it;
 *  MINTED minted its SRT through its SAC. LATE issued its SRT after more of others' payments than a page, and HIDDEN
 *  between two pages' worth. */
const OPERATIONS: Record<string, object[]> = {
  [BURIED]: [
    { type: "create_account", starting_balance: "10000.0000000" },
    payment(null),
    payment(`SRT:${BURIED}`),
    payment(`USDC:${CIRCLE}`),
    payment(null, `PTH:${BURIED}`),
  ],
  [CLAIMED]: [claimable("native"), claimable(`SRT:${CLAIMED}`)],
  [MINTED]: [minted(`USDC:${CIRCLE}`), minted(`SRT:${MINTED}`)],
  [LATE]: [...paidXlm(ISSUED_PAGE + 50), payment(`SRT:${LATE}`), ...paidXlm(10)],
  [HIDDEN]: [...paidXlm(ISSUED_PAGE + 50), payment(`SRT:${HIDDEN}`), ...paidXlm(ISSUED_PAGE + 50)],
};

/** What Horizon has of each issuer's account: PUBLISHED and PROLIFIC name their home domains; ODD names one that would
 *  take the toml's URL elsewhere. */
const ACCOUNTS: Record<string, { home_domain?: string }> = {
  [PUBLISHED]: { home_domain: TOML_HOST },
  [ODD]: { home_domain: `${TOML_HOST}/elsewhere?` },
  [HIDDEN]: {},
  [PROLIFIC]: { home_domain: PROLIFIC_HOST },
  [ANCHOR]: { home_domain: ANCHOR_HOST },
};

/** The stellar.toml each host serves. PUBLISHED's: its SRT, a FAKE it never put in circulation, and an asset of another
 *  issuer's. PROLIFIC's: the ten assets its first pages list, then its SRT. */
const TOMLS: Record<string, string> = {
  [TOML_HOST]: `
[[CURRENCIES]]
code = "SRT"
issuer = "${PUBLISHED}"

[[CURRENCIES]]
code = "FAKE"
issuer = "${PUBLISHED}"

[[CURRENCIES]]
code = "USDC"
issuer = "${CIRCLE}"
`,
  [PROLIFIC_HOST]: [...PROLIFIC_LISTED, "SRT"].map((code) => `[[CURRENCIES]]\ncode = "${code}"\nissuer = "${PROLIFIC}"\n`).join("\n"),
  [ANCHOR_HOST]: ANCHOR_ASSETS.map((code) => `[[CURRENCIES]]\ncode = "${code}"\nissuer = "${ANCHOR}"\n`).join("\n"),
};

const answer = (v: xdr.ScVal) => ({
  latestLedger: 1,
  minResourceFee: "1000",
  transactionData: new SorobanDataBuilder().setResources(1_000_000, 1_000, 1_000).setResourceFee(1_000).build().toXDR("base64"),
  results: [{ auth: [], xdr: v.toXDR("base64") }],
  events: [],
});

/** WAVE's symbol(), name() and decimals() (6, not a classic asset's 7), and the SACs of BAR and AAA, each named
 *  "CODE:ISSUER" as a SAC names itself; nothing else answers. */
function simulate(params: { transaction: string }) {
  const tx = TransactionBuilder.fromXDR(params.transaction, PASS) as Transaction;
  const call = (tx.operations[0] as any).func.invokeContract();
  const contract = Address.fromScAddress(call.contractAddress()).toString();
  const fn = call.functionName().toString();
  for (const [sac, code] of [[BAR_SAC, "BAR"], [AAA_SAC, "AAA"]]) {
    if (contract === sac && fn === "symbol") return answer(nativeToScVal(code, { type: "string" }));
    if (contract === sac && fn === "name") return answer(nativeToScVal(`${code}:${ISSUER}`, { type: "string" }));
    if (contract === sac && fn === "decimals") return answer(nativeToScVal(7, { type: "u32" }));
  }
  if (contract === WAVE && fn === "symbol") return answer(nativeToScVal("WAVE", { type: "string" }));
  if (contract === WAVE && fn === "name") return answer(nativeToScVal("Wave", { type: "string" }));
  if (contract === WAVE && fn === "decimals") return answer(nativeToScVal(6, { type: "u32" }));
  if (contract === WAVE && fn === "balance") return answer(nativeToScVal(0n, { type: "i128" }));
  // A Moment found by its NFT's address is its coin: the NFT is never read as a token of its own.
  if (contract === NFT) world.wrongRequests.push(`simulate ${contract} ${fn}`);
  return { latestLedger: 1, error: "HostError: Error(Contract, #1)" };
}

globalThis.fetch = (async (input: string | URL | Request, init?: RequestInit) => {
  const req = input instanceof Request ? input : new Request(String(input), init);
  const url = new URL(req.url);
  if (url.host === "horizon-testnet.stellar.org" && url.pathname === `/accounts/${ME}`) return Response.json(ACCOUNT);
  const issuerAccount = /^\/accounts\/(G[A-Z2-7]{55})(\/[a-z_]+)?$/.exec(url.pathname);
  if (url.host === "horizon-testnet.stellar.org" && issuerAccount) {
    if (!world.issuerListing) return new Response("down", { status: 503 });
    const [, id, list] = issuerAccount;
    world.issuersNamed.add(id);
    if (!list) return ACCOUNTS[id] ? Response.json({ id, account_id: id, ...ACCOUNTS[id] }) : Response.json({ status: 404 }, { status: 404 });
    // One page of the issuer's operations, its first or its latest: never its payments alone (they leave out claimable
    // balances), never more than a page.
    const order = url.searchParams.get("order");
    if (list !== "/operations" || (order !== "asc" && order !== "desc") || url.searchParams.get("limit") !== String(ISSUED_PAGE)) {
      world.wrongRequests.push(url.href);
    }
    const all = OPERATIONS[id] ?? [];
    const records = order === "desc" ? all.slice(-ISSUED_PAGE).reverse() : all.slice(0, ISSUED_PAGE);
    return Response.json({ _embedded: { records }, _links: { self: { href: url.href }, next: { href: url.href }, prev: { href: url.href } } });
  }
  if (url.host in TOMLS) {
    if (url.pathname !== "/.well-known/stellar.toml" || url.search !== "") world.wrongRequests.push(url.href);
    return new Response(TOMLS[url.host]);
  }
  if (url.host === "horizon-testnet.stellar.org" && url.pathname === "/assets") {
    if (!world.issuerListing) return new Response("down", { status: 503 });
    const issuer = url.searchParams.get("asset_issuer") ?? "";
    const all = (ISSUED[issuer] ?? []).map((a) => ({
      asset_type: a.code.length > 4 ? "credit_alphanum12" : "credit_alphanum4",
      asset_code: a.code,
      asset_issuer: issuer,
      paging_token: `${a.code}_${issuer}_${a.code.length > 4 ? "credit_alphanum12" : "credit_alphanum4"}`,
      accounts: { authorized: a.holders, authorized_to_maintain_liabilities: 0, unauthorized: 0 },
      balances: { authorized: a.balance ?? "0.0000000", authorized_to_maintain_liabilities: "0.0000000", unauthorized: a.frozen ?? "0.0000000" },
      claimable_balances_amount: a.claimable ?? "0.0000000",
      liquidity_pools_amount: a.pools ?? "0.0000000",
      contracts_amount: a.contracts ?? "0.0000000",
      _links: { toml: { href: "" } },
    }));
    // One asset's record (asset_code and asset_issuer): the search's check of its supply, and the directory's lookup
    // (no stellar.toml published). Horizon's code filter is exact: "foo" isn't "FOO".
    const code = url.searchParams.get("asset_code");
    if (code !== null) return Response.json({ _embedded: { records: all.filter((r) => r.asset_code === code) }, _links: {} });
    if (url.searchParams.get("limit") !== String(ISSUED_PAGE)) world.wrongRequests.push(url.href);
    world.issuerPages[issuer] = (world.issuerPages[issuer] ?? 0) + 1;
    // A page after the cursor, as Horizon pages: its next link carries the last record's paging token.
    const cursor = url.searchParams.get("cursor");
    const start = cursor ? all.findIndex((r) => r.paging_token === cursor) + 1 : 0;
    const records = all.slice(start, start + Number(url.searchParams.get("limit")));
    const next = new URL(url.href);
    next.searchParams.set("cursor", records.at(-1)?.paging_token ?? cursor ?? "");
    return Response.json({ _embedded: { records }, _links: { self: { href: url.href }, next: { href: next.href }, prev: { href: url.href } } });
  }
  if (url.host === "soroban-testnet.stellar.org") {
    const body = await req.json();
    return Response.json({ jsonrpc: "2.0", id: body.id, result: body.method === "simulateTransaction" ? simulate(body.params) : null });
  }
  return new Response("offline", { status: 503 });
}) as typeof fetch;

type Result = {
  id: string; kind: string; code: string; name: string | null; contract: string; classic: string | null; image?: string | null; verified: boolean;
  imitates?: string;
  held: boolean; phase?: string; nft?: string; decimals?: number; creator?: string; generation?: number; badges?: string[];
};

async function search(q: string): Promise<Result[]> {
  world.wrongRequests = [];
  const res = await handle(new Request(`http://127.0.0.1/functions/v1/lite/v1/assets?q=${encodeURIComponent(q)}&address=${ME}`));
  const body = await res.json();
  assertEquals([res.status, body.view], [200, "public"], q);
  assertEquals(world.wrongRequests, [], `${q}: the requests the search made`);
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
    {
      id: CAT, kind: "launch", code: "CAT", name: "Curve Cat", contract: CAT, classic: null, image: null, verified: true, phase: "curve", creator: LAUNCHER,
      generation: 2, held: true,
    },
  ]);
  assertEquals(await search(WAVE.toLowerCase()), [
    { id: WAVE, kind: "contract", code: "WAVE", name: "Wave", contract: WAVE, classic: null, verified: false, held: false, decimals: 6 },
  ]);
});

Deno.test("a launch carries its phase, its creator and its launchpad, by name or ticker: only a graduated one swaps", async () => {
  const found = await search("a");
  assertEquals(found.filter((r) => r.kind === "launch").map((r) => [r.id, r.phase, r.held, r.creator, r.generation]), [
    [CAT, "curve", true, LAUNCHER, 2],
    [GRAD, "graduated", false, LAUNCHER, 2],
    [C(34), "graduated", false, LAUNCHER, 1],
  ], "a launch no generation was recorded for is the retired v1 launchpad's");
});

Deno.test("a registry asset DyorHQ doesn't list says so, by its contract, its issuer or its code: the listed ones never", async () => {
  const issuer = BLEND.classic!.split(":")[1];
  for (const q of [BLEND.contract, issuer, BLEND.classic!]) {
    assertEquals((await search(q)).map((r) => [r.id, r.kind, r.verified, r.badges]), [["BUSDC", "registry", true, ["testAsset"]]], q);
  }
  const usdc = (await search("USDC")).filter((r) => r.kind === "registry");
  assertEquals(usdc.map((r) => [r.id, r.badges]), [["USDC", undefined], ["BUSDC", ["testAsset"]]], "Circle's USDC has no badge");
});

// ------------------------------------------------------------------------------------------------ issuers

Deno.test("an issuer finds what it issues: the account's trustline first, then what is in circulation, the largest supply first", async () => {
  world.issuersNamed.clear();
  const found = await search(ISSUER);
  assertEquals(found.map((r) => [r.id, r.kind, r.code, r.verified, r.held]), [
    [FOO, "classic", "FOO", false, true],
    [BAR, "classic", "BAR", false, false],
    [`POOL:${ISSUER}`, "classic", "POOL", false, false],
    [`SOR:${ISSUER}`, "classic", "SOR", false, false],
    [`CLAIM:${ISSUER}`, "classic", "CLAIM", false, false],
    [`ICE:${ISSUER}`, "classic", "ICE", false, false],
  ], "in liquidity pools, contracts, claimable balances or frozen trustlines it is issued all the same; never AAA, which only trustlines name");
  assertEquals(found[1].contract, new Asset("BAR", ISSUER).contractId(PASS), "its contract is its SAC");
  assert(!world.issuersNamed.has(ISSUER), "Horizon's whole list read: nothing else asked of the issuer");
  assertEquals(await search(ISSUER.toLowerCase()), found, "in any case");
});

Deno.test("the registry's issuer: its listed asset, never twice, and never a code it didn't issue, however many trustlines name it", async () => {
  const found = await search(CIRCLE);
  assertEquals(found.map((r) => [r.id, r.kind, r.verified, r.held]), [["USDC", "registry", true, true]], "no USDT, usdc or BTC by Circle");
});

Deno.test("an issuer's real asset after a page of codes nobody issued is still found, on Horizon's next page", async () => {
  world.issuerPages = {};
  assertEquals(ids(await search(CROWDED)), [`SRT:${CROWDED}`], "on Horizon's second page");
  assertEquals(world.issuerPages[CROWDED], 2, "a full page asks for the next; a short one ends it");
});

Deno.test("codes nobody issued never push out an asset its issuer's first operations paid out, however many come first", async () => {
  world.issuerPages = {};
  world.issuersNamed.clear();
  const found = await search(BURIED);
  assertEquals(found.map((r) => [r.id, r.kind, r.verified]), [[`SRT:${BURIED}`, "classic", false], [`PTH:${BURIED}`, "classic", false]],
    "a payment's asset and a path payment's source, the largest supply first; never Circle's USDC, paid to it");
  assertEquals(world.issuerPages[BURIED], ISSUED_PAGES, `Horizon's ${ISSUED_PAGE * ISSUED_PAGES} codes nobody issued read, never more pages`);
  assert(world.issuersNamed.has(BURIED), "its pages ended full: its own word is asked");
  assertEquals(ids(await search(`SRT:${BURIED}`)), [`SRT:${BURIED}`], "its CODE:G… finds it too");
});

Deno.test("codes nobody issued never push out an asset its issuer's stellar.toml publishes; only those it put in circulation show", async () => {
  world.issuerPages = {};
  assertEquals(ids(await search(PUBLISHED)), [`SRT:${PUBLISHED}`], "never FAKE, published but not in circulation, or another issuer's USDC");
  assertEquals(world.issuerPages[PUBLISHED], ISSUED_PAGES);
  assertEquals(ids(await search(ODD)), [], "a home domain that isn't a host name is never read (search() checks the toml's URL)");
});

Deno.test("an issuer's own assets its pages already read leave room for the one they didn't", async () => {
  world.issuerPages = {};
  const listed = PROLIFIC_LISTED.map((code) => `${code}:${PROLIFIC}`).reverse();
  assertEquals(ids(await search(PROLIFIC)), [`SRT:${PROLIFIC}`, ...listed],
    "SRT, the eleventh its stellar.toml names, found past the codes nobody issued, the largest supply first");
  assertEquals(world.issuerPages[PROLIFIC], ISSUED_PAGES);
});

Deno.test("codes nobody issued never push out an asset its issuer put in a claimable balance or minted through its SAC", async () => {
  world.issuerPages = {};
  assertEquals(ids(await search(CLAIMED)), [`SRT:${CLAIMED}`], "a claimable balance's, never the XLM one made out to it");
  assertEquals(ids(await search(MINTED)), [`SRT:${MINTED}`], "a SAC's mint, never Circle's USDC that moved beside it");
  assertEquals([world.issuerPages[CLAIMED], world.issuerPages[MINTED]], [ISSUED_PAGES, ISSUED_PAGES]);
});

Deno.test("codes nobody issued never push out an asset its issuer issued after its first operations, among its latest", async () => {
  world.issuerPages = {};
  assertEquals(ids(await search(LATE)), [`SRT:${LATE}`], `after ${ISSUED_PAGE + 50} payments others made to it`);
  assertEquals(world.issuerPages[LATE], ISSUED_PAGES);
});

Deno.test("an issuer search reads no further than its pages: an asset named only between the issuer's first and latest operations, which others' payments to it count among, isn't listed; its CODE:G… finds it", async () => {
  world.issuerPages = {};
  assertEquals(ids(await search(HIDDEN)), [], `after ${ISSUED_PAGE * ISSUED_PAGES} codes nobody issued: not read`);
  assertEquals(world.issuerPages[HIDDEN], ISSUED_PAGES);
  assertEquals(ids(await search(`SRT:${HIDDEN}`)), [`SRT:${HIDDEN}`], "its CODE:G… finds it all the same");
});

Deno.test("codes nobody issued never push out an asset its issuer's stellar.toml publishes, as many as the search lists", async () => {
  world.issuerPages = {};
  const found = await search(ANCHOR);
  assertEquals(ids(found), ANCHOR_ASSETS.map((code) => `${code}:${ANCHOR}`).reverse(),
    `all ${MAX_RESULTS} past ${ISSUED_PAGE * ISSUED_PAGES} codes nobody issued, the largest supply first`);
  assertEquals(world.issuerPages[ANCHOR], ISSUED_PAGES);
});

Deno.test("the assets an operation names as the issuer's own: every way Horizon writes one, never another issuer's or XLM", () => {
  const own = (code: string) => `${code}:${ISSUER}`;
  const record = (fields: Record<string, unknown>) => ownAssets(fields, ISSUER);
  assertEquals(record({ type: "payment", asset_type: "credit_alphanum4", asset_code: "AAA", asset_issuer: ISSUER }), [own("AAA")]);
  assertEquals(record(payment(`USDC:${CIRCLE}`, own("PTH"))), [own("PTH")], "a path payment's source side");
  assertEquals(record({ type: "manage_sell_offer", selling_asset_code: "SEL", selling_asset_issuer: ISSUER, buying_asset_type: "native" }), [own("SEL")]);
  assertEquals(record({ type: "manage_buy_offer", selling_asset_type: "native", buying_asset_code: "BUY", buying_asset_issuer: ISSUER }), [own("BUY")]);
  assertEquals(record(claimable(own("CLAIM"))), [own("CLAIM")]);
  assertEquals(record(claimable("native")), []);
  assertEquals(record({ type: "clawback", asset_code: "BACK", asset_issuer: ISSUER, from: ME }), [own("BACK")]);
  assertEquals(record({ type: "set_trust_line_flags", asset_code: "FLAG", asset_issuer: ISSUER, trustor: ME }), [own("FLAG")]);
  assertEquals(record(minted(own("SOR"))), [own("SOR")]);
  const sent = (code: string, from: string, type = "transfer") => ({
    type: "invoke_host_function",
    asset_balance_changes: [{ asset_type: "credit_alphanum4", asset_code: code, asset_issuer: ISSUER, type, from, to: ISSUER, amount: "0.0000000" }],
  });
  assertEquals(record(sent("OUT", ISSUER)), [own("OUT")], "sent from the issuer through its SAC");
  assertEquals(record(sent("BACK", ME, "clawback")), [own("BACK")], "clawed back through its SAC");
  assertEquals(record(sent("AAA", ME)), [], "another account's transfer through a SAC anyone may deploy: it may move nothing");
  assertEquals(record({ type: "invoke_host_function", asset_balance_changes: null }), [], "a contract call that moved nothing");
  assertEquals(record(payment(`USDC:${CIRCLE}`)), [], "another issuer's asset");
  assertEquals(record({ type: "create_account", starting_balance: "1.0000000" }), []);
});

Deno.test("an issuer Horizon can't list for now: the search still answers with what it knows", async () => {
  world.issuerListing = false;
  const warn = console.warn;
  console.warn = () => {};
  try {
    assertEquals(ids(await search(ISSUER)), [FOO], "the account's own trustline from it");
    assertEquals(ids(await search(CIRCLE)), ["USDC"]);
    assertEquals(ids(await search(FOO)), [FOO], "the account's own trustline, by its CODE:G…");
    assertEquals(ids(await search(BAR)), [], "an asset whose supply can't be checked: never shown");
  } finally {
    console.warn = warn;
    world.issuerListing = true;
  }
});

Deno.test("CODE:G… with its issuer in small letters finds the asset; a code typed in another case is another asset", async () => {
  assertEquals(ids(await search(`FOO:${ISSUER.toLowerCase()}`)), [FOO]);
  assertEquals(ids(await search(`BAR:${ISSUER.toLowerCase()}`)), [BAR], "issued, held elsewhere");
  assertEquals(ids(await search(`foo:${ISSUER}`)), [], "Stellar's foo isn't FOO, and nobody issued a foo");
  assertEquals(ids(await search(`USDC:${CIRCLE.toLowerCase()}`)), ["USDC"], "the registry's own");
});

Deno.test("CODE:G… or a SAC of a code nobody issued finds nothing, a real issuer's name on it or not", async () => {
  assertEquals(ids(await search(`USDT:${CIRCLE}`)), [], "no USDT by Circle");
  assertEquals(ids(await search(`AAA:${ISSUER}`)), [], "trustlines alone, however many");
  assertEquals(await search(AAA_SAC), [], "its SAC, deployed by anyone, is no more an asset");
  assertEquals((await search(BAR_SAC.toLowerCase())).map((r) => [r.id, r.kind, r.contract, r.verified]), [[BAR, "classic", BAR_SAC, false]],
    "an issued asset's SAC finds the asset");
});

// ------------------------------------------------------------------------------------------------ Moment coins

Deno.test("a graduated Moment's coin by its ticker, its Moment's name or title, or its address, with its Moment, decimals, creator and picture", async () => {
  const coin = {
    id: COIN, kind: "moment", code: "QAHOST", name: "DyorHQ Hosted Moment", contract: COIN, classic: null, image: `${MEDIA}/dusk.jpg`,
    verified: true, held: true, nft: NFT, decimals: 7, creator: ARTIST,
  };
  for (const q of ["qahost", "Hosted", "dusk", COIN, COIN.toLowerCase(), NFT, NFT.toLowerCase()]) assertEquals(await search(q), [coin], q);
  // The query keeps to the main stack's listed, graduated Moments with DyorHQ's metadata.
  const [q, ps] = world.momentQuery!;
  assert(q.includes("m.generation = 2 and m.contract = ? and m.listed and m.title is not null and m.state = 'graduated' and m.coin is not null"), q);
  assert(q.includes("m.coin = ? or m.nft = ?"), "its Moment's address finds it: search() checks no contract call reads the NFT as a token");
  assertEquals(ps[0], STACK);
});

Deno.test("a Moment's coin wears its Moment's picture: a video's poster, never the video, and a photo itself when no poster is recorded", async () => {
  const image = async (q: string) => (await search(q)).find((r) => r.kind === "moment")?.image;
  assertEquals(await image("SGDD"), `${MEDIA}/market-poster.jpg`, "a video's poster");
  assertEquals(await image("Circle Dollar"), `${MEDIA}/usdc.png`, "the photo");
  const bare = { ...MOMENTS[0], media_type: "video", media_url: `${MEDIA}/dusk.mp4`, poster_url: null };
  MOMENTS.push({ ...bare, coin: C(53), nft: C(54), symbol: "NOPIC", name: "No Picture" });
  try {
    assertEquals(await image("NOPIC"), null, "a video with no poster: none, never the video");
  } finally {
    MOMENTS.pop();
  }
});

Deno.test("a Moment's coin whose ticker reads as a listed asset's is a look-alike, as a launch's is: never verified", async () => {
  for (const q of ["USDC", "usdc", "Circle Dollar", FAKE_USDC]) {
    const coin = (await search(q)).find((r) => r.kind === "moment");
    assertEquals([coin?.id, coin?.code, coin?.verified, coin?.imitates], [FAKE_USDC, "USDC", false, "USDC"], q);
  }
  assertEquals((await search("USDC")).filter((r) => r.kind === "registry").map((r) => [r.id, r.verified]), [["USDC", true], ["BUSDC", true]],
    "the registry's own stay verified");
  assertEquals((await search("SGDD")).map((r) => [r.id, r.verified]), [[SGDD, true]], "any other ticker is verified");
  assert(!("imitates" in (await search("SGDD"))[0]), "and imitates nothing");
});

Deno.test("a look-alike names the ticker it reads as, not its own: a folded Moment coin's and a launch's alike", async () => {
  MOMENTS.push({ ...MOMENTS[0], coin: C(55), nft: C(56), symbol: "U5DC", name: "Accra Dollars", title: "Market day" });
  world.moreLaunches = [{ ...LAUNCHES[1], token: C(57), symbol: "X1M", name: "Stellar Lumens Two", look_alike: true }];
  try {
    const coin = (await search("U5DC")).find((r) => r.kind === "moment");
    assertEquals([coin?.code, coin?.verified, coin?.imitates], ["U5DC", false, "USDC"], "U5DC reads as USDC");
    const launch = (await search("X1M")).find((r) => r.kind === "launch");
    assertEquals([launch?.code, launch?.verified, launch?.imitates], ["X1M", false, "XLM"], "the indexer's verdict, naming XLM");
    assert((await search("CAT")).every((r) => !("imitates" in r)), "a launch that isn't one names nothing");
  } finally {
    MOMENTS.pop();
    world.moreLaunches = [];
  }
});

Deno.test("a Moment's coin is found however many launches match too: each kind lists up to the search's most", async () => {
  world.moreLaunches = Array.from({ length: MAX_RESULTS }, (_, i) => ({
    token: C(100 + i), symbol: `GH${i}`, name: `SGDD Ghana Coin ${i}`, look_alike: false, generation: 2, phase: "curve", completed: false,
    graduated: false, creator: LAUNCHER,
  }));
  try {
    for (const q of ["SGDD", "sgdd", "Ghana"]) {
      const found = await search(q);
      assertEquals(found.filter((r) => r.kind === "launch").length, MAX_RESULTS, `${q}: every launch the search lists`);
      assertEquals(found.filter((r) => r.kind === "moment").map((r) => r.id), [SGDD], `${q}: and the Moment's coin`);
    }
  } finally {
    world.moreLaunches = [];
  }
});

Deno.test("never a Moment still collecting (its coin's address is only predicted), another stack's, or one without DyorHQ's metadata", async () => {
  for (const q of ["WAIT", "Still Collecting", "OLDSTK", "BARE"]) assertEquals(await search(q), [], q);
  assertEquals(await search(C(58)), [], "the predicted address of a coin that doesn't exist yet, pasted");
});

Deno.test("never the coin of a Moment that expired: it was never made, and its address names no contract", async () => {
  for (const q of ["GONE", "Ended Early", "Never graduated", C(59), C(60)]) assertEquals(await search(q), [], q);
  const [q] = world.momentQuery!;
  assert(q.includes("m.state = 'graduated'"), q);
});
