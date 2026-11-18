// Recent Activity's whole history (docs/DESIGN-stellar-parity.md §6.10, §8.12.3; WP-43): the account's payments on the
// ledger that DyorHQ didn't make, read from Horizon (_shared/activity_chain.ts), merged with DyorHQ's own items
// (_shared/activity.ts), a page at a time:
// - each kind of Horizon payment reads as what it did for the account: a deposit from another wallet (a payment, a path
//   payment, an account created or merged into it, a Soroban call that paid it), a send, a swap; nothing for a payment
//   that moved none of its own; assets named as the registry names them, a look-alike by its issuer;
// - every transaction once: each of DyorHQ's in-app actions (swap, Earn, launch, send, the setup) is its
//   logged item, never also its Horizon record (by hash, a fee bump's inner hash, a bridge transfer's Stellar side);
// - pages: every item once and in order across pages, when Horizon's pages are mostly DyorHQ's own records, when they
//   are all DyorHQ's own, and when DyorHQ's log and its older transfers together pass a page; a page that lists nothing
//   still has its next one; a payment that arrives after the listing started waits for the next first page; Horizon
//   down leaves DyorHQ's items, said;
// - an anchor transfer from before decision 7 lists once: the ledger's payment while the ledger is read, its own row
//   (with no transaction) otherwise;
// - filters: Deposits and Withdrawals take the ledger's payments, Earn never asks Horizon; a row an earlier API logged
//   in a section that is gone lists as the account's, in its own words; a bad cursor or onchain is 400;
// - the payload of a page with the ledger's payments is the API contract's fixture (activity.onchain.json). A fixture
//   changed on purpose is recorded again, and the diff shows what changed:
//   FIXTURES_RECORD=1 deno test -A --config backend/supabase/functions/deno.json backend/tests/unit/activity_chain.test.ts
import { Keypair, StrKey } from "@stellar/stellar-sdk";
import { assert, assertEquals, assertThrows } from "jsr:@std/assert@1";
import { fakeSql, type Row, setTestEnv } from "../fixtures/routes/harness.ts";

setTestEnv();
const { replaceSql } = await import("../../supabase/functions/_shared/db.ts");
const { signJwt } = await import("../../supabase/functions/_shared/auth.ts");
const { TESTNET } = await import("../../supabase/functions/_shared/networks.ts");
const { forgetReferencePrices } = await import("../../supabase/functions/_shared/refprices.ts");
const { ApiError } = await import("../../supabase/functions/_shared/http.ts");
const chain = await import("../../supabase/functions/_shared/activity_chain.ts");
const { activityPage, cursorArg, encodeCursor, kindArg } = await import("../../supabase/functions/_shared/activity.ts");
const { handle } = await import("../../supabase/functions/lite/index.ts");

const seeded = (byte: number) => Keypair.fromRawEd25519Seed(new Uint8Array(32).fill(byte) as any).publicKey();
const C = (n: number) => StrKey.encodeContract(new Uint8Array(32).fill(n) as any);
const ME = seeded(41);
const FRIEND = seeded(42);
const FRIENDBOT = seeded(43);
/** An anchor's account, which paid a cash deposit before decision 7. */
const ANCHOR = seeded(45);
const XLM = TESTNET.assets.find((a) => a.id === "XLM")!;
const USDC = TESTNET.assets.find((a) => a.id === "USDC")!;
const USDC_CLASSIC = USDC.classic!;
const USDC_ISSUER = USDC_CLASSIC.split(":")[1];
/** An issuer that isn't the registry's, with a "USDC" of its own. */
const FAKE_ISSUER = seeded(44);
const POOL = TESTNET.contracts.blendPools[0].id;
const ECAT = C(51);
const short = (a: string) => `${a.slice(0, 4)}…${a.slice(-4)}`;
const hash = (n: number) => n.toString(16).padStart(64, "0");
const NOW = Date.parse("2026-10-19T12:00:00.000Z");
const minutesAgo = (m: number) => new Date(NOW - m * 60_000);

// ------------------------------------------------------------------------------------------------ the seeded world

const world = {
  /** lite.tx_log. */
  logged: [] as Row[],
  /** lite.bridge_transfers. */
  bridges: [] as Row[],
  /** lite.anchor_transfers. */
  cash: [] as Row[],
  /** Horizon's payments of ME, any order (Horizon's own is by paging token). */
  payments: [] as Record<string, unknown>[],
  horizonDown: false,
  /** Horizon reads made, with their cursor. */
  horizonReads: [] as (string | null)[],
};

function reset(): void {
  Object.assign(world, { logged: [], bridges: [], cash: [], payments: [], horizonDown: false, horizonReads: [] });
  forgetReferencePrices();
}

const ms = (v: unknown) => new Date(v as string).getTime();

/** lite.tx_log read as activity.ts reads it: the account's rows, the filters it names, after the cursor, in its order. */
function txLog(q: string, ps: unknown[]): Row[] {
  let i = 0;
  const user = ps[i++];
  let rows = world.logged.filter((r) => r.address === user);
  if (q.includes("and coalesce(t.section, 'account') = ?")) {
    const section = ps[i++];
    rows = rows.filter((r) => (r.section ?? "account") === section);
  }
  if (q.includes("and t.kind = any(?::text[])")) {
    const kinds = ps[i++] as string[];
    rows = rows.filter((r) => kinds.includes(String(r.kind)));
  }
  if (q.includes("and t.created_at > ?")) {
    const since = (ps[i++] as Date).getTime();
    rows = rows.filter((r) => ms(r.created_at) > since);
  }
  if (q.includes("and t.status = 'success'")) rows = rows.filter((r) => r.status === "success");
  if (q.includes(`and (date_trunc('milliseconds', t.created_at), t.hash collate "C") < (?::timestamptz, ? collate "C")`)) {
    const at = ms(ps[i++]);
    const id = String(ps[i++]);
    rows = rows.filter((r) => ms(r.created_at) < at || (ms(r.created_at) === at && String(r.hash) < id));
  }
  const limit = Number(ps[ps.length - 1]);
  return rows.sort((a, b) => ms(b.created_at) - ms(a.created_at) || (String(a.hash) < String(b.hash) ? 1 : -1)).slice(0, limit);
}

/** A table of transfers beside the log (lite.bridge_transfers `b` by direction, lite.anchor_transfers `c` by kind) read
 *  as activity.ts reads it: the account's rows, the filters it names, after the cursor, in its order. */
