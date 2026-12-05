# The Lite API

The Lite API is DyorHQ's Stellar backend: the `lite` Edge Function (`backend/supabase/functions/lite`). The phone
talks to it through StellarKit's `LiteAPI`. This page is the contract both sides build to. It covers every request,
response and error code, including the parity API of `docs/DESIGN-stellar-parity.md` §6.

The same contract exists in three other forms, kept in step with this page:

| Form | Where | Checked by |
|---|---|---|
| TypeScript types | `backend/supabase/functions/_shared/contract.ts` (`Routes` maps every route to its auth, body and answer) | `deno check` of `contract.ts` |
| Swift models | `ios/Packages/StellarKit/Sources/LiteClient/Models.swift` and `Models+*.swift` | `swift test` in StellarKit |
| Fixtures, one per response | `backend/tests/fixtures/api/*.json` (§17) | `deno test` of `backend/tests/fixtures/`, `sync.sh --check` and `swift test` (§17) |

**Status.** Routes and fields marked *added* are part of the contract now; the package named in §1 makes the server
answer them. Until it lands, the server sends today's payload, and the phone decodes that too: every added field is
optional in Swift.

---

## 0. Conventions

- **Base.** `https://<project>.supabase.co/functions/v1/lite/v1/…` hosted; `http://127.0.0.1:8000/lite/v1/…` on the
  local stack. Paths below start at `/v1`. Requests and answers are JSON (`content-type: application/json`), and a
  request body is at most 64 KB. A path segment is percent-decoded before it is matched; one whose percent-encoding
  doesn't decode (`%ZZ`, a lone `%`, a cut-off UTF-8 sequence such as `%E0%A4%A`) is 400 `bad_arg` ("The request path
  isn't valid.") on every route, before any session check.
- **Amounts** in base units are decimal-integer **strings**: "12500000" is 1.25 of a 7-decimal asset. XLM amounts in
  stroops (1 XLM = 10,000,000) are the same thing. Stellar assets have 7 decimals and Monad's USDC 6.
- **USD** values are JSON numbers. Unknown is `null`, never `0`.
- **Prices in a quote asset** are decimal strings in human units: "0.0000021".
- **Changes and rates** are **fractions**: 0.0123 is +1.23%. The phone turns them into percent in one place (DyorLite's
  `…Percent` accessors).
- **Times** are ISO 8601 in UTC with milliseconds: "2026-10-14T09:41:00.000Z". A calendar day is "2026-10-14".
- **Periods** use the app's `VolumePeriod` raw values: `day | week | month | all` (`VolumePeriodKey` in Swift).
- **Assets** are named by id: a registry id (`XLM`, `USDC`, `BUSDC`), a token's contract id (C…), or for a trustline
  outside the registry `CODE:G…`. `spend` and `receive` maps in intents are keyed by contract id.
