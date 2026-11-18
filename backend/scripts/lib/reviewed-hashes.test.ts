// The reviewed-WASM gate (decision L16, finding F13): the same check for testnet and testnet-qa.
import { assert, assertEquals, assertStringIncludes, assertThrows } from "jsr:@std/assert@1";
import { checkReviewed, describeReviewed, parseReviewed, requireReviewed, sha256Hex } from "./reviewed-hashes.ts";

const wasmA = new TextEncoder().encode("\0asm launchpad-v2 build");
const wasmB = new TextEncoder().encode("\0asm lp-locker build");

async function reviewedFor(files: [string, Uint8Array][], commit = "e324f0c"): Promise<string> {
  const lines = await Promise.all(files.map(async ([f, b]) => `${await sha256Hex(b)}  dist/${f}`));
  return `${lines.join("\n")}\ncommit ${commit}\n`;
}

for (const deployment of ["testnet", "testnet-qa"]) {
  Deno.test(`${deployment}: a missing reviewed file is refused, and the dry run says a real deploy stops there`, async () => {
    const c = checkReviewed(deployment, null, [{ file: "dyor_launchpad_v2.wasm", sha256: await sha256Hex(wasmA) }]);
    assert(!c.ok);
    assert(c.missingFile);
    assertThrows(() => requireReviewed(c), Error, "nothing was deployed");
    assertStringIncludes(describeReviewed(c)[0], "missing: a real deploy stops here");
  });

  Deno.test(`${deployment}: a WASM that differs from the reviewed build by one byte is refused`, async () => {
    const reviewed = await reviewedFor([["dyor_launchpad_v2.wasm", wasmA], ["dyor_lp_locker.wasm", wasmB]]);
    const changed = Uint8Array.from(wasmA);
    changed[changed.length - 1] ^= 1;
    const c = checkReviewed(deployment, reviewed, [
      { file: "dyor_launchpad_v2.wasm", sha256: await sha256Hex(changed) },
      { file: "dyor_lp_locker.wasm", sha256: await sha256Hex(wasmB) },
    ]);
    assert(!c.ok);
    assertEquals(c.rows.map((r) => r.status), ["mismatch", "match"]);
    assertStringIncludes(c.problems[0], "dyor_launchpad_v2.wasm differs from the reviewed build");
    assertThrows(() => requireReviewed(c));
  });

  Deno.test(`${deployment}: a WASM absent from the reviewed list is refused`, async () => {
    const reviewed = await reviewedFor([["dyor_launchpad_v2.wasm", wasmA]]);
    const c = checkReviewed(deployment, reviewed, [
      { file: "dyor_launchpad_v2.wasm", sha256: await sha256Hex(wasmA) },
      { file: "dyor_lp_locker.wasm", sha256: await sha256Hex(wasmB) },
    ]);
    assert(!c.ok);
    assertEquals(c.rows[1].status, "not-reviewed");
    assertThrows(() => requireReviewed(c), Error, "dyor_lp_locker.wasm is not in the reviewed list");
  });

  Deno.test(`${deployment}: an exact match is accepted`, async () => {
    const reviewed = await reviewedFor([["dyor_launchpad_v2.wasm", wasmA], ["dyor_lp_locker.wasm", wasmB]]);
    const c = checkReviewed(deployment, reviewed, [
      { file: "dyor_launchpad_v2.wasm", sha256: await sha256Hex(wasmA) },
      { file: "dyor_lp_locker.wasm", sha256: await sha256Hex(wasmB) },
    ]);
    assert(c.ok, c.problems.join("\n"));
    assertEquals(c.commit, "e324f0c");
    requireReviewed(c);
    assertStringIncludes(describeReviewed(c).at(-1)!, "every WASM matches the reviewed list");
  });

  Deno.test(`${deployment}: a WASM absent from dist is refused even when the list has it`, async () => {
    const reviewed = await reviewedFor([["dyor_launchpad_v2.wasm", wasmA]]);
    const c = checkReviewed(deployment, reviewed, [{ file: "dyor_launchpad_v2.wasm", sha256: null }]);
    assert(!c.ok);
    assertEquals(c.rows[0].status, "absent");
  });
}

Deno.test("the reviewed file takes SHA256SUMS lines with or without a directory, comments and a commit line", () => {
  const h = "ab".repeat(32);
  const r = parseReviewed(`# reviewed by CT-19\n${h}  dist/dyor_a.wasm\n${h.toUpperCase()} *dyor_b.wasm\n\n# commit: 0123abc\n`);
  assertEquals([...r.hashes.entries()], [["dyor_a.wasm", h], ["dyor_b.wasm", h]]);
  assertEquals([...r.commits.entries()], [["dyor_a.wasm", "0123abc"], ["dyor_b.wasm", "0123abc"]]);
  assertThrows(() => parseReviewed(`${h}  dist/dyor_a.wasm\nsomething else\n`), Error, "line 2");
  assertThrows(() => parseReviewed(`${h}  dist/dyor_a.wasm\n${"cd".repeat(32)}  dist/dyor_a.wasm\n`), Error, "listed twice");
  // With no commit line at all, no WASM names a commit.
  assertEquals([...parseReviewed(`${h}  dist/dyor_a.wasm\n`).commits.entries()], [["dyor_a.wasm", null]]);
  // A malformed reviewed file is a refusal too, not a crash.
  const c = checkReviewed("testnet", "garbage", [{ file: "dyor_a.wasm", sha256: h }]);
  assert(!c.ok);
  assertStringIncludes(c.problems[0], "line 1");
});

