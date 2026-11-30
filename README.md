# DyorHQ on Stellar

[![contracts](https://github.com/DyorHQ/multichain-stellar/actions/workflows/contracts.yml/badge.svg)](https://github.com/DyorHQ/multichain-stellar/actions/workflows/contracts.yml)
[![backend](https://github.com/DyorHQ/multichain-stellar/actions/workflows/backend.yml/badge.svg)](https://github.com/DyorHQ/multichain-stellar/actions/workflows/backend.yml)
[![ios](https://github.com/DyorHQ/multichain-stellar/actions/workflows/ios.yml/badge.svg)](https://github.com/DyorHQ/multichain-stellar/actions/workflows/ios.yml)
[![leak-guard](https://github.com/DyorHQ/multichain-stellar/actions/workflows/leak-guard.yml/badge.svg)](https://github.com/DyorHQ/multichain-stellar/actions/workflows/leak-guard.yml)

**The all-in-one, self-custodial crypto app on Stellar.** From one account on an iPhone you swap at the best price,
earn interest, launch coins and pay many addresses at once. An account takes seconds to create, with no KYC wall, no
seed phrase to write down and no XLM to buy first.

> **Status: live on Stellar testnet.** Test assets have no value. Mainnet and the App Store release are next on the
> [roadmap](#roadmap).

[Website](https://dyorhq.fun) · [Docs](https://dyorhq.gitbook.io/docs) · [X](https://x.com/DyorHQ_) ·
[Contracts on StellarExpert](#deployed-contracts-testnet)

## Try it

DyorHQ is in beta on TestFlight, for iPhone: **[testflight.apple.com/join/24dvKxKu](https://testflight.apple.com/join/24dvKxKu)**

1. Open the link above on your iPhone.
2. Download TestFlight if you don't have it. It is Apple's app for testing apps in beta before they reach the App Store.
3. Install DyorHQ and get started. The setup screen gives you free test XLM, so you can swap, earn, launch and
   disperse straight away.
4. Share your feedback on the app, through TestFlight or at [team@dyorhq.fun](mailto:team@dyorhq.fun).

---

## The problem

Crypto is fragmented and hard to enter. A newcomer signs up on an exchange, waits on KYC, learns P2P to buy a first
coin with local currency, then needs a different app to swap, another to earn and another to launch or pay people.
Self-custody adds a seed phrase to protect and a fee token to hold before anything works. Most people stop at the first
step.

## What DyorHQ does

DyorHQ brings the main things people do with crypto into one self-custodial app, for newcomers, active crypto users
and businesses alike.

| Product | What you do | Runs on |
|---|---|---|
| **Swap** | Swap any Stellar token. Every swap is quoted on three venues at once and sent through the best one, with price-impact protection. | Soroswap, Aquarius, Stellar DEX |
| **Earn** | Lend XLM or USDC and earn interest. Withdraw whenever the pool has liquidity. | Blend |
| **Launch** | Fair-launch a coin on a bonding curve, paired with XLM or USDC. At graduation its liquidity moves to a Soroswap pool and is locked forever. | DyorHQ Launchpad contracts |
| **Disperse** | Pay up to 100 addresses in one confirmation: type them, paste a list or import a CSV. | DyorHQ Disperse contract |

Around these sit the parts every wallet needs: a Home overview, a Portfolio with volume and fees paid, send and
receive, a public profile with an @handle, and notifications. The app ships in English, Spanish, French, Simplified
Chinese and Korean.

### Onboarding in seconds

- **Sign in with Apple, Google, an email code or a passkey.** Existing wallets can be imported, and any address can be
  watched without a key.
- **No XLM needed to start.** DyorHQ sponsors the account's reserves and its USDC trustline and pays the setup fee, so
  a new account is created with 0 XLM from a single signature.
- **No seed phrase by default.** A passkey account derives its key from the passkey each time it signs; a 24-word
  backup can be exported at any time and opens the same wallet in any SEP-5 Stellar wallet.

## How it uses Stellar

| Stellar feature | How DyorHQ uses it |
|---|---|
| **Soroban smart contracts** | The Launchpad, launch token, LP Locker, Soroswap graduation executor and Disperse are DyorHQ's own contracts, in Rust (`soroban-sdk` 26, OpenZeppelin `stellar-tokens`). |
| **Sponsored reserves** (CAP-33) | A new account and its USDC trustline are created inside a sponsoring sandwich, so the user starts with 0 XLM. |
| **Fee-bump transactions** (CAP-15) | DyorHQ's sponsor pays the fee for account setup only. Every later transaction is paid by the user at the normal network fee. |
| **Classic accounts and SEP-5** | Each user holds a G-account whose ed25519 key is derived on the phone (`m/44'/148'/0'`), so the account works in any Stellar wallet and with exchanges and anchors. |
| **SEP-41 tokens and Stellar Asset Contracts** | Launched coins are SEP-41 tokens with optional holder rewards. XLM and USDC are used through their asset contracts. |
| **Stellar DEX and path payments** | The built-in exchange is one of the three swap venues. |
| **Stellar RPC** | The primary data plane for simulation, submission, ledger reads and the indexer. |
| **Ecosystem protocols** | Soroswap and Aquarius for swaps and graduation liquidity, Blend for lending. |

## Architecture

The server builds transactions, but it cannot make a user sign anything they did not approve. The phone decodes every
transaction, checks it against the review the user confirmed and against contracts pinned in the app, and only then
signs.

```mermaid
flowchart LR
  subgraph Phone["iPhone app (SwiftUI)"]
    UI["Review screen"]
    V["On-device verifier"]
    K["Key: passkey, Privy or Keychain"]
  end
  subgraph Backend["Backend (Supabase)"]
    API["API: builds unsigned transactions"]
    IDX["Indexer"]
    DB[("Postgres")]
  end
  subgraph Stellar["Stellar testnet"]
    C["DyorHQ Soroban contracts"]
    P["Soroswap · Aquarius · Stellar DEX · Blend"]
  end
  UI -->|"1. request"| API
  API -->|"2. unsigned XDR"| V
  V -->|"3. matches the review"| K
  K -->|"4. signed XDR"| API
  API -->|"5. submit"| C
  C --- P
  C -->|"events"| IDX
  IDX --> DB
```

- **Self-custodial.** Keys never reach a DyorHQ server. A passkey account's key is derived when it signs, an imported
  wallet's key stays in the iPhone's Keychain, and Apple, Google and email sign-ins use a Privy wallet owned by the user.
- **You sign what you see.** The same verification rules run on the phone (Swift) and on the server (TypeScript), and
  both are tested against one shared set of vectors.
- **Pinned contracts.** The app signs calls only to the contracts built into it, and only the calls each action needs.
  It never signs a token `approve`, so no contract is left with an allowance over a user's tokens.
- **One approval per action.** Face ID, the passcode or the passkey is asked once per action, at Confirm.
- **Backend only where needed.** The database holds profiles, indexed history and market data behind row-level
  security. It holds no private key and no signing secret for any user.

The full design is in [docs/DESIGN-stellar-native.md](docs/DESIGN-stellar-native.md) (accounts, onboarding, fees and
Disperse) and [docs/DESIGN-stellar-contracts-v2.md](docs/DESIGN-stellar-contracts-v2.md) (the contracts).

## Deployed contracts (testnet)

| Contract | Address | What it does |
|---|---|---|
| Launchpad | [`CAEEBNR6DDXCRCHBDUGPG5AWND5L2PHHEK4A77PDPHR4MTS5XVFRTMPS`](https://stellar.expert/explorer/testnet/contract/CAEEBNR6DDXCRCHBDUGPG5AWND5L2PHHEK4A77PDPHR4MTS5XVFRTMPS) | Launches coins, runs their bonding curves, books fees, graduates and refunds. |
| LP Locker | [`CDIZ4NTKKCEETUL6RUPHCI35IRHAB7RKB5EOZFGHN7ZFPBXPCNCCWDMP`](https://stellar.expert/explorer/testnet/contract/CDIZ4NTKKCEETUL6RUPHCI35IRHAB7RKB5EOZFGHN7ZFPBXPCNCCWDMP) | Holds graduated coins' liquidity, locked forever, and collects its pool fees. |
| Graduation executor (Soroswap) | [`CA7RDHGNXATQNQSIPA5P7U36NY33OPMLWICI4FFWXPYXZIWTAEBHV5BF`](https://stellar.expert/explorer/testnet/contract/CA7RDHGNXATQNQSIPA5P7U36NY33OPMLWICI4FFWXPYXZIWTAEBHV5BF) | Seeds a graduating coin's Soroswap pool. |
| Disperse | [`CCCAZGM7QF64LMQFDMRQRVWFIYE4HALQONMS7MX72SA6CNS4YPSCWSXG`](https://stellar.expert/explorer/testnet/contract/CCCAZGM7QF64LMQFDMRQRVWFIYE4HALQONMS7MX72SA6CNS4YPSCWSXG) | Pays many recipients in one call. No admin, no fee, no storage, and it never holds a balance. |

Each launched coin is its own token contract, deployed by the Launchpad. The full deployment record, with WASM hashes,
roles and timelocks, is in
[`backend/supabase/functions/_shared/deployments/testnet-v2.json`](backend/supabase/functions/_shared/deployments/testnet-v2.json).
Stellar resets its testnet from time to time (next on 2026-12-16); the contracts are redeployed afterwards and this
table is updated.

### Launchpad at a glance

| Parameter | Value |
|---|---|
| Supply per coin | 1,000,000,000 |
| Launch fee | 10 XLM |
| Curve fee | 1%, split 50% DyorHQ / 50% creator (or holders, with fee sharing on) |
| Creator tax | 0% to 10%, set at launch, on curve trades only |
| Early-buy tax | 98% → 25% → 3% → 0.3% in 5-second steps after launch, then 0 |
| Graduation | At about 10× the launch price. Liquidity moves to Soroswap and is locked forever; leftover supply is burned. |
| If graduation fails | Retries, then a fallback venue, then fee-free pro-rata refunds for every holder |

## Repository

| Path | What it is |
|---|---|
| [`contracts/`](contracts/) | The Soroban contracts (Rust): `launchpad-v2`, `launch-token-v2`, `lp-locker`, `exec-soroswap`, `disperse`, the shared `common` crate and an `integration-tests` suite. Earlier contract sources are kept as the record of what was deployed. |
| [`backend/`](backend/) | The Supabase backend (TypeScript on Deno): the API and indexer Edge Functions, database migrations, deploy and measurement scripts, and tests. |
| [`ios/Packages/`](ios/Packages/) | `StellarKit` (keys, transaction building and the on-device verifier, pure Swift) and `DyorLite` (the app's Stellar store and session). |
| [`app/`](app/) | The DyorHQ iPhone app (SwiftUI), brought in with git subtree. The Stellar screens are in `app/ios/DyorHQ/Lite/`. The copy also carries legacy code from before the app became Stellar-only. |
| [`docs/`](docs/) | Design, API, development and verification documents. |
| [`scripts/`](scripts/), [`.github/workflows/`](.github/workflows/) | Verification scripts, the leak guard and CI. |

## Build and test

Prerequisites: Rust at the exact version `contracts/build.sh` names, with the `wasm32v1-none` target and binaryen's
`wasm-opt`; Deno 2 and PostgreSQL 16; Xcode 26 with an iOS 26 simulator, XcodeGen and Python 3.

```bash
git clone --recurse-submodules https://github.com/DyorHQ/multichain-stellar.git && cd multichain-stellar
```

Contracts: build the WASMs (reproducible, with reviewed hashes in `contracts/review/`) and run the tests.

```bash
contracts/build.sh
(cd contracts && cargo test)
```

Backend: the checks CI runs (type check, unit tests, API fixtures and SQL tests on a throwaway Postgres).

```bash
scripts/agent/verify-backend.sh "$PWD" 01
```

StellarKit, on Linux or macOS, without a simulator:

```bash
(cd ios/Packages/StellarKit && swift test)
```

The app is generated with XcodeGen from `app/ios/`; its project setup is in
[app/ios/Internal/README.md](app/ios/Internal/README.md).

[docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) covers the local backend stack and the app's checks in full, and
[docs/API-lite.md](docs/API-lite.md) documents every API route.

## Quality and security

- **Tests.** Over 250 contract tests, including property tests and an integration suite that graduates a launch
  against the real Soroswap WASM; about 1,000 backend tests; over 400 Swift tests.
- **CI on every push.** Contracts, backend, the iOS packages and app, dependency audits (`cargo audit`, `deno audit`),
  and a leak guard that refuses secrets and internal documents.
- **Reproducible contract builds.** `build.sh` pins the compiler, and deployed WASM hashes are checked against the
  reviewed ones.
- **Audits.** The contracts have been through internal review rounds. An external audit is planned for mainnet.

Report a vulnerability privately through this repository's **Security** tab. See [SECURITY.md](SECURITY.md).

## Roadmap

| Stage | What ships |
|---|---|
| **Now** | Swap, Earn, Launch and Disperse live on Stellar testnet, with sponsored onboarding. |
| **Next** | Stellar mainnet, external audit of the contracts, and the App Store release. |
| **Then** | On-ramp and off-ramp through Stellar anchors, starting in Ghana, so a first purchase with local currency happens inside the app. |
| **Later** | Real-world assets (US stocks, ETFs and commodities, with dividends) and DyorHQ AI, a personalised asset manager. |

## Team

| | |
|---|---|
| **Jeremiah Dzagah**, Co-Founder & CEO | Web3 growth and ecosystem builder with over seven years across community, product, developer relations and go-to-market. Binance Angel in Ghana. |
| **Sherif Inusah**, Co-Founder & CMO | Web3 and financial analyst with over nine years in blockchain research, crypto markets and ecosystem development. |

## Links

- Website: [dyorhq.fun](https://dyorhq.fun)
- Docs: [dyorhq.gitbook.io/docs](https://dyorhq.gitbook.io/docs)
- X: [@DyorHQ_](https://x.com/DyorHQ_)
- Contact: [team@dyorhq.fun](mailto:team@dyorhq.fun)

---

© 2026 DyorHQ. All rights reserved.