- **Auth: three route classes** (the `auth` of each route in `contract.ts`). Viewing never needs a session; DyorHQ's
  own history and every write do.
  - **public**: no token, and nothing about any account: `auth/*`, `config`, `fees`, `markets*`, `prices`,
    `economics`, `earn/markets`, `earn/history`, the local media stand-in's reads and a profile handle's availability
    (`handle/:handle/available`, §18). They read only the database, the in-isolate caches and cached contract views,
    and answer with `Cache-Control: public, max-age=30` (a handle's availability, `no-store`). They ignore an
    `Authorization` header, never refuse it (a handle's availability reads one that verifies, §18). The phone sends them no token, except `prices`, `economics`,
    `earn/markets` and `earn/history` while it holds one: until WP-13, WP-14 and WP-15 serve those without a session,
    today's server still asks for it there.
  - **viewer**: a session is optional: `GET /v1/account`, `/v1/holdings`, `/v1/earn/positions`,
    `/v1/launches`, `/v1/launches/:token`, `/v1/assets` and public profiles, `/v1/profiles` (§18: with a token, the
    accounts the caller blocked are left out). With a valid
    `authorization: Bearer <token>` (§2): the **owner view** of the token's account, `"view": "owner"`. With no
    `Authorization` header: the **public view** for `?address=G…`, `"view": "public"`: on-chain facts only, every
    field from DyorHQ's own history `null` (§2, "Public views"), `Cache-Control: public, max-age=15`. A route about an
    account (`account`, `holdings`, `earn/positions`) answers 400 `address_required` with neither
    (the phone doesn't ask it then: `LiteAPIError.notSignedIn`); the board and a launch answer without
    `?address=`, with no `you`. A token that is present but invalid, expired or from a session that ended (§2) gets
    401, never the public view, so the phone renews instead of silently getting less. The public view never checks the tester list and answers every
    valid G… alike.
  - **session**: the token is required: DyorHQ's history (`portfolio`, `activity`, `launchpad/me`,
    `tx/:hash`) and every write, quote or plan (`account/activate|trust|faucet`, `recipient`, `send`, `disperse/*`, `plans/*`,
    `tx/submit`, `swap/*`, `earn/build`, the `launches/*` writes and quotes, `media/*`,
    `bridge/*`, the own `profile`, `reports` and `blocks`, §18). Without it: 401 `unauthorized`.

  Answers other than the public ones and the public views are `no-store`. The local media stand-in (§12, local stack
  only) takes no session token either: its upload carries a signed token of its own, and its reads are the Debug
  build's media base.
- **Limits.** Counted in Postgres per UTC minute, so every instance of the API shares them: per IP, per account and
  per route class. Per IP: 300 requests across the public routes, and within that 20 on `auth/challenge` and
  `auth/verify` together, 30 on `auth/refresh` and 20 on `auth/signout`; 120 for public views; 30 activations and 30
  faucet taps. Per account: 120 requests in all, and within that 60 quotes (`swap/quote`, `launches/:token/quote`,
  `launches/preview`, `disperse/check`), 60 plan builds (`plans/*/build`, `swap/build`, `launches/build`, `earn/build`,
  `send`, `account/trust`, `disperse`), 20 disperses, 30 disperse checks, 20 submits, 10 upload tickets, 10 metadata
  writes, 5 activations, 3 faucet taps, 10 profile writes (`POST` and `DELETE /v1/profile`), 5 reports and 30 blocks
  (`POST /v1/blocks`, `DELETE /v1/blocks/:address`); per IP, 30 handle availability checks and, without a token, 60
  public profile reads (`GET /v1/profiles`, besides the 120 for public views). On top of those, ceilings
  over every caller together: sign-in (600 a minute
  on testnet, 300 on mainnet), quotes and plan builds (600 each), upload tickets and metadata writes (120 each on
  testnet, 60 on mainnet), the reads of a v2 launch's live state that simulate (1,200 a minute signed in and 600 not, on
  both networks) and five other reads when they reach the RPC or Horizon (the asset search, holdings, the account, Earn
  positions and My Launchpad: 2,400 a minute signed in and 1,200 not, on both networks) and public profile reads
  (`GET /v1/profiles`: 3,000 a minute on both networks, with a session or without one), each set by a
  `LITE_RATE_*_GLOBAL` variable (`LITE_RATE_AUTH_GLOBAL`, `_QUOTE_`, `_BUILD_`, `_UPLOAD_`, `_METADATA_`, `_STATE_`,
  `_STATE_PUBLIC_`, `_LIVE_`, `_LIVE_PUBLIC_`, `_PROFILE_READ_`), where 0 closes that class (for a launch's state, that side of the route;
  for the live reads, the requests that would reach the chain). A value of one of them, or of a `LITE_MEDIA_*_PER_DAY`
  budget, that isn't a whole number stops the functions from starting, as does a rate ceiling or
  `LITE_MEDIA_UPLOADS_PER_DAY` above 2147483647 (each reaches Postgres as an int; `LITE_MEDIA_BYTES_PER_DAY` reaches it
  as a bigint and takes any whole number). A request that needs a session also takes a place from the serving instance's
  own count before its session is checked: 150 a minute per account its token names (a quarter above the account's own
  120), or 300 per IP group when the token doesn't verify, so one caller's flood, with a token the check would refuse
  (access turned off, signed out) included, is turned away (429 `rate_limited`) before the check reads the database. A
  phone within its own limits never meets the per-account count. A token that doesn't verify (an expired one included)
  shares its IP group's 300 a minute in that instance, so behind a busy shared IP (a carrier's NAT) a phone may get 429
  instead of the 401 it renews on; the phone renews before its token expires, so this is rare. The IP is Cloudflare's
  `cf-connecting-ip` whenever that header is present (a value that isn't an IP literal counts as one unknown caller,
  never as the `X-Forwarded-For` entry); without it, the right-most `X-Forwarded-For` entry when that is an IP literal,
  else unknown. No other header counts, and an IPv6 caller counts by its /64. Over a limit: 429 `rate_limited`. When the
  counter can't answer, sign-in, quotes, builds, submits, upload tickets, metadata writes, claims, the reads of a
  launch's live state that simulate, the asset search, holdings, the account, Earn positions and My Launchpad when
  they would reach the chain, and profile writes, reports, public profile reads and handle availability checks are
  refused the same way; everything else (other reads, answers from what the API kept, blocks, renewal and sign-out)
  goes through. The counter is migration 20261121000017's `lite.take_rates`, so that
  migration is applied before these functions are deployed: until it is, the counter can't answer, and besides sign-in
  and the routes above that cost RPC work or money, signed-in Home and Earn reads (holdings, the account, Earn
  positions), public reads that miss their copy and asset searches that would read the chain answer 429
  `rate_limited`. The other GETs that read the chain have no ceiling over every caller, count in their base class alone
  and go through when the counter can't answer: the portfolio (its Earn positions), an owner's launch page (its fresh
  curve), recipient checks, transaction status and on-chain activity. Anything that costs DyorHQ money is also limited
  by its own counts in Postgres (sponsorships, upload budgets).
  - **Metadata writes** (`POST /v1/launches/metadata`): each writes a public JSON object (about 3 KB at most) and a
    row, outside the media budgets, so beside each account's 10 a minute they have a ceiling over every caller,
    `LITE_RATE_METADATA_GLOBAL`: 120 a minute on testnet and 60 on mainnet, sized as upload tickets are, since a launch
    writes its metadata once (again only when the user changes it or the write is retried) and takes at most one
    upload ticket beside it. Full, every write gets 429 `rate_limited` until the UTC minute ends; at 0 the route is
    closed.
  - **Five reads that reach the RPC or Horizon** (the asset search, holdings, the account, Earn positions, My
    Launchpad). Each counts once against a ceiling over every caller, `LITE_RATE_LIVE_GLOBAL` with a session and
    `LITE_RATE_LIVE_PUBLIC_GLOBAL` without one, just before its first read of the chain (the RPC, Horizon, or an
    issuer's `stellar.toml`), and only when it reads the chain: a request answered entirely from what the API kept and
    from its own database counts nothing beyond its base class. Neither has a per-IP or per-account limit of its own
    (the base class has them).
    - *What counts, and the most a counted request costs.* `GET /v1/holdings`: every owner's view (Horizon's account
      read; per Blend pool the pool read anew and the account's positions; a `balance()` simulation per launch token
      held or traded, up to 500, 50 at once), and a public view only when the instance holds no 15 s copy of that
      address (Horizon's account read and the positions per pool: the public view reads no balance live).
      `GET /v1/account`: every owner's view (Horizon's account read and up to 50 `balance()` simulations), and a public
      view only without a 15 s copy (Horizon's read). `GET /v1/earn/positions`: every request where the network has
      Blend pools (the account's positions per pool; the owner's view reads the pool anew too), none where it has none
      (mainnet today). `GET /v1/launchpad/me`: a request with a created coin whose curve the instance hasn't read in the
      last 30 s (one `get_curve` simulation per such coin, up to 200). `GET /v1/assets`: every search that reads the
      chain in any way. With an account (the session's, or the one a public view's `?address=` names), every search, an
      empty `q` included: the account's balances and trustlines on Horizon. `q` an issuer's G…: its listing (up to 3
      pages), and past those its own word of its assets (its account and `stellar.toml`, its first and latest 200
      operations, and up to 30 assets' supply). An exact `CODE:G…` outside the registry: its supply. A C… that the
      registry, the listed launches and the launch index don't answer: the token's `symbol()`, `name()` and `decimals()`
      unless the instance kept them (3 simulations), then either the `balance()` of a token contract for the account (a
      fourth simulation) or a classic asset's supply on Horizon (one read). And the names of up to 5 classic assets the
      directory hasn't kept, each a Horizon read and its issuer's `stellar.toml`. Each simulation can reach the RPC
      twice (one held past 2 s is sent again), so a counted request's worst case in RPC calls is up to twice its
      simulations: up to about 1,000 for an owner's holdings of 500 launch tokens, 100 for an account view, 400 for My
      Launchpad with 200 coins, 8 for a contract search with an account (6 and one Horizon read without); an account
      holding a few launch tokens costs a handful. An issuer search is the most Horizon and `stellar.toml` requests one
      counted request makes, about 50 at most (3 listing pages, its account, toml and 2 operations pages, 30 supply
      reads, 5 directory lookups); a text search with an account, one account read and up to 5 lookups.
    - *Why 2,400 signed in.* The phone sends its session whenever it holds one, so these are owner's views, each
      counted. Home reads the account and the holdings every 30 s while it is on screen (4 a minute); Earn reads the
      positions, the holdings and the account every 30 s (6 a minute on testnet, 4 on mainnet); a settled action reads
      the account, the holdings and the positions once; Portfolio reads the holdings when it opens without them or is
      pulled; My Launchpad (each open or pull) and Portfolio (once a session, and each pull) read `launchpad/me`,
      counted only when a created coin's curve is older than 30 s. A busy minute for one person is about 15, and an
      account's own 120 a minute keeps one account below 120. 2,400 covers about 160 people in such a minute at once,
      400 keeping Earn open or 600 keeping Home open, or 20 accounts at their own 120: an invited beta's 40 people
      active at once ask about 600 at their busiest, a quarter of it, and 240 while they watch. Full, it lets through
      2,400 such requests a minute: for accounts holding five launch tokens each, about 12,000 simulations (up to 24,000
      RPC calls), about as much as a full `LITE_RATE_STATE_GLOBAL`, more only for accounts that hold or created
      hundreds. It is the setting to raise first when signed-in Home or Earn reads start answering 429.
    - *Why 1,200 without a session.* These are passkey accounts that hold no session (their reads never prompt: the
      phone asks for the public view of its own address), phones signed out that keep their address, the search sheet
      (always the public view with no account: only a pasted C…, G… or `CODE:G…` counts, never text) and anyone reading
      the API directly. Home's 30 s poll misses the 15 s copy, so such a phone counts like a signed-in one; 1,200 covers
      about 200 of them keeping Earn open or 300 keeping Home open. Full, it runs about 1,200 Horizon reads a minute,
      or, were every request a contract search, 4,800 simulations (up to 9,600 RPC calls) with `?address=` and 3,600 (up
      to 7,200) without, or, were every request an issuer search past its first listing page, up to about 60,000 Horizon
      and `stellar.toml` requests.
    - *When a ceiling is full* (or at 0, or the counter can't answer): its side's requests that would reach the chain
      get 429 `rate_limited` until the UTC minute ends, and a refused request reads nothing of the chain: its count
      comes before its first read there, and every read that would count waits on it (an asset search's own database
      reads, the launch index and the account's indexed balances, may have run beside it). The other side goes on
      answering, and so does a request answered entirely from what the API kept: a public 15 s copy of `holdings` or
      `account`, My Launchpad's curves read in the last 30 s, and an asset search with no account whose `q` is text, or
      a C… that the registry, the listed launches or the launch index answer, or a token contract whose name the
      instance kept (a classic asset's contract still reads its supply). An asset search with an account always reads
      the account's trustlines, so it is refused like any other read of the chain. Size both against the calls above
      within what the API's RPC and Horizon allow, and raise them as use grows.
  - **A v2 launch's live state** (`GET /v1/launches/:token/state`, contracts v2's page read) counts as a public view
    per IP without a token, or against the account's 120 with one. Its launch-wide reads (the launch, its status and
    curve, the recipient, a takeover, sharing and queued rewards: 7 RPC simulations, 8 for a stuck launch with no
    graduation failure recorded) are kept by the API 15 s per launch in each instance, shared by every caller, owner's
    views and public views alike; requests that arrive while they are being read share that read (for 10 s at most),
    except an owner's view for which it started too early, after the user's own step settled (how current, below).
    Only answers are kept: a token that isn't a launch (404), an RPC failure, or a stuck launch whose graduation RPC
    couldn't simulate is read again by the next request. What depends on the time (the actions open now, a takeover's
    `state`) is worked out on each request. The viewer's own reads (`you` and its pending rewards: 3 simulations, with a
    session's account or `?address=`) run on every request that has a viewer. The public view's answer is `public`,
    with a `max-age` of the whole seconds left of the 15 s its launch-wide reads are kept from when they were read
    (rounded down, 0 at least): 15 at most, less the time since they were read, whether the API kept them or read them
    for this request, and 0 when the API no longer keeps them by the time it answers (never kept, as a stuck launch's
    reads whose graduation RPC couldn't simulate or a read a settled step dropped, or dropped or replaced meanwhile).
    So a cache downstream, the phone's included, never keeps the answer past 15 s from when those reads were read, nor
    while the API itself would read them again, rather than adding its own 15 s on top. The owner's view is
    `no-store`.
    - *How current.* `you` and the viewer's pending rewards are read on every request. The user's own settled action
      shows in the owner's view on the next read, whichever instance serves it: a request with a session looks up when
      the user's own latest step on the launch settled (success or failed; one indexed database read) and reads the
      launch-wide fields anew when what the instance kept, or is reading, started before that or less than 5 s after
      it (the database times the settle, the instance the read), or when the lookup fails; the lookup is made once the
      request is counted (what counts, below). So a screen that reloads
      after the user's claim, graduation or recipient change doesn't show creator fees still booked, Graduate or Claim
      still offered, or the old recipient or takeover. The instance that answers `GET /v1/tx/:hash` with one of the
      launch's v2 steps settled also drops what it kept of that launch from before the step settled, for every view it
      serves. What can still be up to 15 s behind the chain is the launch-wide fields (`status` and its actions,
      `recipient` and `you.isRecipient`, `pendingTakeover`, `creatorFees`, the queued rewards) after another user's
      trade, a keeper's graduation or harvest, or an admin's call, and the public view (no session; `?address=` isn't
      proven, so it never looks up) of the user's own action on an instance that didn't see it settle. A cache in
      front of the public view adds nothing to that (its `max-age`, above).
    - *What counts.* A request that simulates, once, before anything is read: one whose launch-wide reads are read
      anew, or one with a viewer. With a session it counts against `LITE_RATE_STATE_GLOBAL`; without one against
      `LITE_RATE_STATE_PUBLIC_GLOBAL`, so anonymous requests can't use up signed-in users' share. Neither has a per-IP
      limit of its own, so callers behind one shared IP keep the page. A request without a viewer answered from what
      the API kept counts nothing beyond its base class. A counted request runs at most 11 simulations (7 or 8 for
      the launch-wide reads, 3 for the viewer's), 3 when the launch-wide reads are kept. Each simulation can reach the
      RPC twice: one the RPC holds past 2 s is sent again, and the first answer is used. So the worst case in RPC calls
      is up to twice the simulation figures here and below (up to 22 for a counted request). Above its ceiling, or
      when the counter can't answer, a request that would simulate gets 429 `rate_limited`, with nothing read, the
      owner's settled-step lookup included. A ceiling at 0 (or one that can't be read) closes its side of the route:
      every request with a session, or every request without one, gets 429 `rate_limited` before anything is read, a
      view the API kept included.
    - *Why 1,200 signed in.* The phone sends its session whenever it holds one, so nearly every read it makes is an
      owner's view, counted every time. It reads a coin page's state every 20 s while the page is open and the app
      active (3 a minute), once more on a pull to refresh or after an action, and, each time My Launchpad opens or is
      pulled down, once per v2 coin held or created, within seconds (up to 200 of each; an account's own 120 a minute
      keeps one account below 120). 1,200 a minute covers about 40 people active at once who each open My Launchpad
      once a minute with 25 v2 coins and keep a coin page open, or 10 accounts at their own 120: well above an invited
      beta's use, on testnet and at mainnet's invited start. Full, it runs at most about 13,200 simulations a minute
      (220 a second), far fewer when people watch the same coins: up to about 26,400 RPC calls a minute (440 a second)
      when the RPC is slow enough that each is sent twice.
    - *Why 600 without a session.* These are phones signed out (with `?address=` when they had signed in: counted on
      every read) and anyone reading the API directly. 600 covers about 200 signed-out phones each keeping a coin page
      open, or, without `?address=`, about 150 coins watched at once by one instance: a coin's reads are read anew at
      most 4 times a minute in each instance, however many watch it there, so with N instances serving the API the
      coins covered divide by N. Full, at most about 6,600 simulations a minute (110 a second) more, up to about
      13,200 RPC calls a minute (220 a second) when each is sent twice.
    - *When a ceiling is full.* Its side's reads that simulate get 429 `rate_limited` until the UTC minute ends, while
      the other side, and public views the API kept, go on answering. The ceilings bound the RPC's work; size both
      against the RPC calls, up to twice the simulations given, within what the API's RPC allows (a throttled RPC
      fails every quote and build too), and raise them as use grows.
- **New fields.** A field added to an existing answer is optional for the phone (`decodeIfPresent`), so an older
  server's answer still decodes. A server never removes a field without a new contract.

**Errors.** A refusal has an HTTP status and a body:

```jsonc
{ "error": { "code": "not_enough_xlm_for_fee", "message": "Not enough XLM for the network fee.",
             "detail": { "need": "510000", "spendable": "400000" } } }   // detail: facts, or null
```

`message` is plain English. The phone words known codes itself, in the user's language (§16), and shows `message`
verbatim otherwise. `detail` holds every value a code's copy shows (§16). When a contract refused, `code` is
`simulation_failed` and `detail.contractCode` names the reason; `LiteAPI` then reports
`LiteAPIError.server(status:code:message:detail:)` with the contract's code (`launch.slippage`, …) as its `code`. Every
refusal's `detail` reaches the app in that `detail`, as text. A contract's code is always `<area>.<reason>` and the
API's codes never hold a dot, so the two can't be confused.

---

## 1. Routes at a glance

*Auth* is the route's class (§0): **public** routes take no token, **viewer** routes answer the public view without
one, **session** routes need one. *Owner* is the package that serves the parity form.

| Route | Auth | Request | Answer (`contract.ts`) | Fixture | Owner |
|---|---|---|---|---|---|
| `POST /v1/auth/challenge` | public | `{address}` | `AuthChallenge` | `auth-challenge` | — |
| `POST /v1/auth/verify` | public | `{address, nonce, signature, inviteCode?}` | `AuthResult` | `auth-verify`, `auth-verify.legacy` | WP-02b |
| `POST /v1/auth/refresh` *added* | public | `{address, refreshToken}` | `AuthResult` | `auth-refresh`, `error-refresh-reused` | WP-02b |
| `POST /v1/auth/signout` *added* | public | `{refreshToken}` | 204, no body | — | WP-02b |
| `GET /v1/config` | public | | `LiteConfig` | `config`, `config.legacy` | WP-02 |
| `GET /v1/fees` *added* | public | | `Fees` | `fees` | WP-10 |
| `GET /v1/account[?address=]` | viewer | | `AccountView` | `account`, `account.legacy`, `account.missing`, `account.public` | WP-10 |
| `POST /v1/account/activate` | session | `{}` | `ActivationResult` | `plan`, `account-activate` | WP-10 |
| `POST /v1/account/trust` | session | `{asset}` | `PlanView` | `plan` | WP-10 |
| `POST /v1/account/faucet` | session | `{}` | `{hash}` | `account-faucet` | WP-10 |
| `GET /v1/recipient/:address?asset=` *added* | session | | `Recipient` | `recipient` | WP-10 |
| `POST /v1/send` | session | `SendRequest` | `PlanView` | `plan-send` | WP-10 |
| `POST /v1/disperse/check` *added* | session | `DisperseCheckRequest` | `DisperseCheck` | `disperse-check` | — |
| `POST /v1/disperse` *added* | session | `DisperseRequest` | `PlanView` | `plan-disperse` | — |
| `POST /v1/plans/:plan/steps/:step/build` | session | `{}` | `PlanView` | `plan`, `plan.legacy` | WP-10 |
| `POST /v1/tx/submit` | session | `{planId, stepId, signedXdr}` | `Submitted` | `tx-submit` | WP-10 |
| `GET /v1/tx/:hash` | session | | `TxStatus` | `tx-status`, `tx-status.legacy` | WP-10 |
| `POST /v1/swap/quote` | session | `{sell, buy, amount, slippageBps?}` | `SwapQuote` | `swap-quote`, `swap-quote.legacy` | WP-10 |
| `POST /v1/swap/build` | session | `{quoteId, venue?, acceptHighImpact?}` | `PlanView` | `plan` | WP-10 |
| `GET /v1/orders` *added* | session | | `Orders` | — | plan step 3 |
| `POST /v1/orders/limit` *added* | session | `{side, sell, buy, amount, price}` | `PlanView` | `plan` | plan step 3 |
| `POST /v1/orders/cancel` *added* | session | `{offerId}` | `PlanView` | `plan` | plan step 3 |
| `POST /v1/orders/edit` *added* | session | `{offerId, amount, price}` | `PlanView` | `plan` | plan step 3 |
| `GET /v1/markets` *added* | public | | `Markets` | `markets` | WP-13 |
| `GET /v1/markets/:id` *added* | public | | `MarketDetail` | `market` | WP-13 |
| `GET /v1/markets/:id/history?range=` *added* | public | | `PriceHistory` | `market-history` | WP-13 |
| `GET /v1/prices` | public | | `Prices` | `prices` | WP-13 |
| `GET /v1/assets?q=[&address=]` *added* | viewer | | `AssetSearch` | `assets` | WP-18 |
| `GET /v1/holdings[?address=]` *added* | viewer | | `Holdings` | `holdings`, `holdings.partial`, `holdings.public` | WP-18 |
| `GET /v1/portfolio?period=` *added* | session | | `Portfolio` | `portfolio` | WP-18 |
| `GET /v1/activity?section=&kind=&period=&market=&limit=&cursor=&onchain=` | session | | `Activity` | `activity`, `activity.legacy`, `activity.onchain` | WP-18, WP-43 |
| `GET /v1/launches?section=&sort=&q=&limit=&cursor=[&address=]` | viewer | | `LaunchBoard` | `launches`, `launches.legacy` | WP-14 |
| `GET /v1/launches/:token?candles=[&address=]` | viewer | | `LaunchDetail` | `launch`, `launch.legacy`, `launch.public` | WP-14 |
| `POST /v1/launches/:token/quote` | session | `{side, amount}` | `TradeQuote` | `launch-quote`, `launch-quote.legacy`, `launch-quote-sell.legacy` | WP-14 |
| `POST /v1/launches/metadata` *added* | session | `LaunchMetadataRequest` | `{uri}` | `launch-metadata` | WP-14 |
| `POST /v1/launches/build` | session | `LaunchBuildRequest` | `PlanView` | `plan` | WP-14 |
| `GET /v1/economics` *added* | public | | `Economics` | `economics` | WP-14 |
| `GET /v1/launchpad/me` *added* | session | | `MyLaunchpad` | `launchpad-me` | WP-14 |
| `POST /v1/media/upload-url` | session | `{contentType, bytes}` | `UploadTicket` | `media-upload-url` | WP-16 |
| `PUT /v1/local-media/upload/:token` *added*, local stack | signed token | the file's bytes | 204, no body | — (not JSON) | WP-16 |
| `GET /v1/local-media/lite-media/<path>` *added*, local stack | public | | the file's bytes (`MediaBytes`) | — (not JSON) | WP-16 |
| `GET /v1/earn/markets` | public | | `EarnMarkets` | `earn-markets`, `earn-markets.legacy` | WP-15 |
| `GET /v1/earn/positions[?address=]` | viewer | | `EarnPositions` | `earn-positions`, `earn-positions.legacy`, `earn-positions.public` | WP-15 |
| `GET /v1/earn/history?pool=&asset=&range=` *added* | public | | `EarnHistory` | `earn-history` | WP-15 |
| `POST /v1/earn/build` | session | `{action, pool, asset, amount}` | `PlanView` | `plan` | WP-15 |
| `POST /v1/bridge/quote` | session | `{direction, amount}` | `BridgeQuote` | `bridge-quote`, `bridge-quote.legacy` | WP-17 |
| `POST /v1/bridge/start` | session | `{direction, amount, monadAddress}` | `BridgeStart` | `bridge-start-in`, `bridge-start-out` | WP-17 |
| `POST /v1/bridge/:id/source` | session | `{txHash}` | `{id, status}` | `bridge-source` | WP-17 |
| `POST /v1/bridge/:id/claimed` | session | `{txHash}` | `{id, status}` | `bridge-claimed` | WP-17 |
| `GET /v1/bridge/:id` | session | | `BridgeStatus` | `bridge-status` | WP-17 |
| `GET /v1/profile` *added* | session | | `OwnProfile` | — | — |
| `POST /v1/profile` *added* | session | `{handle?, avatarUrl?}` | `OwnProfile` | — | — |
| `DELETE /v1/profile` *added* | session | | 204, no body | — | — |
| `GET /v1/profiles?addresses=` *added* | viewer | | `PublicProfiles` | — | — |
| `GET /v1/handle/:handle/available` *added* | public | | `HandleAvailability` | — | — |
| `POST /v1/reports` *added* | session | `{address, reason, note?}` | 204, no body | — | — |
| `GET /v1/blocks` *added* | session | | `Blocks` | — | — |
| `POST /v1/blocks` *added* | session | `{address}` | 204, no body | — | — |
| `DELETE /v1/blocks/:address` *added* | session | | 204, no body | — | — |

Error bodies: `error`, `error-contract`, `error.legacy`, `error-refresh-reused`, `error-address-required`. The
profile routes (§18) have no fixtures yet: `contract.ts` holds their types.
Moments were removed from the Stellar API (docs/DESIGN-stellar-native.md §3.6): no `/v1/moments` route answers, the
holdings and Portfolio have no Moments part, and `POST /v1/media/upload-url` stays for launch images.

---

## 2. Auth (public)

**`POST /v1/auth/challenge`** `{address: "G…"}` → `{nonce, message, expiresAt}`. The nonce is single use, lives 5
minutes and is 16 to 64 of `A–Z a–z 0–9 _ -`. A new challenge for the same address deletes only that address's used
and expired challenges: every unused one still within its 5 minutes signs in, however long ago it was issued, so a
request anyone makes for a public address never ends a sign-in under way (a slow passkey or wallet prompt included).
How many an address holds at once is bounded by the sign-in limits (§0) and the 5 minutes. The phone signs the latest
one it asked for. `message` is the exact text the phone signs: at most 512 bytes, five lines joined by `\n`,
nothing before, after or between them:

```
DyorHQ Lite sign-in
Network: testnet
Address: G…
Nonce: …
Issued: 2026-10-14T09:41:00.000Z
```

A seed account signs it without a prompt, so the phone signs only this shape (DESIGN-stellar-parity §5.8): the network
it has pinned, its own address, the answer's own `nonce` and an ISO 8601 time, which isn't compared with the phone's
clock. Anything else (another network, address or nonce, a line more or less, `\r\n`) is refused before any key is
read: `LiteAPIError.decoding("the sign-in challenge")`. The phone then checks its own signature as SEP-53 over that
message with the account's key, and sends nothing signed any other way. These five lines are part of the contract: a
server that changes them breaks sign-in on every phone.

**`POST /v1/auth/verify`** `{address, nonce, signature, inviteCode?}` → `AuthResult` `{token, expiresAt, tester:
{address, label}, refreshToken, refreshExpiresAt}` (the last two *added*). `signature` is the base64 ed25519 signature
of the SEP-53 digest of `message`: sha256 of `"Stellar Signed Message:\n" + message`. `token` is the access token, a
JWT valid for **1 hour** (it was 12 hours before refresh tokens). A first sign-in needs `inviteCode` where
`config.inviteRequired` is true (mainnet); testnet needs none. An existing tester's `inviteCode` is ignored, not
consumed, so the phone may send one whenever it has one. Refusals: 401 `unauthorized` (nonce used or expired, signature
wrong), 403 `not_invited`, `bad_invite`, `access_revoked`.

**Refresh tokens** *added*. `refreshToken` is `lrt_` and 32 random bytes in base64url; the server keeps only its
SHA-256. Each sign-in starts a **family**. A refresh token:

- lives 30 days from issue, and each refresh issues a successor with 30 days of its own (a sliding lifetime);
- is **single use**: a refresh rotates it;
- presented a second time revokes its whole family, since a copy is in use somewhere else: 401 `refresh_reused`;
- renews nothing once its family is revoked: a token that a renewal still in flight at that moment handed out is
  refused (401 `refresh_invalid`) and revoked the first time it is presented;
- is kept on the phone with the access token, in a Keychain item for this device only (never synced or backed up).

**`POST /v1/auth/refresh`** *added* `{address, refreshToken}` → `AuthResult`, as verify answers: a new access token and
the refresh token's successor, in the same family. Refusals: 401 `refresh_invalid` (unknown, expired or revoked, or
its session was ended: a token of a family with any token revoked, which a renewal in flight during a sign-out or a
reuse can leave unrevoked, is refused and revoked with whatever else of the family is left), 401 `refresh_reused`
(already used: the family is revoked), 403 `access_revoked` (the tester was turned off: the family is revoked too; this
comes before `refresh_invalid` for such a leftover token, as it does for access tokens).

**`POST /v1/auth/signout`** *added* `{refreshToken}` → 204, no body. Revokes the token's family, and the access tokens
issued in that family stop working at once: 401 `unauthorized` ("This session has ended. Sign in again."). An unknown
token gets 204 too, so the answer says nothing about which tokens exist. The phone calls it, best effort within 3
seconds, when the user signs out of Stellar or of the app, or erases this iPhone.

**Sessions in the access token** *added*. An access token names its family as `sid` (a UUID): verify writes the new
family's, and a refresh keeps it. Every request that carries a token with a `sid` is refused with 401 `unauthorized` once
that family is revoked, by sign-out, by a reused refresh token or by a renewal that finds the tester turned off, the
token a renewal of that family still in flight at that moment hands out included; other families of the same account
keep working. An ended session stays ended: the server keeps the family's revocation for as long as any of its tokens
could still be renewed, and at least a week after the family's last access token was issued, so for longer than an
access token lasts (an hour). A tester who was turned off still gets 403 `access_revoked`, which comes first. A `sid`
that isn't a UUID is 401. A token without a `sid` (issued before sessions were named in tokens, or by a server without
refresh tokens) is accepted until it expires. This, rather than a shorter access token, is how a session ends at once:
the phone renews 10 minutes before `expiresAt`, or half-way through a token that lasts less than 20 minutes, so a
short-lived token would multiply renewals and still leave a window after sign-out.

