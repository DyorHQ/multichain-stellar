import Foundation
import Observation
import StellarKit

/// Everything the Stellar screens read, and every action they take (docs/DESIGN-stellar-parity.md §7.2). Made by
/// `LiteSession` once the account's address is known, and kept with it across network switches, so a return to Stellar
/// shows the last figures at once.
///
/// Reads never prompt and never need a session: the account, its holdings, Earn and the boards are viewer reads, with
/// the session's token when one is held and the account's public view otherwise. DyorHQ's own history (Portfolio,
/// Activity, My Launchpad) needs a session: a seed account gets one silently first; a passkey account with
/// none reports `.needsSignIn` for that part and asks nothing. An action is built once a session is held (a passkey
/// account in the public view signs in once, since the user started it), priced and verified on the phone, and run with
/// one signing run (`run(_:reason:onEvent:)`).
@MainActor
@Observable
public final class LiteStore {
    public let env: LiteEnvironment
    /// The account's Stellar address (G…).
    public let address: String
    let backend: LiteBackend
    /// The session that made it: the signing runs, the sign-in an action may need, and where a paused service is said.
    @ObservationIgnored weak var session: LiteSession?
    /// Public profiles: the account's own (read with the account, saved on this iPhone), other accounts' by address,
    /// and the accounts it blocked. Made with the store, and gone with it at Sign out of Stellar.
    public let profiles: ProfileStore

    // MARK: - Reads (nil or empty until read; `parts` says how each part's last read went)

    public internal(set) var config: LiteConfig?
    public private(set) var account: AccountView?
    public private(set) var fees: StellarFees?
    public private(set) var holdings: StellarHoldings?
    /// Blend's markets, for Earn (public).
    public private(set) var earnMarkets: [EarnMarket] = []
    /// The last Activity read (`refreshActivity(section:kind:period:)`).
    public private(set) var activity: [StellarActivityItem] = []
    /// Portfolio, by the periods read.
    public private(set) var portfolio: [VolumePeriodKey: StellarPortfolio] = [:]
    public private(set) var parts: [LitePart: LiteReadStatus] = [:]
    /// The last read's failure, in the current language; nil once a whole round goes through.
    public internal(set) var lastError: String?
    /// When the balances were last read: by an account read or a holdings read.
    public private(set) var updatedAt: Date?
    /// When the account read adopted last was asked, and only then: a failed account read leaves it as it was, whatever
    /// else landed meanwhile (a holdings read moves `updatedAt` too), and a read asked earlier that lands later counts as
    /// its own earlier time. A screen that needs its own account read to have gone through (a review's preflight, an
    /// action run on its tap) compares this with when it asked.
    public private(set) var accountReadAt: Date?

    // MARK: - Today's screens' reads (LiteLegacyScreens; they go with those screens, WP-50)

    public private(set) var prices: StellarPrices?
    public private(set) var positions: [EarnPosition] = []
    public private(set) var launches: [StellarLaunch] = []
    /// The account's open limit orders and recent fills (`refreshOrders`); nil until read.
    public internal(set) var orders: StellarOrders?

    /// Today's screens' parts: read at least once, and failed at the last read.
    enum Part: Hashable { case account, activity, earn, launches }
    private(set) var loaded: Set<Part> = []
    private(set) var failed: Set<Part> = []

    @ObservationIgnored private var refreshing: Task<Void, Never>?
    /// Each launch's quote asset (its contract), from every launch read: what a curve trade spends.
    @ObservationIgnored private var launchQuotes: [String: String] = [:]
    @ObservationIgnored private var launchSymbols: [String: String] = [:]
    /// The plans run now, and the plans settled: a plan settles once.
    @ObservationIgnored private var runs: [String: Task<[TxStatus], Error>] = [:]
    @ObservationIgnored private var settled: Set<String> = []

    /// `defaults`: where the own profile is saved between launches (the session's); nil saves nothing.
    init(env: LiteEnvironment, backend: LiteBackend, address: String, config: LiteConfig?, defaults: UserDefaults? = nil) {
        self.env = env
        self.backend = backend
        self.address = address
        self.config = config
        profiles = ProfileStore(owner: address, api: backend.api, defaults: defaults)
        profiles.store = self
    }

    var api: LiteAPI { backend.api }
    var network: StellarNetwork { env.pinned.network }
    var isTestnet: Bool { network != .mainnet }

    /// How `part`'s last read went.
    public func status(_ part: LitePart) -> LiteReadStatus { parts[part] ?? .unread }

    // MARK: - Reads

    /// Reads everything again. A call while a refresh is under way waits for that one rather than starting another (a
    /// run that ends as Stellar Home appears asks twice).
    public func refreshAll() async {
        if let refreshing { return await refreshing.value }
        let task = Task { await readAll() }
        refreshing = task
        await task.value
        refreshing = nil
    }

    /// Reads everything again, in place: what was read stays on screen until a new read replaces it, and the header's
    /// warning goes only once a whole round has gone through (a poll never makes it blink). The own profile and the
    /// blocks are read with the account; their failures never reach the header (a server without profiles yet answers
    /// 404, and the profiles say so themselves: `ProfileStore.isAvailable`).
    private func readAll() async {
        async let c: Void = refreshConfig()
        async let f: Void = refreshFees()
        async let a: Void = refreshAccount()
        async let h: Void = refreshHoldings()
        async let e: Void = refreshEarn()
        async let t: Void = refreshActivity()
        async let p: Void = refreshPortfolios()
        async let l: Void = refreshLaunches(sort: "new")
        async let r: Void = profiles.refresh()
        _ = await (c, f, a, h, e, t, p, l, r)
        if failed.isEmpty, !parts.values.contains(.failed) { lastError = nil }
    }

    func refreshConfig() async {
        guard let config = try? await api.config() else { return }
        self.config = config
        session?.read(config: config)
    }

    /// The network fees (public): every step kind's estimate and the base reserve.
    public func refreshFees() async {
        guard let fees = try? await api.fees() else { return }
        adopt(fees: fees)
    }

    /// The account and its XLM position (a viewer read).
    public func refreshAccount() async {
        // The read's time is when it was asked, so a read another caller asked earlier never counts as a later one's.
        let asked = Date()
        do {
            adopt(account: try await api.account(), askedAt: asked)
        } catch {
            failed.insert(.account)
            report(error)
        }
        // Today's screens value the balances at these.
        if let prices = try? await api.prices() { self.prices = prices }
    }

    /// Home's balance card, My Holdings and the allocation (a viewer read): each of its three parts says whether the
    /// server could read it.
    public func refreshHoldings() async {
        let holdingParts: [LitePart] = [.spot, .earn, .launch]
        do {
            let holdings = try await api.holdings()
            self.holdings = holdings
            for part in holdingParts { parts[part] = holdings.parts[part.rawValue] == "failed" ? .failed : .read }
            for launch in holdings.launch { launchSymbols[launch.token] = launch.symbol }
            updatedAt = Date()
        } catch {
            for part in holdingParts { parts[part] = .failed }
            report(error)
        }
    }

    /// Blend's markets (public) and the account's positions (a viewer read).
    public func refreshEarn() async {
        do {
            earnMarkets = try await api.earnMarkets()
            positions = try await api.earnPositions()
            loaded.insert(.earn)
            failed.remove(.earn)
        } catch {
            failed.insert(.earn)
            report(error)
        }
    }

    /// The account's activity (DyorHQ's history), every filter optional.
    public func refreshActivity(section: String? = nil, kind: String? = nil, period: VolumePeriodKey? = nil) async {
        do {
            activity = try await history(.activity) { try await self.api.activity(section: section, kind: kind, period: period) }
            loaded.insert(.activity)
            failed.remove(.activity)
        } catch {
            if status(.activity) == .failed { failed.insert(.activity) }
        }
    }

