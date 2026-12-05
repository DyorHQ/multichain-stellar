#!/usr/bin/env python3
"""The release gate of DyorHQ on Stellar: what an archive must pass before it goes to TestFlight or the App Store.

Four parts, each run where its inputs exist:

    python3 -I scripts/stellar-release-gate.py tree                         # before archiving, from app/ios
    python3 -I scripts/stellar-release-gate.py built <DerivedData> <DyorHQ.app>   # after archiving, before upload
    python3 -I scripts/stellar-release-gate.py settings                     # the archive's build phase, before compiling
    python3 -I scripts/stellar-release-gate.py plist <built Info.plist>     # the archive's build phase, after the plist

tree     project.yml's Release settings: LITE_API_URL is the hosted function (https://<project>.supabase.co/functions/
         v1/lite), LITE_API_URL_MAINNET empty or another hosted function (never Testnet's), LitePinned
         (DYOR_DEBUG_LITE_PINNED) is empty or "testnet", and no Release setting names
         STELLAR_QA_PINS; no testnet-qa pins file (PinnedContracts+TestnetQA.swift) in the tree; scripts/dev/
         check-strings.py --enforce; StellarKit's and DyorLite's `swift test` (StellarKit's include the shared verifier
         vectors, Vectors/verifier.json).
built    Internal/check-lite-strings.py --enforce on the build's .stringsdata (an archive's included), the app's
         Info.plist as `plist` checks it, and the signed app's entitlements its sign-in doors need: Sign in with Apple,
         and the passkey domain (webcredentials:accounts.dyorhq.fun).
settings what only the build knows (scripts/testflight.sh and Xcode Cloud can't see a command-line override): the
         configuration is Release, SWIFT_ACTIVE_COMPILATION_CONDITIONS has no STELLAR_QA_PINS, LITE_API_URL is the hosted
         function, LITE_API_URL_MAINNET is empty or another hosted function, and DYOR_DEBUG_LITE_PINNED is empty or
         "testnet".
plist    the Info.plist that ships: no App Transport Security exception (NSAllowsLocalNetworking, which the Debug build's
         script adds, or any arbitrary-loads key or exception domain), LITE_API_URL the hosted function,
         LITE_API_URL_MAINNET empty or another hosted function, LITE_MEDIA_BASE
         https, LITE_RENDER_BASE empty or https, LitePinned empty or "testnet", and every sign-in door on: PrivyAppID and
         PrivyClientID set (Apple, Google and email), SocialLoginsEnabled and PasskeysEnabled YES. Each door shows only
         where the build carries its setting (AppConfig.swift), so an archive made from a checkout whose
         Secrets.xcconfig lacks one would quietly ship without it; the owner decided every TestFlight build offers every
         way in (2026-11-17).

app/tests/stellar-release-gate.test.mjs runs the settings and plist parts on made-up inputs, and project.yml's and the
pins file's checks, with no Xcode and no network (node --test, as CI's release-gate job does).

It needs no network: nothing here calls a server. The one exception is SwiftPM's: `swift test` uses StellarKit's single
dependency (swift-crypto) at the version Package.resolved pins, from the package's own .build or SwiftPM's cache, and
fetches it from GitHub only on a machine that has neither (a fresh Xcode Cloud runner), as the app's build does.
Prints what it checks and why it refuses ("REFUSED: …"), never a secret: it reads project.yml, the String Catalogs,
test output and the Info.plist's Stellar keys only. Exit 0: passed; 1: refused; 2: it can't run (bad arguments).
"""
import os
import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from urllib.parse import urlparse

IOS = Path(__file__).resolve().parent.parent  # app/ios
APP = IOS.parent  # app/
TARGET = "DyorHQ"
QA_CONDITION = "STELLAR_QA_PINS"
PINNED_OK = ("", "testnet")
ATS_EXCEPTIONS = ("NSAllowsLocalNetworking", "NSAllowsArbitraryLoads", "NSAllowsArbitraryLoadsInWebContent",
                  "NSAllowsArbitraryLoadsForMedia", "NSExceptionDomains")
# AppConfig.swift's reading of a YES/NO key.
TRUE_VALUES = ("yes", "true", "1")
# Passkey accounts' rpId (Mera.relyingParty in DyorKit, project.yml's entitlements): without it no passkey works.
PASSKEY_DOMAIN = "webcredentials:accounts.dyorhq.fun"