**The access token is refused** with 401 `unauthorized` whenever it isn't one this API signed for this network: a
signature that doesn't match, an issuer (`iss`) or audience (`aud`) other than `dyorhq-lite`, another network, a
segment that isn't base64url or JSON that isn't an object; and when it has expired ("Your session expired. Sign in
again."). A malformed token never gets another status.

**What the phone does.** It renews the session before the access token ends (10 minutes before `expiresAt` while the
app is active). On a 401 to a request that carried the token, `LiteAPI` runs one renewal, shared by every request
refused meanwhile, and tries each of them once more. A renewal is `auth/refresh` with the stored refresh token, then,
for a seed account, the silent sign-in above. The phone never presents a refresh token twice (that would revoke its
own family): refreshes of one token at the same time share one request, and a token it already rotated is replaced by
its successor. When neither works, a viewer request is answered with the public view and a session request reports
that the user needs to sign in. None of this asks for Face ID, the passcode or a passkey.

**Public views** (viewer routes without a token, §0): the owner view's shape with `"view": "public"`. On-chain facts
stay; DyorHQ's own history is `null`:

| Route | `null` in the public view | Notes |
|---|---|---|
| `GET /v1/account?address=` | `firstFunding.starterSwap`, `firstFunding.faucet.claimed` | `needsXlm` and `suggestXlm` stay: they follow from the ledger. Launch balances are the indexed ones. |
| `GET /v1/holdings?address=` | `earn[].deposited`, `withdrawn` and `earned` (with `earnedComplete: false`); `launch[].costBasisUsd` and `pnlUsd` | Balances, Earn `supplied`, prices, totals and `change24h` stay. Launch balances are the indexed ones, with no live `balance()` read (`stale: false`). Cached 15 s per address. |
| `GET /v1/earn/positions?address=` | `deposited`, `withdrawn` and `earned` (with `earnedComplete: false`) | |
| `GET /v1/launches/:token[?address=]` | `you.costBasisQuote`, `you.pnlQuote` | `you` is `{balance, costBasisQuote, pnlQuote, isCreator}` for `?address=` (the indexed balance), `null` without it. |
| `GET /v1/launches` | — | The same board. |
| `GET /v1/assets?q=[&address=]` | — | `held` is about `?address=`, and false without it. |

Fixtures: `account.public`, `holdings.public`, `earn-positions.public`, `launch.public`.

---

## 3. `GET /v1/config` (public)

The network, its assets and contracts. The phone's pins win wherever they overlap (contract ids, the fee caps, the
media base, the RPC and explorer links).

| Field | Type | Notes |
|---|---|---|
| `network` | `testnet \| mainnet` | |
| `passphrase`, `horizonUrl` | string | |
| `rpcUrl` | string | The network's keyless public RPC, the one the app pins; never the API's own `STELLAR_RPC_URL`, which can carry a provider's key. Empty where the network has none yet (mainnet). The phone never uses it for checks (its RPC is pinned). |
| `activation` | `friendbot \| sponsored` | `sponsored` on every network: DyorHQ sets an account up with 0 XLM, once. A testnet stack may still ask for `friendbot` (`LITE_ACTIVATION`). |
| `sponsor` | G… | Checked against the pinned sponsor. |
| `assets[]` | `AssetInfo` | `{id, code, name, decimals, contract, classic, note?}`, plus *added* `priceRef` (`XLM`/`USDC`; BUSDC is valued as USDC), `logo` (a bundled logo key or null) and `listed` (false for BUSDC). |
| `contracts` | object | `launchpad` (null when not deployed), `soroswapRouter`, `soroswapFactory`, `aquariusRouter`, `blendPools[] {id, name}`, `cctp {tokenMessengerMinter, messageTransmitter, forwarder, domain}` or null. |
| `allowlist` | `{role: [C…]}` | The roles the phone pins. |
| `bridge` | `{routes, monad: {chainId, usdc} \| null}` | |
| `flags` | `{enabled, maintenance?}` | From `lite.app_config`. |
| `minBuild` | number | Older builds are asked to update. |
| `deployment` *added* | `{id, launchpad}` | `id` is the deployment's name (`testnet`, `testnet-qa`). |
| `explorer` *added* | string | StellarExpert's base. Informational: the phone builds links from its pinned network. |
| `fees` *added* | `{payer, maxFee, maxInclusionPerOp, starterInnerFeeMax, starterSwap, fundingFloor}` | Stroops. `payer` is `user`: users pay their own network fees, at the network's going rate and never above the ceiling of what the transaction calls (its fee class, pinned in the app: docs/DESIGN-stellar-native.md §2.4, "Fee ceilings"); `maxFee` is the most any transaction may declare. DyorHQ pays only an account's setup and, where `starterSwap` (mainnet; a testnet stack rehearsing it with `LITE_STARTER_SWAP=1`), its one starter swap. Informational: the phone enforces its pinned `feePolicy`. |
| `faucet` *added* | `{amount}` or null | Friendbot's grant on testnet, in XLM ("10000"): one claim per address, ever. Null off testnet. |
| `limits` *added* | `{launchName: [min, max], launchSymbol: [min, max], uriMax, uploadBytes, disperseMin, disperseMax, disperseBatch}` | What the server accepts. `launchName` is UTF-8 bytes. `disperseMin` (2) and `disperseMax` (100) are the fewest and the most payouts one dispersal takes, `disperseBatch` (50) how many go in one transaction. |
| `pricing` *added* | `Pricing` | §8. |
| `inviteRequired` *added* | boolean | Whether a first sign-in needs an invite code (§2): false on testnet, true on mainnet. Older servers send none and always ask for one. |
| `privyWallets` *added* | boolean | Whether accounts that sign in with Privy (Apple, Google, an email code, a Privy passkey) may use Stellar: `LITE_PRIVY_WALLETS` on or off (testnet's default on, mainnet's off; any other value is off). Their phone makes its own Privy Stellar wallet and signs with it talking to Privy directly; the API is never in that path, and such an account signs in with SEP-53 like any other (§2). Older servers send none: no. |

---

## 4. `GET /v1/fees` (public, *added*)

```jsonc
{ "network": "testnet", "baseReserve": "5000000", "baseFee": "100",
  "inclusionFee": { "classic": "100", "soroban": "150" },        // the bid now, per operation
  "estimates": { "payment": "10000", "swap_soroswap": "500000", "launch_create": "2500000", … },
  "estimateBasis": { "swap_soroswap": "history", "launch_create": "default" },
  "ceilings": { "trust": "15150", "swap_soroswap": "1240000", "disperse": "590000", … }, "updatedAt": "…" }
```

- **Estimates** are, per step kind, the p90 over 7 days of the declared `maxFee`, × 5/4. Without history, the defaults
  apply (`basis: default`, shipped in Swift too). An estimate is never above the policy's `maxFee`.