function transfers(table: Row[], t: "b" | "c", kindColumn: string, q: string, ps: unknown[]): Row[] {
  let i = 0;
  const user = ps[i++];
  let rows = table.filter((r) => r.address === user);
  if (q.includes(`and ${t}.${kindColumn} = any(?::text[])`)) {
    const kinds = ps[i++] as string[];
    rows = rows.filter((r) => kinds.includes(String(r[kindColumn])));
  }
  // An anchor transfer while the ledger is listed: only one that moved nothing on Stellar.
  if (q.includes(`and ((c.kind = 'deposit' and c.status <> all(?::text[])) or (c.kind = 'withdraw' and c.status = any(?::text[])))`)) {
    const paid = ps[i++] as string[];
    const unpaid = ps[i++] as string[];
    rows = rows.filter((r) => r.kind === "deposit" ? !paid.includes(String(r.status)) : unpaid.includes(String(r.status)));
  }
  if (q.includes(`and ${t}.created_at > ?`)) {
    const since = (ps[i++] as Date).getTime();
    rows = rows.filter((r) => ms(r.created_at) > since);
  }
  if (q.includes(`and ${t}.status = 'completed'`)) rows = rows.filter((r) => r.status === "completed");
  if (q.includes(`and (date_trunc('milliseconds', ${t}.created_at), ${t}.id::text collate "C") < (?::timestamptz, ? collate "C")`)) {
    const at = ms(ps[i++]);
    const id = String(ps[i++]);
    rows = rows.filter((r) => ms(r.created_at) < at || (ms(r.created_at) === at && String(r.id) < id));
  }
  const limit = Number(ps[ps.length - 1]);
  return rows.sort((a, b) => ms(b.created_at) - ms(a.created_at) || (String(a.id) < String(b.id) ? 1 : -1)).slice(0, limit);
}

replaceSql(fakeSql((q, ps) => {
  if (q === "select 1 from lite.testers where address = ? and revoked_at is null") return [{ "?column?": 1 }];
  if (q === "select ref, usd, source, market, change_24h, volume_24h_usd, quoted_at from lite.ref_quotes") {
    // Quoted at the real clock, which the route reads: a quote older than 24 hours prices nothing, so one stamped
    // with the fixtures' NOW would stop pricing the day after it.
    const quotedAt = new Date();
    return [
      { ref: "XLM", usd: "0.2", source: "kraken", market: "Kraken XLM/USD", change_24h: "0", volume_24h_usd: "1", quoted_at: quotedAt },
      { ref: "USDC", usd: "1", source: "kraken", market: "Kraken USDC/USD", change_24h: "0", volume_24h_usd: "1", quoted_at: quotedAt },
    ];
  }
  if (q.startsWith("select hash, address, kind, intent, status, ledger, created_at, section, fee_charged, fee_payer, result from lite.tx_log t where t.address = ?")) {
    return txLog(q, ps);
  }
  if (q.startsWith("select id, direction, amount, status, source_tx, dest_tx, created_at from lite.bridge_transfers b where b.address = ?")) {
    return transfers(world.bridges, "b", "direction", q, ps);
  }
  if (q.startsWith("select id, anchor, kind, asset, amount, status, created_at from lite.anchor_transfers c where c.address = ?")) {
    return transfers(world.cash, "c", "kind", q, ps);
  }
  if (q.startsWith("select * from lite.launches where token = any(")) {
    return (ps[0] as string[]).includes(ECAT) ? [{ token: ECAT, symbol: "ECAT", name: "E2E Cat", quote: XLM.contract, creator: ME, created_at: minutesAgo(600), last_price: "0.00001", price: "0.00001" }] : [];
  }
  if (q.startsWith("select t.hash as h, t.inner_hash as i from lite.tx_log t where t.address = ?")) {
    const [user, hashes] = ps as [string, string[]];
    const logged = world.logged.filter((r) => r.address === user && (hashes.includes(String(r.hash)) || hashes.includes(String(r.inner_hash))))
      .map((r) => ({ h: r.hash, i: r.inner_hash ?? null }));
    const bridged = world.bridges.filter((b) => b.address === user).map((b) => ({ h: String(b.source_tx ?? "").replace(/^0x/, ""), i: String(b.dest_tx ?? "").replace(/^0x/, "") }))
      .filter((b) => hashes.includes(b.h) || hashes.includes(b.i));
    return [...logged, ...bridged];
  }
  throw new Error(`unexpected query: ${q}`);
}));

/** Horizon's `/accounts/ME/payments`: newest first, after ?cursor=, at most ?limit=. */
globalThis.fetch = (async (input: string | URL | Request) => {
  const url = new URL(input instanceof Request ? input.url : String(input));
  if (url.host === "horizon-testnet.stellar.org" && url.pathname === `/accounts/${ME}/payments`) {
    world.horizonReads.push(url.searchParams.get("cursor"));
    if (world.horizonDown) return new Response("down", { status: 503 });
    assertEquals(url.searchParams.get("order"), "desc");
    const cursor = url.searchParams.get("cursor");
    const records = [...world.payments]
      .sort((a, b) => (BigInt(String(b.paging_token)) > BigInt(String(a.paging_token)) ? 1 : -1))
      .filter((r) => cursor === null || BigInt(String(r.paging_token)) < BigInt(cursor))
      .slice(0, Number(url.searchParams.get("limit")));
    return Response.json({ _links: {}, _embedded: { records } });
  }
  return new Response("offline", { status: 503 });
}) as typeof fetch;

// ------------------------------------------------------------------------------------------------ rows and records

let token = 1_000_000;
/** A Horizon payment record at `when`, its paging token in time order. */
function payment(when: Date, fields: Record<string, unknown>): Record<string, unknown> {
  token += 1;
  const id = String(BigInt(when.getTime()) * 4096n + BigInt(token % 4096));
  return { id, paging_token: id, transaction_successful: true, created_at: when.toISOString().replace(/\.\d{3}Z$/, "Z"), ...fields };
}
const pay = (when: Date, tx: string, from: string, to: string, amount: string, asset: Record<string, string> = { asset_type: "native" }) =>
  payment(when, { type: "payment", transaction_hash: tx, source_account: from, from, to, amount, ...asset });
const sacMove = (when: Date, tx: string, source: string, changes: Record<string, string>[]) =>
  payment(when, { type: "invoke_host_function", transaction_hash: tx, source_account: source, asset_balance_changes: changes });
const usdc = { asset_type: "credit_alphanum4", asset_code: "USDC", asset_issuer: USDC_ISSUER };

/** A transaction DyorHQ logged for ME. */
function tx(n: number, kind: string, when: Date, intent: Record<string, unknown>, extra: Row = {}): Row {
  return {
    hash: hash(n),
    inner_hash: hash(n),
    address: ME,
    kind,
    intent: { kind, summary: kind, spend: {}, ...intent },
    status: "success",
    ledger: 1000 + n,
    created_at: when,
    section: kind === "swap" || kind === "payment" ? "spot" : kind.startsWith("earn_") ? "earn" : kind.startsWith("launch_") ? "launch" : "account",
    fee_charged: "41210",
    fee_payer: "user",
    result: null,
    ...extra,
  };
}

