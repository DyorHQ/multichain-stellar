# DyorHQ on Stellar only: the account layer, onboarding and Disperse

**Status:** design, 2026-11-15. Developer document. It supersedes `DESIGN-network-switch.md` and the hybrid fee
model of `DESIGN-stellar-parity.md` §4 where they disagree; the rest of the parity design (plans, verifier, screens)
stands.

DyorHQ is a Stellar app: there is no Monad build and no network switch. The design has two parts:

- **Part A (§1, §2):** the Stellar account and wallet layer, onboarding and gas sponsorship.
- **Part B (§3):** every Moments feature goes; Disperse (pay many addresses in one transaction through a contract)
  takes its place.

**Facts this design rests on** were read on 2026-11-15 from the Stellar and Privy docs and from the live networks:

| Fact | Value |
|---|---|
| Testnet protocol | 30 since 2026-11-03. Mainnet 29; its protocol-30 vote is scheduled for 2026-11-23 |
| Next testnet reset | 2026-12-16 17:00 UTC: every account, contract and history entry is wiped |
| Per-transaction Soroban limits (both networks) | 400 M instructions; 200 disk-read and 200 written entries; 132,096 bytes; **16,384 bytes of events plus return value** |
| Base reserve | 0.5 XLM; an account is 1 XLM, a trustline 0.5 XLM |
| Fee-bump | Any G-account pays for a user-signed transaction; the inner source may hold 0 XLM |
| Sponsored reserves | An account can be created with 0 XLM inside a sponsoring sandwich both sides sign |
| C-addresses (smart wallets) | Cannot sign an envelope, pay a fee, receive a classic `payment`, or use trustlines, the classic DEX or sponsored reserves; a relayer account must be the source |
| Passkeys on chain | Only in contract accounts (secp256r1 since protocol 21). A G-account's signers are ed25519 only |
| Privy and Stellar | ed25519 `raw_sign` only; the Swift SDK (2.18.0) has no Stellar API; no gas sponsorship or policies for Stellar |
| `@stellar/stellar-sdk` 16.3.1 | Cannot read a protocol-30 ledger header (`getLatestLedger` throws). 16.4.1 can |

---

## 1. The account layer: three ways to build it

What the account layer must give a new user: an account in seconds from one tap or one Face ID, no recovery phrase
to write down, no XLM to buy before the first action, keys that never reach a DyorHQ server, and a way back in on a
new phone.

| | 1. Sponsored classic account | 2. Passkey smart account | 3. Classic now, smart-account ready |
|---|---|---|---|
| Address | G… | C… | G… now; a C… the user can add later |
| Key | ed25519 on the phone: from a passkey (PRF), from Privy (Apple, Google), or imported | The passkey itself signs (P-256, checked by the wallet contract); ed25519 keys as extra signers | As 1; later the G key becomes one signer of the smart account |
| Who pays fees | DyorHQ's sponsor wraps each signed transaction in a fee-bump | A relayer account is the source of every transaction | As 1 |
| Account creation | Sponsored reserves, 0 XLM, one signature | Deploy a wallet contract per user (about 0.16 XLM on mainnet), then rent | As 1 |
| Works with today's plans and verifier | Yes: the user is the source, as now | No: every builder, both verifiers and the 39 shared vectors move to signed authorization entries | Yes |
| Classic features (SDEX routes, memos, exchange deposits and withdrawals, anchors) | All | None directly; exchanges must call the asset contract to pay a C-address | All |
| New dependencies | None | A relayer service, an indexer to find a wallet from a passkey on a new phone, the Soneso SDK | None now |
| Recovery | Passkey sync (iCloud Keychain); Apple or Google account; a 24-word export | A second signer added in advance; a lost sole passkey loses the wallet | As 1, improving with 2 |
| What it unlocks beyond onboarding | Nothing new | Spending limits, session keys, several passkeys, on-chain recovery rules | Those, once added |
| Risk | Low | High: it replaces the reviewed signing path | Low |

**The app uses option 3:** the sponsored classic account, with the door kept open for the smart account as a later
feature:

