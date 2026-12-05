// Asks the Soroswap aggregator API for one small quote and the transaction it would build, and prints what that
// transaction calls, read-only (DyorHQ on Stellar, plan step 3). It never signs, submits or stores anything, and never
// prints the API key. Its output is what pins the aggregator: the contract the API calls, the function, the shape of
// its arguments and what the user would authorize, so both verifiers can bind that call before swaps use it.
//
//   read -rs SOROSWAP_API_KEY && export SOROSWAP_API_KEY     # typed, not echoed, not in the shell's history
//   LITE_NETWORK=mainnet deno run -A --config backend/supabase/functions/deno.json backend/scripts/soroswap-check.ts \
//     --from G… [--sell XLM] [--buy USDC] [--amount 1]
//
// --from is any existing account (its sequence number goes in the built transaction; nothing is spent). The output
// holds no secret and can be shared as it is.
import { Address, Transaction, TransactionBuilder, xdr } from "@stellar/stellar-sdk";
import { env } from "../supabase/functions/_shared/env.ts";
import { contractAllowlist } from "../supabase/functions/_shared/networks.ts";
import { soroswapBuild, soroswapQuote, SoroswapError } from "../supabase/functions/_shared/soroswap.ts";

export const USAGE =
  "usage: SOROSWAP_API_KEY=… LITE_NETWORK=mainnet|testnet soroswap-check.ts --from G… [--sell XLM] [--buy USDC] [--amount 1]\n" +
  "Read-only: it asks for a quote and a transaction, prints what the transaction calls, and never signs or sends.";

/** A contract value as a short, readable line: addresses, numbers and symbols as they are, containers one level deep. */
export function render(v: xdr.ScVal, depth = 0): string {
  const t = v.switch().name;
  switch (t) {
    case "scvAddress":
      return Address.fromScVal(v).toString();
    case "scvBool":
      return String(v.b());
    case "scvVoid":
      return "void";
    case "scvU32":
      return `u32 ${v.u32()}`;
    case "scvI32":
      return `i32 ${v.i32()}`;
    case "scvU64":
      return `u64 ${v.u64().toString()}`;
    case "scvI64":
      return `i64 ${v.i64().toString()}`;
    case "scvU128":
    case "scvI128": {
      const parts = t === "scvU128" ? v.u128() : v.i128();
      const big = (BigInt.asIntN(64, BigInt(parts.hi().toString())) << 64n) + BigInt.asUintN(64, BigInt(parts.lo().toString()));
      return `${t === "scvU128" ? "u128" : "i128"} ${big}`;
    }
    case "scvSymbol":
      return `:${v.sym().toString()}`;
    case "scvString":
      return JSON.stringify(v.str().toString());
    case "scvBytes":
      return `bytes(${v.bytes().length})`;
    case "scvVec": {
      const items = v.vec() ?? [];
      return depth >= 3 ? `vec(${items.length})` : `[${items.map((i) => render(i, depth + 1)).join(", ")}]`;
    }
    case "scvMap": {
      const entries = v.map() ?? [];
      return depth >= 3 ? `map(${entries.length})` : `{${entries.map((e) => `${render(e.key(), depth + 1)}: ${render(e.val(), depth + 1)}`).join(", ")}}`;
    }
    default:
      return t;
  }
}

function invocationLines(inv: xdr.SorobanAuthorizedInvocation, roleOf: (c: string) => string, indent: string, out: string[]): void {
  const fn = inv.function();
  if (fn.switch() === xdr.SorobanAuthorizedFunctionType.sorobanAuthorizedFunctionTypeContractFn()) {
    const c = fn.contractFn();
    const contract = Address.fromScAddress(c.contractAddress()).toString();
    out.push(`${indent}${contract} (${roleOf(contract)}) ${c.functionName().toString()}(${c.args().map((a) => render(a)).join(", ")})`);
  } else {
    out.push(`${indent}${fn.switch().name}`);
  }
  for (const sub of inv.subInvocations()) invocationLines(sub, roleOf, indent + "  ", out);
}

/** What a built transaction does, line by line: its source and fee, each operation, the contract call with every
 *  argument, what the user authorizes beneath it, and the contracts its footprint touches. Each contract carries the
 *  role the pins give it, or "not pinned". */