- **Ceilings** (*added*) are, per step kind, the most an unbuilt step of that kind may cost now: its estimate and the
  current inclusion bid, with half again, and never less than its class's measured worst case (half its resource
  ceiling) with the bid; a Soroswap or Aquarius swap's, its class's whole ceiling (its route decides its size); a
  Disperse batch's, a full batch's, its class's ceiling; never above its fee class's ceiling. A plan advertises a later
  step at this figure, the build holds it there, and `assertPlanAffordable` counts it. Max keeps back each step's
  pinned class ceiling instead (and an Enable step's for each trustline the action adds), which no figure here can pass,
  so a rise between the phone's read and the plan never refuses it.
- **Step kinds:** `payment`, `payment_token`, `trust`, `activate`, `restore`, `swap_sdex`, `swap_soroswap`,
  `swap_aquarius`, `blend_submit_deposit`, `blend_submit_withdraw`, `launch_create`, `launch_buy`, `launch_sell`,
  `launch_graduate`, `launch_claim`, `token_approve`, `cctp_burn`, `disperse` (one
  batch of a dispersal), `limit_order` (*added*: a native Stellar DEX offer placed, changed or cancelled; class `classic`).

---

## 5. Account

**`GET /v1/account`** → `AccountView`:

| Field | Notes |
|---|---|
| `address`, `exists`, `network`, `activation`, `sponsor` | |
| `balances[]` | `BalanceRow`: `{asset, code, name, contract, classic, decimals, balance, enabled, note?}`. Every registry asset, every other Horizon trustline (no pool shares) and held launch tokens: those the token index holds (`lite.token_balances`, every move of the coin: curve trades, pool swaps, coins sent to the account or away) and, for the owner, those it traded, as `GET /v1/holdings` counts them, the owner's read live (the indexed balance when the read fails). *Added:* `kind` (`native \| classic \| sac \| launch`), `verified` (false for an asset DyorHQ doesn't list, and for a launch whose ticker reads as a reserved one), `logo`, and on such a look-alike only `imitates`, the reserved ticker it reads as (as a market row's). Real codes only: a launch token carries its own symbol. |
| `reserves` | `{subentries, sponsoredByDyorHQ}`, or null without an account. |
| `xlm` *added* | `{balance, minBalance, sellingLiabilities, spendable, baseReserve, reserves: {base, subentries, sponsoring, sponsored}}`, stroops; null without an account. |
| `firstFunding` *added* | `{needsXlm, suggestXlm, starterSwap, faucet}`: the add-funds card. |

```
minBalance = max(0, 2 + subentries + sponsoring − sponsored) × baseReserve     (baseReserve from the ledger header)
spendable  = max(0, balance − minBalance − sellingLiabilities)
```

The phone recomputes `spendable` from these parts. `firstFunding`: `needsXlm` when spendable < `fees.fundingFloor`
(0.1 XLM); `suggestXlm` is 2 XLM for a missing account, otherwise 1 XLM plus any reserve the account lacks;
`starterSwap` is `available | used | unavailable`; `faucet` is `{amount, claimed}` on testnet, null elsewhere:
`claimed` once the address has had Friendbot's test XLM, by its activation or the faucet (a faucet row in
`lite.tx_log`). The public view (§2) leaves `starterSwap` and `claimed` null.

**`POST /v1/account/activate`** `{}` → a `PlanView` to run, or `{status: "active", account}` when there is nothing to
do.

| Account | Answer |
|---|---|
| Missing, `friendbot` (a testnet stack with `LITE_ACTIVATION=friendbot`) | Friendbot funds it (10,000 test XLM): the address's one claim, logged as its faucet row with Friendbot's transaction. Then the setup's `trust` plan for USDC (below). 502 `friendbot_failed` when Friendbot refuses or can't be reached; 504 `friendbot_slow` when Friendbot's round (its answer, the account showing on the ledger, Horizon's record of the funding) doesn't end within 30 s. |
| Missing, `sponsored` (the default on every network) | An `activate` plan: DyorHQ creates the account with 0 XLM and sponsors the USDC trustline (`feePayer: sponsor`, `sponsorReason: setup`). |
| Exists, USDC not enabled | The rest of the setup, DyorHQ's once: a `trust` plan whose step is the user's `changeTrust` inside the sponsor's sandwich, its own fee 0 for the sponsor's fee-bump (`feePayer: sponsor`, `sponsorReason: setup`, `reserveDelta: 0`). |
| Exists, USDC enabled | `{status: "active", account}`. |

**`POST /v1/account/trust`** `{asset}` → a user-paid `trust` plan (`reserveDelta: 1`).

**`POST /v1/account/faucet`** `{}` → `{hash}`. Testnet only (400 `testnet_only`): Friendbot's 10,000 test XLM for an
account that already existed (an imported wallet), merged in from a Friendbot-funded temporary account that pays the
fee (`feePayer: external`). Once per address, ever: 429 `faucet_used` "You already claimed your test XLM." once the
address has claimed, by this route or by Friendbot's activation. Two claims at once claim once; a merge the network
refused leaves the claim to make. A claim holds its address's lock through one Friendbot round, which ends within 30 s
(504 `friendbot_slow` past it, 502 `friendbot_failed` when Friendbot refuses or can't be reached, nothing claimed
either way), so a second tap waiting on that lock gets its 429 `faucet_used` rather than a database timeout.

**`GET /v1/recipient/:address?asset=`** *added* → `{kind: "account" | "contract", exists, trusts}`. `trusts` is null
where it doesn't apply (XLM, a contract). An M… address: 400 `muxed_unsupported`.

**`POST /v1/send`** `{asset, to, amount, memo?, memoType?}` → `PlanView`. `memoType` is `text` (default, at most 28
bytes), `id` or `hash` (hex or base64). The intent carries `to` and `memo` (§6). Refusals: 409 `recipient_missing`
(a non-XLM send to a missing account), 409 `recipient_no_trust`; today's servers answer 409 `recipient_inactive` and
`recipient_cannot_receive` instead. A new account needs at least 1 XLM (400 `too_small`).

**`POST /v1/disperse/check`** *added* `{asset, recipients: [address]}` → `{asset, recipients: [{address, kind, exists,
trusts}]}`: each address as `GET /v1/recipient` answers it, in the order asked (1 to 100 addresses; an address listed
twice is answered twice). Read from the ledger, 200 entries a call. An M… address anywhere in the list: 400
`muxed_unsupported`; anything that isn't a G… or C…: 400 `bad_address`.