refusals = []


def say(message):
    print(f"stellar-release-gate: {message}", flush=True)


def refuse(message):
    refusals.append(message)
    print(f"stellar-release-gate: REFUSED: {message}", file=sys.stderr, flush=True)


def finish(part):
    if refusals:
        print(f"stellar-release-gate: {part}: {len(refusals)} refusal(s); this build must not ship.", file=sys.stderr)
        sys.exit(1)
    say(f"{part}: passed ✓")
    sys.exit(0)


# --- project.yml, read without a YAML library (python3 -I has the standard library only) ---------------------------

def yaml_values(path):
    """{(key, key, …): value} for every `key: value` line of a block-style YAML file, by its indentation; comments and
    list items are skipped, values unquoted. Enough for project.yml's settings, which are scalars."""
    values, stack = {}, []
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.split(" #", 1)[0].rstrip() if not raw.lstrip().startswith("#") else ""
        match = re.match(r"^(\s*)([A-Za-z0-9_.$()-]+):(?:\s+(.*))?$", line)
        if not match:
            continue
        indent, key, value = len(match.group(1)), match.group(2), (match.group(3) or "").strip()
        while stack and stack[-1][0] >= indent:
            stack.pop()
        stack.append((indent, key))
        if value:
            if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
                value = value[1:-1]
            values[tuple(k for _, k in stack)] = value
    return values


def expand(value):
    """An xcconfig-style value as the build reads it: `$()` (how project.yml writes "//") expands to nothing."""
    return value.replace("$()", "")


def hosted_api(url):
    """Why `url` isn't the hosted Lite function, or None when it is."""
    parsed = urlparse(url)
    host = (parsed.hostname or "").lower()
    if parsed.scheme != "https":
        return f"{url!r} is not https"
    if host in ("localhost", "127.0.0.1", "::1", "0.0.0.0") or host.endswith(".local") or re.fullmatch(r"[\d.]+", host):
        return f"{url!r} is a local address"
    if not host.endswith(".supabase.co") or parsed.path.rstrip("/") != "/functions/v1/lite":
        return f"{url!r} is not the hosted function (https://<project>.supabase.co/functions/v1/lite)"
    return None


def mainnet_api(url, testnet):
    """Why `url`, the build's LITE_API_URL_MAINNET, can't ship, or None when it can: empty (Mainnet not available yet,
    the app stays on Testnet), or a hosted Lite function that isn't Testnet's own."""
    if not url:
        return None
    if problem := hosted_api(url):
        return problem
    if url.rstrip("/") == (testnet or "").rstrip("/"):
        return f"{url!r} is Testnet's API too: Mainnet would talk to Testnet's service"
    return None


def check_project():
    spec = IOS / "project.yml"
    values = yaml_values(spec)
    release = {path[-1]: value for path, value in values.items()
               if path[:2] == ("targets", TARGET) and path[2:5] == ("settings", "configs", "Release")}
    base = {path[-1]: value for path, value in values.items()
            if path[:2] == ("targets", TARGET) and path[2:4] == ("settings", "base")}
    project = {path[-1]: value for path, value in values.items()
               if path[:1] == ("settings",) and (path[1:2] == ("base",) or path[1:3] == ("configs", "Release"))}
    api = expand(release.get("LITE_API_URL", ""))
    if not api:
        refuse("project.yml: the DyorHQ target's Release config sets no LITE_API_URL")
    elif problem := hosted_api(api):
        refuse(f"project.yml: the Release LITE_API_URL {problem}")
    mainnet = expand(release.get("LITE_API_URL_MAINNET", ""))
    if problem := mainnet_api(mainnet, api):
        refuse(f"project.yml: the Release LITE_API_URL_MAINNET {problem}")
    pinned = release.get("DYOR_DEBUG_LITE_PINNED")
    if pinned is None:
        refuse("project.yml: the Release config doesn't set DYOR_DEBUG_LITE_PINNED (LitePinned) empty")
    elif expand(pinned) not in PINNED_OK:
        refuse(f"project.yml: the Release LitePinned is {pinned!r}, not empty or 'testnet'")
    for scope, settings in (("the target's base", base), ("the Release config", release), ("the project's", project)):
        for key, value in settings.items():
            if QA_CONDITION in value:
                refuse(f"project.yml: {scope} setting {key} names {QA_CONDITION}: the Release build would sign with "
                       "testnet-qa's pins")
    say(f"project.yml: Release LITE_API_URL {api or '(none)'}, LitePinned {pinned!r}, no {QA_CONDITION}")