    /// The account's activity for one screen's own list (Swap History's swaps over a range), read as `refreshActivity`
    /// reads it but kept out of `activity` and its status, so what another screen lists stays that screen's read.
    /// `.needsSignIn`: a passkey account with no session, and nothing asks; `.failed`: `lastError` says why.
    public func readActivity(section: String? = nil, kind: String? = nil, period: VolumePeriodKey? = nil) async
        -> (items: [StellarActivityItem], status: LiteReadStatus) {
        do {
            return (try await history(nil) { try await self.api.activity(section: section, kind: kind, period: period) }, .read)
        } catch LiteAPIError.notSignedIn where session?.needsSignIn == true {
            return ([], .needsSignIn)
        } catch {
            return ([], .failed)
        }
    }

    /// A page of the account's whole history for Recent Activity (DyorHQ's, with its payments on the ledger that DyorHQ
    /// didn't make: a deposit from another wallet), filtered by section or kinds, from `cursor` (the page before's
    /// `next`): read as `refreshActivity` reads it but kept out of `activity` and its status, so what another screen lists
    /// stays that screen's read. `.needsSignIn`: a passkey account with no session, and nothing asks; `.failed`:
    /// `lastError` says why.
    public func readActivityPage(section: String?, kinds: [String]?, cursor: String?, limit: Int) async
        -> (page: StellarActivityPage?, status: LiteReadStatus) {
        do {
            return (try await history(nil) {
                try await self.api.activityPage(section: section, kinds: kinds, onchain: true, cursor: cursor, limit: limit)
            }, .read)
        } catch LiteAPIError.notSignedIn where session?.needsSignIn == true {
            return (nil, .needsSignIn)
        } catch {
            return (nil, .failed)
        }
    }

    /// One Earn market's deposits and withdrawals (DyorHQ's history), for Earn's History tab: read on their own, so the
    /// account's activity (`activity`, which every other screen words its rows from) stays as it was.
    public func earnActivity(pool: String, asset: String) async throws -> [StellarActivityItem] {
        try await history(nil) { try await self.api.activity(section: "earn", market: "\(pool):\(asset)") }
    }

    /// Portfolio over `period` (DyorHQ's history).
    public func refreshPortfolio(_ period: VolumePeriodKey) async {
        guard let portfolio = try? await history(.portfolio, { try await self.api.portfolio(period: period) }) else { return }
        self.portfolio[period] = portfolio
    }

    /// The periods already read, again (after an action settles, and with every refresh).
    private func refreshPortfolios() async {
        for period in VolumePeriodKey.allCases where portfolio[period] != nil { await refreshPortfolio(period) }
    }

    /// Today's launch list (a viewer read).
    public func refreshLaunches(sort: String) async {
        do {
            launches = try await api.launches(sort: sort)
            learn(launches)
            loaded.insert(.launches)
            failed.remove(.launches)
        } catch {
            failed.insert(.launches)
            report(error)
        }
    }

    /// A page of the launch board (a viewer read): `section` "explore" or "graduated", `sort` "newest", "market_cap"
    /// or "near_graduation".
    public func launchBoard(section: String, sort: String, query: String? = nil, cursor: String? = nil) async throws -> StellarLaunchBoard {
        let board = try await api.launchBoard(section: section, sort: sort, query: query, cursor: cursor)
        learn(board.launches)
        return board
    }

    /// A launch page (a viewer read), with its candles of `candles` ("1m", "5m", "1h", "1d"), or none with nil.
    public func launchDetail(_ token: String, candles: String? = "5m") async throws -> StellarLaunchDetail {
        let detail = try await api.launch(token, candles: candles)
        learn([detail.launch])
        return detail
    }

    /// The launchpad's terms, read live from the contract (public).
    public func economics() async throws -> StellarEconomics { try await api.economics() }

    /// My Launchpad (DyorHQ's history).
    public func myLaunchpad() async throws -> StellarMyLaunchpad {
        let mine = try await history(.myLaunchpad) { try await self.api.myLaunchpad() }
        learn(mine.held.map(\.launch) + mine.created.map(\.launch))
        return mine
    }

    /// An Earn market's supply rate and utilization over `range` (`.week` or `.month`; public).
    public func earnHistory(pool: String, asset: String, range: VolumePeriodKey) async throws -> StellarEarnHistory {
        try await api.earnHistory(pool: pool, asset: asset, range: range)
    }

    /// Search by code or name, or exactly by a C… id, an issuer's G… or `CODE:G…` (a viewer read).
    public func searchAssets(_ query: String) async throws -> [StellarAssetResult] { try await api.searchAssets(query) }

    /// Whether `address` can receive `asset`, before a send is reviewed.
    public func recipient(_ address: String, asset: String) async throws -> StellarRecipient {
        try await ensureSession()
        return try await api.recipient(address, asset: asset)
    }

    /// An account read asked at `asked`. One asked before the account adopted last, and landing after it, is older than
    /// what is shown: it isn't adopted, and the read time stays the later read's.
    func adopt(account: AccountView, askedAt asked: Date) {
        guard accountReadAt.map({ asked >= $0 }) ?? true else { return }
        adopt(account: account)
        updatedAt = Date()
        accountReadAt = asked
    }

    func adopt(account: AccountView) {
        self.account = account
        for row in account.balances where row.kind == "launch" { launchSymbols[row.contract] = row.code }
        loaded.insert(.account)
        failed.remove(.account)
    }

    func adopt(fees: StellarFees) {
        self.fees = fees
    }

    /// A read of DyorHQ's history (a session route). With no session a seed account signs in silently first; a passkey
    /// account that can't renew by itself reports `.needsSignIn` for `part`, and nothing asks. A read for one screen's own
    /// list names no part: `parts` stays as the shared reads left it.
    private func history<T>(_ part: LitePart?, _ read: () async throws -> T) async throws -> T {
        func mark(_ status: LiteReadStatus) {
            if let part { parts[part] = status }
        }
        if let session, session.access == .publicView {
            if session.needsSignIn {
                mark(.needsSignIn)
                throw LiteAPIError.notSignedIn
            }
            try? await session.renew()
        }
        do {
            let value = try await read()
            mark(.read)
            return value
        } catch LiteAPIError.notSignedIn where session?.needsSignIn == true {
            mark(.needsSignIn)
            throw LiteAPIError.notSignedIn
        } catch {
            mark(.failed)
            report(error)
            throw error
        }
    }

    /// A read that failed: said in the header, and access turned off told to the session (the paused card).
    func report(_ error: Error) {
        lastError = LiteErrorText.describe(error)
        if let api = error as? LiteAPIError, api.code == "access_revoked" { session?.lostAccess() }
    }

    private func learn(_ launches: [StellarLaunch]) {
        for launch in launches {
            launchQuotes[launch.token] = launch.quote
            launchSymbols[launch.token] = launch.symbol
        }
    }

    /// The total in USD at reference prices (testnet assets have no value: the screen says so). Nil until the balances
    /// and the prices are read. Today's Home only: the new one reads `holdings`.
    public var totalValue: Double? {
        guard let account, let prices else { return nil }
        return account.balances.reduce(0) { sum, row in
            sum + Double(row.units) / 1e7 * (prices.usd[row.asset] ?? prices.usd[row.contract] ?? 0)
        } + positions.reduce(0) { sum, p in
            sum + (Double(p.supplied) ?? 0) / 1e7 * (prices.usd[p.code == "XLM" ? "XLM" : "USDC"] ?? 0)
        }
    }

    /// A balance's value in USD at reference prices, when there is a price.
    func value(of row: BalanceRow) -> Double? {
        guard let px = prices?.usd[row.asset] ?? prices?.usd[row.contract], px > 0 else { return nil }
        return Double(row.units) / 1e7 * px
    }

    public func asset(_ id: String) -> AssetInfo? { config?.asset(id) }