/** A UUID, as lite.bridge_transfers' and lite.anchor_transfers' ids are. */
const uuid = (n: number) => `00000000-0000-4000-8000-${n.toString(16).padStart(12, "0")}`;

/** A bridge transfer of ME's to Monad, from before the Bridge was removed from Stellar: its Stellar side is `hash(n)`. */
function bridge(n: number, when: Date, extra: Row = {}): Row {
  return { id: uuid(n), address: ME, direction: "stellar_to_monad", amount: "10000000", status: "completed", source_tx: hash(n), dest_tx: null, created_at: when, ...extra };
}

/** A cash transfer of ME's with an anchor, from before decision 7: it names no Stellar transaction. */
function anchorTransfer(n: number, when: Date, extra: Row = {}): Row {
  return { id: uuid(n), address: ME, anchor: "testanchor.stellar.org", kind: "deposit", asset: "XLM", amount: "100", status: "completed", created_at: when, ...extra };
}

const RECORD = Deno.env.get("FIXTURES_RECORD") === "1";

/** `got` equals the API fixture `name`; FIXTURES_RECORD=1 writes it instead. */
async function matches(name: string, got: unknown): Promise<void> {
  const file = new URL(`../fixtures/api/${name}.json`, import.meta.url);
  const text = JSON.stringify(got, null, 2) + "\n";
  if (RECORD) return await Deno.writeTextFile(file, text);
  assertEquals(JSON.parse(text), JSON.parse(await Deno.readTextFile(file)), name);
}

const userToken = await signJwt({ sub: ME, net: "testnet", aud: "dyorhq-lite", iss: "dyorhq-lite", exp: 4_102_444_800, iat: 1_760_400_000 });

async function ask(path: string) {
  const res = await handle(new Request(`http://127.0.0.1/functions/v1/lite/v1${path}`, {
    headers: { authorization: `Bearer ${userToken}`, "x-forwarded-for": "198.51.100.43" },
  }));
  return { status: res.status, body: await res.json() };
}

/** Every page of `path` (which has its own ?), following `next`: the items in order, the pages read and how many items
 *  each held. */
async function allPages(path: string): Promise<{ items: any[]; pages: number; sizes: number[] }> {
  const items: any[] = [];
  const sizes: number[] = [];
  let next: string | null = null;
  do {
    const r = await ask(`${path}${next ? `&cursor=${next}` : ""}`);
    assertEquals(r.status, 200, JSON.stringify(r.body));
    items.push(...r.body.items);
    sizes.push(r.body.items.length);
    next = r.body.next;
    assert(sizes.length < 200, "the listing ends");
  } while (next);
  return { items, pages: sizes.length, sizes };
}

// ------------------------------------------------------------------------------------------------ what a payment did

Deno.test("each kind of Horizon payment reads as what it did for the account", () => {
  const at = minutesAgo(1);
  const move = (r: Record<string, unknown>) => chain.chainMove(r as any, ME);
  // A payment from another wallet: a deposit; to another: a send; to itself: nothing.
  assertEquals(move(pay(at, hash(1), FRIEND, ME, "25.0000000")), { kind: "deposit", ins: [{ asset: "native", units: 250_000_000n, party: FRIEND }], outs: [] });
  assertEquals(move(pay(at, hash(1), ME, FRIEND, "1.5000000", usdc)), { kind: "payment", ins: [], outs: [{ asset: USDC_CLASSIC, units: 15_000_000n, party: FRIEND }] });
  assertEquals(move(pay(at, hash(1), ME, ME, "1.0000000")), null);
  // Friendbot's or anyone's creation of the account, and a merge into it (no amount on Horizon's record).
  assertEquals(move(payment(at, { type: "create_account", transaction_hash: hash(1), account: ME, funder: FRIENDBOT, starting_balance: "10000.0000000" }))?.ins,
    [{ asset: "native", units: 100_000_000_000n, party: FRIENDBOT }]);
  assertEquals(move(payment(at, { type: "create_account", transaction_hash: hash(1), account: FRIEND, funder: ME, starting_balance: "2.0000000" }))?.kind, "payment");
  assertEquals(move(payment(at, { type: "account_merge", transaction_hash: hash(1), account: FRIEND, into: ME })), {
    kind: "deposit",
    ins: [{ asset: "native", units: null, party: FRIEND }],
    outs: [],
  });
  // A path payment to itself is a swap; from another wallet, a deposit of what arrived.
  const path = { type: "path_payment_strict_send", transaction_hash: hash(1), amount: "2.0000000", ...usdc, source_amount: "10.0000000", source_asset_type: "native" };
  assertEquals(move(payment(at, { ...path, from: ME, to: ME })), {
    kind: "swap",
    ins: [{ asset: USDC_CLASSIC, units: 20_000_000n, party: null }],
    outs: [{ asset: "native", units: 100_000_000n, party: null }],
  });
  assertEquals(move(payment(at, { ...path, from: FRIEND, to: ME }))?.ins, [{ asset: USDC_CLASSIC, units: 20_000_000n, party: FRIEND }]);
  // A Soroban call: what it paid the account, what it took, both (a pool's swap), or none of the account's.
  const pool = C(60);
  const sac = (from: string, to: string, amount: string, asset = usdc) => ({ ...asset, type: "transfer", from, to, amount });
  assertEquals(move(sacMove(at, hash(1), FRIEND, [sac(FRIEND, ME, "3.0000000")]))?.kind, "deposit");
  assertEquals(move(sacMove(at, hash(1), ME, [sac(ME, pool, "3.0000000")])), { kind: "payment", ins: [], outs: [{ asset: USDC_CLASSIC, units: 30_000_000n, party: pool }] });
  assertEquals(move(sacMove(at, hash(1), ME, [sac(ME, pool, "3.0000000"), sac(pool, ME, "14.0000000", { asset_type: "native" } as any)]))?.kind, "swap");
  assertEquals(move(sacMove(at, hash(1), FRIEND, [sac(FRIEND, pool, "3.0000000")])), null);
  assertEquals(move(payment(at, { type: "change_trust", transaction_hash: hash(1) })), null);
});

