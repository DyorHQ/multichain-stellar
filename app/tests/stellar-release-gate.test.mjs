import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { after, before, test } from "node:test";
import { fileURLToPath } from "node:url";

/* The release gate of DyorHQ on Stellar (ios/scripts/stellar-release-gate.py), run as the archive's build phases run it:
   `python3 -I <gate> settings` with the build's settings in its environment, and `python3 -I <gate> plist <Info.plist>`.
   Its project.yml and pins-file checks run through the module itself (importlib, as its hyphenated name can't be
   imported by name), on made-up trees and on the tracked project.yml. Every input is made up here, in a throwaway
   directory, with values generated on each run (a fake project ref and fake Privy ids); nothing reads Secrets.xcconfig
   or a real Info.plist, and nothing needs Xcode, codesign or the network. The `tree` and `built` parts (git, swift test,
   codesign) are not run. Each refusal below fails if its check is dropped or loosened. */
const root = fileURLToPath(new URL("..", import.meta.url));
const GATE = process.env.STELLAR_RELEASE_GATE || path.join(root, "ios/scripts/stellar-release-gate.py");
let dir;
let n = 0;

before(() => {
  dir = mkdtempSync(path.join(tmpdir(), "stellar-release-gate-"));
});
after(() => rmSync(dir, { recursive: true, force: true }));

const letters = (count) => Array.from(randomBytes(count), (b) => "abcdefghijklmnopqrstuvwxyz"[b % 26]).join("");
const REF = letters(20);
const HOSTED = `https://${REF}.supabase.co/functions/v1/lite`;
const PRIVY_APP = `fake${randomBytes(12).toString("hex")}`;
const PRIVY_CLIENT = `client-fake-${randomBytes(12).toString("hex")}`;

/** The gate run with `args`, from the throwaway directory, with PATH and `env` as its whole environment. */
function gate(args, env = {}) {
  const r = spawnSync("python3", ["-I", GATE, ...args], { cwd: dir, env: { PATH: process.env.PATH, ...env }, encoding: "utf8" });
  assert.equal(r.error, undefined, String(r.error));
  return { status: r.status, stdout: r.stdout, stderr: r.stderr, out: r.stdout + r.stderr };
}

function assertPassed(r, part, why) {
  assert.equal(r.status, 0, `${why}\n${r.out}`);
  assert.match(r.stdout, new RegExp(`${part}: passed`), why);
  assert.doesNotMatch(r.out, /REFUSED/, why);
}

function assertRefused(r, why, pattern) {
  assert.equal(r.status, 1, `${why}\n${r.out}`);
  assert.match(r.stderr, /REFUSED: /, why);
  assert.match(r.stderr, /this build must not ship/, why);
  if (pattern) assert.match(r.stderr, pattern, why);
  assert.doesNotMatch(r.out, /Traceback/, why);
}

// ------------------------------------------------------------------------------------------------ settings

const SETTINGS = {
  CONFIGURATION: "Release",
  SWIFT_ACTIVE_COMPILATION_CONDITIONS: "STELLAR_LITE",
  LITE_API_URL: HOSTED,
  DYOR_DEBUG_LITE_PINNED: "",
};

test("settings: a Release build with the hosted function and testnet's pins passes", () => {
  assertPassed(gate(["settings"], SETTINGS), "settings", "the clean settings");
  assertPassed(gate(["settings"], { ...SETTINGS, DYOR_DEBUG_LITE_PINNED: "testnet" }), "settings", "LitePinned testnet");
  assertPassed(gate(["settings"], { ...SETTINGS, LITE_API_URL: `${HOSTED}/` }), "settings", "a trailing slash");
  assertPassed(gate(["settings"], { ...SETTINGS, SWIFT_ACTIVE_COMPILATION_CONDITIONS: "" }), "settings", "no conditions");
  const { DYOR_DEBUG_LITE_PINNED: _pinned, ...unpinned } = SETTINGS;
  assertPassed(gate(["settings"], unpinned), "settings", "LitePinned unset");
});