**`POST /v1/disperse`** *added* `{asset, payouts: [{to, amount}]}` → `PlanView` of kind `disperse` (DESIGN-stellar-native
§3). 2 to 100 payouts of one asset, amounts in base units, paid in the order given through the Disperse contract
(`config.contracts.disperse`), which transfers from the user straight to each recipient. The plan has one step per 50
payouts ("Send to 50 recipients (1 of 2)"), each all or nothing; a later step is built when the one before it
confirmed. A step's intent carries `payouts` (its recipients and amounts, in order), spends exactly their total, and
shows `{asset, total, count, batch, batches}`. The same address may be listed more than once and is paid each time;
the user's own address is allowed. Refused before anything is built, with `detail.recipients` (the addresses, at most
20) and `detail.count`: 400 `too_small` (XLM under 1 XLM as the first payout to an account that doesn't exist), 409
`recipient_missing` and 409 `recipient_no_trust` (a classic asset to an account that doesn't exist, or without its
trustline), 409 `recipient_no_contract` (a C… address with no contract) and 400 `recipient_lost` (the token's own
contract or the Disperse contract, which could never send it back). Also: 400 `muxed_unsupported`, 400 `bad_payouts` (no payouts), 422 `too_few_payouts` (a single payout: `detail.min`, refused before the ledger is read), 400 `too_many_payouts` (`detail.max`), 400
`bad_amount`, 409 `not_enough_balance` (the total is above the user's balance of the asset: `detail.need`,
`detail.balance`, `detail.assetCode`), the `not_enough_xlm*` refusals for XLM, and 503 `not_deployed` where the
deployment has no Disperse contract. Measured on testnet (2026-11-15): a step of 50 emits 9,824 bytes of events for
XLM and 12,624 for a classic asset (the limit is 16,384), and declares a fee under 0.03 XLM.

---

## 6. Plans, steps and transactions

An action is a **plan** of one or more steps. The server builds the first step at once and each later one when the
step before it has confirmed, so sequence numbers and simulations are fresh. The phone verifies every built step
against its intent and the amounts the user confirmed, signs it and submits it.

**`PlanView`** `{planId, kind, expiresAt, steps[], fees}`:

| `PlanStep` field | Notes |
|---|---|
| `id` | `s1`, `s2`, … |
| `label` | English; the phone titles steps itself. |
| `status` | `pending \| built \| submitted \| done \| failed` |
| `intent` | When built (below). |
| `xdr`, `hash` | When built: the unsigned envelope (base64) and its hash (hex). |
| `txHash`, `error`, `builtAt` | |
| `stepKind` *added* | §4's step kinds. |
| `maxFee` *added* | Stroops: a built step's `tx.fee`; an unbuilt step's advertised ceiling, fixed when the plan is made (its kind's ceiling as `GET /v1/fees` serves it: its estimate and the current bid with half again, a Disperse batch at least its share of its class's ceiling by payout count, within its fee class's ceiling), which the build then holds it to. A step that a restore puts second keeps its ceiling, or gets one. |
| `feePayer` *added* | `user` or `sponsor`. |
| `sponsorReason` *added* | `setup` or `starter_swap`, only when `feePayer` is `sponsor`; otherwise null. |
| `reserveDelta` *added* | New base reserves the step holds back (a trustline is 1). |

`fees` *added*: `{userMax, sponsored, newReserves}` across the plan. **The phone recomputes** `maxFee` and the payer from
the transaction itself and believes "DyorHQ pays" only where it can check it; the server's values are for
display before a step is built.

**`Intent`** (the server's self-check and the phone's verifier read the same object):

| Field | Notes |
|---|---|
| `kind` | `payment`, `trust`, `activate`, `swap`, `earn_deposit`, `earn_withdraw`, `launch_create`, `launch_buy`, `launch_sell`, `launch_graduate`, `launch_claim`, `approve`, `bridge_out`, `restore`, `disperse`. |
| `summary` | A plain-language hint; never shown alone. |
| `spend` | The most the user's account may send, per asset contract, base units. |
| `receive` | The least the user receives, per asset contract. |
| `calls[]` | `{contract, fn}` the transaction may call. |
| `ops[]`, `trust[]` | Classic operation types and the `CODE:ISSUER` trustlines it may contain. |
| `display` | Facts the phone words the review from (amounts, tickers, venue, policy). Scalars only. |
| `to` *added* | The destination the user confirmed: G… or C…, or for `bridge_out` the Monad address as 0x-hex. |
| `memo` *added* | `{type: "text" \| "id" \| "hash", value}`, when the transaction carries one. |

**`POST /v1/plans/:plan/steps/:step/build`** `{}` → `PlanView`. 409 `not_ready` before the previous step is done,
`already_sent` after submit; 410 `plan_expired`.

**`POST /v1/tx/submit`** `{planId, stepId, signedXdr}` → `{hash, status: "pending"}`. The hash must match the built
step (409 `stale_step`) and carry the user's signature (400 `unsigned`); the server verifies it again. A step flagged
as DyorHQ's for anything but the setup or a starter swap (an earlier fee rule's `network_fee`) is 409 `stale_step`
and built again. A user-paid fee above its fee class's ceiling: 422 `fee_too_high`, or 422 `fee_above_ceiling` when the
step's own resource fee is above it; a later step's own resource fee above the ceiling its plan advertised, within its
class's: 422 `fee_above_advertised`. On testnet, which has no user fee ceilings, none of these is answered: a user-paid step is built and sent at its own fee, and a later step is advertised at twice its kind's estimate.

**`GET /v1/tx/:hash`** → `TxStatus` `{hash, status: "pending" | "success" | "failed", ledger?, error?, returnValue?}`,
plus *added* `feeCharged` (stroops), `feePayer` (`user | sponsor | external`) and `result: {amountOut}`. `returnValue`
is the contract's answer (a new token); `amountOut` is what the step delivered: an SDEX path payment's
last amount, Soroswap's last `Vec<i128>` element, Aquarius's `u128`, a curve buy's `tokens_out` or a sell's
`quote_out`.

---

## 7. Swap

**`POST /v1/swap/quote`** `{sell, buy, amount, slippageBps?}` (`slippageBps` 1–1000, default 100) → `SwapQuote`:

| Field | Notes |
|---|---|
| `quoteId`, `sell`, `buy`, `amountIn`, `slippageBps`, `expiresAt` | |
| `best` | `{venue, amountOut, path, minOut}`, kept for older clients. |
| `alternatives[]` | `{venue, amountOut, path}`, kept for older clients. |
| `routes[]` *added* | Every venue that answered: `{venue, amountOut, minOut, priceImpactBps, path, best}`. `venue` is `sdex`, `soroswap` or `aquarius`; the first is the best, the one that brings the most. A venue that doesn't answer within 8 s, or offers a route both verifiers would refuse, is left out. `priceImpactBps` compares the rate with the spot rate of the route's own way, never another pool's, chain's or venue's: a Stellar DEX direct pair's best offer (its order book's or its liquidity pool's), else the route's own thousandth, hundredth and tenth of the amount (each bringing 100 base units or more), the two smallest extrapolated to size zero along a constant-product curve, a pool's trade for the amount a second point when only one is usable. It is null where unknown (too few of its own, no book, a trade of under 100 base units, or a route that beats its book); an unknown is never refused, and the phone holds it to a 1.5 s confirm. Also `valueInUsd` and `valueOutUsd` (what the amount sold and the amount bought are worth at the app's prices: mainnet reference prices, a launch coin through its quote asset; null where unknown), `totalLossBps` (1 − valueOut/valueIn, negative for a gain) and, for the best route, `maxAmountAtImpact` (about the most it sells at a price impact under 5%, never more; null when the amount is already under it). |
| `needsEnable` *added* | Asset ids to enable before receiving (the build adds a user-paid `trust` step). |
| `starterSwap` *added* | `{eligible, reason}`. `reason` when not eligible: `activation` (the network doesn't sponsor), `buy_not_xlm`, `sell_not_registry`, `has_xlm` (spendable ≥ 0.05 XLM), `too_small` (min out < 1 XLM), `used`. |

No route: 404 `no_route`. Same asset twice: 400 `same_asset`.

**`POST /v1/swap/build`** `{quoteId, venue?, acceptHighImpact?}` → `PlanView`. `venue` picks one of `routes`; the best when absent. A buy (selling the network's XLM or USDC) whose route's impact is above 15% is 422 `price_impact_too_high` (`detail.impactBps`, `detail.maxBps`) unless `acceptHighImpact` is true, the user's override, which the plan's step and its intent's `display.acceptedImpactBps` (kept in the transaction log) record; a starter swap's SDEX fallback is held to the same block; a sell, or a route stored without an impact, is never refused. An
expired quote: 410 `quote_expired`.


### 7.1 Limit orders (*added*, plan step 3)

Native offers on the Stellar DEX (`ManageSellOffer` / `ManageBuyOffer`). DyorHQ charges no fee: the user pays the
network fee, and each open order keeps one base reserve of XLM until it fills or is cancelled. An account has at most
20 open orders placed through the app. Only listed classic assets can be ordered; an order of an unlisted asset
(placed elsewhere) can only be cancelled.

**`GET /v1/orders`** → `Orders`, read from Horizon:
`{orders[] {offerId, selling, buying, amount, price {n, d}, priceShown, receiveAtLeast, listed, updatedAt}, fills[] {id,
offerId, sold, soldAmount, bought, boughtAmount, at}, maxOpenOrders, reserveStroops}`. Assets are `native` or
`CODE:ISSUER`; amounts are base units; `price` is the exact fraction the network stores and `priceShown` its decimal.

**`POST /v1/orders/limit`** `{side, sell, buy, amount, price}` → `PlanView`. `side` `sell`: sell `amount` of `sell` at
`price` of `buy` each; `buy`: buy `amount` of `buy` at `price` of `sell` each. `sell` and `buy` are asset ids, `amount`
base units, `price` a decimal string (digits, at most one point). The server turns the price into the closest int32
fraction; the review shows that fraction's decimal. A user-paid `trust` step comes first when `buy` isn't enabled.

**`POST /v1/orders/cancel`** `{offerId}` and **`POST /v1/orders/edit`** `{offerId, amount, price}` → `PlanView`
(an edit sells `amount` of what the order sells at `price`, bought per sold).

Each plan's order step has `stepKind` `limit_order` and an intent `order {op, selling, buying, amount, price {n, d},
offerId}` (`offerId` `"0"` for a new order, `amount` `"0"` for a cancel). Both verifiers hold the transaction to that
order: one operation only, the same assets, amount, offer and exact price, and both assets listed unless it cancels.
The phone also holds the order to what the user typed (`PlanBindings.order`), the price within 1e-6 of it.

Errors: 400 `bad_arg`, `bad_amount`, `same_asset`, `bad_price`, `unsupported_asset`; 404 `not_found` (the order is no longer open); 409
`account_missing`, `too_many_orders` (`{max}`), `insufficient_balance` (`{need, free}`), `not_enough_xlm` (`{need,
spendable}`), `not_enough_xlm_for_reserve` (`{need}`).
---

## 8. Markets and assets

**`Pricing`** (in config, markets, holdings and portfolio): `{kind: "reference" | "market", source, network, note}`.
On testnet, assets have no market: XLM and USDC are valued at mainnet reference prices (`kind: reference`, `source:
"Kraken"`, `network: mainnet`, `note` says so). On mainnet `kind` is `market` and `note` is null.

**`GET /v1/markets`** (public, *added*) → `{asOf, pricing, rows: [MarketRow]}`, Popular order: registry rows with
`listed: true` in registry order, then listed and priced launch tokens by 24h USD volume and then newest; at most 50.
Unlisted, smoke and look-alike launches are left out. The phone derives Hot (|change| descending) and Gainers/Losers,
dropping unpriced rows.

| `MarketRow` field | Notes |
|---|---|
| `id` | Registry id, or the launch token's contract. |
| `kind` | `registry \| launch` |
| `contract`, `classic`, `code`, `name`, `decimals` | `classic` is null for a launch. |
| `logo` | A bundled logo key (`XLM`, `USDC`) or null. |
| `image` | A launch's image on DyorHQ's media storage, or null. |
| `verified`, `badges` | Badges: `launch`, `unverified`, `lookAlike` (never listed), `testAsset`. A launch's ticker that reads as a reserved one is `verified: false` with `lookAlike`. |
| `imitates` *added* | On a look-alike only: the reserved ticker its code reads as, in upper case (`U5DC` reads as `USDC`), which its warning names ("Not the real USDC"). |
| `note` | e.g. "Test XLM". |
| `priceUsd`, `change24h`, `volume24hUsd`, `marketCapUsd` | `marketCapUsd` = `priceUsd × circulating` for a launch, null for registry assets. |
| `isNew` | Created less than 24 hours ago; `change24h` is null then. |
| `priceSource` | `{kind: "reference", market: "Kraken XLM/USD", at}` or `{kind: "curve" \| "pool", quote: "XLM", quotePrice: "0.0000021", at}`. |
| `stale` | The price is older than 10 minutes. Older than 24 hours, it is null. |
| `launch` | `{phase: "curve" \| "completed" \| "graduated", progress, pair}`, or null. |

**`GET /v1/markets/:id`** (public, *added*) → `{row: MarketRow, about: {contract, classic, issuer, decimals,
homeDomain}}`. Balances come from `/v1/account`.

**`GET /v1/markets/:id/history?range=day|week|month|all`** (public, *added*) → `{id, range, intervalS, source,
complete, points: [{t, usd}]}`, oldest first. Registry assets: reference candles, `day` in 900 s buckets, `week` and
`month` 3600 s, `all` 86,400 s. Launch tokens: curve and pool candles × the quote's USD price, forward-filled from
creation, `source: "curve+pool"`.

**`GET /v1/assets?q=`** (viewer, so `held` can be set, *added*) → `{results: [{id, kind, code, name, contract, classic,
verified, held}]}`. `kind`: `registry | launch | classic | contract`. At most 30 of each kind, matched on code
and name, or exactly on a C… id, an issuer's G… or `CODE:G…`. A pasted C… that isn't a launch is read live (`symbol()`,
`name()`, `decimals()`) and answered as `kind: contract, verified: false`. Outside the account's own trustlines, a
classic asset is answered only when its issuer put some in circulation (Horizon's supply on trustlines, in claimable
balances, pools or contracts): a code only trustlines name is never listed. An issuer's G… reads Horizon's list of its
assets, at most 600 by code; past a list that long, also up to 30 assets the issuer names itself (its stellar.toml's
`[[CURRENCIES]]`, then those its first 200 and latest 200 operations name: payments, offers, claimable balances, SAC
mints), however many codes nobody issued come first. An asset past those 600 codes that none of these name (no
stellar.toml lists it, and only operations between the first and latest 200 name it, others' payments to the issuer
counting among those) isn't answered for the issuer's G…; its `CODE:G…` or its contract finds it. A launch whose ticker reads as a reserved
one is `verified: false` and names the ticker it reads as (`imitates`, as a market row's). Optional fields: `image`, a
launch's as its board row carries it (its creator's upload on DyorHQ's media storage), null without one; a launch's
`phase`, `creator` and `generation` (1 for the retired launchpad, 2 for launchpad-v2); a contract's `decimals`; and
`badges: ["testAsset"]` on a registry asset DyorHQ doesn't list.

**`GET /v1/prices`** (public) → `{usd: {id: number}, reference, at}`, kept for older clients. Values come from the
reference cache (BUSDC as USDC); an unknown price is left out, never 1.

---

## 9. `GET /v1/holdings` (*added*)

Home's balance card, My Holdings, the allocation ring and Portfolio's assets.

| Field | Notes |
|---|---|
| `address`, `exists`, `asOf`, `pricing` | |
| `xlm` | §5's `xlm`. |
| `spot[]` | `{id, kind: "registry" \| "classic", contract, classic, code, name, decimals, balance, enabled, verified, badges, note, logo, priceUsd, valueUsd, change24h}`. A classic row outside the registry is unverified, with an `unverified` badge; its name comes from the asset's home domain (or null), its logo is null. |
| `earn[]` | Blend positions: `{pool, poolName, asset, code, supplied, deposited, withdrawn, earned, earnedComplete, supplyApy, valueUsd}`. `earnedComplete` is false when deposits from before the server recorded them are missing. |
| `launch[]` | `{token, symbol, name, image, balance, priceUsd, valueUsd, change24h, phase, progress, lookAlike, imitates?, costBasisUsd, pnlUsd, stale}`. Launch tokens are listed here only, and counted once. `stale`: the live balance couldn't be read, so this is the indexed one. `lookAlike` (*added*): the coin's ticker reads as a reserved one, as its launch's row says; a launch token moves without a trustline, so anyone can send one to any account. `imitates` (*added*, on a look-alike only): the reserved ticker it reads as, as a market row's. |
| `totals` | `{spot, earn, launch, total, complete}`, USD. A part that failed is null, `total` is null and `complete` false. |
| `change24h` | `{usd, pct, complete}`: `usd = Σ value × c / (1 + c)` over priced holdings. |
| `parts` | `{spot, earn, launch}`, each `ok` or `failed`. |

---

## 10. `GET /v1/portfolio?period=day|week|month|all` (*added*)

```jsonc
{ "period": "week", "since": "…" /* null for all */, "asOf": "…", "pricing": { … },
  "totals": Stats, "sections": { "spot": Stats, "earn": Stats, "launch": Stats, "bridge": Stats },
  "activity": [ { "id", "section", "kind", "title", "subtitle", "at", "usd", "hash" } ],
  "coverage": { "from": "<first recorded action>", "note": "…" } }
// Stats = { volume, fees, pnl, claimedFees, trades, pnlComplete, networkFeesXlm, networkFeesUsd }
```

Everything is valued at **today's prices**, as Monad's Portfolio is. `networkFeesXlm` (stroops) is the network fees the
user paid in the section, never part of `fees`. `pnlComplete` is false when an outcome is missing.

| Section | Volume | Fees | P&L | Other |
|---|---|---|---|---|
| spot | DyorHQ swaps not touching a launch: amount in × p(sell), or out × p(buy) when sell is unpriced | 0 | Σ(out × p(buy) − in × p(sell)) | |
| launch | curve and pool trades by the user: quote amount × p(quote) | curve fees × p | received − spent + Σ Δtokens × p(token) | `claimedFees`: creator fees claimed |
| earn | deposits and withdrawals × p | 0 | (supplied now + withdrawn − deposited) × p | |
| bridge | completed transfers × p(USDC) | Circle's fee | 0 | `trades` = count |

A launch buy made through DyorHQ counts once, from the trade, and its transaction adds only its network fee.

---

## 11. Launches

**`LaunchRow`** (board, detail, My Launchpad). Today's fields: `token, creator, quote (C…), name, symbol, uri, supply,
quoteReserve, tokenReserve, realQuote, threshold` (base units), `progress` (fraction), `completed, graduated, pair,
lastPrice` (quote price), `volume` (all-time curve volume, base units), `trades, createdAt`. *Added:*

| Field | Notes |
|---|---|
| `quoteCode` | `XLM`, `USDC` |
| `image`, `description`, `links {website, x, telegram}` | From the coin's metadata; the image only from DyorHQ's storage. |
| `burned`, `circulating` | `circulating = supply − burned`. |
| `phase` | `curve \| completed \| graduated` |
| `priceQuote`, `priceUsd` | `quoteReserve / tokenReserve` on the curve; the pool's price after graduation. |
| `change24h`, `isNew` | In USD. |
| `marketCapQuote`, `marketCapUsd` | `priceQuote × circulating`. |
| `volume24hQuote`, `volume24hUsd` | |
| `holders`, `holdersComplete` | From indexed transfers, mints and burns, excluding the launchpad and the pair. `holdersComplete` is false when part of the coin's events couldn't be read: show "n+". |
| `feeBps`, `protocolShareBps`, `creatorFeeBps` | The launch's terms. |
| `poolFeeBps` | The Soroswap pool's fee after graduation; null before. |
| `lookAlike` | The ticker imitates another (never listed). |
| `graduatedAt`, `lastTradeAt` | |

**`GET /v1/launches?section=explore|graduated&sort=newest|market_cap|near_graduation&q=&limit=50&cursor=`** →
`{launches: [LaunchRow], nextCursor, counts: {explore, graduated}}` (`nextCursor` and `counts` *added*). Explore holds
every coin that hasn't graduated, completed curves included. `sort=new|hot|graduated` without `section` stays for older
clients and answers `{launches}`.

**`GET /v1/launches/:token?candles=1m|5m|1h|1d`** → `{launch, curve, trades, candles}`:

- `curve`: `{quoteReserve, tokenReserve, realQuote, threshold, creatorFees, completed, graduated, pair}`, read live;
  null when the RPC didn't answer.
- `trades[]`: `{trader, side, quoteAmount, tokenAmount, price, txHash, ts}`, newest 50, plus *added* `venue: "curve" |
  "soroswap"` (curve and pool trades merged).
- `candles[]`: `{t, o, h, l, c, v}`, prices in the quote asset, at most 300.
- *Added:* `stats {volume24hQuote, volume24hUsd, holders, holdersComplete, marketCapQuote, marketCapUsd, priceQuote,
  priceUsd, change24h}`, `creatorFees {unclaimed, claimed, quote, unclaimedUsd, claimedUsd}`, `you {balance,
  costBasisQuote, pnlQuote, isCreator}` (cost basis and P&L null for coins received by transfer, and in the public
  view), `economics {feeBps, protocolShareBps, creatorFeeBps, supply, phantom, threshold}` and `pricePoints [{t,
  price}]` (at most 300).

**`POST /v1/launches/:token/quote`** `{side: "buy" | "sell", amount}` → buy `{side, used, tokensOut, fees, snipeFee}`,
sell `{side, quoteOut, fees}`; *added* `baseFee`, `creatorFee` and `refund` (the part of a buy a full curve returns).
`fees` is every fee together.

**`POST /v1/launches/metadata`** *added* `{name, symbol, description?, imageUrl?, website?, x?, telegram?}` →
`{uri}`. `imageUrl` must start with `<media base>uploads/<user>/`, and what was uploaded there must fit its ticket (§12;
else 400 `bad_media`); `website` is https; `x` is `https://x.com/…` or
`https://twitter.com/…`; `telegram` is `https://t.me/…`; each link at most 200 characters, the description at most 500.
The name and description hold no control, format or invisible character (else 400 `bad_name` for the name, "Name: no
control or invisible characters.", and 400 `bad_arg` for the description): controls (tab included), bidirectional
embeddings, overrides and isolates, zero-width spaces, joiners and non-joiners, the soft hyphen, the byte-order mark,
tag characters, lone surrogates, line and paragraph separators; every default-ignorable code point (the Khmer inherent
vowels U+17B4 and U+17B5, the reserved U+2065 and U+FFF0–U+FFF8 among them) and the noncharacters (U+FFFF, U+FDD0 and
the others Unicode never assigns); the letters and marks that draw nothing (the Hangul fillers U+115F, U+1160, U+3164
and U+FFA0, the blank braille pattern U+2800, the combining grapheme joiner U+034F, the Khitan small script filler
U+16FE4), so a name of fillers alone, or a name padded with them, is refused; and a variation selector anywhere but
right after a character of the kind it chooses forms of: U+FE0E and U+FE0F after an emoji (after a digit, `#` or `*`
only as a keycap, with U+20E3 right after), U+E0100–U+E01EF after an ideograph, U+FE00–U+FE0D after a character outside
ASCII that is an ideograph, a mathematical symbol or a Myanmar, Phags-pa, Manichaean or Egyptian hieroglyph character,
and Mongolian's U+180B–U+180D and U+180F after a Mongolian character, never after a mark. So one at the start, after
whitespace, after another selector, after a Latin letter or any other ASCII character (`Cat` U+FE0F, U+FE00 after every
letter of a name, `Coin1` U+FE0F with no keycap, `USD|` U+FE01 `Coin`) is refused. Which pairs Unicode registers isn't
checked: an ideograph, a math symbol outside ASCII or a letter of those scripts may carry one selector of its range
after each such character, and any emoji either style selector. Any other code point the server's Unicode doesn't assign
passes, so an emoji newer than it (one the phone's keyboard already offers) isn't refused. Kept as part of what they
belong to: a zero-width joiner inside an emoji sequence (a black cat, a technologist with a skin tone, the rainbow
flag), and a selector right after a character it has forms of (a red heart in its picture style, U+2764 U+FE0F; a
keycap, `1` U+FE0F U+20E3; an ideograph in a registered form, U+845B U+E0100). The description keeps its line breaks,
stored as `\n` whether sent as `\n`, `\r\n` or `\r`. The name is composed (Unicode NFC: an `e` and a combining accent
become one `é`) before its 32 UTF-8 bytes are counted, and is stored and compared composed.

**`POST /v1/launches/build`** `{action: create | buy | sell | graduate | claim, token?, quote?, name?, symbol?, uri?,
creatorFeeBps?, amount?, minOut?}` → `PlanView`. Create: `uri` empty or one this user's metadata call returned, ticker
of 2 to 10 ASCII letters or digits as sent (else 422 `bad_symbol`, before any other check: Soroswap reads a token's
symbol as UTF-8), upper-cased; name at most 32 UTF-8 bytes once composed, with no control, format or invisible
character (400 `bad_name`, the metadata call's rule), a reserved-looking ticker 400 `look_alike_symbol`, creator
fee 0–1000 bps. Buy and sell take `minOut` (the app's fixed 1%).

**`GET /v1/economics`** *added* → `{launchpad}`, read live from the contract (cached 5 minutes); null when not
deployed. The admin is never exposed.

```jsonc
{ "launchpad": { "contract", "launchesEnabled", "supply", "feeBps", "protocolShareBps", "maxCreatorFeeBps",
                 "snipeSchedule": [9800, 2500, 300, 30],   // early-buy tax bps by ledger offset from the launch
                 "quotes": [ { "asset": "XLM", "contract", "phantom", "threshold", "enabled" } ] } }
```

**`GET /v1/launchpad/me`** *added* → My Launchpad:

```jsonc
{ "held": [ { "token", "balance", "valueUsd", "costBasisQuote", "pnlQuote", "pnlUsd", "onCurve", "launch": LaunchRow } ],
  "created": [ { "launch": LaunchRow, "creatorFees": { "unclaimed", "claimed", "quote", "unclaimedUsd", "claimedUsd" } } ],
  "fees": { "byQuote": [ { "quote": "XLM", "received", "claimable", "receivedUsd", "claimableUsd" } ] },
  "activity": [ ActivityItem ] }        // the launch kinds
```

`unclaimed` is the curve's `creator_fees`, read live and cached 30 s. A quote asset's `received` counts the creator fees
claimed on the launches created and the fees launchpad-v2 owed the user from before a recipient change and paid it.

---

## 12. Media

Uploads carry a launch's picture and a profile photo (§18) alike: the same tickets, limits and checks.

**`POST /v1/media/upload-url`** `{contentType, bytes}` → `{uploadUrl, publicUrl, path}`: a one-time signed URL; PUT the
file there, with `content-type` the ticket's type. `uploads/<user>/<uuid>.<ext>`, write-once. Images are jpeg, png, webp
or gif, at most `limits.uploadBytes` (25 MB); another type is 400 `bad_type`. While Moments are off, tickets are issued
for images only: mp4 and quicktime are 400 `bad_media`. Three limits are checked before the URL is issued. Past any of
them the answer is 429 `upload_budget` with `detail: {reason}`, and no ticket is recorded:
- `open`: at most 10 of the user's uploads open at once. An upload is open while its ticket hasn't settled (verified,
  rejected, or nothing stored by the time its URL expired) and was issued less than 2 hours and 5 minutes ago, so its
  URL may still store a file. A slot comes back once one settles or that time has passed: at once when a launch's
  metadata uses the upload, within about 20 minutes (the indexer's check) when it was stored but not used, and only
  after those 2 hours and 5 minutes when nothing was stored. Message: uploads already started need a few minutes to
  clear, or their links must expire, before another can start.
- `address`: 50 uploads and 200 MB per user and UTC day. Every upload of the day counts, whatever became of it, at the
  bytes it declared, or, once checked, the bytes stored when those are more.
- `bucket`: 1000 uploads and 2 GiB per UTC day over every user together (`LITE_MEDIA_UPLOADS_PER_DAY`,
  `LITE_MEDIA_BYTES_PER_DAY`). Each upload counts what it holds or may still hold: one with nothing stored by the time
  its URL expired counts nothing (neither an upload nor bytes); a verified one counts the bytes stored; one not yet
  settled, or rejected, counts the bytes it declared or stored, whichever is more.

The phone shows its own text for `upload_budget`, whatever the reason. When Storage doesn't sign the URL within 5 s, or
answers without one: 502 `storage_error`, and the ticket isn't kept.

**Each upload is checked against its ticket** after it lands: when it is first used (`imageUrl` in
`POST /v1/launches/metadata`), and by the indexer every 10 minutes once the ticket is 10 minutes old. The stored file
must have the ticket's content type, more than 0 and at most the ticket's `bytes`, and first bytes of that kind of
image (a JPEG, PNG, GIF or WebP signature: never SVG, HTML, XML or JSON). A file that doesn't is deleted and never
used: metadata naming it is 400 `bad_media` ("That picture didn't upload as a picture. Choose it again."), and a
launch already showing it loses its image. An older app's launch whose URI is such a picture, or an upload with
nothing stored by the time its URL expired, is no longer listed. Metadata naming an upload with no ticket, or with
nothing stored yet, is 400 `bad_media` too. When Storage can't answer the check: 502 `storage_error`, and nothing is
written. A deleted file can stay in the CDN's cache for a few minutes.

A launch whose URI is its creator's own upload itself (an older app's launch, or one made on the contract directly)
shows that picture (`image` on the board and in search) only once the upload is verified against its ticket. While
nothing is stored there yet, or Storage can't answer, the launch is listed with no image, so a file uploaded later is
never on the board before it is checked. The check that verifies the upload sets it as the launch's image at once, on
every network: the media job's, within about 20 minutes of the upload, or sooner the indexer's own check, each minute
where it watches a v1 launchpad. A launch recorded after that check, while the picture's check couldn't be read (Storage
or its ticket down), gets it from the media job's next run (every 10 minutes, on every network, up to 100 launches a
run). A rejected upload never becomes an image, and its launch is no longer listed. While Storage can't answer, a launch
already showing its verified picture keeps it, a launch's event read again included. A launch on metadata
(`POST /v1/launches/metadata`) shows the image as written: it was verified before the metadata was. A picture its
owner gave up as their profile photo (§18) has its upload marked rejected before it is removed, so metadata naming it
is 400 `bad_media` from then on, a metadata write that checked it just before included (its row is recorded under the
upload's lock, its ticket read again), and a launch made on the contract directly with it as its URI is not listed and
shows no image, one the indexer checked just before included (its row is written under the same lock, the ticket read
again).

An upload with no ticket is the exception: one from before tickets were recorded, or one whose ticket the hourly
housekeeping deleted a week after it settled (below), is shown without a check. A launch made on the contract directly
with such a URI under its creator's own folder is listed with it as its image at once, whatever was, or wasn't, stored
there: a rejected or never-stored upload whose ticket is gone included, whose image link then leads nowhere.

A ticket issued more than a week ago is deleted once its check is final (verified, nothing stored by the time its URL
expired, or rejected with its file deleted after that). The upload then counts as one with no ticket: metadata naming
it is 400 `bad_media` ("Upload the image through DyorHQ first."), so upload the picture again.

**Local media stand-in** *added* (WP-16). The local stack has no Supabase Storage, so the API stores media itself. It
answers only on testnet with `LITE_LOCAL_STORAGE_DIR` set (it and `LITE_PUBLIC_BASE` are refused on mainnet);
anywhere else both routes answer 404 `not_found`. `POST /v1/media/upload-url` then hands out these URLs, built from `LITE_PUBLIC_BASE`:
`uploadUrl` on the first route, `publicUrl` on the second, which is the Debug build's pinned media base
(`http://127.0.0.1:8000/lite/v1/local-media/lite-media/` on the default ports). The launch metadata call stores its
JSON the same way.

- **`PUT /v1/local-media/upload/:token`**, no session token. The body is the file's bytes, `content-type` the ticket's
  type. `:token` is the object's path and expiry, signed with HMAC-SHA256 under `LITE_JWT_SECRET`, valid 10 minutes →
  204, no body. Write-once: a path takes one upload (409 `already_uploaded`). A token that is wrong or expired: 401
  `unauthorized`; a content type that isn't the path's: 400 `bad_type`; more bytes than the type allows: 400
  `too_large`.
- **`GET /v1/local-media/lite-media/<path>`**, public. `<path>` is `<folder>/<owner>/<file>`: `uploads/G…/<uuid>.<ext>`,
  or `launches/G…/<uuid>.json` for metadata → the stored bytes, with the content type they were stored with and
  `x-content-type-options: nosniff`. Nothing stored there, or a path that would leave the storage directory: 404 `not_found`.
- The stand-in's uploads are checked against their tickets as Storage's are, first bytes included, and a mismatch is
  deleted.

---

## 13. Earn (Blend)

**`GET /v1/earn/markets`** → `{markets: [EarnMarket], note}`. `EarnMarket`: `{pool, poolName, asset, code, decimals,
supplyApy, borrowApy, utilization` (fractions), `totalSupplied` (human units, a number), `note}`, plus *added*
`totalSuppliedUsd`, `freeLiquidityUsd` (supplied − borrowed), `priceUsd` and `poolStatus` (`active | on_ice | frozen`:
Blend status 0–1 active, 2–3 on ice, 4–5 and setup frozen). `note` is set on testnet.

**`GET /v1/earn/positions`** → `{positions: [EarnPosition]}`. Today: `{pool, asset, code, supplied, bTokens}`; the
parity rows are §9's `earn` rows (`bTokens` dropped).

**`GET /v1/earn/history?pool=&asset=&range=week|month`** *added* → `{points: [{t, supplyApy, utilization}]}`, from
snapshots every 10 minutes.

**`POST /v1/earn/build`** `{action: "deposit" | "withdraw", pool, asset, amount}` → `PlanView` (a `trust` step first
when the asset isn't enabled).

---

## 14. Activity

**`GET /v1/activity?section=&kind=&period=&market=&limit=&cursor=&onchain=`** → `{items: [ActivityItem], next, onchain?}`,
newest first. Every filter is *added* and optional; `market` is a market row id or an Earn market as `<pool>:<asset>`;
`kind` is one kind or several separated by commas (`deposit,faucet`).

- **Pages** (WP-43): `next` is the next page's `?cursor=`, null after the last page. Each page starts where the one
  before stopped, so an item lists once; a malformed cursor is 400 `bad_arg`. With `onchain=1` a page can hold fewer
  items than `limit`, or none, and still have a `next`: the ledger's records it read were DyorHQ's own or none of the
  filter's. A client reads on while a page lists nothing.
- **`onchain=1`** (Recent Activity, WP-43): the account's payments on the ledger that DyorHQ didn't make are merged in
  time order, read from Horizon's `/accounts/{G}/payments` (a payment or path payment, an account created or merged
  into it, a Soroban call that moved a classic asset's contract): items of `type: "chain"`, kind `deposit` (in from
  another account, section `account`), `payment` (out, section `spot`) or `swap` (both, section `spot`). A transaction
  DyorHQ logged for the account (by its hash, or a fee bump's inner hash) or a bridge transfer's Stellar side is listed
  as DyorHQ's item only. A cash transfer (`type: "cash"`) names no Stellar transaction, so once a listing has listed the
  ledger's payments (the `next` cursor says so), a transfer that paid on Stellar (a deposit `completed` or
  `pending_stellar`, a withdrawal past `pending_user_transfer_start`) is the ledger's item to or from the anchor and its
  own row is left out, for the rest of the listing; one that moved nothing on Stellar keeps its row. `onchain: "failed"`
  when Horizon didn't answer: the rest of the listing is DyorHQ's alone, its cash transfers by that same rule (all of
  them when the listing never listed the ledger's payments). Portfolio's read never includes the ledger's payments.

| Field | Notes |
|---|---|
| `type` | `tx \| bridge \| cash \| chain`. `cash`: only transfers from before cash was removed until mainnet, titled "Transaction". `chain`: a payment on the ledger DyorHQ didn't make (`onchain=1`); its `id` is Horizon's operation id, `display` is `{asset, amount, from}` (deposit), `{asset, amount, to}` (payment) or `{sell, buy, amountIn}` with `result.amountOut` (swap). |
| `id`, `kind`, `status`, `at` | `kind`: an intent kind (§6), a bridge direction, or `deposit`/`withdraw`. |
| `summary` | The server's English words. |
| `amount` | Bridge: base units of the sending side's USDC; cash: the amount as its provider wrote it. |
| `display` | A transaction's intent display, or a cash transfer's `{asset}`. |
| `section` *added* | `spot \| earn \| launch \| bridge \| cash \| account`. A row an earlier API logged in a section that is gone lists as `account`, with the kind and summary it was logged with. |
| `hash`, `feeCharged`, `feePayer`, `result {amountOut}` *added* | |
| `ref` *added* | `{token}` or `{market}`: what the row opens. |
| `symbol`, `name` *added* | The asset, resolved (never "TOKEN"). |
| `title`, `subtitle`, `usd` *added* | English; the phone words known kinds itself. |

---

## 15. Bridge

> **Removed from the Stellar app for now** (testnet): commit 4df139ef ("Bridge: remove the Stellar USDC bridge") removed its server routes, indexer job, phone code and signing rules, so the bridge's code is in that commit's parent (4df139ef^). For mainnet it comes back by hand, never by reverting 4df139ef. Only the files that commit deleted, which held the bridge alone, come back whole from 4df139ef^: `_shared/bridge.ts`, `lite/routes/bridge.ts`, `lite-indexer/jobs/bridges.ts`, the bridge's unit tests, e2e phase and fixtures, and the phone's `Cash/Bridge.swift` and bridge fixtures. Its hunks in shared files (`verify.ts`, `TxVerifier.swift`, `networks.ts`, `plans.ts`, `contract.ts`, `PlanRunner.swift`, `measure-fees.ts` and the others it edited) are re-applied by hand onto the current code: a shared file is never checked out whole from the parent, since those files have changed since and the parent's copy would undo every verifier rule added after it. A restored allowance is a top-level call rule for the pinned messenger only and never rejoins the token spends a nested authorization may hold, so an approve nested in an authorization stays refused. The same commit also regenerated an unrelated fixture (`backend/tests/fixtures/routes/launches.json`) and dropped a plan-runner test (`testTheAccountsOwnEntryGivesItsSpendableXLM`) that a later commit restored. The `lite.bridge_transfers` table and its migration stay, and past transfers still show in Activity as plain history. What follows describes it as it was.

**`POST /v1/bridge/quote`** `{direction: "monad_to_stellar" | "stellar_to_monad", amount}` (the sending side's base
units) → `{route, direction, amountIn, amountOut, fee, etaSeconds, note}`, plus *added* `feeSource: "circle-iris"`
(the fee from Circle's Iris fee API, cached 10 minutes) and `etaBasis`. `etaSeconds` is the median of the last 20
completed transfers that way, or null with fewer than 3; `etaBasis` is how many the median is over. Mainnet's 1Click
quotes also carry `depositAddress` and `depositMemo`.

**`POST /v1/bridge/start`** `{direction, amount, monadAddress}` → `{transfer: {id, status, direction}, plan?, evmSteps?}`:

- Monad → Stellar: `evmSteps` for the Monad wallet (`{kind: "evm", chainId, label, to, data, value}`: approve, then
  `depositForBurnWithHook`). USDC must be enabled on Stellar (409 `needs_usdc`). At least 1 USDC, and at most 10
  relayed transfers a day (429 `bridge_relay_limit`).
- Stellar → Monad: a plan (approve, then `deposit_for_burn`), whose burn intent carries `to` = the Monad address.
- Mainnet: 501 `mainnet_route` until the mainnet program.

**`POST /v1/bridge/:id/source`** `{txHash}` → `{id, status: "attesting"}`. **`POST /v1/bridge/:id/claimed`** `{txHash}` →
`{id, status: "completed"}`.

**`GET /v1/bridge/:id`** → `{id, direction, route, amount, recipient, status, sourceTx, destTx, error, claim?}`. `claim`
is the Monad step that completes a Stellar → Monad transfer once it is attested.

Adding cash and cashing out are removed until mainnet (DESIGN-stellar-parity §1.1, decision 7): there are no cash
routes.

---

## 16. Errors

The codes the phone words, and the HTTP status each comes with. Copy is in the Stellar string tables (5 languages).

| Status, code | When | App copy |
|---|---|---|
| 409 `not_enough_xlm_for_fee` | the fees are above spendable XLM (`detail: {need, spendable}`, and `action`, the plan's kind); also `tx_insufficient_balance` / `tx_insufficient_fee` at submit | Not enough XLM for the network fee. Swap some of what you hold for XLM first. (For a swap, `action` "swap": Not enough XLM for this swap's network fee. Add XLM to your account first.) |
| 409 `not_enough_xlm_for_reserve` | a new trustline's 0.5 XLM doesn't fit; `op_low_reserve`, `CHANGE_TRUST_LOW_RESERVE` | Not enough XLM for Stellar's minimum balance. |
| 409 `not_enough_xlm` | amount + fee + reserve > spendable; `op_underfunded` (native) | Not enough XLM. %@ XLM stays in your account. |
| 422 `fee_too_high` | a fee above its fee class's ceiling, or above the ceiling the plan advertised for the step, because of the bid; or a bid above `maxInclusionPerOp` (`detail: {fee, max}`), before anything is stored or signed | Not signed: the network fee is unusually high right now (%@ XLM). Nothing was sent. Try again in a minute. |
| 422 `fee_above_ceiling` | the step's own resource fee above its fee class's ceiling (`detail: {fee, max}`): its size, not the network's rate, so trying again won't help | Not signed: this transaction needs a larger network fee than the app allows for it. Nothing was sent. |
| 422 `fee_above_advertised` | a later step's own resource fee above the ceiling its plan advertised, within its class's (`detail: {fee, max}`): the call costs more now than when the plan was made, which can pass | Not signed: this step's network fee is higher than the one you confirmed. Nothing was sent. Try again shortly. |
| 429 `sponsor_limit` | a daily, IP or attempt cap on DyorHQ's setup | DyorHQ's free setup is busy today. Try again tomorrow. |
| 409 `already_set_up` | the account's setup already used | Your account is already set up. |
| 409 `starter_used` | the account's starter swap already reserved, sent or paid (when a send races its build; the build itself makes the swap the user's); `detail.canPay` whether the account could pay the swap's fee itself | DyorHQ already paid for your first swap into XLM. Nothing was sent. Try again to pay its network fee yourself. (With `canPay` false: …Add XLM to your account to swap.) |
| 429 `starter_unavailable` | a limit refuses the starter swap between its build and its send, or the sponsor can't fund its fee-bump; `detail.canPay` as above. The build asks every limit the send will, the request's IP's included | DyorHQ's free first swap into XLM isn't available right now. Nothing was sent. Try again to pay its network fee yourself. (With `canPay` false: …Add XLM to your account to swap.) |
| 400 `unsupported_asset` | not a registry id, a launch, a valid `CODE:ISSUER` or a C… token | DyorHQ doesn't support that token on Stellar. |
| 422 `bad_symbol` | create with a ticker that isn't 2 to 10 ASCII letters or digits | Use 2 to 10 letters or digits for the symbol. |
| 400 `look_alike_symbol` | create with a reserved-looking ticker | That ticker looks like another token's. Choose another. |
| 429 `faucet_used` | a second claim of Friendbot's test XLM | You already claimed your test XLM. |
| 400 `muxed_unsupported` | an M… recipient | Muxed (M…) addresses aren't supported. Use the G… address and the memo you were given. |
| 409 `recipient_missing` | a non-XLM send to a missing account | This account doesn't exist yet, so it can't receive %@. |
| 409 `recipient_no_trust` | the recipient hasn't enabled the asset | This account hasn't enabled %@, so it can't receive it. |
| 409 `not_enough_balance` | a dispersal's total above the balance of its asset (`detail: {need, balance, assetCode}`) | Not enough %@ for this list. |
| 409 `recipient_no_contract` | a dispersal to a C… address with no contract (`detail.recipients`) | the server's message (the phone blocks it before Review) |
| 400 `recipient_lost` | a dispersal to the token's own contract or to Disperse itself (`detail.recipients`) | the server's message (the phone blocks it before Review) |
| 422 `too_few_payouts` | fewer than `limits.disperseMin` payouts (`detail.min`) | the server's message (the phone keeps Review off until the list has 2) |
| 400 `too_many_payouts` | more than `limits.disperseMax` payouts (`detail.max`) | At most %@ recipients at a time. |
| 422 `simulation_failed` + `detail.contractCode` | a contract refused: `launch.slippage`, `launch.closed`, `launch.disabled`, `launch.nothing_to_claim`, `trust.missing` | The price moved past your 1% limit. Nothing was sent. Review again for a new price. / This curve isn't taking trades now. / New launches are paused. / Nothing to claim yet. / Enable %@ first. |
| 429 `upload_budget` | the user's open uploads, their daily upload budget, or the one over every user (`detail.reason`: `open`, `address` or `bucket`; §12) | You've uploaded a lot today. Try again tomorrow. |
| 429 `bridge_relay_limit` | the daily relayed-bridge cap | You've bridged in many times today. Try again tomorrow. |
| 422 `tx_rejected` | any other send error (`detail.code` is Stellar's result code) | the server's message, verbatim |
| 401 `unauthorized` | a Bearer token that is invalid or expired, or whose session was signed out or ended (§2) | none: the phone renews and retries once (§2) |
| 401 `refresh_invalid` / `refresh_reused` | a refresh token that is unknown, expired or revoked, or whose session was ended / already used (its family is revoked) | none: a silent sign-in (seed accounts) or the public view (passkey accounts) |
| 400 `address_required` | a viewer route about an account, with neither a token nor `?address=` | none (a phone bug) |
| 400 `bad_handle` | a profile handle its own checks refuse (`detail.reason`: `format`, `reserved` or `blocked`; §18) | the reason in plain words |
| 409 `handle_taken` | a profile handle another account holds or reads like (`detail.reason` `taken`), or one held for the account that gave it up (`held`; §18) | the reason in plain words |
| 429 `handle_cooldown` | a handle change (a clear, or a new handle after a clear or a deletion, included) within a day of the last (`detail.retryAt`, ISO; §18) | You can change your handle again on %@. |
| 400 `bad_image` | a profile photo that isn't the user's own JPEG, PNG or WebP upload (`detail.state` `format`), or whose check didn't answer ok (`pending`, `missing`, `rejected`, `legacy`; §18) | the state in plain words; the phone tries `pending` once more |

Every %@ is in the error's `detail`, so a refusal can be worded from the error alone:

| Code | `detail` |
|---|---|
| `not_enough_xlm` | `minBalance`: what stays in the account (stroops); also `need`, `spendable` |
| `not_enough_xlm_for_fee`, `not_enough_xlm_for_reserve` | `need`, `spendable` (stroops); `action`: the plan's kind, when a plan was refused for its fee |
| `starter_used`, `starter_unavailable` | `limit`, `kind`; `canPay`: whether the account's XLM covers the swap's fee itself |
| `fee_too_high`, `fee_above_ceiling`, `fee_above_advertised` | `fee`: the built fee (stroops); also `max` |
| `bad_handle`, `handle_taken` | `reason` |
| `handle_cooldown` | `retryAt`: when the handle may change again (ISO 8601, UTC) |
| `bad_image` | `state` |
| `recipient_missing`, `recipient_no_trust`, `trust.missing` | `assetCode`; also `asset` (its id) |

The phone reads them from the error: `LiteAPIError.server(status:code:message:detail:)` carries `detail` as text
(strings as sent, numbers and booleans written out, nested values left out), so `LiteErrorText.describe(_:)` can fill
a copy's %@ from the error alone.

Other codes, shown as the server's message: 400 `bad_json`, `too_large`, `bad_arg`, `bad_amount`, `bad_address`,
`bad_asset`, `bad_memo`, `too_small`, `bad_xdr`, `unsigned`, `empty_plan`, `same_asset`, `bad_slippage`, `bad_pool`,
`bad_action`, `bad_request_type`, `bad_side`, `bad_quote`, `bad_name`, `bad_symbol`, `bad_fee`, `bad_uri`,
`bad_media`, `bad_type`, `bad_direction`, `bad_hash`,
`bad_spender`, `testnet_only`, `no_friendbot`; 403 `not_invited`, `bad_invite`,
`access_revoked`; 404 `not_found`, `no_route`; 409 `account_inactive`, `needs_usdc`, `needs_restore`, `not_ready`,
`not_built`, `already_sent`, `stale_step`, `recipient_inactive`, `recipient_cannot_receive`, `already_uploaded`; 410
`plan_expired`, `quote_expired`; 429 `rate_limited`; 500 `self_check_failed`,
`internal`; 501 `mainnet_route`; 502 `friendbot_failed`, `rpc_unavailable` (also: no fee bid ever read), `storage_error`, `bridge_quote_failed`;
503 `not_deployed`, `network_busy`, `storage_unavailable`; 504 `friendbot_slow`. There is no daily fee budget: users
pay their own network fees (docs/DESIGN-stellar-native.md §2.4).

---

## 17. Fixtures

`backend/tests/fixtures/api/<name>.json` holds one example of each answer: `<name>.json` in the parity form and
`<name>.legacy.json` for today's form where it differs (`auth-verify.legacy` is a sign-in answer without a refresh
token). `<name>.public.json` is a viewer route's public view (§2); `account.missing`, `holdings.partial` and the
`error*` bodies are further cases. They are written for testnet with synthetic addresses.

- **`backend/tests/fixtures/fixtures.test.ts`** type-checks each fixture exactly as its `contract.ts` type: it writes
  every fixture into one module as a literal and runs `deno run --check` on it, so a field `contract.ts` lacks, a
  missing required field or a value outside a literal union fails and names the fixture. (Importing the JSON instead
  would let unknown fields and wrong union values through.) It also fails when a fixture isn't listed:
  `deno test --allow-read --allow-run --config backend/supabase/functions/deno.json backend/tests/fixtures/`.
- **`backend/tests/fixtures/sync.sh`** copies them to `ios/Packages/StellarKit/Tests/LiteClientTests/Fixtures/`
  (`--check` only compares). Both copies are committed.
- **`LiteClientTests`** decode every fixture with the model the client uses (`testDecodesApiFixtures`), and fail when
  a model drops a field the fixture carries (each model is encoded back and compared), so a misspelt optional can't
  read as nil. `LiteAPIRouteTests` serve them from a stub server to check each `LiteAPI` method's route, its token
  (none on the public routes but the four still guarded; `?address=` on the viewer routes without one, and no request
  about an account without a viewer) and its error codes and details. `LiteSessionAPITests` check the sign-in (a
  challenge of any other shape is never signed, a signature that isn't SEP-53 is never sent), the refresh (one request
  for refreshes of one token at once, never a rotated token again) and the renewal (one for concurrent 401s, then one
  retry, then the public view or `notSignedIn`). `SavedSessionTests` check the Keychain item's format.
- **Backend packages** add `<area>_fixtures.test.ts`, which produce their answers from seeded data and compare them
  with these files. A deliberate change to an answer changes its fixture, the Swift model and `contract.ts` together:
  a fixture field missing from `contract.ts` fails `fixtures.test.ts`, one the Swift model drops fails
  `LiteClientTests`, and a phone copy left behind fails `sync.sh --check`.

---

## 18. Profiles

*Added.* An account's public profile is a unique **@handle** and a **photo**, shown in place of its short G… address
wherever the app shows the account: its own Profile, Home and side menu, and beside its launches, trades and holdings
for everyone. There is no display name or bio. An account without a profile, or one the caller doesn't get (hidden or
blocked, below), shows its short address. Until these routes are deployed the server answers them 404 `no_route`, and
the phone shows short addresses and keeps the editor's Save off. Types: `contract.ts` (`OwnProfile`, `ProfileUpdate`,
`PublicProfiles`, `HandleAvailability`, `ReportRequest`, `BlockRequest`, `Blocks`); no fixtures yet.

**`GET /v1/profile`** (session) → `{address, handle, avatarUrl, hidden, handleChangeableAt}`: the session's own
profile. `handle` and `avatarUrl` are null when not set (an account that never saved one answers all nulls and
`hidden: false`); `hidden` is true when DyorHQ hid it (it still shows to its owner); `handleChangeableAt` is when the
handle may next be set, changed or cleared (ISO 8601), or null when it may be now (always so for an account that never
had a handle). `no-store`.

**`POST /v1/profile`** (session) `{handle?, avatarUrl?}` → the same shape, as written. A field left out stays as it
is; `null` clears it; other fields are ignored. A body that changes nothing writes nothing.

- **The handle.** Trimmed, composed (Unicode NFC) and lowercased, then 3 to 20 of `a-z`, `0-9` and `_` with at least
  one letter or digit; a control, format or other invisible character anywhere refuses it. Anything else: 400
  `bad_handle`, `detail.reason` `format`. Handles are unique by how they read, their *fold*: the handle in upper case
  with its underscores removed, 0 read as O, 1 and L as I, 5 as S and 8 as B, so `alice1`, `a_l_i_c_e_1` and `AL1CE1`
  are one handle. Refused as `reserved` (400 `bad_handle`): a fold equal to the fold of dyorhq, dyor, admin,
  administrator, support, stellar, official, moderator, mod, help, team, staff, security, system, root, api, null,
  undefined or everyone, of a compound that reads as the platform's or the network's own account or notice
  (stellarhq, stellarorg, stellarfoundation, stellarteam, stellardev, stellarmod, stellarstaff, stellarhelp,
  stellarsecurity, stellarnetwork, sdf, sdfteam, teamdyor, securityteam, securityalert, securitynotice, helpdesk,
  helpcenter, helpteam, modteam, staffteam, staffhelp, systemnotice, systemalert, noreply, donotreply), or of offical,
  oficial or suport (official and support misspelt, or in Spanish and Portuguese); or containing that of dyorhq, dyor,
  admin, official, support or moderator, or of moderador (moderator in Spanish and Portuguese). So `dy0rhq`,
  `the_admin`, `dyorhq_support`, `stellar_hq`, `offical`, `oficial` and `stellar_moderador` are reserved. The
  compounds, offical, oficial and suport are matched whole, never as parts: `stellarfan`, `stellar_jo`, `koffi_caleb`,
  `kofi_claire` and `katsu_port` are ordinary handles. Refused as `blocked` (400 `bad_handle`): a fold containing a
  word of a short list of slurs and profanity. These two checks also read the handle with the other digits people
  write for letters (2 as Z, 3 as E, 4 as A, 6 and 9 as G, 7 as T), save a year from 1900 to 2099 the handle ends with
  (exactly four digits once its underscores are removed, as in `kevin_1994`): the handle is read once with the year's
  four digits kept as digits, and once with its first digit read as a letter and the other three kept, and is refused
  when either reading is (so `officia1999` and `officia1_999`, official with its l written as the 1 of the year, are
  reserved, while `kevin_1994` passes). They match each name and word against a reading letter by letter, where a
  name's m is also found as `rn` or `nn`, its w as `vv`, its d as `cl` (`c1` and `ci` too, since the fold reads L and
  1 as I) and its q as `g` (or 9). A name or word of five letters or more also takes its own rn and vv as the m and w
  they are drawn like. A reserved name of five letters or more, matched whole, and a reserved part of six or more
  (dyorhq, official, support, moderator, moderador) also take a run of each of their letters; a blocked word, the
  parts admin and dyor, and a shorter name count their letters exactly, since a short word found through a run sits
  inside ordinary names and words run together (`techlink`, `phil_tiller`, `brad_milner`). A pair is read as one
  letter only where the name has that letter, so it never eats a letter of the name beside it, and a name that holds
  such a pair as letters of its own (official's ci, stellarnetwork's rn) is found as written too. So `4dmin`,
  `mod3rator`, `st3llar`, `clyorhq`, `rnoclerator`, `clyor_news`, `stellarnetvvork`, `adnnin`, `stellarh9`,
  `stellametwork`, `stelllarhq`, `offiicial`, `suppport` and `moderattor` are reserved too, while `clara`, `cyclist`,
  `social`, `modern`, `corn`, `dinner`, `gold`, `holy_order`, `kofi_daily` and `allen_1994` stay ordinary handles. Known
  to pass, and left to reports and moderation: a blocked word, dyor, or admin inside a longer handle, with a letter
  doubled (`dyoor`, `the_admiin`); a name with a letter dropped or changed (`stelarhq`, `stellerhq`); d written `ol`
  (`olyorhq`); official, support and moderator misspelt or in other languages, but for moderador anywhere and offical,
  oficial and suport whole (`the_offical` and `suporte` pass); a reserved name, matched whole, followed by a year or
  other digits (`oficial_1999`); and a word whose last two letters or more are written as the digits of a year the
  handle ends with. The fold itself, which makes a handle unique, reads none of this (`b4` and `ba` are two handles).
  Refused as `taken` (409 `handle_taken`): another account's handle has the same fold. Refused as `held` (409
  `handle_taken`): the fold is held for another account (below). Setting the same handle again changes nothing.
- **Changes.** An account's handle changes at most once a day: within 24 hours of the last time it was set, changed,
  cleared or deleted with the profile, another change (a clear, or setting a handle where there is none, included) is
  429 `handle_cooldown` with `detail.retryAt`, and the whole request writes nothing. The first handle an account ever
  sets is never held back. A handle given up (changed, cleared, or deleted with the profile) is **held 14 days** for the
  account that gave it up: nobody else may take it meanwhile (409 `handle_taken`, `held`), and that account may take
  it back (a change like any other). An account holds **one handle at most**, the last it gave up: a new hold ends its
  others, so the handle it gave up before is free to anyone from then.
- **The photo.** `avatarUrl` is the `publicUrl` of one of the user's own uploads (`POST /v1/media/upload-url`, §12):
  `uploads/<own address>/<uuid>.jpg`, `.png` or `.webp` on DyorHQ's storage, no GIF. Anything else, another account's
  upload included: 400 `bad_image`, `detail.state` `format`. The upload is then checked against its ticket (§12) and
  stored only when the check answers ok: otherwise 400 `bad_image` with `detail.state` `pending` (nothing stored there
  yet: the phone tries once more a moment later), `missing` (nothing stored before its link expired), `rejected` (not
  a picture of its declared type, or a photo given up before, below; deleted) or `legacy` (no ticket: an upload over
  a week old, a photo given up included; upload it again). When Storage can't answer the check: 502 `storage_error`.
  The photo the profile already shows, sent again, is not checked again (its ticket may be gone a week after it
  settled), unless another request of the account's replaced it before this one is written: it is then checked as a
  new photo. A photo replaced, cleared, or deleted with the profile is **given up for good**: its upload is marked
  rejected, then removed from Storage after the write, unless one of the user's launches shows or names it. Sent
  again, as the photo or as a launch's picture (`POST /v1/launches/metadata`), it is refused (400 `bad_image`; for a
  launch, 400 `bad_media`), whatever is stored at its path later: its upload link can outlive the removal, and the
  media job (§12) removes anything stored there again once that link has expired. `detail.state` is `rejected` while
  its upload ticket is kept, and `legacy` once it is gone: housekeeping deletes a settled ticket over a week old, so a
  photo uploaded more than a week before it was given up has no ticket left to mark and is refused as `legacy` at
  once, and one given up sooner turns from `rejected` to `legacy` about a week after its upload. To use the same
  picture again, upload it again. If Storage refuses the removal, the request still succeeds and the media job
  removes it. A removed photo can stay in the CDN's cache for a few minutes.

**`DELETE /v1/profile`** (session) → 204, no body, whether or not there was a profile: the profile, the reports the
account made and the accounts it blocked, in one transaction; then its photo, from Storage. Its handle, if it had one,
is held 14 days for the account as a clear holds it, so nobody can take it the moment it is deleted, and the account
can set a new one 24 hours after the deletion at the earliest; that hold is then its only one (a handle held for it
before is freed), and its expired holds are deleted. Its photo is given up for good, as a replaced one is. A profile
DyorHQ hid keeps its row, emptied of its handle and photo, so it is still hidden if the account saves a profile again.
Reports others made about the account, and others' blocks of it, stay. The phone calls it when the account is deleted.

**`GET /v1/profiles?addresses=G…,G…`** (viewer) → `{profiles: [{address, handle, avatarUrl}]}`: the public profiles of
1 to 50 distinct accounts (comma-separated, repeats allowed; an empty entry, an invalid G… or more than 50 distinct:
400 `bad_arg`), in the order named. An account with no profile, or one that shows nothing (no handle and no photo), is
left out, and so is a hidden profile, but for the caller's own. With a token, the accounts the caller blocked are left
out too, and the answer is `no-store`; without one it is `public, max-age=15`. A token that is invalid or expired gets
401, as on every viewer route.

**`GET /v1/handle/:handle/available`** (public) → `{available: true}`, or `{available: false, reason}` with `reason`
`format`, `reserved`, `blocked`, `taken` or `held`, as `POST /v1/profile` would refuse it now. A request that carries a
token which verifies is answered for that account: its own handle, and handles held for it, are available to it.
`no-store`. The editor asks it as the user types, debounced.

**`POST /v1/reports`** (session) `{address, reason, note?}` → 204, no body: a report of the account's profile, for
DyorHQ to review. `address` a G… other than the caller's own; `reason` one of `spam`, `impersonation`, `offensive`,
`other`; `note` optional, at most 200 characters once trimmed (line breaks allowed, no other control or invisible
character; blank is no note). Anything else: 400 `bad_arg`. One report per reporter, account and reason in 24 hours: a
repeat within them (whatever its note) is answered 204 with nothing recorded, and doesn't count toward the day. At
most 20 reports a UTC day per reporter: past them, 429 `rate_limited` and nothing is recorded.

**`GET /v1/blocks`** (session) → `{blocked: [G…]}`: the accounts the caller blocked, the latest first.
**`POST /v1/blocks`** (session) `{address}` → 204: blocks a G… other than the caller's own (400 `bad_arg` otherwise);
blocking an account already blocked changes nothing; at most 1,000 per account, past which it is 400 `bad_arg` with
`detail: {reason: "limit", max: 1000}`. **`DELETE /v1/blocks/:address`** (session) → 204, blocked or not (400
`bad_arg` for a path that isn't a G…). A blocked account's profile is left out of the blocker's profile reads; the
phone also hides it everywhere it shows accounts.

**Limits** (§0): `POST` and `DELETE /v1/profile`, 10 a minute per account; reports, 5 a minute per account and 20 a UTC
day; blocks and unblocks, 30 a minute per account; `GET /v1/profiles`, the base class (120 a minute per IP without a
token, per account with one), without a token 60 a minute per IP group besides, and 3,000 a minute over every caller
(`LITE_RATE_PROFILE_READ_GLOBAL`; 0 closes it);
`GET /v1/handle/:handle/available`, 30 a minute per IP group, within the public 300. Over any: 429 `rate_limited`.
When the counter can't answer, profile writes, reports, profile reads and availability checks are refused (429
`rate_limited`); blocks go through.

**Moderation by DyorHQ** (SQL, as the owner; `profiles_test.sql` runs the hiding and the handle's take-down):

- *Hide a profile* from everyone but its owner, whether or not the account has a row (a deleted profile has none):
  `insert into lite.profiles (address, hidden) values ('G…', true) on conflict (address) do update set hidden = true,
  updated_at = now()`. `update lite.profiles set hidden = false, updated_at = now() where address = 'G…'` shows it
  again. The row outlives the owner's `DELETE /v1/profile`, so the profile stays hidden if it is saved again.
- *Take a handle off* and keep it off: hold its fold for an address no key signs for (`'G' || repeat('A', 55)`, whose
  checksum is not an account's), with no end, then clear it, in one transaction:
  `insert into lite.handle_holds (fold, address, until) select handle_fold, 'G' || repeat('A', 55), 'infinity' from
  lite.profiles where address = 'G…' and handle_fold is not null on conflict (fold) do update set address =
  excluded.address, until = excluded.until;` then `update lite.profiles set handle = null, handle_fold = null,
  updated_at = now() where address = 'G…';`. The handle and its look-alikes are then 409 `handle_taken` (`held`) for
  everyone, its former owner included; deleting that hold frees it. A handle that must never be used belongs in
  `handles.ts` `RESERVED_NAMES` (a deployment).
- *Remove a photo* and keep it off: mark its upload rejected and take it off the profile, in one transaction:
  `update lite.media_uploads set status = 'rejected' where path = 'uploads/G…/<file>';` then `update lite.profiles set
  avatar_path = null, updated_at = now() where address = 'G…' and avatar_path = 'uploads/G…/<file>';`. Sent again, the
  photo is 400 `bad_image` (`rejected`, later `legacy` once housekeeping deletes the ticket); the media job deletes
  the file from Storage on one of its next runs (every 10 minutes, §12), or delete it in the dashboard at once; the
  CDN may serve it a few minutes more. An upload over a week old has no ticket left to mark: sent again it is refused
  as `legacy` anyway, and its file is deleted in the dashboard. If a launch shows the same picture, clear it there too
  (`lite.launch_metadata.image`, `lite.launches.image_url`), as a rejection by the check does.
- *Read reports* from `lite.profile_reports`, the latest first by reported account: `select reported, reason, note,
  reporter, created_at from lite.profile_reports order by reported, created_at desc`.
