// A v2 Moment's coin where the app names a token (docs/DESIGN-stellar-parity.md §6.4, §6.6; docs/DESIGN-stellar-
// contracts-v2.md §21 "Swap"): the asset lookup names it (assets.ts resolveAsset), search finds it (routes/assets.ts),
// and an account's balances list it (account.ts), so Swap names it and knows what can be sold. Its page and price are
// moments_v2_feed.ts's (momentCoinMarket). Only the deployment's main Moments stack's coins, read from what the indexer
// recorded (lite.moments, lite.moment_coin_balances, lite.moment_positions), and the owner's balances live. This
// module imports nothing that registers plan builders: plans.ts reads assets.ts, which reads this.
import type { AssetResult, BalanceRow } from "./contract.ts";
import { num, sql } from "./db.ts";
import { env } from "./env.ts";
import { NetworkConfig } from "./networks.ts";
import { isContractId, sv, view } from "./stellar.ts";
import { symbolLooksReserved } from "./symbols.ts";

type Row = Record<string, any>;

/** The most Moment coins one account's balances list. */
const BALANCES_MAX = 50;

const big = (v: unknown): bigint => BigInt(num(v).split(".")[0]);

/** The main stack of v2 Moments, or null where v2 isn't deployed. */
function stackOf(net: NetworkConfig): string | null {
  return net.deploymentV2 && net.contracts.momentsV2 ? net.contracts.momentsV2 : null;
}

/** The main stack's v2 Moments (`m`). */
function ofTheStack(contract: string) {
  return sql()`m.generation = 2 and m.contract = ${contract}`;
}

/** A lookup beside a route's own answer (a token's name, an account's coins): the rows it found, or none, logged, when
 *  the database can't answer it, so the route still answers as it did before Moment coins were known to it. */
export async function besides(what: string, read: () => PromiseLike<readonly Row[]>): Promise<Row[]> {
  try {
    return [...await read()];
  } catch (err) {
    console.warn(`moment coins: ${what} unavailable`, String((err as Error)?.message ?? err).slice(0, 200));
    return [];
  }
}

/** The ticker and name of the main stack's v2 Moment coin `coin` (assets.ts resolveAsset), and whether its ticker reads
 *  as a reserved one (`lookAlike`, symbols.ts: the contract takes any ticker of 2 to 10 letters or digits, so a Moment
 *  published on the contract itself can be called USDC); or null: any other id, and when the database can't say (the
 *  coin is then named by its own symbol() and name(), as any token contract is). */
export async function momentCoinNamed(coin: string, net: NetworkConfig = env.network): Promise<{ code: string; name: string; lookAlike: boolean } | null> {
  const contract = stackOf(net);
  if (!contract || !isContractId(coin)) return null;
  const rows = await besides("the coin's name", () => sql()`select symbol, name from lite.moments where coin = ${coin} and generation = 2 and contract = ${contract} limit 1`);
  return rows.length ? { code: String(rows[0].symbol), name: String(rows[0].name), lookAlike: symbolLooksReserved(String(rows[0].symbol), net) } : null;
}

/** The Moment coins `address` holds by the indexer's count (search's `held`); none when the database can't say. */
export async function momentCoinsHeld(address: string): Promise<Set<string>> {
  const rows = await besides("the coins held", () => sql()`select coin from lite.moment_coin_balances where address = ${address} and balance > 0`);
  return new Set(rows.map((r) => String(r.coin)));
}

/** Search (§6.6): the main stack's v2 Moments whose coin is `q` exactly, or whose ticker or name holds it, listed
 *  Moments only, the exact ticker first; graduated Moments' coins and those still to graduate alike. A coin whose
 *  ticker reads as a reserved one is not verified, as a launch's isn't (launchpad.ts launchSearch). */
export async function momentCoinSearch(q: string, net: NetworkConfig = env.network): Promise<Omit<AssetResult, "held">[]> {
  const text = q.trim();
  const contract = stackOf(net);
  if (!text || !contract) return [];
  try {
    const like = `%${text.replace(/[\\%_]/g, (c) => `\\${c}`)}%`;
    const rows = await sql()`
      select m.coin, m.symbol, m.name from lite.moments m
       where ${ofTheStack(contract)} and m.listed and m.coin is not null
         and (m.coin = ${text} or m.symbol ilike ${like} or m.name ilike ${like})
       order by upper(m.symbol) = upper(${text}) desc, m.created_at desc limit 30`;
    return rows.map((r) => ({
      id: String(r.coin), kind: "moment", code: String(r.symbol), name: String(r.name), contract: String(r.coin), classic: null,
      verified: !symbolLooksReserved(String(r.symbol), net),
    }));
  } catch (err) {
    console.warn("momentCoinSearch: none found", String((err as Error).message ?? err).slice(0, 200));
    return [];
  }
}

/** The v2 Moment coins `address` holds, as balance rows (§6.4): those its indexed balances list, and in the owner view
 *  (`live`) also the coins of graduated Moments it collected or published, each read live with balance() (the indexed
 *  balance when that read fails), so coins just claimed or bought show before the indexer has read them. The public
 *  view's are the indexed ones, with no RPC call. Rows with nothing left are dropped; none when the database can't
 *  say, and the account's other balances stand. A coin whose ticker reads as a reserved one is not verified. */
export async function momentCoinBalances(address: string, live: boolean, net: NetworkConfig = env.network, read: typeof view = view): Promise<BalanceRow[]> {
  const contract = stackOf(net);
  if (!contract) return [];
  const stack = ofTheStack(contract);
  const rows = await besides("an account's coins", () => live
    ? sql()`
        select m.coin, m.symbol, m.name, coalesce(b.balance, 0) as indexed from lite.moments m
          left join lite.moment_coin_balances b on b.coin = m.coin and b.address = ${address}
         where ${stack} and m.coin is not null
           and (b.balance > 0 or (m.state = 'graduated' and (m.creator = ${address}
                or exists (select 1 from lite.moment_positions p where p.nft = m.nft and p.account = ${address}))))
         order by m.created_at desc limit ${BALANCES_MAX}`
    : sql()`
        select m.coin, m.symbol, m.name, b.balance as indexed from lite.moment_coin_balances b
          join lite.moments m on m.coin = b.coin
         where b.address = ${address} and b.balance > 0 and ${stack}
         order by m.created_at desc limit ${BALANCES_MAX}`);
  const indexed = rows.map((r) => big(r.indexed));
  const balances = live
    ? await Promise.all(rows.map((r, i) => read(String(r.coin), "balance", [sv.addr(address)]).then((b) => BigInt(b ?? 0n)).catch(() => indexed[i])))
    : indexed;
  const out: BalanceRow[] = [];
  rows.forEach((r, i) => {
    if (balances[i] <= 0n) return;
    const coin = String(r.coin);
    out.push({
      asset: coin,
      code: String(r.symbol),
      name: String(r.name),
      contract: coin,
      classic: null,
      decimals: 7,
      balance: balances[i].toString(),
      enabled: true,
      kind: "moment",
      verified: !symbolLooksReserved(String(r.symbol), net),
      logo: null,
    });
  });
  return out;
}