test("settings: a Debug build, the testnet-qa pins, a local or foreign API URL or testnet-qa's LitePinned are refused", () => {
  const { CONFIGURATION: _c, ...noConfiguration } = SETTINGS;
  const { LITE_API_URL: _a, ...noApi } = SETTINGS;
  const refused = {
    "a Debug build": [{ ...SETTINGS, CONFIGURATION: "Debug" }, /not Release/],
    "no configuration": [noConfiguration, /not Release/],
    "STELLAR_QA_PINS in the conditions": [{ ...SETTINGS, SWIFT_ACTIVE_COMPILATION_CONDITIONS: "DEBUG STELLAR_QA_PINS" }, /STELLAR_QA_PINS/],
    "STELLAR_QA_PINS alone": [{ ...SETTINGS, SWIFT_ACTIVE_COMPILATION_CONDITIONS: "STELLAR_QA_PINS" }, /STELLAR_QA_PINS/],
    "plain http": [{ ...SETTINGS, LITE_API_URL: `http://${REF}.supabase.co/functions/v1/lite` }, /not https/],
    "the local service": [{ ...SETTINGS, LITE_API_URL: "http://127.0.0.1:8000/lite" }, /not https/],
    "127.0.0.1 over https": [{ ...SETTINGS, LITE_API_URL: "https://127.0.0.1/functions/v1/lite" }, /local address/],
    "localhost": [{ ...SETTINGS, LITE_API_URL: "https://localhost/functions/v1/lite" }, /local address/],
    "::1": [{ ...SETTINGS, LITE_API_URL: "https://[::1]/functions/v1/lite" }, /local address/],
    "a private address": [{ ...SETTINGS, LITE_API_URL: "https://10.0.0.5/functions/v1/lite" }, /local address/],
    "a .local name": [{ ...SETTINGS, LITE_API_URL: "https://box.local/functions/v1/lite" }, /local address/],
    "another function": [{ ...SETTINGS, LITE_API_URL: `https://${REF}.supabase.co/functions/v1/other` }, /not the hosted function/],
    "a look-alike host": [{ ...SETTINGS, LITE_API_URL: `https://${REF}.supabase.co.example.com/functions/v1/lite` }, /not the hosted function/],
    "another host": [{ ...SETTINGS, LITE_API_URL: "https://example.com/functions/v1/lite" }, /not the hosted function/],
    "an empty API URL": [{ ...SETTINGS, LITE_API_URL: "" }, /not https/],
    "no API URL": [noApi, /not https/],
    "testnet-qa's LitePinned": [{ ...SETTINGS, DYOR_DEBUG_LITE_PINNED: "testnet-qa" }, /LitePinned/],
  };
  for (const [why, [env, pattern]] of Object.entries(refused)) assertRefused(gate(["settings"], env), why, pattern);
});

const MAINNET = `https://${letters(20)}.supabase.co/functions/v1/lite`;