Deno.test("a payment's item names assets as the registry does, a look-alike by its issuer, and links its transaction", () => {
  const at = new Date(Date.parse("2026-10-19T11:59:00.000Z"));
  const refs = { XLM: { usd: 0.2 }, USDC: { usd: 1 } } as any;
  const deposit = chain.chainItem(pay(at, hash(7), FRIEND, ME, "25.0000000") as any, ME, TESTNET, refs)!;
  assertEquals(deposit, {
    type: "chain",
    id: deposit.id,
    kind: "deposit",
    status: "success",
    at: "2026-10-19T11:59:00.000Z",
    section: "account",
    hash: hash(7),
    feeCharged: null,
    feePayer: "external",
    ref: null,
    summary: "Received 25 XLM",
    display: { asset: "XLM", amount: "25", from: FRIEND },
    result: null,
    symbol: "XLM",
    name: "Stellar Lumens",
    title: "Received XLM",
    subtitle: `25 XLM from ${short(FRIEND)}`,
    usd: 5,
  });
  const sent = chain.chainItem(pay(at, hash(8), ME, FRIEND, "1.5000000", usdc) as any, ME, TESTNET, refs)!;
  assertEquals([sent.kind, sent.section, sent.feePayer, sent.title, sent.subtitle, sent.display, sent.usd], [
    "payment", "spot", "user", "Sent USDC", `1.5 USDC to ${short(FRIEND)}`, { asset: "USDC", amount: "1.5", to: FRIEND }, 1.5,
  ]);
  // Another issuer's "USDC" never passes for the registry's: its code with its issuer, and no dollar value.
  const fake = chain.chainItem(pay(at, hash(9), FRIEND, ME, "100.0000000", { ...usdc, asset_issuer: FAKE_ISSUER }) as any, ME, TESTNET, refs)!;
  assertEquals([fake.title, fake.symbol, fake.name, fake.usd], [`Received USDC:${short(FAKE_ISSUER)}`, `USDC:${short(FAKE_ISSUER)}`, null, null]);
  // Any other issuer's asset by its code.
  const other = chain.chainItem(pay(at, hash(10), FRIEND, ME, "4.0000000", { ...usdc, asset_code: "BREAD", asset_type: "credit_alphanum12", asset_issuer: FAKE_ISSUER }) as any, ME, TESTNET, refs)!;
  assertEquals([other.title, other.usd], ["Received BREAD", null]);
  // A swap outside DyorHQ, worded as DyorHQ's swaps are: what it spent, in base units, and what it brought.
  const swap = chain.chainItem(payment(at, {
    type: "path_payment_strict_send", transaction_hash: hash(11), from: ME, to: ME, source_account: ME, amount: "2.0000000", ...usdc, source_amount: "10.0000000", source_asset_type: "native",
  }) as any, ME, TESTNET, refs)!;
  assertEquals([swap.kind, swap.title, swap.subtitle, swap.display, swap.result, swap.usd], [
    "swap", "Swapped", "XLM → USDC", { sell: "XLM", buy: "USDC", amountIn: "100000000" }, { amountOut: "20000000" }, 2,
  ]);
  // A merge's amount isn't known: the asset alone.
  const merge = chain.chainItem(payment(at, { type: "account_merge", transaction_hash: hash(12), account: FRIEND, into: ME, source_account: FRIEND }) as any, ME, TESTNET, refs)!;
  assertEquals([merge.title, merge.subtitle, merge.display, merge.usd], ["Received XLM", `XLM from ${short(FRIEND)}`, { asset: "XLM", amount: null, from: FRIEND }, null]);
  // A record without a transaction hash links nothing: it isn't listed.
  assertEquals(chain.chainItem(pay(at, "nope", FRIEND, ME, "1.0000000") as any, ME, TESTNET, refs), null);
});

// ------------------------------------------------------------------------------------------------ every transaction once

/** One of each action DyorHQ settles in the app, logged, newest first, with the Horizon records the ledger keeps of
 *  those that moved money; and a deposit from another wallet between them. */
function everyAction(): { inApp: string[]; deposit: Date } {
  const at = (m: number) => minutesAgo(m);
  const actions: [string, Record<string, unknown>, Row?][] = [
    ["swap", { spend: { [XLM.contract]: "100000000" }, receive: { [USDC.contract]: "18843366" }, display: { venue: "soroswap", sell: "XLM", buy: "USDC", amountIn: "100000000", minOut: "18843366" } }, { result: { amountOut: "18938032" } }],
    ["earn_deposit", { spend: { [XLM.contract]: "500000000" }, calls: [{ contract: POOL, fn: "submit" }], display: { asset: "XLM", amount: "500000000", pool: "TestnetV2" } }],
    ["earn_withdraw", { receive: { [XLM.contract]: "100000000" }, calls: [{ contract: POOL, fn: "submit" }], display: { asset: "XLM", amount: "100000000", pool: "TestnetV2" } }],
    ["launch_create", { display: { symbol: "ECAT", name: "E2E Cat", quote: "XLM", initialBuy: "0" } }],
    ["launch_buy", { spend: { [XLM.contract]: "500000000" }, display: { token: ECAT, symbol: "ECAT", quote: "XLM", amount: "500000000", minOut: "1" } }, { result: { amountOut: "12000000000000" } }],
    ["launch_sell", { spend: { [ECAT]: "1000000000000" }, display: { token: ECAT, symbol: "ECAT", quote: "XLM", amount: "1000000000000", minOut: "1" } }, { result: { amountOut: "40000000" } }],
    ["launch_claim", { display: { token: ECAT, symbol: "ECAT", quote: "XLM", amount: "12000000" } }, { result: { amountOut: "12000000" } }],
    ["payment", { spend: { [XLM.contract]: "125000000" }, display: { asset: "XLM", amount: "12.5", to: FRIEND, memo: null }, to: FRIEND }],
    ["trust", { trust: [USDC.classic], display: { asset: "USDC" } }],
    ["faucet", { display: { amount: "10000" } }, { fee_payer: "external", section: "account" }],
  ];
  const inApp: string[] = [];
  actions.forEach(([kind, intent, extra], k) => {
    const when = at(10 * (k + 1));
    const row = tx(100 + k, kind, when, intent, extra);
    world.logged.push(row);
    inApp.push(String(row.hash));
    // What the ledger keeps of it: a payment record for each that moved a classic asset to or from the account.
    const h = String(row.hash);
    if (kind === "payment") world.payments.push(pay(when, h, ME, FRIEND, "12.5000000"));
    else if (kind === "faucet") world.payments.push(payment(when, { type: "account_merge", transaction_hash: h, account: FRIENDBOT, into: ME, source_account: FRIENDBOT }));
    else if (kind === "swap") world.payments.push(sacMove(when, h, ME, [{ asset_type: "native", type: "transfer", from: ME, to: C(70), amount: "10.0000000" }, { ...usdc, type: "transfer", from: C(70), to: ME, amount: "1.8938032" }]));
    else if (kind === "earn_deposit" || kind === "launch_buy" || kind === "launch_create") world.payments.push(sacMove(when, h, ME, [{ asset_type: "native", type: "transfer", from: ME, to: C(71), amount: "50.0000000" }]));
    else if (kind === "earn_withdraw" || kind === "launch_sell" || kind === "launch_claim") world.payments.push(sacMove(when, h, ME, [{ asset_type: "native", type: "transfer", from: C(71), to: ME, amount: "4.0000000" }]));
  });
  // A sponsored starter swap is logged by its fee bump; Horizon may name its inner transaction.
  const bumped = tx(200, "swap", at(5), actions[0][1], { hash: hash(200), inner_hash: hash(201), result: { amountOut: "1" } });
  world.logged.push(bumped);
  inApp.push(hash(200));
  world.payments.push(sacMove(at(5), hash(201), ME, [{ asset_type: "native", type: "transfer", from: ME, to: C(70), amount: "1.0000000" }]));
  // And from another wallet, between them.
  const deposit = at(45);
  world.payments.push(pay(deposit, hash(300), FRIEND, ME, "25.0000000"));
  return { inApp, deposit };
}

