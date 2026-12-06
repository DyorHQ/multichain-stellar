# Working in this repository

DyorHQ on Stellar: an iPhone app where the server builds every transaction and the phone checks it against what the
user confirmed before it signs. The work now is the **mainnet release**: spot swaps, limit orders, price alerts, the
Market home and a closed beta of recurring buys (DCA), beside the existing testnet app. `docs/DEVELOPMENT.md` explains
the layout, `docs/ARCHITECTURE.md` and `docs/DESIGN-stellar-native.md` the design, `docs/DECISIONS.md` the numbered
design decisions the code cites.

`app/CLAUDE.md` holds the rules for `app/` (the iOS app's own copy); they apply here too.

## Rules

- **Never deploy, and never act on a live service.** The owner deploys every contract and runs every mainnet and
  go-live step himself, with his own keys: contract deploys and admin calls, Supabase migrations and function deploys,
  secrets, role accounts, funding the sponsor. Code and scripts may prepare these steps; the steps themselves go in the
  pull request's description for him to run.
- **Public keys only.** Never create, ask for, accept, store or print a secret key, seed phrase or API key. Role
  addresses live in `backend/supabase/functions/_shared/deployments/custody-*.json`. The Soroswap API key is the Edge
  Function secret `SOROSWAP_API_KEY` in the mainnet Supabase project, set by the owner; it never appears in the repo,
  the app, logs, tests or errors.
- **One pull request per milestone.** Work on a branch off `main`, open one PR per milestone and leave it for the
  owner, who reviews and merges it. Never merge, and don't start the next milestone until the previous PR is merged.
  Never force-push or rewrite history on a pushed branch.
- **This is a public repository.** Internal documents never go here: plans, handoffs, gap and bug reviews, audit
  reports and findings, runbooks and owner procedures, checklists and decision logs belong in the private repository
  `DyorHQ/internal`. `docs/` holds developer documentation only. Commit messages and PR text don't describe open
  vulnerabilities, incidents or key history.
- **Secrets stay unread.** Never cat, grep, echo or diff env files, `Secrets.xcconfig`, `.secrets/` or key files, and
  don't grep a whole checkout for key names. `app/scripts/dev/env-names.sh <file>` lists variable names only.
- **The leak guard must pass.** Run `scripts/dev/install-hooks.sh` once per clone. Never use `--no-verify` or change
  `core.hooksPath`. A reviewed false positive gets its own commit in `.leakguard` (and `.gitleaks.toml`) before the
  change that needs it. The `leak-guard` workflow flags every commit that touches `.gitleaks.toml`, `.leakguard` or
  `.github/` for the owner's review: keep such a change in one commit, never an edit and its revert.
- **Testnet keeps working.** Every mainnet path is added beside testnet's, behind the network the app is on. Testnet
  behavior, pins and tests don't change unless the milestone says so.

## Settled product decisions

These override older text in the design docs.

- Mainnet scope: spot swaps through the Soroswap aggregator API with a 0.25% partner fee, paid to Treasury in USDC,
  and the existing three-venue router (`_shared/swap.ts`) as the fallback; limit orders as native Stellar DEX offers
  (ManageSellOffer and ManageBuyOffer), free; price alerts; the Market home; DCA as a closed beta at 0.1% per run, on a
  new orders contract with a tester allowlist, caps that ship at zero and a pause that never blocks cancel or reclaim.
- Earn, Disperse and Launch stay on testnet only.
- Role accounts (Admin, Guardian, Treasury, Keeper, Sponsor hot) are single keys for now; the multisig tooling stays
  for later. There is no sponsor vault: the owner tops up the sponsor hot account himself.
- One account for both networks: the same key and address open on Mainnet and Testnet, set up once.
- Contracts have no upgrade function. A fix is a new deployment.

## How the code fits together

- **Server and phone check the same rules.** A new transaction shape changes `backend/supabase/functions/_shared/verify.ts`,
  the Swift `TxVerifier` (`ios/Packages/StellarKit/Sources/StellarCore/Verify/`) and the shared vectors together:
  `backend/tests/vectors/gen-vectors.ts` writes `ios/Packages/StellarKit/Tests/StellarCoreTests/Vectors/verifier.json`.
- **Pins.** Contract ids, roles and fee ceilings come from `_shared/deployments/*.json`; `backend/scripts/gen-pinned.ts`
  writes the app's `PinnedContracts`. The phone refuses anything that isn't pinned.
- **Network.** `_shared/networks.ts` holds each network's profile; the backend serves one network per deployment
  (`LITE_NETWORK`). The app picks the network at run time (`LiteNetworkChoice`, `LiteGate`); Mainnet stays off until
  its pins and API address exist.
- **Owner tooling.** `backend/scripts/owner-v2.ts`, `admin-v2.ts`, `custody-check.ts` and `mainnet-env-check.ts`
  prepare and check owner steps. They read role accounts from the custody files.

## Checks

```bash
cd contracts && ./build.sh && cargo test
```

```bash
deno test -A --frozen --config backend/supabase/functions/deno.json backend/tests/unit/
deno test -A --frozen --config backend/supabase/functions/deno.json backend/scripts/
```

```bash
scripts/agent/verify-backend.sh "$PWD" 01   # CI's type check, unit tests, API fixtures and SQL tests (Postgres 16)
```

```bash
cd ios/Packages/StellarKit && swift test   # runs on Linux too
```

```bash
node --test tests/leak-guard.test.mjs
```

The app itself builds only on macOS with Xcode (`docs/DEVELOPMENT.md`, "The app"). Without a Mac, CI's `ios`
workflow builds the app and DyorLite and runs their tests: push the branch and read its result.
