# The Stellar app's own files and checks

DyorHQ is Stellar's only (docs/DESIGN-stellar-native.md §2.6): one project, `project.yml` → `DyorHQ.xcodeproj`, with
the Stellar packages (StellarKit and DyorLite, from the repository's `ios/Packages`) and the `STELLAR_LITE` condition
for every build. Its conditionals, and the Monad code they keep out, are deleted in the next build.

This app is a copy of the public DyorHQ app, kept in the private DyorHQ/multichain-stellar repository as `app/`: a git
subtree of the public app (`scripts/app-subtree-pull.sh`), which no longer tracks the public app's Monad screens.

`ios/Internal` holds:

- `Resources/`: the app's Stellar resources, the `Lite` and `Stellar*` string tables and the XLM logo.
- `Tests/`: the app's hosted tests (target `DyorHQInternalTests`), run by the DyorHQ scheme's Test action.
- `check-lite-strings.py`: the Stellar string tables, below.
- `testflight-internal.sh`: archives the app and uploads it for the internal TestFlight group only.

## Generating and building

From `app/ios/` (`--spec project.local.yml` in a checkout without the secrets config):

```bash
cd app/ios
xcodegen generate --spec project.local.yml
xcodebuild -project DyorHQ.xcodeproj -scheme DyorHQ -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath DerivedData-app \
  -skipPackagePluginValidation CODE_SIGNING_ALLOWED=NO build
```

Debug reads the local stack (`LITE_API_URL`, default `http://127.0.0.1:8000/lite`; pass another on the command line,
`LITE_API_URL=http://127.0.0.1:9500/lite`) and allows plain HTTP to local addresses (a build script adds
`NSAllowsLocalNetworking` to the Debug app's Info.plist only). Release reads the hosted service. The testnet-qa pins,
where `backend/scripts/gen-pinned.ts` wrote them, need `LITE_PINNED=testnet-qa DYOR_EXTRA_CONDITIONS=STELLAR_QA_PINS`.

`xcodebuild test` can't attach to the simulator on every Mac; the hosted tests also run injected into the installed
app (`DYLD_INSERT_LIBRARIES=…/libXCTestBundleInject.dylib`, `XCInjectBundleInto`, `XCTestBundlePath`, then
`simctl launch … -XCTest All`).

The hosted tests compare text with English, so run them on a simulator whose language is English. A new install takes
the device's language, so on a simulator in another language the app's text is translated.
`simctl spawn … defaults write fun.dyorhq.app AppleLanguages` doesn't force English: it writes outside the app's
container, so the app never reads it.

## check-lite-strings.py

```bash
python3 -I Internal/check-lite-strings.py --derived DerivedData-app            # after a Debug build
python3 -I Internal/check-lite-strings.py --derived DerivedData-app --enforce
```

It reads the `.stringsdata` the build extracts, what each source looks up and in which table, for the Stellar code:
every source under `ios/DyorHQ/Lite/`, and the `#if STELLAR_LITE` blocks of the app's other sources. Build first: a
`.stringsdata` older than its source (and the compile's other outputs older too) means the build is out of date. It fails when:

- a key in the `Lite` table or a `Stellar*` table (for example `StellarHome`) is missing from
  `Internal/Resources/<table>.xcstrings`, or isn't translated into es, fr, zh-Hans and ko;
- a translation changes a name that is never translated (Stellar, Monad, DyorHQ, XLM, USDC, EURC, Soroswap, Aquarius,
  Blend, Circle CCTP, Freighter, StellarExpert);
- a key in the default table (`Text("…")` or `LocalizedStringResource("…")` without a table) isn't one of the
  upstream snapshot's `Localizable.xcstrings` keys (the latest `Squashed 'app/' …` commit; `--base <rev>` picks
  another): new copy names its table;
- a source uses any other table;
- with `--enforce`, a `Lite` or `Stellar*` table holds a key the Stellar code doesn't use (without it, these are only
  listed).

New keys reach a table with `xcrun xcstringstool sync Internal/Resources/<table>.xcstrings --stringsdata <file>…`,
given every `.stringsdata` under the build's `DyorHQ.build/Objects-normal`. Never `scripts/dev/strings-sync.sh`: it
syncs the shared catalogs.

The script runs with Python 3's standard library, in isolated mode, from `app/ios/` (or anywhere: it finds the
repository from its own path). It prints paths, line numbers and keys, never a file's contents, and exits 0 when clean,
1 on a finding and 2 when it can't run.