Deno.test("Recent Activity lists a deposit from another wallet, and each action settled in the app exactly once", async () => {
  reset();
  const { inApp, deposit } = everyAction();
  const { items, pages } = await allPages("/activity?onchain=1");
  assertEquals(pages, 1);
  // Every in-app action once, by its own logged item; the deposit once, as the ledger's.
  const byHash = new Map<string, any[]>();
  for (const i of items) byHash.set(i.hash, [...(byHash.get(i.hash) ?? []), i]);
  for (const h of inApp) assertEquals(byHash.get(h)?.map((i) => i.type), ["tx"], `${h}: one item, DyorHQ's`);
  assertEquals(byHash.get(hash(201)), undefined, "a fee bump's inner transaction is the bump's item");
  assertEquals(items.length, inApp.length + 1);
  assertEquals(new Set(items.map((i) => i.id)).size, items.length, "ids are unique");
  const received = byHash.get(hash(300))!;
  assertEquals(received.map((i) => [i.type, i.kind, i.section, i.title, i.subtitle, i.at]), [
    ["chain", "deposit", "account", "Received XLM", `25 XLM from ${short(FRIEND)}`, deposit.toISOString()],
  ]);
  // Newest first, the ledger's deposit in its place among DyorHQ's.
  assertEquals(items.map((i) => i.at), [...items.map((i) => i.at)].sort().reverse());
  // Without ?onchain=1: DyorHQ's items alone, and Horizon isn't asked.
  world.horizonReads = [];
  const r = await ask("/activity");
  assertEquals([r.body.items.length, r.body.next, "onchain" in r.body, world.horizonReads.length], [inApp.length, null, false, 0]);
});

Deno.test("a row an earlier API logged in a section that is gone lists as the account's, in its own words", async () => {
  reset();
  // lite.tx_log keeps what was logged: a kind and a section this API no longer has.
  world.logged.push(tx(400, "moment_collect", minutesAgo(5), { summary: "Collect 1 edition of Harbour lights", spend: { [USDC.contract]: "50000000" } }, { section: "moments" }));
  const r = await ask("/activity");
  assertEquals(r.status, 200);
  assertEquals(r.body.items.map((i: any) => [i.kind, i.section, i.summary, i.status]), [["moment_collect", "account", "Collect 1 edition of Harbour lights", "success"]]);
});

Deno.test("GET /v1/activity is activity.disperse.json for a dispersal: one item per batch with its recipients, never also the ledger's", async () => {
  reset();
  const payouts = [{ to: FRIEND, amount: "1250000000" }, { to: ANCHOR, amount: "2500000000" }, { to: ECAT, amount: "300000000" }];
  const intent = (list: typeof payouts, batch: number) => ({
    summary: `Send ${batch === 1 ? "405" : "30"} USDC to ${list.length} recipients`,
    spend: { [USDC.contract]: list.reduce((n, p) => n + BigInt(p.amount), 0n).toString() },
    calls: [{ contract: C(60), fn: "disperse" }],
    payouts: list,
    display: { asset: "USDC", total: batch === 1 ? "405" : "30", count: list.length, batch, batches: 2 },
  });
  world.logged = [
    // Logged as every step is now: DyorHQ's sponsor paid its network fee.
    tx(401, "disperse", minutesAgo(9), intent(payouts, 1), { section: "spot", step_kind: "disperse", fee_payer: "sponsor", result: { amountOut: "4050000000" } }),
    tx(402, "disperse", minutesAgo(8), intent([payouts[2]], 2), { section: "spot", step_kind: "disperse", fee_payer: "sponsor", result: { amountOut: "300000000" } }),
  ];
  // The ledger shows each batch's transfers as one call of the user's: DyorHQ's own item stands for it.
  const moved = (to: string, amount: string) => ({ ...usdc, type: "transfer", from: ME, to, amount });
  world.payments = [
    sacMove(minutesAgo(9), hash(401), ME, [moved(FRIEND, "125.0000000"), moved(ANCHOR, "250.0000000"), moved(ECAT, "30.0000000")]),
    sacMove(minutesAgo(8), hash(402), ME, [moved(ECAT, "30.0000000")]),
  ];
  const r = await ask("/activity?onchain=1");
  assertEquals(r.status, 200, JSON.stringify(r.body));
  await matches("activity.disperse", r.body);
  assertEquals(r.body.items.map((i: any) => [i.type, i.kind, i.section, i.title, i.subtitle, i.symbol, i.usd, i.payouts]), [
    ["tx", "disperse", "spot", "Sent USDC", "30 USDC to 1 recipient", "USDC", 30, [payouts[2]]],
    ["tx", "disperse", "spot", "Sent USDC", "405 USDC to 3 recipients", "USDC", 405, payouts],
  ]);
  // The Spot section and the kind's own filter list them; a row whose intent lists no recipients says none.
  assertEquals((await ask("/activity?section=spot&kind=disperse")).body.items.length, 2);
  world.logged = [tx(403, "disperse", minutesAgo(7), { ...intent(payouts, 1), payouts: undefined }, { section: "spot" })];
  world.payments = [];
  const bare = (await ask("/activity")).body.items[0];
  assertEquals([bare.title, bare.subtitle, bare.payouts], ["Sent USDC", "405 USDC to 3 recipients", null]);
});

Deno.test("a bridge transfer's Stellar transaction is its transfer's item, never also the ledger's", async () => {
  reset();
  // From Monad: the keeper's mint on Stellar is the transfer's transaction.
  world.bridges = [bridge(400, minutesAgo(3), { direction: "monad_to_stellar", source_tx: `0x${"ab".repeat(32)}`, dest_tx: hash(400) })];
  world.payments = [sacMove(minutesAgo(3), hash(400), C(80), [{ ...usdc, type: "mint", to: ME, amount: "12.5000000" }]), pay(minutesAgo(4), hash(401), FRIEND, ME, "1.0000000")];
  const r = await ask("/activity?onchain=1");
  assertEquals(r.body.items.map((i: any) => [i.type, i.hash]), [["bridge", hash(400)], ["chain", hash(401)]]);
  assertEquals(r.body.onchain, "read");
});