def packages_dir():
    """The Stellar packages project.yml builds with (StellarKit's path, ../../ios/Packages/StellarKit)."""
    values = yaml_values(IOS / "project.yml")
    path = values.get(("packages", "StellarKit", "path"))
    if not path:
        refuse("project.yml names no StellarKit package path")
        return None
    return (IOS / path).resolve().parent


def sources_named(root, pattern):
    """The files under `root` whose name matches `pattern`, skipping build products, derived data and git."""
    for folder, dirs, files in os.walk(root):
        dirs[:] = [d for d in dirs if not (d.startswith(("DerivedData", ".")) or d in ("build", "node_modules")
                                           or d.endswith(".xcodeproj"))]
        yield from (Path(folder) / name for name in files if re.fullmatch(pattern, name))


def check_no_qa_pins(packages):
    found = sorted(p for root in (packages, IOS) if root and root.is_dir()
                   for p in sources_named(root, r"PinnedContracts\+\w*QA\w*\.swift"))
    for path in found:
        refuse(f"a testnet-qa pins file is in the tree: {os.path.relpath(path, IOS)} (gen-pinned.ts --deployment "
               "testnet-qa writes it for local runs; delete it)")
    if not found:
        say("no testnet-qa pins file in the tree")


# --- the checks other scripts make -----------------------------------------------------------------------------------

def run(command, cwd, env=None, quiet=False):
    """(exit status, output) of `command`; its output is echoed unless quiet."""
    result = subprocess.run(command, cwd=cwd, env=env, capture_output=True, text=True)
    output = result.stdout + result.stderr
    if not quiet and output.strip():
        print(output.rstrip(), flush=True)
    return result.returncode, output


def check_strings():
    """scripts/dev/check-strings.py --enforce reads the app repository's tracked catalogs. In the multichain-stellar
    repository the app is app/: it runs against an index of app/ alone, as scripts/agent/verify-app.sh does."""
    top = subprocess.run(["git", "rev-parse", "--show-toplevel"], cwd=APP, capture_output=True, text=True)
    if top.returncode:
        refuse("check-strings.py needs a git checkout of the app; this isn't one")
        return
    command = [sys.executable, "-I", "scripts/dev/check-strings.py", "--enforce"]
    root = Path(top.stdout.strip()).resolve()
    if root == APP.resolve():
        status, _ = run(command, APP)
    else:
        prefix = APP.resolve().relative_to(root).as_posix() + "/"
        listed = subprocess.run(["git", "ls-files", "-s", "-z", "--", prefix], cwd=root, capture_output=True, check=True).stdout
        with tempfile.TemporaryDirectory() as scratch:
            index = os.path.join(scratch, "index")
            env = dict(os.environ, GIT_INDEX_FILE=index)
            subprocess.run(["git", "update-index", "-z", "--index-info"], cwd=root, env=env, check=True,
                           input=listed.replace(b"\t" + prefix.encode(), b"\t"))
            git_dir = subprocess.run(["git", "rev-parse", "--absolute-git-dir"], cwd=root, capture_output=True, text=True,
                                     check=True).stdout.strip()
            status, _ = run(command, APP, env=dict(env, GIT_DIR=git_dir, GIT_WORK_TREE=str(APP.resolve())))
    if status:
        refuse("check-strings.py --enforce found untranslated or malformed text (above)")


