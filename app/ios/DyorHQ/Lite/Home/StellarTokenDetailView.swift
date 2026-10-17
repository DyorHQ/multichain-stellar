// Stellar copy of ios/DyorHQ/Home/HomeView.swift TokenDetailView (42cd8c7 sha256:04028a04a0e6)
// A Stellar token's page (docs/DESIGN-stellar-parity.md §8.3). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import BigInt
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// The page of `asset` (a registry id such as "XLM", a classic asset as "CODE:G…", or a token's contract), pushed, laid
/// out as Monad's `TokenDetailView` lays out a Monad token's: the price with its 24h change and where the price comes
/// from, the past 24 hours' chart, a warning for a look-alike or for an asset DyorHQ doesn't list, the account's balance
/// (for XLM, what Stellar's minimum balance keeps and what is available), what the asset is, and Swap and StellarExpert.
///
/// A DyorHQ launch's coin opens its launch page instead (`StellarLaunchDetailView`), the page the Launch board opens,
/// from Home's rows and the search alike: its curve, chart, stats and ticket live there. Only a launch whose ticker
/// imitates another's stays on this page, for its warning, with the way to its launch page.
///
/// Figures are public reads (`/v1/markets/:id` and its history) and the account's viewer reads (`LiteStore.account` and
/// `holdings`), so the page fills with or without a session (decision 6). An asset no market lists (an unverified classic
/// asset, a token found by its contract, or a Moment's coin) is named by the asset search and shows no price: a page the
/// search opened knows it at once (`remember`), and any other page reads the search beside the market, never after it.
struct StellarTokenDetailView: View {
    let asset: String
    @Environment(\.stellarSession) private var session
    @Environment(Router.self) private var router
    @Environment(\.dismiss) private var dismiss
    /// The page's own read of the asset's market: its row and its About.
    @State private var detail: StellarMarketDetail?
    /// What the asset search knows of an asset no market lists.
    @State private var found: StellarAssetResult?
    @State private var read: Read = .reading
    @State private var history: [PricePoint] = []
    @State private var loadingHistory = true
    /// Retry reads the page again.
    @State private var reloads = 0
    /// A look-alike launch's way to its launch page.
    @State private var showLaunch = false
    /// A Moment coin's way to its Moment.
    @State private var showMoment = false

    init(asset: String) {
        self.asset = asset
        _found = State(initialValue: Self.searched[asset])
    }

    /// What the asset search found while the app is open, by each result's id, contract and classic asset: the page of
    /// an asset the search just listed opens on what the search said of it (a launch's page at once, a token no market
    /// lists with no wait), and reads the rest itself.
    static var searched: [String: StellarAssetResult] = [:]
    /// The most results `searched` keeps before it starts again.
    static let searchedLimit = 600

    /// Keeps `results` in `searched`.
    static func remember(_ results: [StellarAssetResult]) {
        if searched.count + 3 * results.count > searchedLimit { searched = [:] }
        for result in results {
            for key in [result.id, result.contract, result.classic].compactMap({ $0 }) { searched[key] = result }
        }
    }

    /// How the page's read of the asset's market went.
    enum Read: Equatable {
        case reading
        /// A market lists it (`detail`).
        case listed
        /// No market lists it (404): an unverified asset, named by the search (`found`) when it could be.
        case unlisted
        case failed(String)
    }

    /// What the page says about the asset before anything else, as Monad's token page does: a look-alike's warning, or the
    /// Unverified card for an asset DyorHQ doesn't list (`classic`: a classic asset, checked by its issuer; otherwise a
    /// token, checked by its contract).
    enum Warning: Equatable {
        case imitation(String)
        case unverified(classic: Bool)
    }

    /// What reads the page again: Retry, and the session's store (a page opened before the session had one).
    private struct Reading: Equatable {
        let reloads: Int
        let store: ObjectIdentifier?
    }

    private var store: LiteStore? { session?.store }
    private var isTestnet: Bool { session?.isTestnet ?? AppNetwork.stellar.isTestnet }