Deno.test("an anchor transfer from before decision 7 lists once: the ledger's payment while the ledger is read", async () => {
  reset();
  // A cash deposit: the anchor paid the account on Stellar; DyorHQ's row of it names no transaction.
  world.cash = [anchorTransfer(500, minutesAgo(30))];
  world.payments = [pay(minutesAgo(29), hash(500), ANCHOR, ME, "100.0000000")];
  const rows = (r: { body: any }) => r.body.items.map((i: any) => [i.type, i.kind, i.title, i.hash]);
  const ledgers = [["chain", "deposit", "Received XLM", hash(500)]];
  assertEquals(rows(await ask("/activity?onchain=1&kind=deposit,faucet")), ledgers, "Deposits: once, with its transaction");
  assertEquals(rows(await ask("/activity?onchain=1")), ledgers, "All: once");
  // DyorHQ's alone (Portfolio's, a section the ledger has none of, Horizon down): the transfer's own row, as before.
  const own = [["cash", "deposit", "Transaction", null]];
  assertEquals(rows(await ask("/activity")), own);
  assertEquals(rows(await ask("/activity?onchain=1&section=cash")), own);
  world.horizonDown = true;
  const warn = console.warn;
  console.warn = () => {};
  try {
    const down = await ask("/activity?onchain=1&kind=deposit,faucet");
    assertEquals([rows(down), down.body.onchain, down.body.next], [own, "failed", null]);
  } finally {
    console.warn = warn;
  }
});

Deno.test("an anchor transfer whose payment an earlier page listed doesn't list again once Horizon stops answering", async () => {
  reset();
  // Newest first: three swaps, the anchor's payment of a cash deposit (29 min), the deposit's own row (30 min), an older
  // swap (40 min), and more of other wallets' payments than one of Horizon's pages holds.
  for (const [n, m] of [[600, 1], [601, 2], [602, 3], [603, 40]] as const) {
    world.logged.push(tx(n, "swap", minutesAgo(m), { display: { sell: "XLM", buy: "USDC", amountIn: "10000000" } }));
    world.payments.push(sacMove(minutesAgo(m), hash(n), ME, [{ asset_type: "native", type: "transfer", from: ME, to: C(70), amount: "1.0000000" }]));
  }
  world.cash = [anchorTransfer(604, minutesAgo(30))];
  world.payments.push(pay(minutesAgo(29), hash(604), ANCHOR, ME, "100.0000000"));
  for (let k = 0; k < 120; k++) world.payments.push(pay(minutesAgo(50 + k), hash(6000 + k), FRIEND, ME, "1.0000000"));
  const kinds = (r: { body: any }) => r.body.items.map((i: any) => [i.type, i.hash]);
  const first = await ask("/activity?onchain=1&limit=4");
  assertEquals(kinds(first), [["tx", hash(600)], ["tx", hash(601)], ["tx", hash(602)], ["chain", hash(604)]], "the deposit as the ledger's payment");
  assertEquals(cursorArg(first.body.next)?.ledger, true, "the listing has listed the ledger's payments");
  world.horizonDown = true;
  const warn = console.warn;
  console.warn = () => {};
  try {
    const rest = await ask(`/activity?onchain=1&limit=4&cursor=${first.body.next}`);
    assertEquals([kinds(rest), rest.body.onchain, rest.body.next], [[["tx", hash(603)]], "failed", null], "the deposit's own row stays out: listed once");
  } finally {
    console.warn = warn;
  }
});

Deno.test("an anchor transfer that moved nothing on Stellar keeps its own row while the ledger is read", async () => {
  reset();
  world.cash = [
    // A withdrawal the account never paid in, and a deposit the anchor never paid out: the ledger has nothing of them.
    anchorTransfer(700, minutesAgo(10), { kind: "withdraw", status: "pending_user_transfer_start" }),
    anchorTransfer(701, minutesAgo(20), { status: "incomplete" }),
    // A deposit the anchor paid: the ledger's payment stands for it.
    anchorTransfer(702, minutesAgo(30)),
    // A withdrawal the account paid in: the ledger's payment to the anchor stands for it.
    anchorTransfer(703, minutesAgo(40), { kind: "withdraw", status: "completed" }),
  ];
  world.payments = [pay(minutesAgo(29), hash(702), ANCHOR, ME, "100.0000000"), pay(minutesAgo(39), hash(703), ME, ANCHOR, "50.0000000")];
  const r = await ask("/activity?onchain=1");
  assertEquals(r.body.items.map((i: any) => [i.type, i.kind, i.hash]), [
    ["cash", "withdraw", null],
    ["cash", "deposit", null],
    ["chain", "deposit", hash(702)],
    ["chain", "payment", hash(703)],
  ]);
  // Without the ledger every transfer is DyorHQ's own row, as before.
  const own = await ask("/activity");
  assertEquals(own.body.items.map((i: any) => [i.type, i.kind]), [["cash", "withdraw"], ["cash", "deposit"], ["cash", "deposit"], ["cash", "withdraw"]]);
});

// ------------------------------------------------------------------------------------------------ pages

/** 140 logged transactions, 100 of them on Horizon too, and 70 payments from other wallets between them: more than one
 *  of Horizon's pages, most of their records DyorHQ's own. */
function aLongHistory(): string[] {
  const expected: { at: number; id: string; key: string }[] = [];
  for (let k = 0; k < 140; k++) {
    const when = minutesAgo(3 + 7 * k);
    const row = tx(1000 + k, k % 3 ? "swap" : "payment", when, { display: { sell: "XLM", buy: "USDC", amountIn: "1", asset: "XLM", amount: "1", to: FRIEND } });
    world.logged.push(row);
    expected.push({ at: when.getTime(), id: String(row.hash), key: String(row.hash) });
    if (k < 100) world.payments.push(pay(when, String(row.hash), ME, FRIEND, "1.0000000"));
  }
  for (let k = 0; k < 70; k++) {
    const when = minutesAgo(5 + 13 * k);
    const p = pay(when, hash(5000 + k), FRIEND, ME, "2.0000000");
    world.payments.push(p);
    expected.push({ at: Date.parse(String(p.created_at)), id: String(p.id), key: hash(5000 + k) });
  }
  return expected.sort((a, b) => b.at - a.at || (a.id < b.id ? 1 : -1)).map((e) => e.key);
}

Deno.test("pages list every item once and in order, when most of Horizon's records are DyorHQ's own", async () => {
  reset();
  const expected = aLongHistory();
  for (const limit of [7, 50, 200]) {
    world.horizonReads = [];
    const { items, pages } = await allPages(`/activity?onchain=1&limit=${limit}`);
    assertEquals(items.map((i) => i.hash), expected, `limit ${limit}`);
    assert(pages >= Math.ceil(expected.length / limit), `limit ${limit}: ${pages} pages`);
    // Horizon is read from where the page before stopped: on from the first page, never from the top again.
    assertEquals(world.horizonReads.filter((c) => c === null).length, 1, `limit ${limit}: ${world.horizonReads.join(",")}`);
  }
});

