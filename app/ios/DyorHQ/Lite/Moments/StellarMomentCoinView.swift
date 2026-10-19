// Stellar copy of ios/DyorHQ/Home/HomeView.swift TokenDetailView (42cd8c7 sha256:04028a04a0e6)
// Stellar copy of ios/DyorHQ/Home/HomeView.swift TokenDetailView.launchedOnDyorHQ (42cd8c7 sha256:2cb107cb314c)
// A Stellar Moment's coin page (docs/DESIGN-stellar-parity.md §8.3, §8.11; docs/DESIGN-stellar-contracts-v2.md §21
// "Moment page", "Swap"). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// A v2 Moment's coin, as Monad's token page shows a DyorHQ Moment's coin: its price from its Soroswap pool and its line
/// over the past 24 hours (each trade the API's indexer read from the pool), or "Not trading yet" until the Moment
/// graduates (and for a Moment that expired, that the coin was never made); where it was made, with its Moment, or
/// Monad's warning for a ticker that reads as a listed asset's; the account's balance and its coins as they vest, with
/// Claim; About; and Buy and Sell, which trade on its pool through Swap. Every way to a Moment's coin leads here: the
/// Moment's page (its pool, and the coins owed before graduation), Home's search and holdings (`StellarTokenDetailView`)
/// and a `stellar:coin/<C…>` reference (`StellarDestination.momentCoin`).
struct StellarMomentCoinView: View {
    let coin: String
    @Environment(\.stellarSession) private var session
    @Environment(Router.self) private var router
    /// The coin's market and its Moment, as `/v1/markets/<coin>` answers them: nil until read.
    @State private var detail: StellarMarketDetail?
    @State private var history: [PricePoint] = []
    @State private var loadingHistory = true
    @State private var vesting: StellarMomentVestingV2?
    @State private var failure: String?
    @State private var reloads = 0
    @State private var claiming = false

    /// The coin `coin`; `detail` when its opener has read it already (`StellarTokenDetailView`).
    init(coin: String, detail: StellarMarketDetail? = nil) {
        self.coin = coin
        _detail = State(initialValue: detail?.row.contract == coin ? detail : nil)
    }

    private var store: LiteStore? { session?.store }
    private var row: StellarMarketRow? { detail?.row }
    private var moment: StellarMomentRowV2? { detail?.moment }
    private var symbol: String { row?.code ?? moment?.symbol ?? StellarAccountID(coin)?.short ?? coin }
    /// Its Moment hasn't graduated (or its pool couldn't be read): no market, no price and no chart.
    private var notTradingYet: Bool { StellarMomentCoinText.notTradingYet(detail) }
    /// Its Moment expired before graduating: the coin was never made, and its address names no contract.
    private var neverMade: Bool { StellarMomentCoinText.neverMade(detail) }
    /// Its ticker reads as a listed asset's: Monad's warning in place of where it was made.
    private var isImitation: Bool { row.map(StellarMomentCoinText.isImitation) == true }
    /// The account's coins, as its balances last read them.
    private var balance: Int64 { StellarMomentCoinText.balance(of: coin, in: store?.account) }
    private var claimable: String { vesting?.claimable.total ?? "0" }