export function describe(tx: Transaction, roles: Record<string, string[]>): string[] {
  const roleOf = (c: string) => Object.entries(roles).filter(([, ids]) => ids.includes(c)).map(([r]) => r).join(", ") || "not pinned";
  const out = [`source ${tx.source}`, `fee ${tx.fee} stroops, ${tx.operations.length} operation(s): ${tx.operations.map((o) => o.type).join(", ")}`];
  for (const op of tx.operations as any[]) {
    if (op.type !== "invokeHostFunction") continue;
    const fn = op.func as xdr.HostFunction;
    if (fn.switch() !== xdr.HostFunctionType.hostFunctionTypeInvokeContract()) {
      out.push(`host function ${fn.switch().name}`);
      continue;
    }
    const ic = fn.invokeContract();
    const contract = Address.fromScAddress(ic.contractAddress()).toString();
    out.push(`calls ${contract} (${roleOf(contract)})`, `function ${ic.functionName().toString()}`);
    ic.args().forEach((a, i) => out.push(`  arg ${i}: ${render(a)}`));
    for (const entry of (op.auth ?? []) as xdr.SorobanAuthorizationEntry[]) {
      out.push(`authorizes (${entry.credentials().switch().name}):`);
      invocationLines(entry.rootInvocation(), roleOf, "  ", out);
    }
  }
  const data = tx.toEnvelope().v1().tx().ext();
  if (data.switch() === 1) {
    const fp = data.sorobanData().resources().footprint();
    const contractsOf = (keys: xdr.LedgerKey[]) =>
      [...new Set(keys.filter((k) => k.switch() === xdr.LedgerEntryType.contractData()).map((k) => Address.fromScAddress(k.contractData().contract()).toString()))];
    out.push(`footprint reads ${contractsOf(fp.readOnly()).map((c) => `${c} (${roleOf(c)})`).join(", ") || "no contract"}`);
    out.push(`footprint writes ${contractsOf(fp.readWrite()).map((c) => `${c} (${roleOf(c)})`).join(", ") || "no contract"}`);
    out.push(`resource fee ${data.sorobanData().resourceFee().toString()} stroops`);
  }
  return out;
}

/** "1.5" whole units as base units (7 decimals); null for anything else. */
export function baseUnits(text: string): bigint | null {
  const m = /^([0-9]{1,12})(?:\.([0-9]{1,7}))?$/.exec(text);
  if (!m) return null;
  const units = BigInt(m[1]) * 10_000_000n + BigInt((m[2] ?? "").padEnd(7, "0") || "0");
  return units > 0n ? units : null;
}

function arg(args: string[], name: string): string | undefined {
  const i = args.indexOf(name);
  return i >= 0 ? args[i + 1] : undefined;
}

export async function main(args: string[], out: (line: string) => void = console.log): Promise<number> {
  const from = arg(args, "--from");
  if (args.includes("--help") || !from || !/^G[A-Z2-7]{55}$/.test(from)) {
    out(USAGE);
    return 2;
  }
  const net = env.network;
  const assetOf = (id: string) => net.assets.find((a) => a.id === id.toUpperCase());
  const sell = assetOf(arg(args, "--sell") ?? "XLM");
  const buy = assetOf(arg(args, "--buy") ?? "USDC");
  const amount = baseUnits(arg(args, "--amount") ?? "1");
  if (!sell || !buy || sell.id === buy.id || amount === null) {
    out(`--sell and --buy are two of ${net.assets.map((a) => a.id).join(", ")}; --amount is a positive number of whole units`);
    return 2;
  }
  if (!env.soroswapApiKey) {
    out("SOROSWAP_API_KEY is not set in this shell (see the comment at the top of this script)");
    return 2;
  }
  out(`network ${net.name}, selling ${amount} base units of ${sell.id} for ${buy.id}, from ${from}`);
  try {
    const quote = await soroswapQuote({ assetIn: sell.contract, assetOut: buy.contract, amount, slippageBps: 100 });
    out(`quote: ${quote.amountOut} base units of ${buy.id}, at least ${quote.minOut ?? "?"} after slippage, price impact ${quote.priceImpactBps ?? "?"} bps`);
    const keys = Object.keys(quote.raw).sort();
    out(`quote fields: ${keys.join(", ")}`);
    for (const k of ["platform", "feeBps", "routePlan", "trade"]) {
      if (k in quote.raw) out(`quote ${k}: ${JSON.stringify(quote.raw[k]).slice(0, 600)}`);
    }
    const built = await soroswapBuild(quote, from);
    const tx = TransactionBuilder.fromXDR(built, net.passphrase);
    if (!(tx instanceof Transaction)) {
      out("the API built a fee-bump transaction; the app signs only plain ones");
      return 1;
    }
    for (const l of describe(tx, contractAllowlist(net))) out(l);
    out("Nothing was signed or sent. This output holds no secret.");
    return 0;
  } catch (e) {
    out(e instanceof SoroswapError ? e.message : `failed: ${e instanceof Error ? e.message : "unknown error"}`);
    return 1;
  }
}

if (import.meta.main) Deno.exit(await main(Deno.args));