Deno.test("pages list each of DyorHQ's items once when its log and its older transfers together pass a page", async () => {
  reset();
  // 30 logged transactions, and 20 bridge transfers and 6 anchor transfers between them from before the Bridge and cash
  // were removed: no read of one table fills a page of 40, the three together pass it.
  const listed: { at: number; id: string; type: string }[] = [];
  for (let k = 0; k < 30; k++) {
    const row = tx(2000 + k, "swap", minutesAgo(2 + 3 * k), { display: { sell: "XLM", buy: "USDC", amountIn: "1" } });
    world.logged.push(row);
    listed.push({ at: ms(row.created_at), id: String(row.hash), type: "tx" });
  }
  for (let k = 0; k < 20; k++) {
    const row = bridge(3000 + k, minutesAgo(3 + 4 * k));
    world.bridges.push(row);
    listed.push({ at: ms(row.created_at), id: String(row.id), type: "bridge" });
  }
  for (let k = 0; k < 6; k++) {
    const row = anchorTransfer(4000 + k, minutesAgo(4 + 11 * k));
    world.cash.push(row);
    listed.push({ at: ms(row.created_at), id: String(row.id), type: "cash" });
  }
  // Newest first, then by id, as the reads order their rows (some share their minute).
  const order = (types: string[]) => listed.filter((e) => types.includes(e.type)).sort((a, b) => b.at - a.at || (a.id < b.id ? 1 : -1)).map((e) => e.id);
  for (const limit of [40, 7]) {
    // DyorHQ's alone: every item. With the ledger read (it holds none of these here), the anchor transfers are its own.
    assertEquals((await allPages(`/activity?limit=${limit}`)).items.map((i) => i.id), order(["tx", "bridge", "cash"]), `limit ${limit}`);
    assertEquals((await allPages(`/activity?onchain=1&limit=${limit}`)).items.map((i) => i.id), order(["tx", "bridge"]), `onchain, limit ${limit}`);
  }
});

Deno.test("a page lists DyorHQ's items newer than anything Horizon has left to give, when every record it read was DyorHQ's own", async () => {
  reset();
  // 320 sends made in the app, each on Horizon too: more of DyorHQ's own records than a page reads of Horizon.
  for (let k = 0; k < 320; k++) {
    const when = minutesAgo(2 + k);
    const row = tx(6000 + k, "payment", when, { display: { asset: "XLM", amount: "1", to: FRIEND } });
    world.logged.push(row);
    world.payments.push(pay(when, String(row.hash), ME, FRIEND, "1.0000000"));
  }
  const first = await ask("/activity?onchain=1&limit=40");
  assertEquals([first.body.items.length, first.body.items.every((i: any) => i.type === "tx"), typeof first.body.next], [40, true, "string"]);
  const { items, sizes } = await allPages("/activity?onchain=1&limit=40");
  assertEquals(items.map((i) => i.hash), world.logged.map((r) => r.hash), "each once, newest first");
  // Every page full; the eighth read stopped at its limit, so one more, empty, says the listing ended.
  assertEquals(sizes, [...Array(8).fill(40), 0]);
});

Deno.test("a page that lists nothing still has its next one, and the pages after it reach the rows past it", async () => {
  reset();
  // Swaps: 10 made in the app, then 330 deposits from other wallets, more records than a page reads of Horizon.
  const swaps: string[] = [];
  for (let k = 0; k < 10; k++) {
    const when = minutesAgo(400 + k);
    const row = tx(7000 + k, "swap", when, { display: { sell: "XLM", buy: "USDC", amountIn: "1" } });
    world.logged.push(row);
    swaps.push(String(row.hash));
    world.payments.push(sacMove(when, String(row.hash), ME, [{ asset_type: "native", type: "transfer", from: ME, to: C(70), amount: "1.0000000" }, { ...usdc, type: "transfer", from: C(70), to: ME, amount: "0.1800000" }]));
  }
  for (let k = 0; k < 330; k++) world.payments.push(pay(minutesAgo(2 + k), hash(8000 + k), FRIEND, ME, "1.0000000"));
  const first = await ask("/activity?onchain=1&kind=swap&limit=40");
  assertEquals([first.body.items.length, typeof first.body.next], [0, "string"], "none of the filter's among the records a page reads");
  const listed = await allPages("/activity?onchain=1&kind=swap&limit=40");
  assertEquals([listed.items.map((i) => i.hash), listed.sizes.at(-1)], [swaps, 10]);

  // Deposits: Friendbot's setup of the account, then 330 sends made in the app (each on Horizon too).
  reset();
  const faucet = tx(7100, "faucet", minutesAgo(400), { display: { amount: "10000" } }, { fee_payer: "external" });
  world.logged.push(faucet);
  world.payments.push(payment(minutesAgo(400), { type: "create_account", transaction_hash: faucet.hash, account: ME, funder: FRIENDBOT, starting_balance: "10000.0000000" }));
  for (let k = 0; k < 330; k++) {
    const row = tx(7200 + k, "payment", minutesAgo(2 + k), { display: { asset: "XLM", amount: "1", to: FRIEND } });
    world.logged.push(row);
    world.payments.push(pay(minutesAgo(2 + k), String(row.hash), ME, FRIEND, "1.0000000"));
  }
  const deposits = await allPages("/activity?onchain=1&kind=deposit,faucet&limit=40");
  assertEquals([deposits.items.map((i) => [i.type, i.kind]), deposits.sizes[0]], [[["tx", "faucet"]], 0]);
});

Deno.test("a payment that arrives after the listing started waits for the next first page, and nothing shows twice", async () => {
  reset();
  aLongHistory();
  const first = await ask("/activity?onchain=1&limit=5");
  // Arrives now, newer than anything listed.
  world.payments.push(pay(new Date(NOW), hash(9000), FRIEND, ME, "3.0000000"));
  const rest: any[] = [];
  let next = first.body.next;
  while (next) {
    const r = await ask(`/activity?onchain=1&limit=40&cursor=${next}`);
    rest.push(...r.body.items);
    next = r.body.next;
  }
  const listed = [...first.body.items, ...rest].map((i) => i.hash);
  assert(!listed.includes(hash(9000)), "not out of order in a later page");
  assertEquals(new Set(listed).size, listed.length);
  assertEquals((await ask("/activity?onchain=1&limit=5")).body.items[0].hash, hash(9000), "the next first page has it");
});