    var body: some View {
        List {
            if let row {
                headerSection(row)
                if isImitation {
                    imitationSection(row)
                } else if let moment {
                    launchedOnDyorHQ(moment)
                }
                if balance > 0 {
                    Section("Your Balance") {
                        LabeledContent("Amount") { Text(verbatim: StellarMomentText.coins(String(balance), symbol: symbol)).monospacedDigit() }
                        LabeledContent("Value") {
                            if notTradingYet { Text("Not trading yet").foregroundStyle(.secondary) } else { USDText(value: StellarMomentCoinText.value(balance, priceUsd: row.priceUsd)) }
                        }
                    }
                }
                coinsSection
                Section("About") {
                    LabeledContent("Name", value: row.name)
                    if !neverMade, let contract = StellarAccountID(coin) { StellarAddressRow(title: "Contract", address: contract) }
                    LabeledContent("Decimals", value: String(row.decimals))
                }
                tradeSection(row)
            } else if let failure {
                Section {
                    InlineError(message: failure)
                    Button("Try Again", systemImage: "arrow.clockwise") { reloads += 1 }
                }
            } else {
                Section { HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Loading…").foregroundStyle(.secondary) } }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(Text(verbatim: symbol))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task(id: "\(reloads)-\(session?.address ?? "")") { await load() }
        .sheet(isPresented: $claiming) { claimSheet }
    }

    // MARK: Sections

    private func headerSection(_ row: StellarMarketRow) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 10) {
                    StellarTokenLogo.init(symbol: row.code, image: row.image, size: 44)
                    if neverMade {
                        Text("Expired").font(.system(.title2, design: .rounded).weight(.semibold)).foregroundStyle(.secondary)
                    } else if notTradingYet {
                        Text("Not trading yet").font(.system(.title2, design: .rounded).weight(.semibold)).foregroundStyle(.secondary)
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            USDText(price: row.priceUsd, font: .system(.largeTitle, design: .rounded).weight(.semibold))
                            if row.isNew { StellarTokenBadge(.new) } else { StellarChangeBadge(value: row.change24h.map { $0 * 100 }) }
                        }
                    }
                }
                if neverMade {
                    Paragraph(LocalizedStringResource("Its Moment expired before graduating, so this coin was never made and never trades. Collectors keep their editions.", table: "StellarMoments", comment: "On the coin page of a Stellar Moment that expired before graduating: its coin was never created"))
                        .font(.footnote).foregroundStyle(.secondary)
                } else if notTradingYet {
                    Paragraph("Its Moment hasn't graduated yet, so the coin has no market. It trades once the Moment graduates.").font(.footnote).foregroundStyle(.secondary)
                } else {
                    if let price = row.priceSource.quotePrice, let quote = row.priceSource.quote {
                        // A coin's price in its pool's other asset, then where it trades: "0.00000029 USDC · Soroswap".
                        Text(verbatim: "\(StellarMomentCoinText.quotePrice(price)) \(quote) · Soroswap").font(.footnote).monospacedDigit().foregroundStyle(.secondary)
                    }
                    Text("Past 24 hours").font(.footnote).foregroundStyle(.secondary)
                    StellarPriceChart(points: history, isLoading: loadingHistory, tint: StellarMomentCoinText.tint(history))
                        .frame(height: 180)
                }
            }
            .padding(.vertical, 6)
        }
    }

    /// A coin whose ticker reads as a listed asset's (anyone can publish a Moment on the contract with any ticker): Monad's
    /// look-alike warning, which keeps its place whatever made the coin, a DyorHQ Moment included.
    private func imitationSection(_ row: StellarMarketRow) -> some View {
        Section {
            Label {
                Text("Not the real \(StellarMomentCoinText.imitated(row))", tableName: "StellarCommon", comment: "[tight] A warning badge on a Stellar look-alike token: the value is the code it imitates (USDC), never translated")
            } icon: {
                Image(systemName: "exclamationmark.shield")
            }
            .font(.subheadline.weight(.semibold)).foregroundStyle(Color.attention)
            Paragraph("This token carries the name of another token but is a different contract. Check the contract below before you trade it, and never follow a link or site its name points to.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    /// Where the coin was made: DyorHQ Moments, its Moment's phase and creator, and the Moment itself (Monad's "Open the
    /// Moment"), over the Moments tab.
    private func launchedOnDyorHQ(_ moment: StellarMomentRowV2) -> some View {
        Section {
            LabeledContent("Made on", value: tr("DyorHQ Moments"))
            LabeledContent("Phase", value: StellarMomentCoinText.phase(moment.state, deadline: StellarFormat.date(moment.deadline)))
            if let creator = StellarAccountID(moment.creator) { StellarAddressRow(title: "Creator", address: creator) }
            Button("Open the Moment", systemImage: "photo.on.rectangle") {
                Haptics.tap()
                router.openStellar(.momentV2(nft: moment.nft))
            }
        } header: {
            Text("Launched on DyorHQ")
        } footer: {
            Paragraph("Anyone can launch a coin or publish a Moment on DyorHQ: this says where the coin was made, not that DyorHQ vouches for it.")
        }
    }

    /// The account's coins in the Moment as they vest: owed until graduation, then what can be claimed now, what was
    /// claimed and what still vests, with Claim. Nothing for an account that was promised none.
    @ViewBuilder private var coinsSection: some View {
        if let vesting, vesting.vests, let owed = StellarMomentCoinText.owed(vesting) {
            Section {
                if vesting.startsAt == nil {
                    LabeledContent("Coins owed", value: StellarMomentText.coins(owed.total, symbol: symbol))
                } else {
                    let due = (Int64(claimable) ?? 0) > 0
                    LabeledContent("Claimable now") {
                        Text(verbatim: StellarMomentText.coins(claimable, symbol: symbol)).monospacedDigit()
                            .fontWeight(due ? .semibold : .regular).foregroundStyle(due ? Color.brand : .primary)
                    }
                    LabeledContent("Claimed", value: StellarMomentText.coins(owed.claimed, symbol: symbol))
                    LabeledContent("Still vesting", value: StellarMomentText.coins(owed.vesting, symbol: symbol))
                    if due {
                        Button {
                            Haptics.tap()
                            claiming = true
                        } label: {
                            Label(tr("Claim \(StellarMomentText.units(claimable)) $\(symbol)"), systemImage: "arrow.down.circle").fontWeight(.semibold)
                        }
                        .disabled(session?.canSign != true)
                    }
                }
            } header: {
                Text("Your coins")
            } footer: {
                if vesting.startsAt == nil { Paragraph("Coins are minted to you as they vest once the Moment graduates.") }
            }
        }
    }

    /// Buy and Sell, on the coin's pool through Swap, once its Moment graduated; and the coin on StellarExpert, once it
    /// exists (its contract is deployed at graduation).
    private func tradeSection(_ row: StellarMarketRow) -> some View {
        Section {
            if !notTradingYet {
                Button("Buy \(symbol)", systemImage: "arrow.down.left.circle") {
                    Haptics.tap()
                    router.openStellarSwap(sell: "USDC", buy: coin)
                }
                if balance > 0 {
                    Button("Sell \(symbol)", systemImage: "arrow.up.right.circle") {
                        Haptics.tap()
                        router.openStellarSwap(sell: coin, buy: "USDC")
                    }
                }
            }
            if moment?.state == "graduated", let page = StellarAccountID(coin)?.explorerURL() {
                Link(destination: page) {
                    Label { Text("View on StellarExpert", tableName: "StellarCommon") } icon: { Image(systemName: "safari") }
                }
            }
        }
    }

    // MARK: Claim

    @ViewBuilder private var claimSheet: some View {
        if let store, let moment {
            StellarConfirmationSheet(
                title: "Claim \(symbol)", confirmTitle: "Claim",
                build: {
                    try await MomentsV2Store(store: store).claimPlan(nft: moment.nft, name: moment.title ?? moment.name, symbol: moment.symbol, title: tr("Claim"))
                },
                onDone: { reloads += 1 }, onCompleted: { _ in reloads += 1 }
            ) {
                DetailRow("Claimable", verbatim: StellarMomentText.coins(claimable, symbol: symbol))
            }
        }
    }

    // MARK: Loading

    /// The coin's market and its Moment first, then side by side its price line, the account's vesting in the Moment and
    /// its balances, each shown as it lands.
    private func load() async {
        guard let session else { return }
        do {
            detail = try await session.publicReads.market(coin)
            failure = nil
        } catch {
            if !Task.isCancelled, detail == nil { failure = LiteErrorText.describe(error) }
            return
        }
        async let line: Void = loadHistory(session.publicReads)
        async let coins: Void = loadVesting()
        async let account: Void = refreshAccount()
        _ = await (line, coins, account)
    }

    private func refreshAccount() async {
        await store?.refreshAccount()
    }

    private func loadHistory(_ reads: LitePublicReads) async {
        defer { loadingHistory = false }
        guard !notTradingYet else { history = []; return }
        if let read = try? await reads.history(coin, range: .day) { history = StellarMomentCoinText.points(read) }
    }

    private func loadVesting() async {
        guard let store, let nft = moment?.nft else { return }
        vesting = try? await MomentsV2Store(store: store).vesting(nft)
    }
}

/// What a Moment's coin page shows, from what it read: whether the coin trades, the account's balance and coins, its
/// value, its phase and its price line.
enum StellarMomentCoinText {
    /// No market: a coin whose Moment hasn't graduated, or whose pool couldn't be read. A pool priced in USDC with USDC's
    /// dollar price unknown still trades: its price shows in USDC, and Buy and Sell stay.
    static func notTradingYet(_ detail: StellarMarketDetail?) -> Bool {
        guard let detail else { return false }
        return detail.moment?.state != "graduated" || detail.row.priceSource.kind != "pool"
    }

    /// A coin whose Moment expired before graduating: it was never made (a Moment's coin is created at graduation), so it
    /// never trades.
    static func neverMade(_ detail: StellarMarketDetail?) -> Bool {
        detail?.moment?.state == "expired"
    }

    /// A coin whose ticker reads as a listed asset's, as the server says (`lookAlike`: the Moments contract takes any
    /// ticker, so a Moment published on it directly can be called USDC).
    static func isImitation(_ row: StellarMarketRow) -> Bool {
        row.badges.contains("lookAlike")
    }

    /// The code a look-alike reads as, which its warning names: the server's (`imitates`: "U5DC" reads as USDC), else its
    /// own code, from a server that doesn't name it.
    static func imitated(_ row: StellarMarketRow) -> String {
        row.imitates ?? row.code
    }

    /// The account's coins (base units) as its balances list them; 0 when they don't.
    static func balance(of coin: String, in account: AccountView?) -> Int64 {
        account?.balances.first { $0.asset == coin || $0.contract == coin }?.units ?? 0
    }

    /// `units` of a 7-decimal coin at `priceUsd` a coin, in dollars; nil without a price.
    static func value(_ units: Int64, priceUsd: Double?) -> Double? {
        priceUsd.map { Double(units) / 1e7 * $0 }
    }

    /// The account's coins in the Moment, collector's and creator's together: promised, claimed, and still to vest after
    /// what is claimable now; nil when it was promised none.
    static func owed(_ vesting: StellarMomentVestingV2) -> (total: String, claimed: String, vesting: String)? {
        let sides = [vesting.collector, vesting.creator].compactMap { $0 }
        let total = sides.reduce(Int64(0)) { $0 + (Int64($1.total) ?? 0) }
        guard total > 0 else { return nil }
        let claimed = sides.reduce(Int64(0)) { $0 + (Int64($1.claimed) ?? 0) }
        let vested = sides.reduce(Int64(0)) { $0 + (Int64($1.vested) ?? 0) }
        return (String(total), String(claimed), String(max(0, total - vested)))
    }

    /// The phase a Moment's coin page names, Monad's words: Collecting, Window closed, Graduation pending, Graduated,
    /// Expired.
    static func phase(_ state: String, deadline: Date? = nil, now: Date = Date()) -> String {
        switch state {
        case "graduated": tr("Graduated")
        case "graduation_pending": tr("Graduation pending")
        case "expired": tr("Expired")
        default: deadline.map { $0 <= now } == true ? tr("Window closed") : tr("Collecting")
        }
    }

    /// The price line, oldest first, as the chart draws it.
    static func points(_ history: StellarPriceHistory) -> [PricePoint] {
        history.points.compactMap { point in StellarFormat.date(point.t).map { (time: $0, usd: point.usd) } }
            .enumerated().map { PricePoint(block: UInt64($0.offset), time: $0.element.time, usd: $0.element.usd) }
    }

    /// The line's colour: down in the negative colour, else the positive one.
    static func tint(_ points: [PricePoint]) -> Color {
        guard let first = points.first?.usd, let last = points.last?.usd else { return .positive }
        return last < first ? .negative : .positive
    }

    /// A coin's price in its pool's other asset, as the app writes prices: a dust price in leading-zero notation
    /// ("0.0₆2916").
    static func quotePrice(_ text: String) -> String {
        guard let value = Double(text), value > 0 else { return text }
        return NumberStyle.number(value)
    }
}
#endif