Deno.test("each block of the reviewed file names the commit its WASMs were built from", async () => {
  const v2 = await sha256Hex(wasmA);
  const disperse = await sha256Hex(wasmB);
  const later = "cd".repeat(32);
  const aba = "aba398da082973ff2898a0f49c697a4a4f22149c";
  const df = "df361e46059a6268f6b2797dcd150f8f3e5df410";
  // The v2 list and its commit line, then Disperse's own block, as a later approval appends it.
  const text = `${v2}  dist/dyor_launchpad_v2.wasm\ncommit ${aba}\n# dyor_disperse.wasm: contracts/disperse\n${disperse}  dist/dyor_disperse.wasm\ncommit ${df}\n`;
  const r = parseReviewed(text);
  assertEquals(r.commits.get("dyor_launchpad_v2.wasm"), aba);
  assertEquals(r.commits.get("dyor_disperse.wasm"), df);
  const alone = checkReviewed("testnet", text, [{ file: "dyor_disperse.wasm", sha256: disperse }]);
  assert(alone.ok);
  assertEquals(alone.commit, df);
  assertStringIncludes(describeReviewed(alone)[0], `(built from ${df})`);
  assertEquals(alone.rows[0].commit, df);
  assertEquals(checkReviewed("testnet", text, [{ file: "dyor_launchpad_v2.wasm", sha256: v2 }]).commit, aba);
  assertEquals(checkReviewed("testnet", text, [{ file: "dyor_launchpad_v2.wasm", sha256: v2 }, { file: "dyor_disperse.wasm", sha256: disperse }]).commit,
    `${aba}, ${df}`);
  // Before an approval adds Disperse's block, the list doesn't name it: the dry run's header names no commit for it.
  const before = `${v2}  dist/dyor_launchpad_v2.wasm\ncommit ${aba}\n`;
  const unlisted = checkReviewed("testnet", before, [{ file: "dyor_disperse.wasm", sha256: disperse }]);
  assert(!unlisted.ok);
  assertEquals(unlisted.commit, null);
  assertEquals(unlisted.rows[0].commit, null);
  assertEquals(describeReviewed(unlisted)[0], "contracts/review/reviewed-wasm.sha256");
});

Deno.test("a commit line always closes its block: anything else is refused, naming its line", async () => {
  const v2 = await sha256Hex(wasmA);
  const disperse = await sha256Hex(wasmB);
  const later = "cd".repeat(32);
  const aba = "aba398da082973ff2898a0f49c697a4a4f22149c";
  const df = "df361e46059a6268f6b2797dcd150f8f3e5df410";
  const text = `${v2}  dist/dyor_launchpad_v2.wasm\ncommit ${aba}\n${disperse}  dist/dyor_disperse.wasm\ncommit ${df}\n`;
  // A WASM after the last commit line: no commit names where it was built.
  assertThrows(() => parseReviewed(`${text}${later}  dist/dyor_later.wasm\n`), Error, "line 5: dyor_later.wasm comes after the last commit line");
  const trailing = checkReviewed("testnet", `${text}${later}  dist/dyor_later.wasm\n`, [{ file: "dyor_later.wasm", sha256: later }]);
  assert(!trailing.ok);
  assertStringIncludes(trailing.problems[0], "line 5");
  // An empty block: two commit lines in a row, or a header-style commit line at the top.
  assertThrows(() => parseReviewed(`${text}commit ${df}\n`), Error, "line 5: a commit line with no WASM listed since the previous one");
  assertThrows(() => parseReviewed(`# commit: 0123abc\n${v2}  dist/dyor_launchpad_v2.wasm\n`), Error, "line 1: a commit line with no WASM");
  assertThrows(() => parseReviewed(`# reviewed v2 list\ncommit ${aba}\n${v2}  dist/dyor_launchpad_v2.wasm\ncommit ${aba}\n`), Error, "line 2:");
  // A name listed twice, even with the same hash: in one block, or in two.
  assertThrows(() => parseReviewed(`${v2}  dist/dyor_launchpad_v2.wasm\n${v2}  dist/dyor_launchpad_v2.wasm\ncommit ${aba}\n`), Error,
    "line 2: dyor_launchpad_v2.wasm is listed twice");
  assertThrows(() => parseReviewed(`${text}${disperse}  dist/dyor_disperse.wasm\ncommit ${df}\n`), Error, "line 5: dyor_disperse.wasm is listed twice");
  // Each refusal is a refusal of the check too, never a crash.
  const top = checkReviewed("testnet", `# commit: 0123abc\n${v2}  dist/dyor_launchpad_v2.wasm\n`, [{ file: "dyor_launchpad_v2.wasm", sha256: v2 }]);
  assert(!top.ok);
  assertStringIncludes(top.problems[0], "line 1");
});