Deno.test("Horizon down: DyorHQ's items, said, and the rest of the listing doesn't ask Horizon again", async () => {
  reset();
  const { inApp } = everyAction();
  world.horizonDown = true;
  const warn = console.warn;
  console.warn = () => {};
  try {
    const first = await ask("/activity?onchain=1&limit=4");
    assertEquals([first.status, first.body.onchain, first.body.items.map((i: any) => i.type)], [200, "failed", ["tx", "tx", "tx", "tx"]]);
    world.horizonDown = false;
    const reads = world.horizonReads.length;
    const rest = await ask(`/activity?onchain=1&limit=100&cursor=${first.body.next}`);
    assertEquals([rest.body.onchain, rest.body.next, world.horizonReads.length], ["failed", null, reads]);
    const newestFirst = [...world.logged].sort((a, b) => ms(b.created_at) - ms(a.created_at)).map((r) => r.hash);
    assertEquals(newestFirst.length, inApp.length);
    assertEquals([...first.body.items, ...rest.body.items].map((i: any) => i.hash), newestFirst);
  } finally {
    console.warn = warn;
  }
});

Deno.test("GET /v1/activity?onchain=1 is activity.onchain.json: a deposit from another wallet beside DyorHQ's swap, and the next page's cursor", async () => {
  reset();
  const swapAt = new Date("2026-10-19T11:50:00.000Z");
  world.logged = [
    tx(700, "swap", swapAt, {
      summary: "Swap 10 XLM for at least 1.8843366 USDC",
      spend: { [XLM.contract]: "100000000" },
      receive: { [USDC.contract]: "18843366" },
      display: { venue: "soroswap", sell: "XLM", buy: "USDC", amountIn: "100000000", minOut: "18843366" },
    }, { result: { amountOut: "18938032" } }),
    tx(701, "trust", new Date("2026-10-19T11:30:00.000Z"), { summary: "Enable USDC", trust: [USDC_CLASSIC], display: { asset: "USDC" } }),
  ];
  world.payments = [
    // The ledger's record of DyorHQ's swap: its logged item stands for it.
    { id: "22671500000000001", paging_token: "22671500000000001", type: "invoke_host_function", created_at: "2026-10-19T11:50:05Z", transaction_hash: hash(700),
      source_account: ME, asset_balance_changes: [{ asset_type: "native", type: "transfer", from: ME, to: C(70), amount: "10.0000000" }] },
    { id: "22671508857999361", paging_token: "22671508857999361", type: "payment", created_at: "2026-10-19T11:55:00Z", transaction_hash: hash(702),
      source_account: FRIEND, from: FRIEND, to: ME, amount: "25.0000000", asset_type: "native" },
  ];
  const r = await ask("/activity?onchain=1&limit=2");
  assertEquals(r.status, 200);
  assertEquals(r.body.items.map((i: any) => i.hash), [hash(702), hash(700)]);
  assertEquals(cursorArg(r.body.next), { logged: [swapAt.toISOString(), hash(700)], chain: "0", ledger: true }, "the ledger read to its end; DyorHQ's on after the swap");
  await matches("activity.onchain", r.body);
  const rest = await ask(`/activity?onchain=1&limit=2&cursor=${r.body.next}`);
  assertEquals([rest.body.items.map((i: any) => i.kind), rest.body.next, rest.body.onchain], [["trust"], null, "read"]);
});

// ------------------------------------------------------------------------------------------------ filters and arguments

Deno.test("Deposits and Withdrawals take the ledger's payments too; Earn and Launch never ask Horizon", async () => {
  reset();
  everyAction();
  const deposits = await ask("/activity?onchain=1&kind=deposit,faucet");
  assertEquals(deposits.body.items.map((i: any) => [i.type, i.kind]), [["chain", "deposit"], ["tx", "faucet"]]);
  world.payments.push(pay(minutesAgo(2), hash(600), ME, FRIEND, "7.0000000"));
  const withdrawals = await ask("/activity?onchain=1&kind=payment");
  assertEquals(withdrawals.body.items.map((i: any) => [i.type, i.kind, i.title]), [["chain", "payment", "Sent XLM"], ["tx", "payment", "Sent XLM"]]);
  const swaps = await ask("/activity?onchain=1&kind=swap");
  assertEquals(swaps.body.items.map((i: any) => i.type), ["tx", "tx"]);
  world.horizonReads = [];
  const earn = await ask("/activity?onchain=1&section=earn");
  const launch = await ask("/activity?onchain=1&section=launch");
  assertEquals([earn.body.items.map((i: any) => i.kind), launch.body.items.length, world.horizonReads.length], [["earn_deposit", "earn_withdraw"], 4, 0]);
  assertEquals(earn.body.onchain, "read");
});

Deno.test("?kind= takes one kind or several, ?cursor= only a page's next, ?onchain= 1 or 0", async () => {
  reset();
  assertEquals(kindArg("swap"), ["swap"]);
  assertEquals(kindArg("deposit,faucet,deposit"), ["deposit", "faucet"]);
  assertEquals(kindArg(null), null);
  for (const bad of ["Swap", "swap,", ",", "a-b", Array(17).fill("swap").map((k, i) => k + "_".repeat(i)).join(",")]) {
    assertThrows(() => kindArg(bad), ApiError, undefined, bad);
  }
  const cursor = { logged: ["2026-10-19T11:00:00.000Z", hash(5)] as [string, string], chain: "123456" };
  assertEquals(cursorArg(encodeCursor(cursor)), cursor);
  assertEquals(cursorArg(encodeCursor({ logged: null, chain: false })), { logged: null, chain: false });
  assertEquals(cursorArg(encodeCursor({ ...cursor, ledger: true })), { ...cursor, ledger: true });
  // A next written before the ledger flag: the listing hasn't listed the ledger's payments.
  assertEquals(cursorArg(btoa(JSON.stringify({ v: 1, d: null, h: "123456" })).replace(/=+$/, "")), { logged: null, chain: "123456" });
  for (const bad of ["nope!", btoa("{}"), btoa(JSON.stringify({ v: 1, d: ["yesterday", "x"], h: null })), btoa(JSON.stringify({ v: 1, d: null, h: "12a" })),
    btoa(JSON.stringify({ v: 1, d: null, h: null, l: false }))]) {
    assertThrows(() => cursorArg(bad), ApiError, undefined, bad);
  }
  for (const path of ["/activity?cursor=nope", "/activity?onchain=2", "/activity?kind=Swap"]) {
    const r = await ask(path);
    assertEquals([r.status, r.body.error.code], [400, "bad_arg"], path);
  }
});

Deno.test("Portfolio's read is DyorHQ's alone, as before: the period's settled items, no Horizon", async () => {
  reset();
  everyAction();
  world.horizonReads = [];
  const page = await activityPage(ME, { section: null, kind: null, period: "all", market: null, limit: 3, settled: true, onchain: true }, NOW);
  assertEquals([page.items.length, page.items.every((i) => i.type === "tx"), world.horizonReads.length], [3, true, 0]);
});
