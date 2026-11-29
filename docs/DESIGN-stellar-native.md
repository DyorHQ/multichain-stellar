# DyorHQ on Stellar only: the account layer, onboarding and Disperse

**Status:** design, 2026-11-15. Developer document. It supersedes `DESIGN-network-switch.md` and the hybrid fee
model of `DESIGN-stellar-parity.md` §4 where they disagree; the rest of the parity design (plans, verifier, screens)
stands.

DyorHQ is a Stellar app: there is no Monad build and no network switch. The design has two parts:

- **Part A (§1, §2):** the Stellar account and wallet layer, onboarding and the fee model (§2.4).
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
| Who pays fees | The user, from their own XLM (DyorHQ pays the setup, §2.4) | A relayer account is the source of every transaction | As 1 |
| Account creation | Sponsored reserves, 0 XLM, one signature | Deploy a wallet contract per user (about 0.16 XLM on mainnet), then rent | As 1 |
| Works with today's plans and verifier | Yes: the user is the source, as now | No: every builder, both verifiers and the 39 shared vectors move to signed authorization entries | Yes |
| Classic features (SDEX routes, memos, exchange deposits and withdrawals, anchors) | All | None directly; exchanges must call the asset contract to pay a C-address | All |
| New dependencies | None | A relayer service, an indexer to find a wallet from a passkey on a new phone, the Soneso SDK | None now |
| Recovery | Passkey sync (iCloud Keychain); Apple or Google account; a 24-word export | A second signer added in advance; a lost sole passkey loses the wallet | As 1, improving with 2 |
| What it unlocks beyond onboarding | Nothing new | Spending limits, session keys, several passkeys, on-chain recovery rules | Those, once added |
| Risk | Low | High: it replaces the reviewed signing path | Low |

**The app uses option 3:** the sponsored classic account, with the door kept open for the smart account as a later
feature:

- It delivers what the app needs now: one-tap onboarding and an account set up at no cost to the user. Both are
  protocol features of classic accounts.
- It keeps the security model that has been reviewed: the server builds, the phone decodes and checks every
  transaction against what the user confirmed, and the phone signs.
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

An account that already exists gets its setup trustline the same way (a sandwich around `ChangeTrust`, reason
`setup`). A trustline the user adds later is theirs: its fee and its 0.5 XLM reserve (§2.4).

### 2.4 Fees: the user pays the normal fee (under a ceiling on mainnet)