test("settings: Mainnet's API passes empty (Mainnet not available yet) or as another hosted function, never Testnet's or a local one", () => {
  assertPassed(gate(["settings"], { ...SETTINGS, LITE_API_URL_MAINNET: "" }), "settings", "Mainnet's API empty");
  assertPassed(gate(["settings"], { ...SETTINGS, LITE_API_URL_MAINNET: MAINNET }), "settings", "Mainnet's own hosted function");
  const refused = {
    "Testnet's API as Mainnet's": [{ ...SETTINGS, LITE_API_URL_MAINNET: HOSTED }, /LITE_API_URL_MAINNET .* Testnet's API too/],
    "Testnet's with a trailing slash": [{ ...SETTINGS, LITE_API_URL_MAINNET: `${HOSTED}/` }, /Testnet's API too/],
    "the local service": [{ ...SETTINGS, LITE_API_URL_MAINNET: "http://127.0.0.1:8000/lite" }, /LITE_API_URL_MAINNET .* not https/],
    "another host": [{ ...SETTINGS, LITE_API_URL_MAINNET: "https://example.com/functions/v1/lite" }, /LITE_API_URL_MAINNET .* not the hosted function/],
  };
  for (const [why, [env, pattern]] of Object.entries(refused)) assertRefused(gate(["settings"], env), why, pattern);
});

// ------------------------------------------------------------------------------------------------ the Info.plist

const esc = (s) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
const plistValue = (v) =>
  typeof v === "boolean"
    ? (v ? "<true/>" : "<false/>")
    : typeof v === "string"
    ? `<string>${esc(v)}</string>`
    : `<dict>${Object.entries(v).map(([k, x]) => `<key>${esc(k)}</key>${plistValue(x)}`).join("")}</dict>`;

/** An XML Info.plist holding `info`, written to the throwaway directory; its path. */
function writePlist(info) {
  const file = path.join(dir, `Info-${++n}.plist`);
  writeFileSync(file, `<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0">${plistValue(info)}</plist>\n`);
  return file;
}

const without = (info, key) => Object.fromEntries(Object.entries(info).filter(([k]) => k !== key));

const INFO = {
  CFBundleShortVersionString: "1.0",
  CFBundleVersion: "34",
  LITE_API_URL: HOSTED,
  LITE_MEDIA_BASE: `https://${REF}.supabase.co/storage/v1/object/public/lite-media/`,
  LITE_RENDER_BASE: `https://${REF}.supabase.co/storage/v1/render/image/public/lite-media/`,
  LitePinned: "",
  PrivyAppID: PRIVY_APP,
  PrivyClientID: PRIVY_CLIENT,
  SocialLoginsEnabled: "YES",
  PasskeysEnabled: "YES",
};

test("plist: the Info.plist of a clean Release build passes, and names no secret", () => {
  for (const [why, info] of Object.entries({
    "the clean Info.plist": INFO,
    "LitePinned testnet": { ...INFO, LitePinned: "testnet" },
    "no image renderer (the originals load)": without(INFO, "LITE_RENDER_BASE"),
    "an empty image renderer": { ...INFO, LITE_RENDER_BASE: "" },
    "an empty transport-security dictionary": { ...INFO, NSAppTransportSecurity: {} },
    "true written as true": { ...INFO, SocialLoginsEnabled: "true", PasskeysEnabled: "1" },
  })) {
    const r = gate(["plist", writePlist(info)]);
    assertPassed(r, "plist", why);
    assert.match(r.stdout, /sign-in doors on: Apple, Google, email, passkey/, why);
    assert.ok(!r.out.includes(PRIVY_APP) && !r.out.includes(PRIVY_CLIENT), `${why}: a Privy id was printed`);
  }
});

test("plist: every transport-security exception, a local API, an http media or render base and testnet-qa's pins are refused", () => {
  const exceptions = {
    NSAllowsLocalNetworking: true,
    NSAllowsArbitraryLoads: true,
    NSAllowsArbitraryLoadsInWebContent: true,
    NSAllowsArbitraryLoadsForMedia: true,
    NSExceptionDomains: { "example.com": { NSExceptionAllowsInsecureHTTPLoads: true } },
  };
  for (const [key, value] of Object.entries(exceptions)) {
    assertRefused(gate(["plist", writePlist({ ...INFO, NSAppTransportSecurity: { [key]: value } })]), key, new RegExp(`allows ${key}`));
  }
  // Allowed but set to false is still an exception key in the plist that ships.
  assertRefused(gate(["plist", writePlist({ ...INFO, NSAppTransportSecurity: { NSAllowsLocalNetworking: false } })]), "NSAllowsLocalNetworking false");
  const refused = {
    "the local service": [{ ...INFO, LITE_API_URL: "http://127.0.0.1:8000/lite" }, /LITE_API_URL .* not https/],
    "a local API over https": [{ ...INFO, LITE_API_URL: "https://localhost/functions/v1/lite" }, /LITE_API_URL .* local address/],
    "no API URL": [without(INFO, "LITE_API_URL"), /LITE_API_URL/],
    "an http media base": [{ ...INFO, LITE_MEDIA_BASE: "http://127.0.0.1:8000/lite/v1/local-media/lite-media/" }, /LITE_MEDIA_BASE .* not https/],
    "no media base": [without(INFO, "LITE_MEDIA_BASE"), /LITE_MEDIA_BASE/],
    "an http render base": [{ ...INFO, LITE_RENDER_BASE: `http://${REF}.supabase.co/storage/v1/render/image/public/lite-media/` }, /LITE_RENDER_BASE .* not https/],
    "a render base with no scheme": [{ ...INFO, LITE_RENDER_BASE: `${REF}.supabase.co/storage/v1/render/image/public/lite-media/` }, /LITE_RENDER_BASE/],
    "testnet-qa's LitePinned": [{ ...INFO, LitePinned: "testnet-qa" }, /LitePinned is 'testnet-qa'/],
  };
  for (const [why, [info, pattern]] of Object.entries(refused)) assertRefused(gate(["plist", writePlist(info)]), why, pattern);
});

test("plist: Mainnet's API passes empty or unset, or as another hosted function, never Testnet's", () => {
  assertPassed(gate(["plist", writePlist({ ...INFO, LITE_API_URL_MAINNET: "" })]), "plist", "empty");
  assertPassed(gate(["plist", writePlist({ ...INFO, LITE_API_URL_MAINNET: "$(LITE_API_URL_MAINNET)" })]), "plist", "an unset variable");
  assertPassed(gate(["plist", writePlist({ ...INFO, LITE_API_URL_MAINNET: MAINNET })]), "plist", "Mainnet's own hosted function");
  assertRefused(gate(["plist", writePlist({ ...INFO, LITE_API_URL_MAINNET: HOSTED })]), "Testnet's API", /LITE_API_URL_MAINNET .* Testnet's API too/);
  assertRefused(gate(["plist", writePlist({ ...INFO, LITE_API_URL_MAINNET: "http://127.0.0.1:8000/lite" })]), "local", /LITE_API_URL_MAINNET .* not https/);
});

test("plist: a sign-in door that would be missing is refused, without printing either Privy id", () => {
  const refused = {
    "no PrivyAppID": [without(INFO, "PrivyAppID"), /PrivyAppID/],
    "no PrivyClientID": [without(INFO, "PrivyClientID"), /PrivyClientID/],
    "a blank PrivyAppID": [{ ...INFO, PrivyAppID: "   " }, /PrivyAppID/],
    "an unexpanded PrivyAppID": [{ ...INFO, PrivyAppID: "$(PRIVY_APP_ID)" }, /PrivyAppID/],
    "an unexpanded PrivyClientID": [{ ...INFO, PrivyClientID: "$(PRIVY_CLIENT_ID)" }, /PrivyClientID/],
    "social logins off": [{ ...INFO, SocialLoginsEnabled: "NO" }, /SocialLoginsEnabled/],
    "no passkeys setting": [without(INFO, "PasskeysEnabled"), /PasskeysEnabled/],
    "passkeys off": [{ ...INFO, PasskeysEnabled: "no" }, /PasskeysEnabled/],
  };
  for (const [why, [info, pattern]] of Object.entries(refused)) {
    const r = gate(["plist", writePlist(info)]);
    assertRefused(r, why, pattern);
    assert.ok(!r.out.includes(PRIVY_APP) && !r.out.includes(PRIVY_CLIENT), `${why}: a Privy id was printed`);
  }
});

test("plist: a file that isn't a readable plist, or isn't there, is refused, not a crash", () => {
  const garbage = path.join(dir, "garbage.plist");
  writeFileSync(garbage, "not a plist at all\n");
  assertRefused(gate(["plist", garbage]), "garbage", /isn't a readable Info\.plist/);
  assertRefused(gate(["plist", path.join(dir, "missing.plist")]), "a missing file", /isn't a readable Info\.plist/);
  assertRefused(gate(["plist", dir]), "a directory", /isn't a readable Info\.plist/);
});

test("usage errors exit 2 and check nothing", () => {
  for (const args of [[], ["nope"], ["plist"], ["plist", "a", "b"], ["settings", "extra"], ["built", "only-one"], ["tree", "extra"]]) {
    const r = gate(args, SETTINGS);
    assert.equal(r.status, 2, `${JSON.stringify(args)}\n${r.out}`);
    assert.doesNotMatch(r.out, /REFUSED|passed|Traceback/, JSON.stringify(args));
    assert.equal(r.stdout, "", JSON.stringify(args));
  }
});

// ------------------------------------------------------------------------------------------------ project.yml and the tree

/** The gate's refusals from its project.yml check and/or its pins-file check, with app/ios taken to be `ios` ("-": the
 *  real app/ios, whose tracked project.yml is all check_project reads). */
function checks(ios, parts) {
  const snippet = [
    "import importlib.util, json, sys",
    "from pathlib import Path",
    "spec = importlib.util.spec_from_file_location('stellar_release_gate', sys.argv[1])",
    "gate = importlib.util.module_from_spec(spec)",
    "spec.loader.exec_module(gate)",
    "if sys.argv[2] != '-': gate.IOS = Path(sys.argv[2])",
    "if 'project' in sys.argv[3:]: gate.check_project()",
    "if 'pins' in sys.argv[3:]: gate.check_no_qa_pins(None)",
    "print(json.dumps(gate.refusals))",
  ].join("\n");
  const r = spawnSync("python3", ["-I", "-c", snippet, GATE, ios, ...parts], { cwd: dir, env: { PATH: process.env.PATH }, encoding: "utf8" });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  return JSON.parse(r.stdout.trim().split("\n").at(-1));
}

/** A made-up app/ios with `project` as its project.yml; its path. */
function iosTree(project) {
  const ios = path.join(dir, `ios-${++n}`);
  mkdirSync(ios);
  writeFileSync(path.join(ios, "project.yml"), project);
  return ios;
}

const hostedRelease = `"https:/$()/${REF}.supabase.co/functions/v1/lite"`;
const projectYml = ({ base = '"$(inherited) STELLAR_LITE $(DYOR_EXTRA_CONDITIONS)"', api = hostedRelease, mainnet = '""', pinned = '""', projectRelease = "" } = {}) => `
name: DyorHQ
settings:
  base:
    SWIFT_VERSION: "5.10"
  configs:
    Release:
      SWIFT_COMPILATION_MODE: wholemodule
${projectRelease}
targets:
  DyorHQ:
    type: application
    settings:
      base:
        SWIFT_ACTIVE_COMPILATION_CONDITIONS: ${base}
        DYOR_EXTRA_CONDITIONS: ""
      configs:
        Debug:
          LITE_API_URL: "http:/$()/127.0.0.1:8000/lite"
          DYOR_DEBUG_LITE_PINNED: "$(LITE_PINNED)"
        Release:
          LITE_API_URL: ${api}
${mainnet === null ? "" : `          LITE_API_URL_MAINNET: ${mainnet}\n`}${pinned === null ? "" : `          DYOR_DEBUG_LITE_PINNED: ${pinned}\n`}`;

test("project.yml: the tracked project's Release settings pass, and so does a made-up clean one", () => {
  assert.deepEqual(checks("-", ["project"]), []);
  assert.deepEqual(checks(iosTree(projectYml()), ["project"]), []);
  assert.deepEqual(checks(iosTree(projectYml({ pinned: '"testnet"' })), ["project"]), []);
  assert.deepEqual(checks(iosTree(projectYml({ mainnet: null })), ["project"]), [], "no Mainnet API set");
  assert.deepEqual(checks(iosTree(projectYml({ mainnet: `"https:/$()/${letters(20)}.supabase.co/functions/v1/lite"` })), ["project"]), [],
    "Mainnet's own hosted function");
});

test("project.yml: a local or missing Release API URL, an unset or testnet-qa LitePinned and STELLAR_QA_PINS anywhere are refused", () => {
  const refused = {
    "a local Release API URL": [{ api: '"http:/$()/127.0.0.1:8000/lite"' }, [/Release LITE_API_URL .* not https/]],
    "another Release host": [{ api: '"https:/$()/example.com/functions/v1/lite"' }, [/not the hosted function/]],
    "no Release API URL": [{ api: '""' }, [/sets no LITE_API_URL/]],
    "Testnet's API as Mainnet's": [{ mainnet: hostedRelease }, [/Release LITE_API_URL_MAINNET .* Testnet's API too/]],
    "a local Mainnet API": [{ mainnet: '"http:/$()/127.0.0.1:8000/lite"' }, [/Release LITE_API_URL_MAINNET .* not https/]],
    "no Release LitePinned": [{ pinned: null }, [/doesn't set DYOR_DEBUG_LITE_PINNED/]],
    "testnet-qa's LitePinned": [{ pinned: '"testnet-qa"' }, [/LitePinned is 'testnet-qa'/]],
    "STELLAR_QA_PINS in the target's base": [{ base: '"$(inherited) STELLAR_LITE STELLAR_QA_PINS"' }, [/the target's base setting SWIFT_ACTIVE_COMPILATION_CONDITIONS names STELLAR_QA_PINS/]],
    "STELLAR_QA_PINS in the project's Release": [{ projectRelease: '      OTHER_SWIFT_FLAGS: "-D STELLAR_QA_PINS"' }, [/the project's setting OTHER_SWIFT_FLAGS names STELLAR_QA_PINS/]],
    "all at once": [
      { api: '"http:/$()/127.0.0.1:8000/lite"', pinned: null, base: '"STELLAR_QA_PINS"', projectRelease: '      OTHER_SWIFT_FLAGS: "-D STELLAR_QA_PINS"' },
      [/not https/, /doesn't set DYOR_DEBUG_LITE_PINNED/, /target's base/, /the project's/],
    ],
  };
  for (const [why, [options, patterns]] of Object.entries(refused)) {
    const got = checks(iosTree(projectYml(options)), ["project"]);
    assert.equal(got.length, patterns.length, `${why}: ${JSON.stringify(got)}`);
    patterns.forEach((p, i) => assert.match(got[i], p, why));
  }
  // The Release config's own settings are read too.
  const releaseQa = projectYml().replace('          LITE_API_URL: "https', '          OTHER_SWIFT_FLAGS: "-D STELLAR_QA_PINS"\n          LITE_API_URL: "https');
  const got = checks(iosTree(releaseQa), ["project"]);
  assert.equal(got.length, 1, JSON.stringify(got));
  assert.match(got[0], /the Release config setting OTHER_SWIFT_FLAGS names STELLAR_QA_PINS/);
});

test("the tree: a testnet-qa pins file is refused; the same file in derived data or a build folder is not the tree's", () => {
  const ios = iosTree(projectYml());
  assert.deepEqual(checks(ios, ["pins"]), []);
  for (const folder of ["DerivedData-x/Build", ".build/checkouts", "build/Release"]) {
    mkdirSync(path.join(ios, folder), { recursive: true });
    writeFileSync(path.join(ios, folder, "PinnedContracts+TestnetQA.swift"), "// generated\n");
  }
  assert.deepEqual(checks(ios, ["pins"]), []);
  mkdirSync(path.join(ios, "DyorHQ/Lite"), { recursive: true });
  writeFileSync(path.join(ios, "DyorHQ/Lite/PinnedContracts+TestnetQA.swift"), "// generated\n");
  const got = checks(ios, ["pins"]);
  assert.equal(got.length, 1, JSON.stringify(got));
  assert.match(got[0], /testnet-qa pins file is in the tree: DyorHQ\/Lite\/PinnedContracts\+TestnetQA\.swift/);
});
