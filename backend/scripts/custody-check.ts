// Checks a network's custody file against the chain, read-only (mainnet plan, section 1). For mainnet and for the
// testnet rehearsal: it only reads accounts from Horizon, so it is the one owner script that may look at mainnet.
//
//   deno run -A --config backend/supabase/functions/deno.json backend/scripts/custody-check.ts --network mainnet|testnet
//
// One ✓ or ✗ line per rule: every placeholder still in the file, every rule between roles (custody.ts), and for each
// filled-in role its account's master weight, signers, weights and thresholds against its policy (multisig.ts), plus
// the treasury's USDC trustline (the Soroswap partner payout is in USDC). Exit 0 only when every line passes, so a
// file with placeholders fails, as it should until the owner's details are in.
import { Horizon } from "@stellar/stellar-sdk";
import { MAINNET, TESTNET } from "../supabase/functions/_shared/networks.ts";
import { custodyErrors, custodyPath, CUSTODY_ROLES, parseCustody } from "./lib/custody.ts";
import { checkMultisig, type MultisigSpec } from "./lib/multisig.ts";
import { consoleIo, type Io, repoRoot } from "./lib/owner-files.ts";
import { type AccountInfo, accountInfo, allNeededPass, type CheckLine, line, renderCheck } from "./lib/preflight-v2.ts";

export const USAGE = "usage: custody-check.ts --network mainnet|testnet [--file <custody file>]\nRead-only: it never signs or sends.";

export interface CustodyCtx {
  io: Io;
  root: string;
  /** The account as Horizon reports it on `network`; null when it doesn't exist. */
  account(network: "mainnet" | "testnet", id: string): Promise<AccountInfo | null>;
}

export function realCtx(): CustodyCtx {
  const servers = { mainnet: new Horizon.Server(MAINNET.horizonUrl), testnet: new Horizon.Server(TESTNET.horizonUrl) };
  return {
    io: consoleIo(),
    root: repoRoot(),
    async account(network, id) {
      try {
        return accountInfo(id, await servers[network].loadAccount(id));
      } catch (e: any) {
        if (e?.response?.status === 404 || e?.name === "NotFoundError") return null;
        throw new Error(`Horizon (${network}) didn't answer for ${id}: ${e?.message ?? e}`);
      }
    },
  };
}

const LABELS: Record<string, string> = {
  admin: "admin",
  guardian: "guardian",
  treasury: "treasury",
  sponsorVault: "sponsor vault",
  sponsorHot: "sponsor hot",
  keeper: "keeper",
};

export async function main(args: string[], ctx: CustodyCtx): Promise<number> {
  try {
    let network: "mainnet" | "testnet" | null = null;
    let file: string | null = null;
    for (let i = 0; i < args.length; i++) {
      if (args[i] === "--network" && (args[i + 1] === "mainnet" || args[i + 1] === "testnet")) network = args[++i] as "mainnet" | "testnet";
      else if (args[i] === "--file" && args[i + 1]) file = args[++i];
      else throw new Error(`unknown argument ${args[i]}\n${USAGE}`);
    }
    if (!network) throw new Error(USAGE);
    const path = file ?? custodyPath(ctx.root, network);
    const custody = parseCustody(await Deno.readTextFile(path), network, path.replace(ctx.root, ""));
    const lines: CheckLine[] = [];
    for (const e of custody.empty) lines.push(line(false, `${e} is filled in`, "still a placeholder: waiting for the owner's account details"));
    const rules = custodyErrors(custody);
    lines.push(line(rules.length === 0, "the roles keep the rules between them", rules.join("; ")));
    const usdc = (network === "mainnet" ? MAINNET : TESTNET).assets.find((a) => a.id === "USDC")!.classic!;
    for (const s of custody.slots) {
      const label = LABELS[s.role];
      if (!s.account) continue;
      const signers = s.signers.filter((k): k is string => k !== null);
      if (signers.length !== s.signers.length || (s.policy === "hot-with-owners" && !s.hot)) {
        lines.push(line(false, `${label} account checked`, "some of its keys are still placeholders"));
        continue;
      }
      const spec: MultisigSpec = { policy: s.policy, account: s.account, signers, hot: s.hot ?? undefined };
      const a = await ctx.account(network, s.account);
      lines.push(...checkMultisig(label, a, spec));
      if (s.role === "treasury" && a) {
        const t = a.trustlines.find((x) => x.asset === usdc);
        lines.push(line(!!t && t.authorized, "treasury trusts USDC (the Soroswap partner payout)", t ? "" : `${s.account} has no USDC trustline`));
      }
    }
    ctx.io.out(`Custody on ${network} (${path.replace(ctx.root, "")}):`);
    for (const l of lines) ctx.io.out(renderCheck(l));
    const ok = allNeededPass(lines);
    ctx.io.out(ok ? "Every role is in place." : `✗ Not ready: fix the lines above. Roles: ${Object.keys(CUSTODY_ROLES).filter((r) => custody.slots.some((s) => s.role === r)).map((r) => LABELS[r]).join(", ")}.`);
    return ok ? 0 : 1;
  } catch (e) {
    ctx.io.err(`custody-check: ${(e as Error).message}`);
    return 1;
  }
}

if (import.meta.main) Deno.exit(await main(Deno.args, realCtx()));