    // MARK: - Max

    /// The most of `asset` an action of `stepKind` can spend (base units), so a spend never strands the account: for
    /// XLM what it can send and still pay the action's own network fees (`feeKeepBack(stepKinds:)`) and hold the
    /// `newReserves` it adds, from the account's own figures (`XLMReserve.maxSend`, §4.5); for any
    /// other asset, the whole balance (its fee is the user's XLM, checked before it is signed). The user pays their own
    /// network fees (docs/DESIGN-stellar-native.md §2.4): Max on an XLM amount is the one place that keeps XLM back for
    /// them, and the screens' Max buttons call it.
    public func maxAmount(asset: String, stepKind: String, newReserves: Int = 0) -> Int64 {
        maxAmount(asset: asset, stepKind: stepKind, newReserves: newReserves, transactions: 1)
    }

    /// `maxAmount(asset:stepKind:newReserves:)` for an action that signs `transactions` transactions of that kind (a
    /// dispersal's batches), each keeping its own fee, and an Enable step for each new reserve (a trustline the action
    /// adds first). What it keeps back is `feeKeepBack(stepKinds:)` for those transactions, with the reserves: the same
    /// figure the review's not-enough-XLM check counts. With fee ceilings it is at least what the server counts before
    /// anyone signs (plans.ts `assertPlanAffordable`). On testnet the server counts a later step at the same twice its
    /// estimate, but a step built with the plan at its own fee, which nothing caps: it may count more, and then refuses
    /// the amount (`not_enough_xlm_for_fee`) before anything is signed.
    public func maxAmount(asset: String, stepKind: String, newReserves: Int = 0, transactions: Int) -> Int64 {
        guard isXLM(asset) else { return balance(asset) }
        guard let position = account?.xlm ?? holdings?.xlm, let reserve = XLMReserve(position) else { return 0 }
        let kinds = Array(repeating: stepKind, count: max(1, transactions)) + Array(repeating: "trust", count: max(0, newReserves))
        return reserve.maxSend(keeping: feeKeepBack(stepKinds: kinds), newReserves: newReserves)
    }

    // MARK: - What network fees keep back

    /// The XLM an action's network fees keep back, in stroops, for Max and for the review's not-enough-XLM check alike:
    /// one transaction per kind in `stepKinds`, as the server builds them (a dispersal's batches, an Enable before a
    /// swap). Where the network has no user fee ceilings (testnet): twice each kind's current estimate (GET /v1/fees,
    /// else the shipped defaults), which is what the server counts for a step before anyone signs (fees.ts
    /// `feeCeiling`). Where it has them (mainnet): each kind's pinned class ceiling, which no fee the server builds can
    /// pass, so a fee that rose between the read and the plan never refuses Max.
    public func feeKeepBack(stepKinds: [String]) -> Int64 {
        Self.feeKeepBack(stepKinds: stepKinds, policy: env.pinned.feePolicy, estimates: fees)
    }

    /// `feeKeepBack(stepKinds:)` for a plan the review prices (`PreparedAction.fees`): a built step of the user's at its
    /// own fee, one not built yet at its kind's figure above, a step DyorHQ pays at nothing.
    public func feeKeepBack(_ plan: PlanFees) -> Int64 {
        Self.feeKeepBack(plan, policy: env.pinned.feePolicy, estimates: fees)
    }

    /// Whether the build's network holds user-paid steps to fee ceilings (`FeePolicy.userCeilings`: mainnet).
    public var feeCeilings: Bool { env.pinned.feePolicy.userCeilings }

    /// `feeKeepBack(stepKinds:)` for `policy` and `estimates`.
    public nonisolated static func feeKeepBack(stepKinds: [String], policy: FeePolicy, estimates: StellarFees?) -> Int64 {
        stepKinds.reduce(Int64(0)) { sum($0, keepBack($1, policy: policy, estimates: estimates) ?? fallback(policy: policy)) }
    }

    /// `feeKeepBack(_:)` for `policy` and `estimates`. A step not built yet whose kind has no figure counts its own (the
    /// server's ceiling for it).
    public nonisolated static func feeKeepBack(_ plan: PlanFees, policy: FeePolicy, estimates: StellarFees?) -> Int64 {
        plan.steps.filter { $0.payer == .user }.reduce(Int64(0)) { total, step in
            sum(total, step.built ? step.maxFee : step.stepKind.flatMap { keepBack($0, policy: policy, estimates: estimates) } ?? step.maxFee)
        }
    }

    /// One transaction of `kind`: twice its estimate without ceilings, its class ceiling with them; nil for a kind with
    /// neither.
    nonisolated static func keepBack(_ kind: String, policy: FeePolicy, estimates: StellarFees?) -> Int64? {
        if policy.userCeilings { return FeeClass.of(stepKind: kind).map { policy.cap($0).maxFee } }
        guard let estimate = estimates?.estimate(kind) ?? StellarFeeDefaults.estimate(kind), estimate >= 0 else { return nil }
        return sum(estimate, estimate)
    }

    /// A transaction of a kind the phone has no figure for: the most any is estimated at, twice (the most any class
    /// allows, with ceilings).
    nonisolated static func fallback(policy: FeePolicy) -> Int64 {
        guard !policy.userCeilings else { return policy.maxUserFee }
        let most = StellarFeeDefaults.estimates.values.max() ?? 0
        return sum(most, most)
    }