    /// The asset's market row: the page's own read, else Top Tokens' (shown at once while the page reads).
    private var row: StellarMarketRow? { detail?.row ?? session?.publicReads.markets.first { $0.id == asset || $0.contract == asset } }
    /// The account's Spot row of the asset, when it holds it (a zero balance included).
    private var holding: StellarHoldings.SpotHolding? { store?.holdings?.spot.first { $0.id == asset || $0.contract == asset } }

    /// The asset's registry id, or its own id when it has none.
    private var id: String { row?.id ?? found?.id ?? holding?.id ?? asset }
    private var classic: String? { detail?.about.classic ?? row?.classic ?? found?.classic ?? holding?.classic ?? (Self.isClassicID(asset) ? asset : nil) }
    private var contract: String? {
        detail?.about.contract ?? row?.contract ?? found?.contract ?? holding?.contract ?? (StrKey.isValid(.contract, asset) ? asset : nil)
    }
    private var code: String {
        row?.code ?? found?.code ?? holding?.code ?? classic.flatMap(Self.classicCode) ?? StellarAccountID(asset)?.short ?? asset
    }
    private var name: String? { row?.name ?? found?.name ?? holding?.name }
    private var decimals: Int? { Self.decimals(about: detail?.about, row: row, holding: holding, found: found, classic: classic) }
    private var isXLM: Bool { id == "XLM" || classic == "native" }

    /// The issuer of a classic asset other than XLM: the market's About, else the account in its "CODE:G…".
    private var issuer: String? {
        detail?.about.issuer ?? classic.flatMap { $0 == "native" ? nil : $0.split(separator: ":").last.map(String.init) }
    }

    /// No market lists the asset: no price, no chart.
    private var unlisted: Bool { read == .unlisted }

    private var warning: Warning? {
        Self.warning(row: row, found: found, holding: holding, unlisted: unlisted, classic: classic != nil)
    }

    /// A launch (a look-alike's, the only one this page shows) not yet in its pool: it trades on its launch page only.
    private var onCurve: Bool { row.map(Self.isOnCurve) ?? found.map(Self.isOnCurve) ?? false }

    /// A DyorHQ Moment's coin, as the search found it.
    private var momentCoin: StellarAssetResult? { found.flatMap { $0.kind == "moment" && $0.verified ? $0 : nil } }

    /// The account's balance of the asset (base units) and its decimals.
    private var balance: (units: Int64, decimals: Int)? {
        Self.balance(of: id, contract: contract, isXLM: isXLM, account: store?.account, holdings: store?.holdings)
    }

    private var xlm: StellarXLMPosition? { store?.account?.xlm ?? store?.holdings?.xlm }

    // MARK: Body

