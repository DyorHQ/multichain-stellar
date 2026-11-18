#!/bin/zsh
# Xcode Cloud runs this after each xcodebuild action. For an archive it is the RELEASE GATE of scripts/testflight.sh:
# a cloud archive goes to TestFlight without ever running that script, so the same checks run here, and a non-zero
# exit fails the archive action before its TestFlight post-action can distribute the build.
#
# 1. The build number: Xcode Cloud numbers its own builds (CI_BUILD_NUMBER, from App Store Connect's Xcode Cloud
#    settings), not project.yml. An archive numbered lower than project.yml's CFBundleVersion is refused, by its
#    Info.plist and by CI_BUILD_NUMBER, so a cloud build never goes out under a number a local release already passed.
# 2. The Stellar release gate (scripts/stellar-release-gate.py, no network): its tree part (project.yml's Release
#    settings, no testnet-qa pins file, the String Catalogs, StellarKit's and DyorLite's tests with the shared verifier
#    vectors) and its built part (this archive's Stellar text, from CI_DERIVED_DATA_PATH, and the archived Info.plist).
#    The archive's own build phases ran the settings and Info.plist parts already. swift test fetches StellarKit's
#    pinned swift-crypto when the runner hasn't got it (the only network it uses, as the build's own resolution does).
# 3. The SECURITY GATE: anywhere in the .xcarchive and the App Store export, every non-public Secrets.xcconfig value,
#    keyed RPC-provider URLs and private-key patterns (scripts/dev/secret-scan.sh, which prints names only, never
#    values). The values come from the Secrets.xcconfig that ci_post_clone.sh writes from the workflow's environment.
# The Monad gates of earlier builds (check-launchpad-addresses.py --release, DyorKit's release tests) no longer run:
# nothing Monad ships reachable in a Stellar build, and they needed public Monad RPCs.
set -euo pipefail
set +x # never trace: the scanner holds secret values in variables
[[ ${CI_XCODEBUILD_ACTION:-} == archive ]] || exit 0
cd "$(dirname "$0")/.."

ARCHIVE=${CI_ARCHIVE_PATH:-}
if [[ -z $ARCHIVE || ! -d $ARCHIVE ]]; then
  echo "error: CI_ARCHIVE_PATH does not name an archive, so it cannot be checked; refusing to ship it." >&2
  exit 1
fi
APP="$ARCHIVE/Products/Applications/DyorHQ.app"
[[ -d $APP ]] || { echo "error: the archive has no app bundle at $APP; refusing to ship it." >&2; exit 1; }

FLOOR=$(sed -n 's/.*CFBundleVersion: "\(.*\)"/\1/p' project.yml)
BUILT=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP/Info.plist" 2>/dev/null || true)
[[ $FLOOR == <-> ]] || { echo "error: project.yml has no numeric CFBundleVersion; refusing to ship." >&2; exit 1; }
for number in "$BUILT" ${CI_BUILD_NUMBER:-}; do
  if [[ $number != <-> ]] || (( number < FLOOR )); then
    echo "error: REFUSING TO SHIP — build number '$number' is lower than project.yml's $FLOOR (set Xcode Cloud's next build number to $FLOOR or more)." >&2
    exit 1
  fi
done
echo "Build number: ${CI_BUILD_NUMBER:-$BUILT} (project.yml: $FLOOR) ✓"

for tool in python3 swift; do
  command -v $tool >/dev/null || { echo "error: $tool is missing, so the Stellar release gate cannot run; refusing to ship." >&2; exit 1; }
done
if ! python3 -I scripts/stellar-release-gate.py tree >&2; then
  echo "error: REFUSING TO SHIP — the Stellar release gate refused this tree (above)." >&2
  exit 1
fi
DERIVED=${CI_DERIVED_DATA_PATH:-}
[[ -n $DERIVED && -d $DERIVED ]] || { echo "error: CI_DERIVED_DATA_PATH is not set, so this build's text cannot be checked; refusing to ship." >&2; exit 1; }
if ! python3 -I scripts/stellar-release-gate.py built "$DERIVED" "$APP" >&2; then
  echo "error: REFUSING TO SHIP — the Stellar release gate refused the archive (above)." >&2
  exit 1
fi

SCANNER=../scripts/dev/secret-scan.sh
[[ -f $SCANNER ]] || { echo "error: $SCANNER is missing; refusing to ship an unchecked archive." >&2; exit 1; }
LEAKS=()
if grep -rqE 'alchemy\.com/v2/[A-Za-z0-9_-]|infura\.io/v3/[0-9a-f]|quiknode\.pro/[0-9a-f]' "$ARCHIVE"; then LEAKS+=("keyed RPC provider URL"); fi
# The .ipa of the App Store export, when this action exported one, is unpacked and checked too.
for target in "$ARCHIVE" ${CI_APP_STORE_SIGNED_APP_PATH:-}; do
  [[ -e $target ]] || continue
  if ! env -u SECRET_SCAN_ENV -u SECRET_SCAN_XCCONFIG -u BASH_ENV -u SHELLOPTS /bin/bash "$SCANNER" --path "$target" >&2; then
    LEAKS+=("secret values or key patterns listed above by secret-scan (${target:t})")
  fi
done
if (( ${#LEAKS[@]} )); then
  echo "error: REFUSING TO SHIP — the archive contains: ${LEAKS[*]}" >&2
  echo "Keep secrets server-side (see the notes in project.yml); do not add secret values to the Xcode Cloud workflow." >&2
  exit 1
fi
echo "Security gate: no secrets found in the archive ✓"
