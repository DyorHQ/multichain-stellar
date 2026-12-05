// Every 10 minutes (docs/DESIGN-stellar-parity.md §6.11): the sponsor's and the keeper's XLM, recorded with the run in
// lite.job_runs, and a warning when either is under LITE_SPONSOR_MIN_XLM or LITE_KEEPER_MIN_XLM, naming the account by
// its role and public key, what it holds and the threshold (never a secret). A balance Horizon can't answer is never
// taken for a low one: the run fails with an error that says whose balance couldn't be read and why, logged too, while
// the other account is still read and warned about. An account Horizon doesn't know (a testnet reset removes it) holds
// nothing, and is warned about. Runs older than a week are dropped.
import { sql, tableExists } from "../../_shared/db.ts";
import { env } from "../../_shared/env.ts";
import { errorText } from "../../_shared/http.ts";
import { classicBalances, fromStroops, keeper, sponsorAddress } from "../../_shared/stellar.ts";

export interface Funds {
  address: string;
  /** XLM, as a decimal. */
  xlm: string;
  /** The warning threshold, in XLM. */
  min: number;
  low: boolean;
}

/** Why a balance couldn't be read: the status of Horizon's error answer (its problem JSON) when it gave one, else the
 *  error's own text (URLs stripped), else that its answer couldn't be read (the SDK's error for a body that isn't JSON
 *  has no text). */
function readFailure(err: unknown): string {
  const response = (err as { response?: unknown } | null)?.response;
  const status = typeof response === "object" && response !== null ? (response as { status?: unknown }).status : undefined;
  if (typeof status === "number") return `Horizon answered ${status}`;
  return errorText(err, 120) || "Horizon's answer couldn't be read";
}

async function funds(role: "sponsor" | "keeper", address: string, min: number): Promise<Funds> {
  let acct: Awaited<ReturnType<typeof classicBalances>>;
  try {
    acct = await classicBalances(address);
  } catch (err) {
    throw new Error(`couldn't read the ${role}'s XLM (${address}): ${readFailure(err)}`);
  }
  const stroops = BigInt(acct?.balances.find((b) => b.asset === "native")?.balance ?? "0");
  const low = stroops < BigInt(min) * 10_000_000n;
  if (low) console.warn(`ops: the ${role} ${address} holds ${fromStroops(stroops)} XLM, under ${min} XLM: top it up`);
  return { address, xlm: fromStroops(stroops), min, low };
}

export async function ops(): Promise<{ sponsor: Funds; keeper: Funds; prunedRuns: number }> {
  // Both read whatever the other's read does, so a low one is still warned about when the other can't be read.
  const [s, k] = await Promise.allSettled([
    funds("sponsor", sponsorAddress(), env.sponsorMinXlm),
    funds("keeper", keeper().publicKey(), env.keeperMinXlm),
  ]);
  let prunedRuns = 0;
  if (await tableExists("lite.job_runs")) {
    prunedRuns = (await sql()`delete from lite.job_runs where started_at < now() - interval '7 days'`).count;
  }
  const failed = [s, k].flatMap((r) => (r.status === "rejected" ? [errorText(r.reason, 200)] : []));
  for (const f of failed) console.warn(`ops: ${f}`);
  if (s.status === "rejected" || k.status === "rejected") throw new Error(failed.join("; "));
  return { sponsor: s.value, keeper: k.value, prunedRuns };
}