    var body: some View {
        Group {
            if let launch = launchPage {
                StellarLaunchDetailView(token: launch, launch: store?.launches.first { $0.token == launch })
            } else if resolving {
                // A token's contract the phone has no word on yet: whether it is a launch, which opens its launch page, or
                // another token, read first.
                ProgressView()
                    .controlSize(.large)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemGroupedBackground))
                    .navigationTitle(Text(verbatim: code))
                    .navigationBarTitleDisplayMode(.inline)
            } else {
                page
            }
        }
        .task(id: Reading(reloads: reloads, store: store.map(ObjectIdentifier.init))) { await load() }
    }

    /// The coin whose launch page this page is, for a DyorHQ launch that doesn't imitate another: what the phone read
    /// already (Top Tokens, the account's holdings, the launches) says so, or the page's own read does.
    private var launchPage: String? {
        if let detail { return Self.opensLaunchPage(detail.row) ? detail.row.id : nil }
        if let found, found.kind == "launch", found.verified { return found.id }
        let known = Self.knownLaunch(asset, markets: session?.publicReads.markets ?? [], holdings: store?.holdings,
                                     launches: store?.launches ?? [])
        return known == true ? asset : nil
    }

    /// A token's contract nothing read yet tells about, while its market is read.
    private var resolving: Bool {
        read == .reading && detail == nil && found == nil
            && Self.knownLaunch(asset, markets: session?.publicReads.markets ?? [], holdings: store?.holdings, launches: store?.launches ?? []) == nil
    }

    private var page: some View {
        List {
            priceSection
            if let warning { warningSection(warning) }
            if let momentCoin { momentSection(momentCoin) }
            if let balance, balance.units > 0 { balanceSection(balance) }
            aboutSection
            actionsSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle(Text(verbatim: code))
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $showLaunch) {
            StellarLaunchDetailView(token: id, launch: store?.launches.first { $0.token == id })
        }
        .navigationDestination(isPresented: $showMoment) {
            if let nft = momentCoin?.nft { StellarMomentDetailView(nft: nft) }
        }
    }

    // MARK: Price

    private var priceSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 10) {
                    StellarTokenLogo.init(symbol: code, classic: classic, image: row?.image, size: 44)
                    if unlisted {
                        Text("No market", tableName: "StellarToken", comment: "[tight] A Stellar token's page, in place of its price: DyorHQ lists no market for this token, so it has no price")
                            .font(.system(.title2, design: .rounded).weight(.semibold)).foregroundStyle(.secondary)
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            USDText(price: row?.priceUsd, font: .system(.largeTitle, design: .rounded).weight(.semibold))
                            if row?.isNew == true { StellarTokenBadge(.new) } else { ChangeBadge(value: row?.change24hPercent) }
                        }
                    }
                }
                if let row, let source = Self.sourceLine(row, isTestnet: isTestnet) {
                    Text(verbatim: source).font(.footnote).foregroundStyle(.secondary)
                }
                if unlisted {
                    Paragraph(LocalizedStringResource("DyorHQ lists no market for this token, so it has no price or chart here.", table: "StellarToken", comment: "A Stellar token's page, under “No market”: an asset DyorHQ doesn't list (any Stellar asset or token can be added by its address) has no price and no chart. DyorHQ is never translated"))
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text("Past 24 hours").font(.footnote).foregroundStyle(.secondary)
                    PriceChart(points: history, isLoading: loadingHistory, tint: (row?.change24h ?? 0) < 0 ? Color.negative : Color.positive)
                        .frame(height: 180)
                }
                if case .failed(let message) = read {
                    HStack(alignment: .firstTextBaseline) {
                        InlineError(message: message)
                        Spacer(minLength: 8)
                        Button("Retry") { reloads += 1 }.font(.footnote.weight(.semibold))
                    }
                }
            }
            .padding(.vertical, 6)
        } footer: {
            if isTestnet, !unlisted {
                Paragraph(LocalizedStringResource("Dollar values use mainnet market prices. Testnet assets have no value.", table: "StellarToken", comment: "Under a Stellar token's price on its page: its dollar figures come from real mainnet prices, while testnet assets themselves are worth nothing"))
            }
        }
    }

    /// Where the asset's dollar price comes from (§8.3): a registry asset's reference market (on testnet, mainnet's,
    /// which a testnet asset doesn't have), or a launch's curve or pool, in its quote asset. Nil when the row doesn't say.
    static func sourceLine(_ row: StellarMarketRow, isTestnet: Bool) -> String? {
        let code = row.code
        switch row.priceSource.kind {
        case "reference":
            guard let market = row.priceSource.market, !market.isEmpty else { return nil }
            return isTestnet
                ? liteTr(LocalizedStringResource("Mainnet market price (\(market)). Testnet \(code) has no value.", table: "StellarToken", comment: "A Stellar token's page, under its price on testnet: the dollar price is a real mainnet market's, while the testnet asset is worth nothing. The values are the market (Kraken XLM/USD) and the asset's code (XLM), never translated"))
                : liteTr(LocalizedStringResource("Market price (\(market)).", table: "StellarToken", comment: "A Stellar token's page, under its price on mainnet: where the dollar price comes from. The value is the market (Kraken XLM/USD), never translated"))
        case "curve":
            guard let quote = row.priceSource.quote, !quote.isEmpty else { return nil }
            return liteTr(LocalizedStringResource("Price on its DyorHQ curve, in \(quote).", table: "StellarToken", comment: "A Stellar launch coin's page, under its price: the price is set by its bonding curve on the DyorHQ launchpad. The value is the asset it is priced in (XLM, USDC), never translated. DyorHQ is never translated"))
        case "pool":
            guard let quote = row.priceSource.quote, !quote.isEmpty else { return nil }
            return liteTr(LocalizedStringResource("Price on Soroswap, in \(quote).", table: "StellarToken", comment: "A graduated Stellar launch coin's page, under its price: the price is its Soroswap pool's. The value is the asset it is priced in (XLM, USDC), never translated. Soroswap is never translated"))
        default:
            return nil
        }
    }

    // MARK: Warnings

    @ViewBuilder
    private func warningSection(_ warning: Warning) -> some View {
        switch warning {
        case .imitation(let code):
            // A look-alike keeps its warning, whatever made it (a DyorHQ launch called USDC included).
            Section {
                Label {
                    Text("Not the real \(code)", tableName: "StellarCommon", comment: "[tight] A warning badge on a Stellar look-alike token: the value is the code it imitates (USDC), never translated")
                } icon: {
                    Image(systemName: "exclamationmark.shield")
                }
                .font(.subheadline.weight(.semibold)).foregroundStyle(Color.attention)
                Paragraph(LocalizedStringResource("This token carries the name of another token. Check its contract before you trade it.", table: "StellarToken", comment: "A Stellar token's page, under “Not the real USDC”: a look-alike token named like a listed one"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        case .unverified(let classic):
            Section {
                Label("Unverified token", systemImage: "exclamationmark.shield").font(.subheadline.weight(.semibold)).foregroundStyle(Color.attention)
                Paragraph(classic
                    ? LocalizedStringResource("DyorHQ didn't list this asset. Anyone can issue a Stellar asset with any code, including a real one's. Check the issuer below before you trade it.", table: "StellarToken", comment: "A Stellar token's page, under “Unverified token”, for a classic Stellar asset DyorHQ doesn't list. DyorHQ and Stellar are never translated")
                    : LocalizedStringResource("DyorHQ didn't list this token. Anyone can make a Stellar token with any name, including a real one's. Check the contract below before you trade it.", table: "StellarToken", comment: "A Stellar token's page, under “Unverified token”, for a token contract DyorHQ doesn't list. DyorHQ and Stellar are never translated"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    /// The page's warning: a look-alike's first, whatever else it is, then Unverified for an asset DyorHQ doesn't list
    /// (a classic trustline outside the registry, a token found by its contract, or anything no market lists), from what
    /// the server said about it (`StellarTokenBadge.kind`); none for XLM, the registry's assets and a launch.
    static func warning(row: StellarMarketRow?, found: StellarAssetResult?, holding: StellarHoldings.SpotHolding?, unlisted: Bool,
                        classic: Bool) -> Warning? {
        let said: StellarTokenBadge.Kind?
        if let row {
            said = StellarTokenBadge.kind(badges: row.badges, verified: row.verified, code: row.code)
        } else if let found {
            said = StellarTokenBadge.kind(badges: StellarSearchList.badges(of: found), verified: found.verified, code: found.code)
        } else if let holding {
            said = StellarTokenBadge.kind(badges: holding.badges, verified: holding.verified, code: holding.code)
        } else {
            said = unlisted ? .unverified : nil
        }
        switch said {
        case .imitation(let code)?: return .imitation(code)
        case .unverified?: return .unverified(classic: classic)
        case .launch?, .moment?, .testAsset?, .new?, nil: return nil
        }
    }

    /// Where a Moment's coin was made, in place of the Unverified card, as Monad's token page says it for a DyorHQ coin,
    /// with the way to its Moment.
    private func momentSection(_ coin: StellarAssetResult) -> some View {
        Section {
            LabeledContent("Made on", value: tr("DyorHQ Moments"))
            if coin.nft != nil {
                Button("Open the Moment", systemImage: "photo.on.rectangle") { showMoment = true }
            }
        } header: {
            Text("Launched on DyorHQ")
        } footer: {
            Paragraph("Anyone can launch a coin or publish a Moment on DyorHQ: this says where the coin was made, not that DyorHQ vouches for it.")
        }
    }

    // MARK: Balance

    private func balanceSection(_ balance: (units: Int64, decimals: Int)) -> some View {
        Section {
            LabeledContent("Amount") {
                Text(verbatim: StellarFormat.amount(balance.units, code: code, decimals: balance.decimals)).monospacedDigit()
            }
            LabeledContent("Value") {
                if unlisted {
                    Text("No market", tableName: "StellarToken", comment: "[tight] A Stellar token's page, in place of its price: DyorHQ lists no market for this token, so it has no price").foregroundStyle(.secondary)
                } else {
                    USDText(value: row?.priceUsd.map { Amount.units(BigUInt(balance.units), decimals: balance.decimals) * $0 })
                }
            }
            if isXLM, let xlm, let split = Self.xlmSplit(xlm) {
                LabeledContent {
                    Text(verbatim: StellarFormat.amount(split.locked, code: "XLM")).monospacedDigit()
                } label: {
                    Text("Locked", tableName: "StellarToken", comment: "[tight] The XLM balance on its page, a row label (an adjective): the XLM the Stellar network keeps as the account's minimum balance and for open offers, which can't be spent")
                }
                LabeledContent("Available") { Text(verbatim: StellarFormat.amount(split.available, code: "XLM")).monospacedDigit() }
            }
        } header: {
            Text("Your Balance")
        } footer: {
            if isXLM, let xlm, let split = Self.xlmSplit(xlm), split.locked > 0 {
                let locked = StellarFormat.units(split.locked)
                Paragraph(LocalizedStringResource("Stellar keeps \(locked) XLM of your balance as your account's minimum balance and for open offers. It's returned when you remove an asset or close an offer.", table: "StellarToken", comment: "Under the XLM balance on its page: the part of it the Stellar network keeps (its minimum balance, and XLM held by open offers). The value is an amount (1.5). Stellar and XLM are never translated"))
            }
        }
    }

    /// XLM that Stellar keeps (the minimum balance and what open offers hold) and what the account can spend, in stroops;
    /// nil when the server's figures aren't whole numbers.
    static func xlmSplit(_ xlm: StellarXLMPosition) -> (locked: Int64, available: Int64)? {
        guard let minimum = Int64(xlm.minBalance), let selling = Int64(xlm.sellingLiabilities), let spendable = Int64(xlm.spendable) else { return nil }
        return (minimum + selling, spendable)
    }

    /// The account's balance of an asset, in base units, with its decimals: XLM's whole balance, else its row in the
    /// account's balances or its holdings, by id or contract; nil when the account doesn't hold it.
    static func balance(of id: String, contract: String?, isXLM: Bool, account: AccountView?, holdings: StellarHoldings?) -> (units: Int64, decimals: Int)? {
        if isXLM, let xlm = account?.xlm ?? holdings?.xlm, let units = Int64(xlm.balance) { return (units, StellarFormat.decimals) }
        func same(_ asset: String, _ token: String) -> Bool { asset == id || (contract != nil && token == contract) }
        if let row = account?.balances.first(where: { same($0.asset, $0.contract) }) { return (row.units, row.decimals) }
        if let row = holdings?.spot.first(where: { same($0.id, $0.contract) }) { return (row.units, row.decimals) }
        return nil
    }

    // MARK: About

    /// The asset's decimals for About: its market's, else its row's or the account's holding's, else what the asset
    /// search read of a token found by its contract, else a classic asset's 7; nil when nothing says (no row rather than
    /// a guess).
    static func decimals(about: StellarMarketDetail.About?, row: StellarMarketRow?, holding: StellarHoldings.SpotHolding?,
                         found: StellarAssetResult?, classic: String?) -> Int? {
        about?.decimals ?? row?.decimals ?? holding?.decimals ?? found?.decimals ?? (classic == nil ? nil : StellarFormat.decimals)
    }

    private var aboutSection: some View {
        Section("About") {
            if let name { LabeledContent("Name", value: name) }
            LabeledContent {
                Text(verbatim: code).textSelection(.enabled)
            } label: {
                Text("Code", tableName: "StellarToken", comment: "[tight] A Stellar token's page, About: the asset's code, its ticker (XLM, USDC)")
            }
            if let issuer = issuer.flatMap(StellarAccountID.init) {
                StellarAddressRow(resource: LocalizedStringResource("Issuer", table: "StellarToken", comment: "[tight] A Stellar token's page, About: the Stellar account that issues this classic asset, a G… address"), address: issuer)
            }
            if let contract = contract.flatMap(StellarAccountID.init) {
                StellarAddressRow(title: "Contract", address: contract)
            }
            if let decimals { LabeledContent("Decimals", value: String(decimals)) }
        }
    }

    // MARK: Actions

    private var actionsSection: some View {
        Section {
            if onCurve {
                // Never Swap: no venue routes a coin still on its curve. It trades on its launch page.
                Button {
                    showLaunch = true
                } label: {
                    Label {
                        Text("Buy on its Launch Page", tableName: "StellarToken", comment: "A Stellar launch coin's page: opens its launch page, where a coin still on its bonding curve is bought")
                    } icon: {
                        Image(systemName: "arrow.up.right.circle")
                    }
                }
            } else {
                Button("Swap \(code)", systemImage: "arrow.left.arrow.right") {
                    let pair = Self.swapPair(id)
                    // Off this page, onto the Earn tab's Swap side with the pair set.
                    dismiss()
                    router.openStellarSwap(sell: pair.sell, buy: pair.buy)
                }
            }
            if let page = Self.explorerURL(classic: classic, contract: contract, id: id) {
                Link(destination: page) {
                    Label {
                        Text("View on StellarExpert", tableName: "StellarCommon", comment: "A menu item and a link: opens this address, contract or transaction on StellarExpert, a Stellar block explorer. StellarExpert is never translated")
                    } icon: {
                        Image(systemName: "safari")
                    }
                }
            }
        }
    }

    /// What Swap opens with for an asset: bought with USDC, or USDC bought with XLM.
    static func swapPair(_ id: String) -> (sell: String, buy: String) {
        (id == "USDC" ? "XLM" : "USDC", id)
    }

    /// The asset's page on StellarExpert for the build's pinned network: a classic asset's (XLM's own included), else the
    /// token's contract.
    static func explorerURL(classic: String?, contract: String?, id: String, network: StellarNetwork = LiteGate.pinned.network) -> URL? {
        if let classic, let page = StellarExplorer.asset(classic, network: network) { return page }
        if let contract, let page = StellarExplorer.contract(contract, network: network) { return page }
        return StellarExplorer.asset(id, network: network)
    }

    // MARK: Launches

    /// A launch coin on its curve, or past it and not yet in its pool (graduating, or refunding): it trades on its launch
    /// page only.
    static func isOnCurve(_ row: StellarMarketRow) -> Bool {
        row.kind == "launch" && row.launch?.phase != "graduated"
    }

    /// The same for a launch the search found: one whose phase it doesn't say opens its launch page too, which serves
    /// every phase.
    static func isOnCurve(_ found: StellarAssetResult) -> Bool {
        found.kind == "launch" && found.phase != "graduated"
    }

    /// Whether a market might list what the search found: the server's markets are the registry's assets and DyorHQ's
    /// launches only (`/v1/markets/:id`), never a classic asset, a Moment's coin or any other token.
    static func mayHaveMarket(_ found: StellarAssetResult) -> Bool {
        found.kind == "registry" || found.kind == "launch"
    }

    /// A DyorHQ launch that opens its launch page: every one but a look-alike, which keeps its warning here.
    static func opensLaunchPage(_ row: StellarMarketRow) -> Bool {
        row.kind == "launch" && !row.badges.contains("lookAlike")
    }

    /// Whether what the phone read already says `asset` is a DyorHQ launch that opens its launch page: true for one Top
    /// Tokens lists (never a look-alike) or the account holds, or a launch read that isn't a look-alike; false for a
    /// look-alike, any other market row, or an id that isn't a contract; nil for a contract nothing read tells about.
    static func knownLaunch(_ asset: String, markets: [StellarMarketRow], holdings: StellarHoldings?, launches: [StellarLaunch]) -> Bool? {
        if let row = markets.first(where: { $0.id == asset || $0.contract == asset }) { return opensLaunchPage(row) }
        guard StrKey.isValid(.contract, asset) else { return false }
        if let launch = launches.first(where: { $0.token == asset }) { return launch.lookAlike != true }
        if holdings?.launch.contains(where: { $0.token == asset }) == true { return true }
        if holdings?.spot.contains(where: { $0.contract == asset }) == true { return false }
        return nil
    }

    // MARK: Reading

    /// Reads the asset's market (`readMarket`), then its past 24 hours; an asset no market lists is named by the asset
    /// search instead. A launch's page reads its own.
    private func load() async {
        guard let session, launchPage == nil else { return }
        if read != .reading { read = .reading }
        let market = await Self.readMarket(asset, found: found, session: session)
        if Task.isCancelled { return }
        switch market {
        case .listed(let market):
            detail = market
            read = .listed
            if Self.opensLaunchPage(market.row) { return }
            loadingHistory = true
            let points = (try? await session.publicReads.history(market.row.id, range: .day))?.points ?? []
            if Task.isCancelled { return }
            history = Self.chartPoints(points)
            loadingHistory = false
        case .unlisted(let result):
            found = result ?? found
            read = .unlisted
            loadingHistory = false
        case .failed(let message):
            read = .failed(message)
            loadingHistory = false
        }
    }

    /// What the page's read of a market found.
    enum MarketRead {
        /// A market lists the asset.
        case listed(StellarMarketDetail)
        /// No market lists it: what the asset search says it is, when it said.
        case unlisted(StellarAssetResult?)
        /// The read failed, in the current language.
        case failed(String)
    }

    /// The market of `asset`, or what the asset search says of an asset no market lists, in one wait: an asset the search
    /// `found` as a classic asset, a Moment's coin or another token has no market and is read no further; a contract or a
    /// classic asset nothing names yet is searched for beside its market, never after its 404, and a market that lists it
    /// answers without waiting for that search.
    static func readMarket(_ asset: String, found: StellarAssetResult?, session: LiteSession) async -> MarketRead {
        if let found, !mayHaveMarket(found) { return .unlisted(found) }
        let named = found != nil || !(StrKey.isValid(.contract, asset) || isClassicID(asset))
        let search = named ? nil : Task { await lookUp(asset, session: session) }
        do {
            let market = try await session.publicReads.market(asset)
            search?.cancel()
            return .listed(market)
        } catch LiteAPIError.server(404, _, _, _) {
            return .unlisted(await search?.value)
        } catch {
            search?.cancel()
            return .failed(LiteErrorText.describe(error))
        }
    }

    /// What the asset search (`StellarSearchList.ask`) says `asset` is; nil when it finds nothing.
    static func lookUp(_ asset: String, session: LiteSession) async -> StellarAssetResult? {
        let results = await StellarSearchList.ask(asset, session: session)
        remember(results)
        return results.first { $0.id == asset || $0.contract == asset || $0.classic == asset }
    }

    /// The history's points for the chart, oldest first, numbered in order so points that share a time stay apart.
    static func chartPoints(_ points: [StellarPriceHistory.Point]) -> [PricePoint] {
        points.enumerated().compactMap { index, point in
            guard let time = StellarFormat.date(point.t), point.usd.isFinite, point.usd > 0 else { return nil }
            return PricePoint(block: UInt64(index), time: time, usd: point.usd)
        }
    }

    // MARK: Ids

    /// Whether `id` is a classic asset written "CODE:G…": a 1 to 12 character code and a checked account.
    static func isClassicID(_ id: String) -> Bool {
        let parts = id.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...12).contains(parts[0].count), parts[0].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return false }
        return StrKey.isValid(.accountID, String(parts[1]))
    }

    /// The code of a classic asset written "CODE:G…"; nil for "native" and anything else.
    static func classicCode(_ classic: String) -> String? {
        isClassicID(classic) ? classic.split(separator: ":").first.map(String.init) : nil
    }
}
#endif
