// The reviewed-WASM gate (docs/DESIGN-stellar-contracts-v2.md §17 step 3, §19.1; decision L16, finding F13).
//
// CT-19's exit writes contracts/review/reviewed-wasm.sha256: the lines of contracts/dist/SHA256SUMS for the reviewed
// v2 WASMs (`<sha256>  dist/<file>.wasm`), then a commit line naming the commit they were built from. A later review
// appends its own block the same way (Disperse's: its WASM line, then its commit line). deploy-contracts-v2.ts refuses
// to upload any WASM whose sha256 differs from that file, a WASM the file doesn't list, or a run without the file, for
// testnet-qa and the owner's testnet alike. A dry run prints the comparison instead of stopping.
import { Buffer } from "node:buffer";

export const REVIEWED_FILE = "contracts/review/reviewed-wasm.sha256";

export interface Reviewed {
  /** WASM file name (no directory) → sha256 hex. */
  hashes: Map<string, string>;
  /** WASM file name → the commit its block names (`parseReviewed`); null for every WASM of a file with no commit line. */
  commits: Map<string, string | null>;
}

/** Parses the reviewed file. Accepted lines: `<64 hex>  [*][dir/]<name>.wasm`, a commit line (`commit <sha>` or
 *  `# commit: <sha>`), other `#` comments and blank lines. Anything else, or a name listed twice with two hashes, is an
 *  error naming the line.
 *
 *  One rule: a commit line closes its block. It names the commit the WASMs listed since the previous commit line were
 *  built from, so WASMs reviewed at different commits each keep their own (the v2 list, then Disperse's). A file
 *  with any commit line must be blocks only, so every WASM names its commit; refused, naming the line: a commit line
 *  with no WASM since the previous one (a commit line at the top among them), a WASM after the last commit line, and a
 *  name listed twice, even with the same hash. A file with no commit line names no commit for any WASM. */
export function parseReviewed(text: string): Reviewed {
  const hashes = new Map<string, string>();
  const commits = new Map<string, string | null>();
  let block: { name: string; line: number }[] = [];
  let commitLines = 0;
  let repeated: { name: string; line: number } | null = null;
  for (const [i, raw] of text.split(/\r?\n/).entries()) {
    const line = raw.trim();
    if (line === "") continue;
    const c = line.match(/^#?\s*commit\b[:\s]*([0-9a-f]{7,64})\b/i);
    if (c) {
      if (block.length === 0) throw new Error(`${REVIEWED_FILE} line ${i + 1}: a commit line with no WASM listed since the previous one`);
      commitLines++;
      for (const b of block) commits.set(b.name, c[1].toLowerCase());
      block = [];
      continue;
    }
    if (line.startsWith("#")) continue;
    const m = line.match(/^([0-9a-fA-F]{64})\s+\*?(?:\S*\/)?([A-Za-z0-9_.-]+\.wasm)$/);
    if (!m) throw new Error(`${REVIEWED_FILE} line ${i + 1}: expected "<sha256>  dist/<name>.wasm"`);
    const [, h, name] = m;
    const prev = hashes.get(name);
    if (prev && prev !== h.toLowerCase()) throw new Error(`${REVIEWED_FILE} line ${i + 1}: ${name} is listed twice`);
    if (prev) repeated ??= { name, line: i + 1 };
    hashes.set(name, h.toLowerCase());
    block.push({ name, line: i + 1 });
  }
  if (commitLines === 0) {
    for (const name of hashes.keys()) commits.set(name, null);
    return { hashes, commits };
  }
  if (repeated) throw new Error(`${REVIEWED_FILE} line ${repeated.line}: ${repeated.name} is listed twice`);
  if (block.length) {
    throw new Error(`${REVIEWED_FILE} line ${block[0].line}: ${block[0].name} comes after the last commit line, so no commit names where it was built`);
  }
  return { hashes, commits };
}

export async function sha256Hex(bytes: Uint8Array): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", Uint8Array.from(bytes));
  return Buffer.from(new Uint8Array(digest)).toString("hex");
}