def check_swift(packages):
    for name in ("StellarKit", "DyorLite"):
        package = packages / name if packages else None
        if not package or not (package / "Package.swift").is_file():
            refuse(f"{name} isn't at {package}: the release can't be tested")
            continue
        say(f"swift test: {name}" + (" (with the shared verifier vectors)" if name == "StellarKit" else ""))
        status, output = run(["swift", "test", "--disable-automatic-resolution"], package, quiet=True)
        summary = [line.strip() for line in output.splitlines() if re.search(r"Executed \d+ tests?", line)]
        failures = [line.strip() for line in output.splitlines() if re.search(r"error: |: error:|failed -|XCTAssert", line)]
        for line in failures[:40]:
            print(f"  {line}", flush=True)
        if summary:
            print(f"  {summary[-1]}", flush=True)
        if status:
            refuse(f"{name}'s swift test failed (exit {status}){'' if failures else ': ' + output.strip()[-400:]}")


def check_lite_strings(derived):
    status, _ = run([sys.executable, "-I", "Internal/check-lite-strings.py", "--derived", str(derived), "--enforce"], IOS)
    if status == 2:
        refuse("check-lite-strings.py could not run on this build (above): the Stellar text is unchecked")
    elif status:
        refuse("check-lite-strings.py --enforce found Stellar text that isn't translated or in its table (above)")


# --- the build's own settings and the Info.plist that ships ----------------------------------------------------------

def check_settings(env):
    configuration = env.get("CONFIGURATION", "")
    if configuration != "Release":
        refuse(f"the archive is built {configuration or '(no configuration)'}, not Release")
    conditions = env.get("SWIFT_ACTIVE_COMPILATION_CONDITIONS", "")
    if QA_CONDITION in conditions.split():
        refuse(f"SWIFT_ACTIVE_COMPILATION_CONDITIONS has {QA_CONDITION}: this build would sign with testnet-qa's pins "
               "(drop DYOR_EXTRA_CONDITIONS)")
    api = env.get("LITE_API_URL", "")
    if problem := hosted_api(api):
        refuse(f"the build's LITE_API_URL {problem}")
    if problem := mainnet_api(env.get("LITE_API_URL_MAINNET", ""), api):
        refuse(f"the build's LITE_API_URL_MAINNET {problem}")
    pinned = env.get("DYOR_DEBUG_LITE_PINNED", "")
    if pinned not in PINNED_OK:
        refuse(f"the build's LitePinned (DYOR_DEBUG_LITE_PINNED) is {pinned!r}, not empty or 'testnet'")
    say(f"build settings: {configuration}, conditions {conditions.strip()!r}, LITE_API_URL {api}, LitePinned {pinned!r}")


def check_plist(path):
    try:
        info = plistlib.loads(Path(path).read_bytes())
    except (OSError, ValueError) as error:
        refuse(f"{path} isn't a readable Info.plist ({error.__class__.__name__})")
        return
    transport = info.get("NSAppTransportSecurity") or {}
    for key in ATS_EXCEPTIONS:
        if key in transport:
            refuse(f"the Info.plist allows {key} ({transport[key]!r}): a Release build never talks plain HTTP or to "
                   "local addresses (the Debug build's Local Networking script adds NSAllowsLocalNetworking)")
    api = info.get("LITE_API_URL", "")
    if problem := hosted_api(api):
        refuse(f"the Info.plist's LITE_API_URL {problem}")
    if problem := mainnet_api(info_string(info, "LITE_API_URL_MAINNET"), api):
        refuse(f"the Info.plist's LITE_API_URL_MAINNET {problem}")
    media = info.get("LITE_MEDIA_BASE", "")
    if urlparse(media).scheme != "https":
        refuse(f"the Info.plist's LITE_MEDIA_BASE {media!r} is not https")
    # The image renderer is optional (without it the app loads the originals, as a Debug build does), but one that is
    # set is https like the bucket it renders.
    render = info.get("LITE_RENDER_BASE", "")
    if render and urlparse(render).scheme != "https":
        refuse(f"the Info.plist's LITE_RENDER_BASE {render!r} is not https")
    pinned = info.get("LitePinned", "")
    if pinned not in PINNED_OK:
        refuse(f"the Info.plist's LitePinned is {pinned!r}, not empty or 'testnet'")
    say(f"Info.plist: no App Transport Security exception, LITE_API_URL {api}, LitePinned {pinned!r}, "
        f"build {info.get('CFBundleShortVersionString')} ({info.get('CFBundleVersion')})")
    check_doors(info)