- It delivers what the app needs now: one-tap onboarding, an account that costs the user nothing, and no fees. All
  three are protocol features of classic accounts.
- It keeps the security model that has been reviewed: the server builds, the phone decodes and checks every
  transaction against what the user confirmed, the phone signs, the sponsor pays.
- The smart-account stack is real (OpenZeppelin's account is audited at v0.8.0 and Soneso ships a native Swift
  client), but it is still moving: the signing digest changed between 0.7 and 0.8, protocol 27 changed credentials,
  and protocol 31 drafts change them again. Adopting it now means rebuilding the signing path twice.
- The upgrade path is on chain: an OpenZeppelin smart account accepts a G-address as a signer next to passkeys. A
  user who wants spending limits or a second device later deploys one controlled by the key they already have.

Option 2 stays the right destination for accounts that want rules on chain. §5 lists what it needs.

---

## 2. Part A design

### 2.1 Sign-in methods

Three doors on the first screen, one line under them for everything else:

| Door | Key | Signs with |
|---|---|---|
| Continue with Apple, Continue with Google | A Privy Stellar wallet created by the phone through Privy's client API, owned by the user alone | Privy `raw_sign` of the transaction hash, authorized by the SDK's signature for each request |
| Continue with a passkey | The passkey's PRF output → 24 words → SEP-5 `m/44'/148'/0'`. Nothing is stored; the passkey is asked when a key is needed | ed25519 on the phone |
| More options: recovery phrase, secret key | SEP-5 from the phrase; an `S…` secret key as it is | ed25519 on the phone, behind App Lock |

- **Passkey rules.** The relying party stays `accounts.dyorhq.fun` and the PRF salts stay as they are: both are part
  of every existing key. The passkey button needs iOS 18; older systems don't show it. "I already have a passkey"
  signs in with the same ceremony. The 24 words can be shown in Profile, so the account opens in any SEP-5 wallet.
- **What changes in the passkey code.** The Monad derivation, the Perpl trading key and the Monad signing session go;
  the ceremony, the salts, the phrase derivation and the reveal screen stay. The key provider signs a whole plan
  from one ceremony instead of one per signature.
- **Privy rules.** The phone checks the wallet is the user's own before the first signature, as today. New accounts
  through Privy are Apple and Google.
- **Email and password** is no longer offered to new users. An existing account still signs in from More options.

### 2.2 The account root

Today every Stellar key is filed under the account's Monad address (`StellarKeychain.saveAccount(_:owner:)`,
`DyorHQLiteKeys`, the `lite.*.<evm>` defaults, `Session.Account.address`). A Stellar-only app files it under the
Stellar address.

- `Session.Account` gains `stellar: StellarAccountID` and the UI reads only that. The Monad address stays inside
  `Session` as the internal id of an existing sign-in, so no key is re-derived or moved while onboarding changes. It
  is never shown, and no Monad endpoint is called.
- Removing it re-files storage under the G-address (a one-time read of the old entry, then a write of the new one)
  and deletes DyorKit's Monad services with their tests.
- Watch-only takes a G-address.

### 2.3 Account setup: sponsored, one signature

`POST /v1/account/activate` answers the sponsored plan on every network (`activation: "sponsored"` on testnet too):

```
source = sponsor
op 1  BeginSponsoringFutureReserves  source = sponsor   sponsored = user
op 2  CreateAccount                  source = sponsor   destination = user, startingBalance 0
op 3  ChangeTrust USDC               source = user
op 4  EndSponsoringFutureReserves    source = user
```

The user signs once; the sponsor signs at submit, after its sponsorship is reserved (as today). The account then
holds 0 XLM and one sponsored trustline. On testnet the setup screen's first task is the one claim of 10,000 test
XLM (Friendbot through `/v1/account/faucet`), so there is something to use.

Later trustlines are sponsored the same way (a sandwich around `ChangeTrust`), so a 0-XLM account can add an asset.

### 2.4 Gas: every step is fee-bumped

| Piece | Before | Stellar only |
|---|---|---|
| `plans.ts` `payerOf` | Sponsor for setup and the mainnet starter swap; the user otherwise | Sponsor for every step kind, reason `network_fee`; setup stays `setup` |
| The step the phone signs | Its own fee, paid by the user | **Fee 0.** A transaction with fee 0 is valid only inside a fee-bump, so an unbumped copy can never charge the user. If the network refuses a 0-fee Soroban inner transaction, the fallback is the minimum fee with the pinned cap |
| `submitStep` | Sends as signed | Reserves the sponsorship, wraps in the sponsor's fee-bump (`resource fee + inclusion bid`), sends; the log keys on the outer hash |
| Limits (`lite.reserve_sponsorship`) | Once per address and kind; daily count, fee and per-IP caps | Kind `fee`: per address per day (count and stroops), per IP per day, and one daily ceiling for the sponsor account, all in Postgres. A refusal is `429 sponsor_limit`, and the phone says fees are paused for today rather than failing silently |
| `PlanFees`, `TxVerifier` | The sponsor may appear only in an activation | A sponsored step is accepted only when its decoded fee is 0 (or within the fallback cap). "Network fee: paid by DyorHQ" is shown from what the phone decoded, never from the server's word |
| `assertPlanAffordable`, Max, the add-funds card | Count the user's fees and reserves | Count only what the user sends; an account with 0 XLM is normal |
| The starter swap | A mainnet special case | Removed: every swap is sponsored |

- **What the sponsor pays** is bounded three ways: only steps of plans this server built for a signed-in account
  (the hash must match), within that account's daily allowance, under the sponsor's own daily ceiling.
- **Sponsor key.** A function secret on testnet, as now. Mainnet reopens it (a signing service with its own
  limits); out of scope here.
- **Abuse on mainnet** needs a device-level limit before the allowance is worth farming. App Attest fits (no
  identity, no KYC); it is designed in §5, not built now.

### 2.5 Onboarding

Onboarding follows a few rules: one decision per screen, a first task inside onboarding, a bottom button that never
moves, entrances that assemble rather than appear, and spacing that separates groups clearly.

| Screen | What it shows | Motion |
|---|---|---|
| **Landing** | The wordmark; a hero of asset discs drifting in depth around it (XLM, USDC, launch coins); a headline with one accent word; three stacked buttons (Apple, Google, passkey); "More options"; one line: DyorHQ never holds your keys | Hero pieces spring in one after another (40 ms apart), the headline rises by words, buttons last. The hero follows a drag with parallax and settles with the drag's velocity |
| **More options** (sheet) | Recovery phrase or secret key; existing email account | A custom sheet: tracks the finger 1:1, rubber-bands past its top, dismisses on distance or a flick |
| **Setting up** | A checklist that completes as the real steps do: Creating your account · Adding USDC · Fees are on us | Each row draws its check when its request returns; no timer pretends |
| **First task** (testnet) | "Get 10,000 test XLM" with one button; the balance counts up when it lands | Number roll; success haptic |
| **Ready** | The address (short), "Enter DyorHQ" | Cross-fade into Home |

Rules for every new screen:

- **Spacing scale** `4 · 8 · 12 · 16 · 24 · 32 · 44`. Inside a group 8 to 12; between groups 24 to 32; between
  sections 44; side gutters 20.
- **Motion** (`Design/Motion.swift`): springs only for anything touched; a drag tracks 1:1 and hands its velocity to
  the release spring; dismiss on distance (40% of travel) or velocity; rubber-band at edges
  `x·d·0.55 / (d + 0.55·|x|)`; a flick lands where its momentum projects; bounce only after a gesture; enter and
  exit on the same axis. Under Reduce Motion: tracking stays, entrances become fades, no bounce.
- Every string in the five languages; Dynamic Type; VoiceOver labels on the hero (hidden) and the checklist (live
  region).

### 2.6 The Stellar-only shell

- One project: the Stellar packages join `project.yml`; `Internal/generate.py`, `check-build23.py`,
  `check-copies.py` and the `#if STELLAR_LITE` rule retire (the flag is defined for every build; the conditionals go
  when the Monad code does).