Each step's network fee is paid by the user from their own XLM, at the network's normal level (on mainnet, never
above a pinned ceiling). DyorHQ pays an account's setup once and, on mainnet, one starter conversion of USDC into
XLM. The user never handles fees as a step. Every action shows its review (`StellarConfirmationSheet`, or Claim
All's own) with its network fees, and signs and sends nothing until Confirm; Face ID, the passcode or the passkey is
asked then, once per action, and a plan of several transactions is approved once. Claim All sends each claim as its
own action, so it asks once per claim, and says so before its Confirm. Behind the review, the phone's bindings and
verifier hold every transaction signed to what the review showed.

| Piece | Rule |
|---|---|
| `plans.ts` `payerOf` | The sponsor for the setup (`activate`, and the setup trustline of an account that already exists: reason `setup`) and the mainnet starter swap (`starter_swap`); the user for every other step |
| A user step's fee | The simulation's resource fee plus an inclusion bid: the network's p90 of recent ledgers' bids, at least 100 (`fees.ts`). With user fee ceilings (mainnet), the bid is refused above `maxInclusionPerOp`, and a later step is held to the ceiling the plan advertised for it (its estimate and today's bid with half again, never less than its class's measured worst case with the bid; a Soroswap or Aquarius swap at its class's ceiling; a Disperse batch at least its share of its class's ceiling by payout count; a first step pushed behind a restore at its class's ceiling). A resource fee above its class's ceiling is 422 `fee_above_ceiling` (no try again), above the advertised one 422 `fee_above_advertised` (try again shortly); a bid above it, 422 `fee_too_high`. Without them (testnet), none of these 422s applies: a user step is checked for what it calls |
| The ceiling | Mainnet only: per fee class, read from what the transaction calls, and per plan (the fee ceilings below), pinned in the app. The server refuses to build above them (422 `fee_too_high`), and both verifiers refuse to sign above them. **Testnet has no user fee ceilings** (networks.ts `userCaps` null, the pins' `FeePolicy.userCeilings` false): a user-paid step is checked for what it calls, never for its fee (no class ceiling, `maxFee`, `planMaxFee`, inclusion cap on the user's bid or advertised ceiling), and the server never answers `fee_above_ceiling` or `fee_above_advertised`. The sponsor's own limits hold on both: a sponsored step at fee 0 within `maxFee`, the activation within `activationMaxFee`. `LITE_FEE_CEILINGS=mainnet` holds a testnet server to mainnet's ceilings, and the tests run the ceiling path that way (local-stack.sh doesn't pass it yet) |
| A sponsored step | Declares fee 0, and `submitStep` wraps it in the sponsor's fee-bump after reserving the sponsorship. A transaction with fee 0 is valid only inside a fee-bump, so an unwrapped copy can never charge the user |
| `TxVerifier`, `verify.ts` | Fee 0 only for a setup trustline (the sponsor's sandwich) or the starter swap; a step marked as DyorHQ's with a fee, or fee 0 anywhere else, is refused. "Paid by DyorHQ" is shown from what the phone decoded, never from the server's word |
| Limits (`lite.reserve_sponsorship`) | Kinds `activate` and `starter`: once per address, per-IP and daily counts, and the sponsor's daily ceiling. The `fee` kind and its per-address daily limits are gone (migration 16) |
| `assertPlanAffordable`, Max | Count the fees and new reserves with the amount: a built step at its fee, a later one at its advertised ceiling. Max on XLM and the review's not-enough-XLM check keep back one figure, `LiteStore.feeKeepBack`: on testnet twice each transaction's current estimate (GET /v1/fees, else the shipped defaults), which is also what the server advertises a later step at there; on mainnet each step at its kind's pinned class ceiling, which no advertised ceiling or built fee can pass. Both add an Enable step's for each trustline the action adds, and the reserves (`LiteStore.maxAmount`, `XLMReserve.maxSend(keeping:)`). Claim All keeps back the same figure for each claim; with fee ceilings it also holds a claim built again before it is sent to its plan's fee or its kind's current estimate, whichever is higher, the "Up to" its review shows, and sets aside one built above it. Without them nothing holds a claim to a fee, and its review shows about what each costs. Short of XLM for the fee: `409 not_enough_xlm_for_fee` before anything is signed |
| No XLM yet | Testnet: the setup's Friendbot claim. Mainnet: the one starter swap, offered by the first-funding card (selling USDC, the registry asset the server makes a starter from; its state asked with a Soroswap swap's fee and the request's IP, as the build asks). The build checks every sponsor limit the send will, the IP's included, so a starter the IP's count refuses is the user's own swap at once. When its route's fee-bump doesn't fit the starter's cap it takes the quote's SDEX route. The phone binds a starter step the review held built to the lesser of the two minimums the quote showed, and the review shows that lesser figure for the asset (the least the phone enforces, never a step's own claim); one built during the run is held to the picked route's. A plan names each received asset in at most one step, and a step not built yet carries no intent, so no figure can stand in front of the one enforced. Whether a swap is a starter is the phone's own read of the account's ledger entry through the pinned RPC (balance, subentries, sponsorships, liabilities, at the pinned base reserve), never the server's account view. A refusal at the send is the starter's own (`starter_unavailable`, `starter_used`), saying whether the account could pay the fee itself. `LITE_STARTER_SWAP=1` rehearses it on testnet; `local-stack.sh --starter-fallback` lowers its cap so the SDEX fallback is taken |
| Trustlines | A trustline holds the user's reserve and costs a fee, so a step may enable only an asset the phone's own form implies: the token a swap buys, an Earn withdrawal's asset, the token chosen in Add token; a send enables nothing (`PlanBindings.enabling`, `TxVerifier.enables`, `verify.ts` `enables`, shared vectors). The setup's trustline is DyorHQ's, of the one asset the build pins for it (`PinnedContracts.setupAsset`, the network's USDC, written by gen-pinned.ts). Every trustline a plan adds or changes is at the maximum limit; a lower one, or a removal, is refused. Built steps are checked before anything of the plan signs (`LiteStore.checkBuilt`). Enable binds the asset whose issuer its review shows |
| What a plan may call | Each call rule applies only to the role it was written for (`CALL_CLASSES`, `FeeClass.callClasses`): a token's `transfer` on tokens (the app signs no `approve`: the Stellar USDC bridge, the one allowance it took, is removed), `graduate` and `claim_creator_fees` on a launchpad, Blend's `submit` on the pool and only to deposit or withdraw, a withdrawal asking for the asset its intent receives and, its requests together, for at least the minimum the review shows (Blend pays a request up to the supply and takes no minimum of its own, so the request is what binds it: both verifiers, shared vectors); the executors are never called directly. Each action names the fee classes its steps may be (`PlanBindings.classes`): a classic send's payment or a token send's transfer, a swap's trustline and its venue's call, Earn's trustline (a withdrawal's) and Blend call, a dispersal's batches, a launch's own call, and a restore where it calls a contract; and the classic operations they may hold (`PlanBindings.ops`), since "classic" is one class: a classic send's payment or new account, a swap's trustline and, for a swap routed through the SDEX only, its path payment (in a Soroswap or Aquarius swap only the starter's own fee-0 step may take the SDEX route, and no unbuilt step may be an SDEX swap), a trustline for an Enable, a withdrawal or a trade, the setup's sponsored activation and trustline, none for a deposit. An action whose form receives nothing signs no step that receives. Some actions bind their calls by function and arguments (`PlanBindings.calls`): a token send, the token's own `transfer` from the user to the address typed, made (never its `approve`); a fee recipient change, its own change and at most one harvest of the launch's pool. A step of any other class, operation or call is refused before anything signs (`LiteStore.checkBuilt`, `PlanRunner`), and so is a plan that names a step twice (the phone and `plans.ts`). A step held unbuilt needs a kind the phone knows (an exact table, `FeeClass.stepKinds`, as `STEP_KIND_CLASSES`) and never a restore; a step built during the run must be the kind the user reviewed (its class): only DyorHQ's fee-0 starter swap, in a plan the phone bound as a starter, may go out through its SDEX route. A restore, built with the plan, brings back archived data, all of it written (one with no data, or with data it only reads, is refused here and in both verifiers), and serves the step right after it (never last, never two in a row), which must use every entry it brings back. An SDEX swap, which calls no contract, has no restore |
| Approval | One Face ID per action, for every account whatever App Lock says (App Lock governs opening the app): `PlanApproval` signs each step of one plan once and lets the key go at the last signature, with nothing kept between actions (§2.1). A phone with no passcode signs on the user's Confirm alone |

#### Fee ceilings (mainnet's, from testnet's measurement of 2026-11-18; re-measured on mainnet before release)

Testnet has no user fee ceilings (above). On mainnet a user-paid transaction declares at most its fee class's ceiling. The class is read from what the transaction calls, by
the called contract's pinned role and the function (a launch's buy apart from its creation, a Blend withdrawal apart
from a deposit), never from the server's step kind (`TxVerifier.feeClass`, `verify.ts feeClassOf`). An unbuilt step is
held to its kind's class ceiling, and once built to its transaction's. One plan's user-paid steps may declare at most
`planMaxFee` together, so one approval can't sign many transactions at the largest ceiling. `PlanFees` and `PlanRunner`
refuse above them, and the server refuses to build above any (422 `fee_too_high` for the bid, `fee_above_ceiling` for
the transaction's own size), before anyone signs.

**One rule for every row** (`backend/scripts/measure-fees.ts`, which re-measures mainnet the same way before release):
the resource fee is max(2 × the p90 of the declared resource fee of successful transactions since protocol 30, 2 × the
worst legitimate case), rounded up to the next 10,000, where the worst legitimate case is the largest simulated or
recorded case (`backend/scripts/fee-simulations.testnet.json`, which keeps each deciding history case with its hash) or
the largest counted transaction of the class that restored archived data inline (a call that touches an archived
balance restores it in the same transaction). The fee is that plus one operation's inclusion cap, the one being set
(50 × the sampled p99: 10,000). The history counts DyorHQ's own transactions and other users' of the same contracts,
classed exactly as the verifiers class them; protocol 30 is active on testnet from ledger 5,540,313 (2026-11-03).
Measured 2026-11-18.

| Class | What it calls | n (DyorHQ's) | p90 | Worst legitimate case | Ceiling: resource / fee | Set by |
|---|---|---:|---:|---|---|---|
| classic | no contract | 216 (216) | – | – | 0 / 20,000 | fixed: two operations at the inclusion cap |
| token | a token's transfer or approve | 156 (6) | 10,822 | a transfer restoring an archived balance, 904,620 (recorded 2026-10-15, before protocol 30: a dated exception); under protocol 30 an XLM transfer restoring a contract's archived balance simulates at 206,758 | 1,810,000 / 1,820,000 | the dated exception |
| swap | the Soroswap router's swap | 225 (23) | 222,893 | a swap restoring four archived entries inline, 612,410 (recorded) | 1,230,000 / 1,240,000 | the inline restore |
| aquarius | the Aquarius router's swap | 2 (0) | 54,038 | none measured (not routed on testnet) | 110,000 / 120,000 | the p90, on too few: only swaps along a route both verifiers take count |
| earnDeposit | Blend's submit with a deposit | 17 (13) | 729,815 | a first deposit, 719,342 | 1,460,000 / 1,470,000 | the p90 |
| earnWithdraw | Blend's submit of withdrawals | 16 (12) | 70,157 | a withdrawal from a position archived two weeks, restored inline and bumped to 120 days by Blend, 936,867 (simulated) | 1,880,000 / 1,890,000 | aged state |
| launchCreate | a launch (v1, v2) | 28 (28) | 2,231,416 | a launch, 2,491,277 | 4,990,000 / 5,000,000 | the simulation |
| launchTrade | a buy, sale or refund | 70 (70) | 336,291 | a sale on a launch whose data is all archived, 2,387,829 (simulated) | 4,780,000 / 4,790,000 | aged state |
| launchGraduate | a graduation | 35 (35) | 2,660,436 | a graduation, 2,730,292 | 5,470,000 / 5,480,000 | the simulation |
| launchHarvest | the lp-locker's harvest | 9 (9) | 542,903 | a harvest restoring archived data inline, 542,903 | 1,090,000 / 1,100,000 | both |
| launchClaim | claims, rescues, a recipient change | 30 (30) | 121,918 | a recipient change with 0.37 days left on the launch's entries, bumped to 30 days, 1,640,277 (simulated) | 3,290,000 / 3,300,000 | aged state |
| disperse | Disperse | 25 (25) | 288,236 | – | 580,000 / 590,000 | the p90 (see the exception) |
| restore | restoreFootprint | 0 | – | – | 1,000,000 / 1,010,000 | not measured: the earlier value kept |

- **Aged state:** a contract bumps the entries it touches once they fall under its threshold (Blend a user's position
  under 100 days, to 120; launchpad-v2 every launch entry under 7 days, to 30), and protocol 30 restores an archived
  entry inline in the same call, so the first call after weeks away pays that rent. Simulated 2026-11-18 on the public
  testnet RPC, as the real accounts, in recording mode: an Earn withdrawal at 97 days left (Blend's smallest bump,
  about 23 days) 224,067, at 2.1 days left 852,201, archived 936,867; a fee claim with 0.37 days left 1,520,953 and on an
  archived graduated launch 1,472,089; a sale of a coin held since October 852,768, and on an all-archived launch
  2,387,829. Entries at their largest (a 1,460-byte launch) add 7 to 8%, within the ceilings. Rent moves with the
  network's state size: mainnet is measured again before release.

- **The exception, Disperse to contracts:** DyorHQ's batches so far pay accounts (G…), whose balances can't be
  archived. A payout to a contract (C…) that restores or creates its balance costs about 146,000 more (simulated
  2026-11-17 against the testnet-qa Disperse: one archived recipient 419,982 declared, seven 1,298,164). Two such
  payouts sit within about 2.4% of the ceiling; a batch with three or more is above it and refused before signing
  (`fee_above_ceiling`) where the ceiling applies (mainnet; testnet has none). Smaller batches for contract recipients,
  or a higher ceiling (which also needs a higher `planMaxFee`), would lift it.
- **Inclusion:** getFeeStats sampled over time (60 samples every 60 s, then 10 every 30 s): Soroban and classic p90 100,
  p99 200. `maxInclusionPerOp` 10,000 (50 × p99). The server bids the network's p90, never capped below it, and
  refuses above the cap; a failed fee read keeps the last bid read, and with none it builds nothing (502
  `rpc_unavailable`). Keepers bid the p90 within the cap.
- **Totals:** `maxFee` 6,000,000 (above the largest ceiling, a graduation's); `planMaxFee` 12,000,000, the most one
  approval may sign across a plan's steps: about ten times a 100-payout dispersal's two batches at the Disperse ceiling
  (1,180,000).
- **Mainnet:** to be measured on mainnet before release with the same script (its header has the steps). Its values are
  testnet's, copied; mainnet is on protocol 29 until its protocol-30 vote (2026-11-23), and its surge pricing differs.

- **What the sponsor pays** is bounded: only setup and starter steps of plans this server built for a signed-in
  account (the hash must match), once per address, under the sponsor's own daily ceiling.
- **Release order.** The functions deploy before migration 16: from then on nothing reserves a `fee` sponsorship, and
  a step built under the earlier rule (reason `network_fee`) is answered `409 stale_step` and built again. The
  migration releases reserved `fee` rows and lets sent ones settle.
- **Sponsor key.** A function secret on testnet, as now. Mainnet reopens it (a signing service with its own
  limits); out of scope here.
- **Abuse on mainnet.** The setup and the starter are once per address, so farming them means many addresses. A
  device-level limit (App Attest: no identity, no KYC) is designed in §5, not built now.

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

- **Tabs:** exactly Home · Swap · Earn · Launch (`StellarTab`, in that order). Swap and Earn are tabs of their own, with
  no switch between them; every way into a swap (Home's add-funds card, a token page, a graduated coin's Buy and Sell,
  Portfolio, Recent Activity, the side menu's Spot, a notification, onboarding) opens the Swap tab with its pair
  (`Router.openStellarSwap`). Disperse opens full screen over the tabs, as Portfolio does (`PresentedScreen.disperse`),
  from Home's Disperse action, the side menu, its notification and onboarding; its list is kept per account while the
  app is signed in (`StellarDisperseLists`), so closing the window keeps it and another account never sees it. Until
  the session is ready it rests as Swap, Earn and Launch do (`StellarRestingTab`), with its Close.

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
  `getLedgerEntries` per 200 keys), for up to 100 addresses.
- `POST /v1/disperse {asset, payouts: [{to, amount}]}` → a plan of ⌈n/50⌉ steps of kind `disperse`, each built when
  the one before it confirmed (fresh sequence, fresh simulation). A dispersal pays **2 to 100** recipients, so it is
  one or two batches: fewer is 422 `too_few_payouts`, more is 400 `too_many_payouts`. `/v1/config` serves the limits
  (`disperseMin`, `disperseMax`, `disperseBatch`).
- Builder: `invoke(account, disperse, "disperse", [from, token, payouts])`. Intent: `kind: "disperse"`,
  `spend {token: batch total}`, `calls [{contract: disperse, fn: "disperse"}]`, **`payouts: [{to, amount}]`**, and
  display fields (asset code, total, count, batch i of n).
- Verifier (`verify.ts` and `TxVerifier.swift`, same rule and reasons): the contract is the pinned Disperse; `from`
  is the user; the argument list equals the intent's payouts, in order; the authorization beneath the call is
  exactly one `transfer(user, to_i, amount_i)` of that token per payout; the total is within `spend`.
- The pin: `contracts.disperse` in the deployment file and in `PinnedContracts`, generated by `gen-pinned.ts`.
- Section `spot`; Activity shows one row per batch ("Sent 405 USDC to 4 recipients"), with the recipients from the
  step's intent.
- Fees: the user's, like every step after the setup (§2.4).

### 3.5 The app

- **Entry points:** a full-screen window over the tabs (§2.6), from Home's Disperse action, the side menu, its
  notification and onboarding.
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
  failed batch stops the run and says which recipients were and weren't paid. Review waits for at least 2 recipients
  ("Add at least 2 recipients"; with one, as a stopped run can leave, "Add another recipient, or pay this one with
  Send"), and a list holds at most 100.
- **A run whose outcome is unknown** (a batch signed, its answer lost): the tab's result says which batches may have
  been paid, and keeps them out of the list, while the app runs. After a relaunch the review knows nothing of it:
  Activity shows what went out.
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

### 3.7 Swap: the best price across three venues

- **Venues.** A quote (`POST /v1/swap/quote`) asks the Stellar DEX (Horizon's path finding), Soroswap (its router) and
  Aquarius (its find-path API) at once (`swap.ts` `SWAP_VENUES`), with each route's price-impact read in the same
  round. Each venue gets 8 s (`VENUE_WAIT`); one that doesn't answer in time, or answers along another path, is left
  out. So is a route through a token off the allowlist, which both verifiers would refuse, and an Aquarius chain that
  doesn't run from the token sold to the token bought, or whose amount isn't a whole number; its path is read from the
  chain itself. Testnet's Aquarius answers find-path with one chain per pair, often through AQUA and its issuer's USDC
  and USDT, so for many pairs only the Stellar DEX and Soroswap are offered.
- **The best, automatically.** The route that brings the most is first and marked best (`pickBest`), whichever venue it
  is. The phone shows only it: what it brings, "via Aquarius" (or Soroswap, or the Stellar DEX) with its path and price
  impact, and the minimum received. There is no venue list and no picker; a requote that finds another venue better
  moves the screen with it.
- **Review.** The review builds the route the screen shows (`/v1/swap/build` with its venue) and binds its minimum, and
  the phone's verifier holds the transaction to it. The phone reads every value a venue's transaction carries, the
  executable tag (SCV_EXECUTABLE_TAG) that Aquarius's pools key storage with included.
- **Price impact.** One measure everywhere (`priceImpactBps`): the route's rate for the amount against the spot rate of
  its own way. Only the route's own way sets it, never another pool, chain or venue: a thin pool priced better
  elsewhere never makes a deep route read high, nor a deep one elsewhere a thin route read low.
  - A Stellar DEX direct pair: its best offer, the better of its order book's lowest ask and its liquidity pool's
    reserves less the pool's fee, both asked in the same round. A route that beats it is unknown; neither, unknown.
  - Anything else: the route's own small trades (a thousandth, a hundredth and a tenth of the amount), the two
    smallest that bring 100 base units or more (read at the middle of the venue's rounding; 0 or no answer is
    unknown, and the route's own are never dropped), extrapolated to a trade of size zero along a constant-product
    curve through both: to first order the line through them, exact for a constant-product pool. For a pool (Soroswap,
    Aquarius) the trade for the amount is a second point when only one small trade is usable; an order-book path
    known only at its tenth is unknown. A lone thousandth is its own spot.
  - A trade that brings under 100 base units is unknown. A dust-size buy of a coarse token can read a little high.
  - Over random pools and direct books (fees, decimals 0–18, unanswered and 0 small trades, thin tops, a second pool,
    two venues) every reading is within 1.5 points of the truth, and every unknown is one of the above. A Stellar DEX
    path through another asset whose way is an order book reads high once its impact is high (its second level is a
    straight line, which the fit takes for a curve): about 17.5% at a true 16%, never past the block under 13.5%. An
    offer at its top smaller than its thousandth is averaged in, so it reads against the levels behind it.
  - Unknown is never blocked; it warns ("Price impact unknown") on the screen and the review, and the review's
    Confirm is held for 1.5 s, buy or sell.
  - The hint (`maxAmountAtImpact`) aims at 4.9%, so the amount it names reads under 5% quoted again. The screen shows
    the impact beside the route, and the review on a row of its own, from the quote reviewed.
  - From 3% the figure stands out. From 5% a warning under You Receive names it, and the button reads "Swap Anyway".
  - From 10% the review's Confirm is held for 1.5 s (`HoldToConfirmButton`: the brand's full fill, a darker fill
    sweeping across while held, the neutral fill when disabled); VoiceOver's action asks first.
  - Above 15% a buy (it spends the network's XLM or USDC) is blocked: no review, and the screen says how much stays
    under 5% (`maxAmountAtImpact`). `/v1/swap/build` refuses it too, 422 `price_impact_too_high`, unless the user's
    override is on (Trading Preferences, off by default, kept on the iPhone), which the build sends
    (`acceptHighImpact`) and the plan's step and its log row record (`acceptedImpactBps`). A starter swap's SDEX
    fallback is held to the same block. The screen's tier counts the fallback the plan may take; the review's Price
    impact row, its hold and its question name the stricter of the two until the swap step is built, then the built
    route's own. Unknown is the stricter beside a known figure under 10% (it warns and holds); from 10% the figure,
    which holds as well. A sell is never blocked, so a holder can always get out. The phone words the 422 itself, in the user's language, with its two figures.
- **Value.** Each route carries what it sells and brings in dollars and the loss between them (`valueInUsd`,
  `valueOutUsd`, `totalLossBps`); You Receive shows the change ("$167.86 (−83.2%)") and the review a Value row. Dollar
  values use mainnet prices everywhere; on testnet, where pools aren't priced like mainnet markets, Swap and its review
  say that testnet pool prices are illustrative. The loss never drives a tier: on testnet it holds that gap.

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
the setup and starter limits belongs to the same step toward mainnet.
