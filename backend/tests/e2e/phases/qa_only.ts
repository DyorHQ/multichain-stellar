// Where the end-to-end phases may launch a coin or publish a Moment (docs/DESIGN-stellar-parity.md §6.16): on the
// testnet-qa deployment only (local-stack.sh start --deployment testnet-qa). The live deployment's contracts are the
// ones every phone's board and feed read through the hosted indexer, so a test coin or Moment made on them is shown to
// everyone; a phase that would make one anywhere else is skipped, with the reason.

/** Why a phase that makes `what` on `contract` (the stack's own, from /v1/config) is skipped on the stack `config`
 *  describes; null on testnet-qa, where it runs. */
export function notOnTestnetQa(config: { deployment?: { id?: string | null } | null }, contract: string | null | undefined, what: string): string | null {
  const id = config.deployment?.id ?? "this network";
  if (id !== "testnet-qa") return `not on ${id}: ${what} are made on testnet-qa only, never on the live contracts every phone reads`;
  if (!contract) return `testnet-qa has no contract for ${what} here`;
  return null;
}