export interface WasmHash {
  file: string;
  /** null when the file is absent from dist. */
  sha256: string | null;
}

export type HashStatus = "match" | "mismatch" | "not-reviewed" | "absent" | "no-reviewed-file";

export interface HashRow extends WasmHash {
  reviewed: string | null;
  /** The commit the reviewed list says this WASM was built from. */
  commit: string | null;
  status: HashStatus;
}

export interface HashCheck {
  deployment: string;
  ok: boolean;
  /** No reviewed file at all. */
  missingFile: boolean;
  /** The commits the checked WASMs were built from, in their order, as the reviewed list says ("a, b"); null when it
   *  names none for them. */
  commit: string | null;
  rows: HashRow[];
  /** One line per refusal reason. */
  problems: string[];
}

/** Compares the WASMs a run would upload with the reviewed list. `reviewedText` null: the file is missing. The check
 *  is the same for every deployment (there is no exemption: testnet-qa and testnet alike, F13). */
export function checkReviewed(deployment: string, reviewedText: string | null, wasms: WasmHash[]): HashCheck {
  const problems: string[] = [];
  let reviewed: Reviewed | null = null;
  if (reviewedText === null) {
    problems.push(`${REVIEWED_FILE} is missing: a real deploy stops here (CT-19 writes it when the review exits)`);
  } else {
    try {
      reviewed = parseReviewed(reviewedText);
    } catch (e) {
      problems.push((e as Error).message);
    }
  }
  const rows: HashRow[] = wasms.map((w) => {
    const want = reviewed?.hashes.get(w.file) ?? null;
    let status: HashStatus;
    if (w.sha256 === null) status = "absent";
    else if (!reviewed) status = "no-reviewed-file";
    else if (want === null) status = "not-reviewed";
    else status = want === w.sha256 ? "match" : "mismatch";
    if (status === "absent") problems.push(`${w.file} is absent from contracts/dist`);
    if (status === "not-reviewed") problems.push(`${w.file} is not in the reviewed list`);
    if (status === "mismatch") problems.push(`${w.file} differs from the reviewed build (sha256 ${w.sha256}, reviewed ${want})`);
    return { ...w, reviewed: want, commit: reviewed?.commits.get(w.file) ?? null, status };
  });
  const commits = [...new Set(rows.map((r) => r.commit).filter((c): c is string => c !== null))];
  return { deployment, ok: problems.length === 0, missingFile: reviewedText === null, commit: commits.length ? commits.join(", ") : null, rows, problems };
}

/** For a real run: throws with every problem when the check fails. */
export function requireReviewed(check: HashCheck): void {
  if (!check.ok) {
    throw new Error(`reviewed-hash check failed for ${check.deployment}; nothing was deployed:\n  ${check.problems.join("\n  ")}`);
  }
}

/** The dry run's lines. */
export function describeReviewed(check: HashCheck): string[] {
  const out: string[] = [];
  if (check.missingFile) out.push(`missing: a real deploy stops here (${REVIEWED_FILE} is written by CT-19)`);
  else out.push(`${REVIEWED_FILE}${check.commit ? ` (built from ${check.commit})` : ""}`);
  for (const r of check.rows) {
    const label = {
      match: "✓ matches the reviewed hash",
      mismatch: `✗ differs from the reviewed hash ${r.reviewed}`,
      "not-reviewed": "✗ not in the reviewed list",
      absent: "✗ absent from dist",
      "no-reviewed-file": "– nothing to compare with",
    }[r.status];
    out.push(`  ${r.file.padEnd(30)} ${r.sha256 ?? "-".padEnd(64)}  ${label}`);
  }
  out.push(check.ok ? "  ✓ every WASM matches the reviewed list" : "  ✗ a real deploy stops here");
  return out;
}