- `RootView` shows onboarding or `StellarRootView`. `NetworkRoot`, the network chip and sheet, `AppNetwork` and the
  remote `stellarLite` flag go.
- Monad screens (`Perps`, `Bridge`, `Swap`, `Trade`, `Launchpad`, `Moments`, Monad `Home`) leave the target;
  the pieces the Stellar screens reuse (`HomeHeader`, `Components`, `ProfileView`, `SideMenuView`, the App Lock
  parts of `Theme`) stay.
- `AppEnvironment` stops building Monad services; `BackendSync` and `SocialSession` (which sign with the Monad key)
  are off.
- **Leaving Monad.** An account that has a Monad wallet keeps one row in Profile, "Monad wallet", showing the
  address and the export of its phrase or key, so nobody loses access to funds by updating.

---

## 3. Part B: Disperse

### 3.1 What it is

Pay many recipients from one account in one confirmation. The reference is Smol's Disperse: pick a token; build a
list of addresses and amounts by typing, pasting or importing a file; fix what the list flags (invalid lines,
duplicates); see the total, the count and the balance left; send.

What changes on Stellar:

- No approval step. One signature authorizes the call and exactly one transfer per recipient.
- The contract never holds the money (Smol's pulls the total in, then pays out).
- It is needed, not just convenient: a Soroban transaction carries one contract call, so launch coins and any other
  contract token can't be sent to several people at once any other way.
- A list longer than one transaction's limit is sent as several batches, in order, each all-or-nothing.

### 3.2 The contract (`contracts/disperse`, built)

```rust
pub struct Payout { pub to: MuxedAddress, pub amount: i128 }
pub fn disperse(e: Env, from: Address, token: Address, payouts: Vec<Payout>) -> Result<i128, Error>
```

- `from.require_auth()`, then `token.transfer(from, to, amount)` per payout, in order; returns the total; one event
  `["disperse", from, token] {total, count}`.
- Refuses an empty list, a zero or negative amount, and a total beyond `i128`, before any transfer.
- No state, admin, upgrade or fee. 4.5 KB. Errors `11_101…11_103`.
- **Batch size.** Each transfer emits the token's own event; a transaction's events may total 16,384 bytes. That
  allows about 65 payouts of a classic asset and 84 of XLM. The backend sends **50** per transaction.

### 3.3 What a recipient needs

| Asset | Recipient | Result |
|---|---|---|
| XLM | An existing account | Paid |
| XLM | A G-address with no account, amount ≥ 1 XLM | Paid, and the account is created |
| XLM | A G-address with no account, amount < 1 XLM | Refused before signing: needs at least 1 XLM |
| A classic asset | An account without its trustline, or no account | Refused before signing: the recipient must add the asset first |
| Any | A C-address | Paid (a first receipt adds about 0.04 XLM of rent to the fee) |
| A launch coin before graduation | Anyone | Refused: the coin can't move until it graduates |
| Any | An M-address | Refused in the app for now, as in Send; the contract already accepts it |

### 3.4 Backend

- `POST /v1/disperse/check {asset, recipients: [address]}` → per address `{kind, exists, trusts}` (one
  `getLedgerEntries` per 200 keys).
- `POST /v1/disperse {asset, payouts: [{to, amount}]}` → a plan of ⌈n/50⌉ steps of kind `disperse`. Each step is
  built when the one before it confirmed (fresh sequence, fresh simulation). At most 500 payouts a plan.
- Builder: `invoke(account, disperse, "disperse", [from, token, payouts])`. Intent: `kind: "disperse"`,
  `spend {token: batch total}`, `calls [{contract: disperse, fn: "disperse"}]`, **`payouts: [{to, amount}]`**, and
  display fields (asset code, total, count, batch i of n).
- Verifier (`verify.ts` and `TxVerifier.swift`, same rule and reasons): the contract is the pinned Disperse; `from`
  is the user; the argument list equals the intent's payouts, in order; the authorization beneath the call is
  exactly one `transfer(user, to_i, amount_i)` of that token per payout; the total is within `spend`.
- The pin: `contracts.disperse` in the deployment file and in `PinnedContracts`, generated by `gen-pinned.ts`.
- Section `spot`; Activity shows one row per batch ("Sent 405 USDC to 4 recipients"), with the recipients from the
  step's intent.
- Fees: sponsored like every other step (§2.4).

### 3.5 The app

- **Entry points:** the tab Moments leaves (Home · Earn · Launch · **Disperse**), and a Home action.
- **Screen** (`Lite/Disperse/`): token row with balance; the list (address in grouped monospace, amount, swipe to
  remove); an add row; Paste list, Import, Export, Split equally; an issues card (invalid, duplicate with Merge,
  can't receive, own address); a footer with Total, Recipients and Balance after, and the Review button.
- **Paste and import:** one recipient per line, `address, amount` (comma, semicolon, tab or spaces). The review
  sheet shows All, Valid, Duplicates and Invalid with counts; duplicates offer Merge or Skip; invalid lines can be
  copied out. Import reads a `.csv` or `.txt` from Files; Export shares `dyorhq-disperse-YYYY-MM-DD.csv`
  (`address,amount`).
- **Split equally:** a total across the listed recipients, the remainder spread one unit at a time from the top,
  with Max.
- **Review:** the existing confirmation sheet with a recipients list bound to the plan
  (`PlanBindings.Destination.confirmedList`); one confirmation covers every batch; progress shows batch i of n; a
  failed batch stops the run and says which recipients were and weren't paid.
- **Logic lives in DyorLite** (`DisperseList`: parsing, validation, merge, split, totals, batches), tested without
  UI.
- Gestures follow §2.5's motion rules: rows swipe to remove with velocity; the review sheet is draggable.

### 3.6 Removing Moments

Moments were removed in this order, because other features leaned on Moments' files:

1. `POST /v1/media/upload-url` and the local-media routes moved out of `lite/routes/moments.ts` (Launch uses them).
2. Backend: the Moments routes, `_shared/moments*.ts`, `moment_coins.ts`, the indexer's Moments handlers and keeper
   jobs, their step kinds, fees, verifier rules, error text, holdings/portfolio/activity/search branches, tests and
   fixtures. Tables stay (a migration that drops data is not needed for a testnet that resets); the v1 and v2
   contract sources stay as the record of what is deployed, out of the app's pins.
3. Packages: `MomentsV2*`, `LiteMomentsView`, `StellarMomentState`, Moments in `LiteAPI`, `TxVerifier`,
   `PlanBindings`, `RuntimeProvenance`, pins and titles; vectors regenerated.
4. App: `Lite/Moments/`, the artwork and badge views, both string tables, the tab, routing (`stellar:moment/…`),
   Home, Portfolio, Search, Activity and Token rows, the share-link handler; the Monad `Moments/` folder leaves with
   the rest of Monad (§2.6).
5. Docs: `API-lite.md`, `ARCHITECTURE.md`.

---

## 4. Verification

1. Checks: backend unit, fixture and SQL suites; contracts; StellarKit on Linux and macOS; DyorLite; the app's test
   target; the shared vectors equal on both sides.
2. One journey on a fresh local stack and the simulator: Continue with a passkey → set up → claim → swap →
   disperse to 3 → Activity. The same with a recovery phrase.

## 5. Later: the smart account

What option 2 needs when it is taken up: the Soneso SDK's `OZSmartAccountKit` beside StellarKit; a relayer (the
managed Channels service to start, a self-hosted one for mainnet); builders that answer a host function and
authorization entries instead of an envelope; both verifiers judging an entry's invocation tree and the digest the
passkey signs; balances and history for a C-address from the asset contracts' entries and events; a keeper for each
wallet's instance TTL; and a second signer at creation, so one lost passkey never loses a wallet. App Attest for
sponsorship limits belongs to the same step toward mainnet.