def info_string(info, key):
    """An Info.plist key as AppConfig.swift reads it: trimmed, and an unset xcconfig variable ("$(NAME)") as empty."""
    raw = info.get(key, "")
    raw = raw.strip() if isinstance(raw, str) else ""
    return "" if raw.startswith("$(") else raw


def check_doors(info):
    """Every sign-in door is on in the Info.plist that ships, as AppConfig.swift reads it. Prints which doors are on,
    never a value."""
    privy = bool(info_string(info, "PrivyAppID")) and bool(info_string(info, "PrivyClientID"))
    social = info_string(info, "SocialLoginsEnabled").lower() in TRUE_VALUES
    passkeys = info_string(info, "PasskeysEnabled").lower() in TRUE_VALUES
    if not privy:
        refuse("the Info.plist has no PrivyAppID or no PrivyClientID (PRIVY_APP_ID and PRIVY_CLIENT_ID in "
               "Secrets.xcconfig): Apple, Google and email sign-in would be missing")
    if not social:
        refuse("the Info.plist's SocialLoginsEnabled isn't YES (SOCIAL_LOGINS_ENABLED=YES in Secrets.xcconfig): Apple "
               "and Google sign-in would be missing")
    if not passkeys:
        refuse("the Info.plist's PasskeysEnabled isn't YES (PASSKEYS_ENABLED=YES in Secrets.xcconfig): passkey sign-in "
               "would be missing")
    doors = (["Apple", "Google"] if privy and social else []) + (["email"] if privy else []) + \
        (["passkey"] if passkeys else []) + ["recovery phrase", "secret key", "Watch"]
    say(f"sign-in doors on: {', '.join(doors)}")


def check_entitlements(app):
    """The signed app's entitlements its doors need: Sign in with Apple (Default) and the passkey domain. Reads them with
    codesign, after it verifies the signature: an app whose signature doesn't hold can't be checked, and is refused."""
    try:
        verified = subprocess.run(["codesign", "--verify", str(app)], capture_output=True)
        result = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", str(app)], capture_output=True)
    except OSError as error:
        refuse(f"codesign couldn't run ({error.__class__.__name__}): the app's entitlements are unchecked")
        return
    if verified.returncode:
        refuse(f"{app} isn't validly signed (codesign --verify, exit {verified.returncode}): its entitlements are "
               "unchecked")
        return
    if result.returncode:
        refuse(f"codesign couldn't read {app}'s entitlements (exit {result.returncode}; is it signed?): Sign in with Apple "
               "and passkeys are unchecked")
        return
    try:
        entitlements = plistlib.loads(result.stdout) if result.stdout.strip() else {}
    except ValueError as error:
        refuse(f"{app}'s entitlements aren't a readable plist ({error.__class__.__name__})")
        return
    apple = entitlements.get("com.apple.developer.applesignin") or []
    domains = entitlements.get("com.apple.developer.associated-domains") or []
    if not isinstance(apple, list) or "Default" not in apple:
        refuse("the app isn't entitled to Sign in with Apple (com.apple.developer.applesignin [Default], project.yml's "
               "entitlements): Apple sign-in would fail")
    if not isinstance(domains, list) or PASSKEY_DOMAIN not in domains:
        refuse(f"the app's associated domains lack {PASSKEY_DOMAIN} (project.yml's entitlements): passkey sign-in would "
               "fail")
    if isinstance(apple, list) and "Default" in apple and isinstance(domains, list) and PASSKEY_DOMAIN in domains:
        say(f"entitlements: Sign in with Apple, {PASSKEY_DOMAIN}")


def main(argv):
    part = argv[1] if len(argv) > 1 else ""
    if part == "tree" and len(argv) == 2:
        check_project()
        packages = packages_dir()
        check_no_qa_pins(packages)
        check_strings()
        check_swift(packages)
    elif part == "built" and len(argv) == 4:
        check_lite_strings(Path(argv[2]))
        check_plist(Path(argv[3]) / "Info.plist")
        check_entitlements(Path(argv[3]))
    elif part == "settings" and len(argv) == 2:
        check_settings(os.environ)
    elif part == "plist" and len(argv) == 3:
        check_plist(argv[2])
    else:
        print(__doc__.split("\n\n")[1], file=sys.stderr)
        sys.exit(2)
    finish(part)


if __name__ == "__main__":
    main(sys.argv)