    nonisolated private static func sum(_ a: Int64, _ b: Int64) -> Int64 {
        let (value, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : value
    }

    /// Whether `id` (a registry id or a contract) is XLM.
    func isXLM(_ id: String) -> Bool {
        id == "XLM" || id == "native" || (config?.asset("XLM")?.contract).map { $0 == id } == true
    }

    /// The account's balance of `id` (a registry id or a contract), in base units.
    func balance(_ id: String) -> Int64 {
        if let row = account?.balances.first(where: { $0.asset == id || $0.contract == id }) { return row.units }
        if let row = holdings?.spot.first(where: { $0.id == id || $0.contract == id }) { return row.units }
        if let row = holdings?.launch.first(where: { $0.token == id }) { return Int64(row.balance) ?? 0 }
        return 0
    }

    // MARK: - Actions → prepared plans

    /// A swap's price across Stellar's venues. A quote needs a session (a passkey account in the public view signs in
    /// once: the user typed an amount to swap).
    public func swapQuote(sell: String, buy: String, amount: Int64, slippageBps: Int) async throws -> SwapQuote {
        try await ensureSession()
        return try await api.quoteSwap(sell: sell, buy: buy, amount: amount, slippageBps: slippageBps)
    }

    /// The swap `quote` prices, through `venue` (one of its routes; nil for the best). `selling` and `buying`: the two
    /// sides as the screen shows them, which the cap and the minimum are keyed by (`LiteSpendAsset`); without them, the
    /// quote's ids by the same rule (`spendAsset(id:)`).
    /// `acceptHighImpact`: the user's override (Settings) for a buy above the price-impact block, which the review asked
    /// for; the server records it on the step. Sent only while the setting itself is on (`highImpactOverrideKey`, in the
    /// session's own defaults).
    public func swapPlan(_ quote: SwapQuote, venue: String? = nil, selling: LiteSpendAsset? = nil, buying: LiteSpendAsset? = nil,
                         acceptHighImpact: Bool = false) async throws -> PreparedAction {
        let cap = try limit(selling ?? spendAsset(id: quote.sell), quote.amountIn, step: tr("Swap"))
        try await ensureSession()
        let accept = acceptHighImpact && (session?.defaults ?? .standard).bool(forKey: Self.highImpactOverrideKey)
        let plan = try await api.buildSwap(quoteId: quote.quoteId, venue: venue, acceptHighImpact: accept)
        let sell = cap.names.values.first?.code ?? code(quote.sell)
        let buy = code(quote.buy)
        let route = venue.flatMap { v in quote.routes?.first { $0.venue == v } }
        let out = route?.amountOut ?? quote.best.amountOut
        let least = try Self.swapMinimum(quoted: out, minOut: route?.minOut ?? quote.best.minOut, slippageBps: quote.slippageBps)
        // The asset the user chose to buy, pinned on the phone: the verifiers let the bought token off the route
        // allowlist because the intent names it, so the run must hold the intent to this one.
        let bought = (buying ?? spendAsset(id: quote.buy))?.key(network: env.pinned.network)?.contract ?? PlanBindings.anyAsset
        guard bought != PlanBindings.anyAsset else { throw PlanRunner.Failure.refused(step: tr("Swap"), reason: "the asset you buy can't be checked") }
        var bindings = PlanBindings(minimums: [bought: least])
        // A starter swap DyorHQ pays for may go out through the quote's SDEX route instead, when the picked route's
        // fee-bump doesn't fit DyorHQ's cap (plans.ts): that step alone, built with a fee of 0 and held built by the
        // review, is bound to the lesser of the two minimums the quote showed, which the review shows for the asset (a
        // starter built during the run keeps the picked route's: `PlanBindings.starterMinimums`). Only where the swap is
        // a starter by what the phone reads itself, never on the quote's or the account view's word.
        if let sold = cap.limits.keys.first, (venue ?? quote.best.venue) != "sdex", await isStarterSwap(sold: sold, bought: bought),
           let sdex = quote.routes?.first(where: { $0.venue == "sdex" }),
           let fallback = try? Self.swapMinimum(quoted: sdex.amountOut, minOut: sdex.minOut, slippageBps: quote.slippageBps) {
            bindings.starterMinimums = [bought: min(least, fallback)]
        }
        let main = LiteTitles.intent(kind: "swap", display: ["amountIn": .string(quote.amountIn), "sell": .string(sell), "buy": .string(buy)])
        let picked = route?.venue ?? quote.best.venue
        return try prepare(plan, limits: cap.limits, spendNames: cap.names, bindings: bindings,
                           classes: Self.swapClasses(venue: picked), ops: Self.swapOps(venue: picked), title: tr("Swap"),
                           titles: Self.unbuilt(plan, main: main, before: LiteTitles.intent(kind: "trust", display: ["asset": .string(buy)])),
                           section: isLaunchToken(quote.sell) || isLaunchToken(quote.buy) ? .launch : .spot, reference: "stellar:swap",
                           summary: .swap(amountIn: Int64(quote.amountIn) ?? 0, sell: sell, buy: buy, quotedOut: Int64(out) ?? 0))
    }

    /// Where the user's override for a buy above the price-impact block lives (Trading Preferences, off by default):
    /// this iPhone's own setting.
    public static let highImpactOverrideKey = "stellar.swap.allowHighImpact"

    /// Whether a swap of `sold` for `bought` (asset contracts) is the starter swap DyorHQ may pay, by what the phone
    /// pins and reads itself (docs/DESIGN-stellar-native.md §2.4): on mainnet, selling the network's USDC as the build
    /// pins it (`PinnedContracts.setupAsset`) for XLM, from an account whose spendable XLM is below the pinned starter
    /// threshold. The spendable XLM is the account's own ledger entry, read through the pinned RPC at the pinned base
    /// reserve (`LiteBackend.reserve(of:)`), never the server's account view or holdings: a server that understates the
    /// balance makes no swap a starter. Read only when the pinned facts hold; a failed read is no starter.
    func isStarterSwap(sold: String, bought: String) async -> Bool {
        guard Self.mayBeStarterSwap(sold: sold, bought: bought, pinned: env.pinned) else { return false }
        let spendable = ((try? await backend.reserve(of: address)) ?? nil)?.spendable
        return Self.isStarterSwap(sold: sold, bought: bought, spendable: spendable, pinned: env.pinned)
    }

    /// The pinned half of `isStarterSwap(sold:bought:)`: mainnet, the pinned USDC sold for XLM, a starter threshold and
    /// a base reserve pinned.
    nonisolated static func mayBeStarterSwap(sold: String, bought: String, pinned: PinnedContracts) -> Bool {
        pinned.network == .mainnet && !pinned.setupAsset.isEmpty && sold == pinned.setupAsset
            && bought == AssetContract.id(.native, network: pinned.network) && pinned.feePolicy.starterThreshold > 0 && pinned.feePolicy.baseReserve > 0
    }

    /// `isStarterSwap(sold:bought:)` from the account's spendable XLM as the pinned RPC read it (nil while unread: no
    /// starter).
    nonisolated static func isStarterSwap(sold: String, bought: String, spendable: Int64?, pinned: PinnedContracts) -> Bool {
        guard mayBeStarterSwap(sold: sold, bought: bought, pinned: pinned), let spendable else { return false }
        return spendable < pinned.feePolicy.starterThreshold
    }

    /// A send to `to` (G… or C…), with the memo the recipient gave (`memoType` "text", "id" or "hash"). `spending`: the
    /// asset as the review shows it, which the cap is keyed by (`LiteSpendAsset`); without it, `asset` by the same rule.
    public func sendPlan(asset: String, to: String, amount: Int64, memo: String?, memoType: String? = nil,
                         spending: LiteSpendAsset? = nil) async throws -> PreparedAction {
        let sent = spending ?? spendAsset(id: asset)
        let cap = try limit(sent, String(amount), step: tr("Send"))
        try await ensureSession()
        let plan = try await api.send(asset: asset, to: to, amount: amount, memo: memo, memoType: memoType)
        try Self.spendsOnly(cap.limits, plan: plan)
        let shape = Self.sendShape(sent, to: to, from: address, network: env.pinned.network)
        let typed = PlanBindings(destination: .confirmed(to: to, memo: Self.boundMemo(memo, type: memoType)), calls: shape.calls)
        return try prepare(plan, limits: cap.limits, spendNames: cap.names, bindings: typed, classes: shape.classes, ops: shape.ops, title: tr("Send"),
                           section: .spot, reference: "stellar:home",
                           summary: .send(amount: amount, code: cap.names.values.first?.code ?? code(asset), to: to))
    }

    /// What a send's steps may be, from what the user sends and where (the server's rule, plans.ts `stepKindOf`): a
    /// classic asset to an account (G…) is a classic payment, or a new account for XLM, and calls no contract, so it has
    /// no restore; anything else (a token, or any asset to a contract, C…) is the token's own transfer, with a restore
    /// of its data if it is archived, and no classic operation. That transfer is the one call the send makes: on the
    /// token the user chose, from `user` to `to`, and made (`PlanBindings.calls`). The token's approve, which its fee
    /// class shares, pays nobody and leaves an allowance standing, so it is never a send. A token the phone can't name
    /// binds no call at all, so nothing is signed.
    nonisolated static func sendShape(_ asset: LiteSpendAsset?, to: String, from user: String,
                                      network: StellarNetwork) -> (classes: Set<FeeClass>, ops: Set<PlanBindings.Op>, calls: [PlanBindings.Call]?) {
        if case .classic? = asset, to.hasPrefix("G") { return ([.classic], [.payment, .createAccount], nil) }
        guard let token = asset?.key(network: network)?.contract else { return ([.token, .restore], [], []) }
        return ([.token, .restore], [], [PlanBindings.Call(role: "token", fn: "transfer", args: [0: user, 1: to], contract: token, required: true)])
    }

    /// What each of `recipients` (G… or C…) needs to receive `asset`, by address: whether it exists and, for a classic
    /// asset, has enabled it. Each address is asked once.
    public func disperseCheck(asset: String, recipients: [String]) async throws -> [String: StellarDisperseCheck.Recipient] {
        try await ensureSession()
        var seen = Set<String>()
        let asked = recipients.filter { seen.insert($0).inserted }
        guard !asked.isEmpty else { return [:] }
        let answer = try await api.disperseCheck(asset: asset, recipients: asked)
        return Dictionary(answer.recipients.map { ($0.address, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// A dispersal of `asset` to `list`'s recipients, in the list's order: one step per batch, each paying the next of
    /// them through the Disperse contract. The review confirms the whole list once: the phone refuses to sign a step
    /// that pays anyone else, another amount, or more than the list's total (`PlanBindings.Destination.confirmedList`).
    /// `spending`: the asset as the review shows it, which the cap is keyed by and whose decimals the list's amounts must
    /// be in (`LiteSpendAsset`); without it, `asset` by the same rule.
    public func dispersePlan(asset: String, list: DisperseList, spending: LiteSpendAsset? = nil) async throws -> PreparedAction {
        guard let total = list.total, total > 0, list.withoutAmount == 0 else {
            throw PlanRunner.Failure.refused(step: tr("Send"), reason: "the list has a recipient without an amount")
        }
        let cap = try limit(spending ?? spendAsset(id: asset), String(total), step: tr("Send"))
        // The amounts the review shows and the ones signed are read at the same decimals.
        guard cap.names.values.first?.decimals == list.decimals else {
            throw PlanRunner.Failure.refused(step: tr("Send"), reason: "the amounts aren't in the asset's decimals")
        }
        try await ensureSession()
        let payouts = list.payouts
        let plan = try await api.buildDisperse(asset: asset, payouts: payouts)
        try Self.spendsOnly(cap.limits, plan: plan)
        let code = cap.names.values.first?.code ?? code(asset)
        // The batches the server hasn't built yet, titled from the list: each is the next slice of it.
        let batches = list.batches(of: config?.limits?.disperseBatch ?? DisperseList.batchSize)
        var titles: [String: String] = [:]
        if batches.count == plan.steps.count {
            for (index, step) in plan.steps.enumerated() where step.intent == nil {
                let sum = batches[index].reduce(Int64(0)) { $0 + $1.amount }
                titles[step.id] = LiteTitles.disperse(total: StellarAmount.format(sum, decimals: list.decimals, maxFraction: 4), asset: code,
                                                      count: batches[index].count, batch: index + 1, batches: batches.count)
            }
        }
        return try prepare(plan, limits: cap.limits, spendNames: cap.names, bindings: PlanBindings(destination: .confirmedList(payouts)),
                           classes: [.disperse, .restore], ops: [], title: tr("Send"),
                           titles: titles, section: .spot, reference: "stellar:disperse",
                           summary: .disperse(total: total, code: code, count: payouts.count, decimals: list.decimals))
    }

    /// Enables `asset` (a trustline: the registry's id or `CODE:ISSUER`): it holds one base reserve of the user's own XLM
    /// while enabled. The plan may enable that asset and no other (`PlanBindings.enabling`). `shown`: the asset as the
    /// review names it (`CODE:ISSUER`, from the account's balances), when it shows an issuer: the id is read in
    /// `/v1/config` and the review's issuer in `/v1/account`, and testnet pins two USDC-coded assets, so when the two
    /// differ nothing is enabled.
    public func enablePlan(asset: String, shown: String? = nil) async throws -> PreparedAction {
        let code = code(asset)
        guard case .classic? = spendAsset(id: asset), let contract = spendAsset(id: asset)?.key(network: env.pinned.network)?.contract else {
            throw PlanRunner.Failure.refused(step: tr("Enable \(code)"), reason: "the asset can't be checked")
        }
        if let shown, Self.assetContract(shown, network: env.pinned.network) != contract {
            throw PlanRunner.Failure.refused(step: tr("Enable \(code)"), reason: "the asset shown isn't the one this enables")
        }
        try await ensureSession()
        let plan = try await api.enable(asset: asset)
        return try prepare(plan, limits: [:], bindings: PlanBindings(enabling: [contract]), classes: [.classic], ops: [.changeTrust],
                           title: tr("Enable \(code)"), section: .account,
                           reference: "stellar:home", summary: .enable(code: code))
    }

    /// A deposit to an Earn market, or a withdrawal from it; with `all`, a withdrawal of the whole position, with what it
    /// earns until it goes through (`amount`, what the screen showed, is then the least it receives).
    /// `name`: the asset as the screen named it, which its steps' titles (and so the passkey prompts), its notification and
    /// a shortfall then say too, when the registry holds it unlisted (Blend's test USDC, under Circle's code); words only.
    /// The market's asset is the server's contract: it must be one the build pins, by the code and decimals the screen
    /// shows (`pinnedLimit`), which a deposit's cap and a withdrawal's minimum are keyed by.
    public func earnPlan(deposit: Bool, market: EarnMarket, amount: Int64, all: Bool = false, name: String? = nil) async throws -> PreparedAction {
        let cap = try pinnedLimit(market.asset, amount, shown: LiteSpendName(code: market.code, decimals: market.decimals),
                                  step: deposit ? tr("Deposit") : tr("Withdraw"))
        let capped = cap.limits.keys.first ?? market.asset
        try await ensureSession()
        let plan = try await api.buildEarn(deposit: deposit, pool: market.pool, asset: market.asset, amount: amount, all: !deposit && all)
        let names = name.flatMap { name in
            asset(market.asset)?.listed == false && !name.isEmpty && name != market.code ? [market.code: name] : nil
        } ?? [:]
        let code = names[market.code] ?? market.code
        let main = LiteTitles.intent(kind: deposit ? "earn_deposit" : "earn_withdraw", display: ["amount": .string(String(amount)), "asset": .string(code)])
        // A withdrawal receives what the user asked for, at least.
        if deposit { try Self.spendsOnly(cap.limits, plan: plan) }
        return try prepare(plan, limits: deposit ? cap.limits : [:], spendNames: cap.names,
                           bindings: deposit ? .none : PlanBindings(minimums: [capped: amount]),
                           // A deposit spends what the account holds: no classic step at all. A withdrawal may first
                           // enable the asset it brings back.
                           classes: deposit ? [.earnDeposit, .restore] : [.classic, .earnWithdraw, .restore], ops: deposit ? [] : [.changeTrust],
                           title: deposit ? tr("Deposit") : tr("Withdraw"),
                           titles: Self.unbuilt(plan, main: main, before: LiteTitles.intent(kind: "trust", display: ["asset": .string(code)])),
                           section: .earn, reference: "stellar:earn/\(market.id)", summary: .earn(deposit: deposit, amount: amount, code: code), names: names)
    }

    /// A curve trade's price: `amount` of the quote asset to buy with, or of coins to sell.
    public func launchQuote(token: String, buy: Bool, amount: Int64) async throws -> StellarLaunchQuote {
        try await ensureSession()
        return StellarLaunchQuote(buy: buy, amount: amount, quote: try await api.quoteTrade(token: token, buy: buy, amount: amount))
    }

    /// A curve buy (spending `amount` of the coin's quote asset) or sell (`amount` coins), bringing at least `minOut`.
    /// The quote is the launch read's contract: it must be one the build pins (`pinnedSpend`), which a buy's cap and a
    /// sale's minimum are keyed by and named from; the coin is the C… the screen shows.
    public func launchTradePlan(token: String, buy: Bool, amount: Int64, minOut: Int64) async throws -> PreparedAction {
        let step = buy ? tr("Buy") : tr("Sell")
        let coin = try limit(.token(contract: token, code: code(token), decimals: StellarFormatDecimals.coin), String(amount), step: step)
        try await ensureSession()
        var request = LiteAPI.LaunchRequest(action: buy ? "buy" : "sell", token: token)
        request.amount = String(amount)
        request.minOut = String(minOut)
        let quoted = try pinnedLimit(try await quoteAsset(of: token), amount, shown: nil, step: step)
        guard let quote = quoted.limits.keys.first, let quoteName = quoted.names[quote] else {
            throw PlanRunner.Failure.refused(step: step, reason: "the asset you spend can't be checked")
        }
        let cap = buy ? quoted : coin
        let plan = try await api.buildLaunch(request)
        try Self.spendsOnly(cap.limits, plan: plan)
        return try prepare(plan, limits: cap.limits, spendNames: quoted.names.merging(coin.names) { $1 },
                           bindings: PlanBindings(minimums: [buy ? token : quote: minOut]), classes: [.classic, .launchTrade, .restore], ops: [.changeTrust],
                           title: step, section: .launch,
                           reference: "stellar:launch/\(token)",
                           summary: .launchTrade(buy: buy, symbol: code(token), amount: amount, quoteCode: quoteName.code))
    }

    /// A new coin: its image uploaded and its metadata written first, then the launch (with the developer buy). The
    /// ticker is checked as typed: one that isn't 2 to 10 ASCII letters or digits is refused before anything is sent,
    /// as the server refuses it (422 `bad_symbol`); the rest go out upper-cased.
    public func launchCreatePlan(_ form: StellarLaunchForm, image: Data?) async throws -> PreparedAction {
        guard let symbol = Self.launchSymbol(form.symbol) else {
            throw LiteAPIError.server(status: 422, code: "bad_symbol", message: tr("Use 2 to 10 letters or digits for the symbol."), detail: nil)
        }
        // The developer buy's quote, as the build pins it (`pinnedSpend`): the cap is keyed by it and named from it.
        let cap: (limits: [String: Int64], names: [String: LiteSpendName]) =
            form.developerBuy > 0 ? try pinnedLimit(form.quote, form.developerBuy, shown: nil, step: tr("Launch a coin")) : ([:], [:])
        try await ensureSession()
        let imageUrl = try await image.asyncMap { try await upload($0, contentType: "image/jpeg") }
        let uri = try await api.launchMetadata(name: form.name, symbol: symbol, description: form.description, imageUrl: imageUrl,
                                               website: form.website, x: form.x, telegram: form.telegram)
        var request = LiteAPI.LaunchRequest(action: "create", quote: form.quote, name: form.name, symbol: symbol, uri: uri,
                                            creatorFeeBps: form.creatorFeeBps)
        request.amount = String(form.developerBuy)
        request.minOut = String(form.minOut)
        let plan = try await api.buildLaunch(request)
        return try prepare(plan, limits: cap.limits, spendNames: cap.names,
                           bindings: form.developerBuy > 0 ? PlanBindings(minimums: [PlanBindings.anyAsset: form.minOut]) : .none,
                           classes: [.launchCreate, .restore], ops: [], title: tr("Launch a coin"),
                           section: .launch, reference: nil, summary: .launchCreate(symbol: symbol, name: form.name))
    }

    /// Whether `symbol` can be a coin's ticker: 2 to 10 ASCII letters or digits as typed, spaces around it aside, the
    /// server's rule (Soroswap reads a token's symbol as UTF-8, so a coin with any other could never graduate). Create
    /// checks it before it sends anything.
    public nonisolated static func isLaunchSymbol(_ symbol: String) -> Bool {
        let scalars = symbol.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars
        return (2...10).contains(scalars.count) && scalars.allSatisfy { ("A"..."Z").contains($0) || ("a"..."z").contains($0) || ("0"..."9").contains($0) }
    }

    /// The ticker Create sends for what the user typed: trimmed and upper-cased once it passes `isLaunchSymbol`, nil
    /// otherwise. Checked before upper-casing, which turns letters outside ASCII into ASCII ones ("ß" into "SS").
    public nonisolated static func launchSymbol(_ typed: String) -> String? {
        isLaunchSymbol(typed) ? typed.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() : nil
    }

    /// Moves a coin whose curve is full to its Soroswap pool (anyone may; the user pays only the network fee).
    public func graduatePlan(token: String) async throws -> PreparedAction {
        try await ensureSession()
        let plan = try await api.buildLaunch(LiteAPI.LaunchRequest(action: "graduate", token: token))
        return try prepare(plan, limits: [:], classes: [.launchGraduate, .restore], ops: [], title: tr("Graduate"), section: .launch,
                           reference: "stellar:launch/\(token)",
                           summary: .launchGraduate(symbol: code(token)))
    }

    /// The creator's fees of each coin, one plan per coin, in order.
    public func claimPlan(tokens: [String]) async throws -> [PreparedAction] {
        try await ensureSession()
        var actions: [PreparedAction] = []
        for token in tokens {
            let plan = try await api.buildLaunch(LiteAPI.LaunchRequest(action: "claim", token: token))
            actions.append(try prepare(plan, limits: [:], classes: [.launchClaim, .restore], ops: [], title: tr("Claim"), section: .launch,
                                       reference: "stellar:launch/\(token)",
                                       summary: .launchClaim(symbol: code(token))))
        }
        return actions
    }

    /// Testnet's Friendbot: its test XLM for an account that already existed, once per address, ever (the server
    /// refuses a second claim with 429 `faucet_used`). The account is read again whatever the answer, so
    /// `firstFunding.faucet.claimed` says what the server now holds: done after the claim, and after a refusal for a
    /// claim made before or one the server is still settling.
    public func faucet() async throws {
        try await ensureSession()
        do {
            _ = try await api.faucet()
        } catch {
            await refreshAccount()
            throw error
        }
        await refreshAccount()
    }

    /// Whether the account may still claim Friendbot's test XLM: testnet, the account read, and its claim not made.
    /// False while unknown: the offer shows only once the server says it is open.
    public var canClaimFriendbot: Bool {
        isTestnet && account?.firstFunding?.faucet?.claimed == false
    }

    /// Uploads a photo, a video or a cover frame to DyorHQ's media storage; its URL. A profile photo goes the same way
    /// (`ProfileStore.setAvatar(jpeg:)`).
    func upload(_ data: Data, contentType: String) async throws -> String {
        let ticket = try await api.uploadTicket(contentType: contentType, bytes: data.count)
        try await api.upload(data, contentType: contentType, to: ticket)
        return ticket.publicUrl
    }

    /// Before an action is built: a session (`LiteSession.ensureSession`).
    func ensureSession() async throws {
        guard let session else { throw LiteAPIError.notSignedIn }
        try await session.ensureSession()
    }

    /// The plan, priced on the phone: a step above the pinned caps throws here, so the review never shows a fee the
    /// run would refuse. `bindings`: what the user's form computed and typed besides the spends (the minimums, the
    /// destination and memo); a step already built that names other ones throws here too, and the run holds every step
    /// to them (`PlanRunner.run`). `classes` and `ops`: the fee classes the action's steps may be and the classic
    /// operations they may hold (`PlanBindings.classes`, `.ops`), from the action itself, never the plan. `names`: an
    /// asset the screen named (`PreparedAction.names`), by its code.
    func prepare(_ plan: PlanView, limits: [String: Int64], spendNames: [String: LiteSpendName] = [:], bindings: PlanBindings = .none,
                 classes: Set<FeeClass>, ops: Set<PlanBindings.Op>, title: String, titles: [String: String] = [:], section: LiteSection,
                 reference: String?, summary: LiteActionSummary, names: [String: String] = [:]) throws -> PreparedAction {
        var bindings = bindings
        bindings.classes = classes
        bindings.ops = ops
        try Self.checkBuilt(plan, bindings: bindings, user: address, pinned: env.pinned)
        let fees = try PlanFees(plan: plan, pinned: env.pinned, estimates: fees)
        let spends = limits.keys.sorted().map { spendNames[$0]?.code ?? (isXLM($0) ? "XLM" : code($0)) }.map { names[$0] ?? $0 }
        return PreparedAction(plan: plan, limits: limits, bindings: bindings, title: title, titles: titles, section: section, reference: reference,
                              fees: fees, summary: summary, spends: spends, names: names, spendNames: spendNames)
    }

    /// The steps the server built already, against `bindings`, in plan order: the review never shows a minimum, a
    /// destination, a memo or a trustline the run would refuse, and a plan whose later step enables what the action
    /// doesn't need is refused before its first step signs. A step not built yet is checked when the run builds it.
    nonisolated static func checkBuilt(_ plan: PlanView, bindings: PlanBindings, user: String, pinned: PinnedContracts) throws {
        // A plan with nothing to sign is never shown for review: the run would refuse it, and nothing would be sent.
        guard !plan.steps.isEmpty else { throw PlanRunner.Failure.refused(step: plan.kind, reason: "the plan has no transaction") }
        guard !PlanBindings.repeatsAStep(plan) else { throw PlanRunner.Failure.refused(step: plan.kind, reason: PlanBindings.repeatedStep) }
        // Every unbuilt step of a kind the action may have, and every restore built and serving the step after it.
        do {
            try bindings.checkPlan(plan) { step in PlanRunner.feeClass(of: step, pinned: pinned) }
        } catch let PlanBindings.Refusal.planStep(index, reason) {
            throw PlanRunner.Failure.refused(step: plan.steps[index].label, reason: reason)
        }
        var check = PlanBindings.Check(bindings, user: user, pinned: pinned)
        let trust = TxVerifier(user: user, pinned: pinned, enables: bindings.enables)
        // Who pays each built step, from its transaction: a starter swap DyorHQ pays is held to the starter's minimums.
        var starters: Set<String> = []
        for step in plan.steps {
            // A step of the action the user confirms: a built one by what its transaction holds and calls, one not built
            // yet by the kind the server names (`checkPlan`; the run reads its transaction once it is built).
            guard let xdr = step.xdr, let intent = step.intent else {
                check.unbuilt()
                continue
            }
            do {
                let envelope = try TransactionEnvelope(base64: xdr)
                let starter = (try? trust.feePayer(envelope, intent: intent, flaggedPayer: step.feePayer)) == .dyorHQ(.starterSwap)
                try check.transaction(envelope.transaction, feeClass: trust.feeClass(envelope.transaction), starter: starter)
                try trust.checkTrustlines(envelope, intent: intent)
                if starter { starters.insert(step.id) }
            } catch let PlanBindings.Refusal.step(reason) {
                throw PlanRunner.Failure.refused(step: step.label, reason: reason)
            } catch let f as VerificationFailure {
                throw PlanRunner.Failure.refused(step: step.label, reason: f.reason)
            } catch let f as PlanRunner.Failure {
                throw f
            } catch {
                throw PlanRunner.Failure.refused(step: step.label, reason: "\(error)")
            }
        }
        for (index, step) in plan.steps.enumerated() {
            guard let intent = step.intent else { continue }
            do {
                try check.step(intent, spends: intent.spend.values.contains { (Int64($0) ?? 1) != 0 }, last: index == plan.steps.count - 1,
                               starter: starters.contains(step.id))
            } catch PlanBindings.Refusal.minimum {
                throw PlanRunner.Failure.minimumNotConfirmed(step: step.label)
            } catch PlanBindings.Refusal.destination {
                throw PlanRunner.Failure.destinationNotConfirmed(step: step.label)
            } catch PlanBindings.Refusal.settings {
                throw PlanRunner.Failure.settingsNotConfirmed(step: step.label)
            }
        }
        // Every step built: the plan pays every recipient confirmed and makes every call the action must, as its run's
        // end would require.
        guard plan.steps.allSatisfy({ $0.xdr != nil && $0.intent != nil }) else { return }
        let last = plan.steps.last?.label ?? plan.kind
        do {
            try check.finish()
        } catch let PlanBindings.Refusal.step(reason) {
            throw PlanRunner.Failure.refused(step: last, reason: reason)
        } catch {
            throw PlanRunner.Failure.destinationNotConfirmed(step: last)
        }
    }

    /// What a swap's steps may be (`PlanBindings.classes`): a trustline for the asset bought, and the call of the venue
    /// the user picked (the quote's best when the screen named none), with a restore of its data. An SDEX swap is
    /// classic and calls no contract, so it has no restore; a venue the app doesn't know adds nothing, so its call is
    /// refused.
    nonisolated static func swapClasses(venue: String) -> Set<FeeClass> {
        switch venue {
        case "soroswap": return [.classic, .swap, .restore]
        case "aquarius": return [.classic, .aquarius, .restore]
        default: return [.classic]
        }
    }

    /// The classic operations a swap's steps may hold (`PlanBindings.ops`): the trustline for the asset bought, and the
    /// path payment only for a swap the user routed through the SDEX. A Soroswap or Aquarius swap goes out through its
    /// own router, never along an SDEX path the server picks; its starter's SDEX route is the starter's alone
    /// (`PlanBindings.starterMinimums`). A venue the app doesn't know gets no path payment either.
    nonisolated static func swapOps(venue: String) -> Set<PlanBindings.Op> {
        venue == "sdex" ? [.changeTrust, .pathPaymentStrictSend] : [.changeTrust]
    }

    /// A swap's minimum as the screen showed it: the route's own (`minOut`), never less than the quoted amount less the
    /// quote's slippage, and never nothing.
    nonisolated static func swapMinimum(quoted: String, minOut: String?, slippageBps: Int) throws -> Int64 {
        let out = Int64(quoted) ?? 0
        let bps = Int64(min(max(slippageBps, 0), 10_000))
        let product = out.multipliedFullWidth(by: 10_000 - bps)
        let floor = out > 0 && product.high < 10_000 ? Int64(10_000).dividingFullWidth(product).quotient : 0
        let least = max(minOut.flatMap { Int64($0) } ?? 0, floor)
        guard least > 0 else { throw PlanRunner.Failure.minimumNotConfirmed(step: tr("Swap")) }
        return least
    }

    /// The memo the user typed, as the server binds it in a send's intent (account.ts `memoOf`): an id as its number, a
    /// hash as 64 lowercase hex characters (from hex or base64), text as typed; nil without one.
    nonisolated static func boundMemo(_ value: String?, type: String?) -> Intent.Memo? {
        guard let value, !value.isEmpty else { return nil }
        switch type ?? "text" {
        case "id":
            return Intent.Memo(type: "id", value: UInt64(value).map(String.init) ?? value)
        case "hash":
            let isHex = value.count == 64 && value.allSatisfy(\.isHexDigit)
            if isHex { return Intent.Memo(type: "hash", value: value.lowercased()) }
            guard let bytes = Data(base64Encoded: value), bytes.count == 32 else { return Intent.Memo(type: "hash", value: value) }
            return Intent.Memo(type: "hash", value: bytes.map { String(format: "%02x", $0) }.joined())
        default:
            return Intent.Memo(type: type ?? "text", value: value)
        }
    }

    /// The key a step's `intent.receive` names an asset by, worked out on the phone rather than taken from the server's
    /// config: a registry asset ("XLM", "USDC") by its contract when the build pins it (the `token` role), else by the
    /// asset contract of its classic asset (native, or CODE:ISSUER); a C… as given; a CODE:ISSUER by its asset contract.
    /// `PlanBindings.anyAsset` when none of these applies, which a swap refuses (`swapPlan`).
    func contract(_ asset: String) -> String {
        spendAsset(id: asset)?.key(network: env.pinned.network)?.contract ?? PlanBindings.anyAsset
    }

    /// A classic asset's contract ("native", or CODE:ISSUER), as Stellar derives it; nil for anything else. A code is 1 to
    /// 12 ASCII letters or digits, as Stellar's asset codes are (`Asset.isCode`): anything else typed or pasted (seven
    /// two-byte letters are 14 bytes, past the 12 an asset code holds) names no asset, and never reaches `AssetContract.id`.
    public nonisolated static func assetContract(_ classic: String, network: StellarNetwork) -> String? {
        if classic == "native" { return AssetContract.id(.native, network: network) }
        let parts = classic.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, Asset.isCode(parts[0]), StrKey.isValid(.accountID, parts[1]) else { return nil }
        return AssetContract.id(.credit(code: parts[0], issuer: parts[1]), network: network)
    }

    // MARK: - Running

    /// Whether running an action asks the user first (Face ID, Touch ID or the passcode; a passkey): a screen may run an
    /// action on its tap only when it does, and otherwise shows the review and waits for Confirm (`LiteSession`).
    public var approvalAuthenticates: Bool { session?.approvalAuthenticates ?? false }

    /// Verifies, signs and sends every step of `action`, within the limits and fees the user confirmed. One approval for
    /// the whole plan (`LiteSession.approve`; `reason` is its prompt, in the current language): Face ID or the passcode
    /// once, whatever App Lock says, or the passkey once, named by the first step's title. It signs each step once, lets the key go at the
    /// last signature, and keeps nothing for the next action. It runs in the store's own task, so it goes on, and the
    /// plan settles once (`LiteSession.onSettled`), even if the sheet that started it closes; a second call for the same
    /// plan waits for the first.
    @discardableResult
    public func run(_ action: PreparedAction, reason: String, onEvent: @escaping @Sendable (PlanRunner.Event) -> Void = { _ in }) async throws -> [TxStatus] {
        if let running = runs[action.id] { return try await running.value }
        let task = Task { try await self.execute(action, reason: reason, onEvent: onEvent) }
        runs[action.id] = task
        defer { runs[action.id] = nil }
        return try await task.value
    }

    private func execute(_ action: PreparedAction, reason: String, onEvent: @escaping @Sendable (PlanRunner.Event) -> Void) async throws -> [TxStatus] {
        guard let session else { throw LiteAPIError.notSignedIn }
        // A step not built yet is built during the run, which needs a session.
        try await ensureSession()
        let approval = try await session.approve(action.plan, reason: reason)
        defer { approval.end() }
        let step = StepTitle()
        let results = try await backend.run(action.plan, user: address, limits: action.limits, bindings: action.bindings, fees: action.fees,
                                            signer: { try await approval.signer(reason: step.title ?? action.title) },
                                            onEvent: { event in
                                                if case let .signing(id, label) = event {
                                                    step.title = action.plan.steps.first { $0.id == id }.map(action.title(of:)) ?? label
                                                }
                                                onEvent(event)
                                            })
        settle(action, results: results)
        return results
    }

    /// A plan went through: said once (`LiteSession.onSettled`), then the figures it changed are read again.
    private func settle(_ action: PreparedAction, results: [TxStatus]) {
        guard settled.insert(action.id).inserted else { return }
        let words = LiteTitles.settled(action.summary, results: results)
        let settledAction = LiteSettledAction(planId: action.id, kind: action.summary.kind, title: words.title, body: words.body,
                                              section: action.section, reference: action.reference ?? Self.reference(action.summary, results: results),
                                              hashes: results.map(\.hash), at: Date())
        session?.onSettled?(settledAction)
        Task { await refreshAfterSettle() }
    }

    /// After any settled action: the account, the holdings, Earn and Portfolio (§8.2.7).
    private func refreshAfterSettle() async {
        async let a: Void = refreshAccount()
        async let h: Void = refreshHoldings()
        async let e: Void = refreshEarn()
        async let p: Void = refreshPortfolios()
        _ = await (a, h, e, p)
    }

    /// A new coin's reference, from what its transaction returned (the coin's contract).
    nonisolated static func reference(_ summary: LiteActionSummary, results: [TxStatus]) -> String? {
        let value = results.last?.returnValue
        switch (summary, value) {
        case (.launchCreate, .string(let token)?) where StrKey.isValid(.contract, token): return "stellar:launch/\(token)"
        case (.launchCreate, _): return "stellar:launch"
        default: return nil
        }
    }

    /// An asset's code (XLM, USDC, a coin's symbol) by its id or contract; never an old server's stand-in.
    func code(_ id: String) -> String {
        let known = [account?.balances.first { $0.asset == id || $0.contract == id }?.code, asset(id)?.code, launchSymbols[id],
                     launches.first { $0.token == id }?.symbol]
        return known.lazy.compactMap(LiteFormat.name).first ?? LiteFormat.short(id)
    }

    /// Whether `id` is a coin of the launchpad, as the server files a swap (plans.ts `sectionOf`: a side its launches
    /// list): one the store read as a launch's (a launch list or page, the holdings, the balances). Any other token
    /// contract makes a plain swap, as every swap is on Monad.
    func isLaunchToken(_ id: String) -> Bool {
        launchSymbols[id] != nil || launches.contains { $0.token == id }
    }

    /// A coin's quote asset (its contract), from the launches read, else its page, read without its candles (the page's
    /// slowest read, and none is needed here).
    private func quoteAsset(of token: String) async throws -> String {
        if let quote = launchQuotes[token] { return quote }
        return try await launchDetail(token, candles: nil).launch.quote
    }

    /// The phone's titles for the steps the server hasn't built yet: they come with an English label only (the server
    /// builds a plan's first step at once and the others as they come up). The plan's main step is its last; the steps
    /// before it enable the asset it needs.
    nonisolated static func unbuilt(_ plan: PlanView, main: String?, before: String?) -> [String: String] {
        var titles: [String: String] = [:]
        for (index, step) in plan.steps.enumerated() where step.intent == nil {
            titles[step.id] = index == plan.steps.count - 1 ? main : before
        }
        return titles
    }
}

/// The title of the step being signed now: what the passkey prompt names.
/// A step's display fields as a store compares them with its own form (`LaunchV2Store.formChanges`). A list reads the same whether the server sends it as an array or as a comma-separated
/// string; a field that is absent or of another kind reads as nil, which never matches a form's value.
struct BoundDisplay {
    private let display: [String: StellarJSON]

    init(_ display: [String: StellarJSON]?) {
        self.display = display ?? [:]
    }

    /// A whole number, sent as a number or as its digits.
    func whole(_ key: String) -> Int? {
        switch display[key] {
        case .number(let n)? where n == n.rounded() && abs(n) < 1e15: Int(n)
        case .string(let s)?: Int(s)
        default: nil
        }
    }

    /// A base-units amount or another figure, as its digits.
    func text(_ key: String) -> String? {
        switch display[key] {
        case .string(let s)?: s
        case .number(let n)? where n == n.rounded() && abs(n) < 1e15: String(Int64(n))
        default: nil
        }
    }

    func flag(_ key: String) -> Bool? {
        switch display[key] {
        case .bool(let b)?: b
        case .string("true")?: true
        case .string("false")?: false
        default: nil
        }
    }

    /// A list of strings: the field read back through its JSON, so an array reads as one.
    func strings(_ key: String) -> [String]? {
        guard display[key] != nil, let data = try? JSONEncoder().encode(display),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        switch object[key] {
        case let list as [Any]:
            let strings = list.compactMap { $0 as? String }
            return strings.count == list.count ? strings : nil
        case let text as String:
            return text.isEmpty ? [] : text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        default:
            return nil
        }
    }
}

private final class StepTitle: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    var title: String? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private extension Optional {
    func asyncMap<T>(_ transform: (Wrapped) async throws -> T) async rethrows -> T? {
        guard let self else { return nil }
        return try await transform(self)
    }
}

extension ISO8601DateFormatter {
    static let liteUI: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

extension String {
    /// A server timestamp (ISO 8601, with or without fractions of a second) as a date.
    var liteDate: Date? { ISO8601DateFormatter.liteUI.date(from: self) ?? ISO8601DateFormatter().date(from: self) }
}
