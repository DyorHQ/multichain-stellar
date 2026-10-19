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
/// from, the past 24 hours' chart, a warning for a look-alike or for an asset DyorHQ doesn't list (or where a DyorHQ coin
/// was made), the account's balance (for XLM, what Stellar's minimum balance keeps and what is available), what the asset
/// is, and Swap and StellarExpert.
///
/// A DyorHQ launch's coin, from Home's rows and the search alike, keeps this page, as Monad's does: its price on its
/// curve or in its Soroswap pool, where it was made, its phase and creator, and the way to its launch page on the Launch
/// tab, where a coin still on its curve is bought and sold ("Trade … on its Launch page", never Swap). A DyorHQ Moment's
/// coin has its own page (`StellarMomentCoinView`), opened in this one's place once its market or the search says what
/// it is.
///
/// Figures are public reads (`/v1/markets/:id` and its history) and the account's viewer reads (`LiteStore.account` and
/// `holdings`), so the page fills with or without a session (decision 6). An asset no market lists (an unverified classic
/// asset, or a token found by its contract) is named by the asset search, or by the account's holding of it, and shows no
/// price: a page the search opened knows it at once (`remember`), and any other page reads the search beside the market,
/// never after it.
/// A launch's creator and launchpad come from the search too, read beside its chart when nothing read says them.
struct StellarTokenDetailView: View {
    let asset: String
    @Environment(\.stellarSession) private var session
    @Environment(Router.self) private var router
    @Environment(\.dismiss) private var dismiss
    /// The page's own read of the asset's market: its row and its About.
    @State private var detail: StellarMarketDetail?
    /// What the asset search knows of the asset: an asset no market lists, or a launch's creator and launchpad.
    @State private var found: StellarAssetResult?
    @State private var read: Read = .reading
    @State private var history: [PricePoint] = []
    @State private var loadingHistory = true
    /// Retry reads the page again.
    @State private var reloads = 0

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

    /// What the page says about the asset before anything else, as Monad's token page does: a look-alike's warning, the
    /// Unverified card for an asset DyorHQ doesn't list (`classic`: a classic asset, checked by its issuer; otherwise a
    /// token, checked by its contract), or what Blend's test USDC is, as its row's "Blend test" says.
    enum Warning: Equatable {
        case imitation(String)
        case unverified(classic: Bool)
        case testAsset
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
        Self.warning(row: row, found: found, holding: holding, unlisted: unlisted, classic: classic != nil,
                     launch: store?.holdings?.launch.first { $0.token == id })
    }

    /// What the phone read of the asset as a DyorHQ launch: its market row, the launch board's or a launch page's read, the
    /// account's holding of it, and what the search found.
    private var launch: Launched {
        Launched(row: row, read: store?.launches.first { $0.token == id }, holding: store?.holdings?.launch.first { $0.token == id },
                 found: found, generations: StellarLaunchGenerations.shared.known)
    }

    /// A launch not yet in its pool: it trades on its launch page only.
    private var onCurve: Bool { launch.onCurve }

    /// The account's balance of the asset (base units) and its decimals.
    private var balance: (units: Int64, decimals: Int)? {
        Self.balance(of: id, contract: contract, isXLM: isXLM, account: store?.account, holdings: store?.holdings)
    }

    private var xlm: StellarXLMPosition? { store?.account?.xlm ?? store?.holdings?.xlm }

    // MARK: Body

    var body: some View {
        if Self.isMomentCoin(detail: detail, row: row, found: found) {
            // Its own page, with the market read here when there is one: it isn't read again.
            StellarMomentCoinView(coin: detail?.row.contract ?? found?.contract ?? asset, detail: detail)
        } else {
            tokenPage
        }
    }

    /// Whether the asset is a DyorHQ Moment's coin, which opens its own page (`StellarMomentCoinView`): by its market
    /// (`isMomentCoin`), Top Tokens' row of it, or the asset search (kind "moment").
    static func isMomentCoin(detail: StellarMarketDetail?, row: StellarMarketRow?, found: StellarAssetResult?) -> Bool {
        detail?.isMomentCoin == true || row?.kind == "moment" || found?.kind == "moment"
    }

    private var tokenPage: some View {
        Group {
            if resolving {
                // A token's contract the phone has no word on yet: what it is (a launch, a Moment's coin, any other token),
                // read first.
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

    /// A token's contract nothing read yet tells about, while its market is read.
    private var resolving: Bool {
        read == .reading && detail == nil && found == nil
            && !Self.isKnown(asset, markets: session?.publicReads.markets ?? [], holdings: store?.holdings, launches: store?.launches ?? [])
    }

    private var page: some View {
        List {
            priceSection
            if let warning {
                warningSection(warning)
            } else if launch.isLaunch {
                launchSection
            }
            if let balance, balance.units > 0 { balanceSection(balance) }
            aboutSection
            actionsSection
        }
        .listStyle(.insetGrouped)
        .navigationTitle(Text(verbatim: code))
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: Price

    private var priceSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 10) {
                    StellarTokenLogo.init(symbol: code, classic: classic, image: Self.image(row: row, found: found), size: 44)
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

    /// The picture the asset's logo wears: its market row's, else what the search found (a Moment's coin's Moment's
    /// picture), shown only through the media policy (`StellarTokenLogo`).
    static func image(row: StellarMarketRow?, found: StellarAssetResult?) -> String? {
        row?.image ?? found?.image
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
        case .testAsset:
            Section {
                Label {
                    Text("Blend test", tableName: "StellarCommon", comment: "[tight] A badge on Blend's test USDC: a test token only the Blend lending protocol's testnet pool uses, not Circle's USDC. Blend is never translated")
                } icon: {
                    Image(systemName: "testtube.2")
                }
                .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Paragraph(LocalizedStringResource("Only Blend's testnet pool uses this test USDC. It isn't Circle's USDC.", table: "StellarToken", comment: "A Stellar token's page, under “Blend test”, for Blend's test USDC: a test token the Blend lending protocol's testnet pool lends, which is not Circle's USDC. Blend, USDC and Circle are never translated"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    /// The page's warning: a look-alike's first, whatever else it is, named as the code it reads as when the server names
    /// it, then Unverified for an asset DyorHQ doesn't list (a classic trustline outside the registry, a token found by its
    /// contract, or anything no market lists), then Blend's test USDC, from what the server said about it
    /// (`StellarTokenBadge.kind`); none for XLM, the listed registry assets, a launch and a Moment's coin, which say where
    /// they were made instead. The account's holding of a launch coin (`launch`) that says it is a look-alike warns
    /// whatever else was read: anyone can send a launch coin to any account.
    static func warning(row: StellarMarketRow?, found: StellarAssetResult?, holding: StellarHoldings.SpotHolding?, unlisted: Bool,
                        classic: Bool, launch: StellarHoldings.LaunchHolding? = nil) -> Warning? {
        let said: StellarTokenBadge.Kind?
        if let row {
            said = StellarTokenBadge.kind(badges: row.badges, verified: row.verified, code: row.code, imitates: row.imitates)
        } else if let found {
            said = StellarTokenBadge.kind(badges: StellarSearchList.badges(of: found), verified: found.verified, code: found.code,
                                          imitates: found.imitates)
        } else if let holding {
            said = StellarTokenBadge.kind(badges: holding.badges, verified: holding.verified, code: holding.code)
        } else {
            said = unlisted ? .unverified : nil
        }
        if case .imitation(let code)? = said { return .imitation(code) }
        if let launch, launch.lookAlike == true { return .imitation(launch.imitates ?? launch.symbol) }
        switch said {
        case .unverified?: return .unverified(classic: classic)
        case .testAsset?: return .testAsset
        case .imitation?, .launch?, .moment?, .new?, nil: return nil
        }
    }

    /// Where a DyorHQ launch's coin was made, in place of the Unverified card, as Monad's token page says it
    /// (`launchedOnDyorHQ`): the launchpad (the retired v1 one or Stellar's live one, once known), the coin's phase, its
    /// creator, and the way to its launch page.
    private var launchSection: some View {
        Section {
            if let retired = launch.retired {
                LabeledContent("Made on", value: retired ? tr("A retired DyorHQ launchpad") : liteTr(LocalizedStringResource("The DyorHQ launchpad on Stellar", table: "StellarToken", comment: "A Stellar launch coin's page, “Made on” in “Launched on DyorHQ”: the coin was launched on DyorHQ's live launchpad on the Stellar network. DyorHQ and Stellar are never translated")))
            }
            if let phase = launch.phase.flatMap(Self.phaseTitle) { LabeledContent("Phase", value: phase) }
            if let creator = launch.creator.flatMap(StellarAccountID.init) { StellarAddressRow(title: "Creator", address: creator) }
            Button("Open the Launch Page", systemImage: "arrow.up.right.circle") { openLaunchPage() }
        } header: {
            Text("Launched on DyorHQ")
        } footer: {
            Paragraph("Anyone can launch a coin or publish a Moment on DyorHQ: this says where the coin was made, not that DyorHQ vouches for it.")
        }
    }

    /// A launch's phase as its page says it: on its curve, or graduated to its Soroswap pool (§8.3); full and waiting to
    /// graduate, or in refund mode, as Monad names those; nil for one the app doesn't know.
    static func phaseTitle(_ phase: String) -> String? {
        switch phase {
        case "curve": return liteTr(LocalizedStringResource("On its curve", table: "StellarToken", comment: "[tight] A Stellar launch coin's page, its phase in “Launched on DyorHQ”: the coin still trades on its bonding curve"))
        case "graduated": return liteTr(LocalizedStringResource("Graduated to Soroswap", table: "StellarToken", comment: "[tight] A Stellar launch coin's page, its phase in “Launched on DyorHQ”: the coin left its bonding curve and trades in its Soroswap pool. Soroswap is never translated"))
        case "completed": return LaunchPhase.migrating.title
        case "rescued": return LaunchPhase.refund.title
        default: return nil
        }
    }

    /// The coin's launch page on the Launch tab, as Monad's token page opens it: this page stays on Home's stack, as
    /// Monad's does (only Swap leaves it, §8.3).
    private func openLaunchPage() {
        router.openStellar(.launch(token: id))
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

    /// The account's balance of an asset, in base units, with its decimals, by id or contract: XLM's whole balance; a
    /// DyorHQ coin's as its holdings list it (the launch's, or the Moment coin's in the account), which My Holdings and
    /// the search show, else its row in the account's balances; any other asset's row in the account's balances, else
    /// its holdings'. Nil when the account doesn't hold it.
    static func balance(of id: String, contract: String?, isXLM: Bool, account: AccountView?, holdings: StellarHoldings?) -> (units: Int64, decimals: Int)? {
        if isXLM, let xlm = account?.xlm ?? holdings?.xlm, let units = Int64(xlm.balance) { return (units, StellarFormat.decimals) }
        func same(_ asset: String, _ token: String) -> Bool { asset == id || (contract != nil && token == contract) }
        if let coin = holdings?.launch.first(where: { same($0.token, $0.token) }), let units = Int64(coin.balance) { return (units, StellarFormat.decimals) }
        // A Moment's holding with no coin in the account (only editions, or coins owed) leaves it to the balances.
        if let moment = holdings?.moments.holdings?.first(where: { $0.coin.map { same($0, $0) } ?? false }),
           let units = Int64(moment.balance), units > 0 { return (units, StellarFormat.decimals) }
        if let row = account?.balances.first(where: { same($0.asset, $0.contract) }) { return (row.units, row.decimals) }
        if let row = holdings?.spot.first(where: { same($0.id, $0.contract) }) { return (row.units, row.decimals) }
        return nil
    }

    // MARK: About

    /// The asset's decimals for About: its market's, else its row's or the account's holding's, else what the asset
    /// search said (a token found by its contract, a Moment's coin), else a classic asset's 7, and a Moment's coin's
    /// (moment-coin's DECIMALS) from a server that doesn't say; nil when nothing says (no row rather than a guess).
    static func decimals(about: StellarMarketDetail.About?, row: StellarMarketRow?, holding: StellarHoldings.SpotHolding?,
                         found: StellarAssetResult?, classic: String?) -> Int? {
        about?.decimals ?? row?.decimals ?? holding?.decimals ?? found?.decimals
            ?? (classic != nil || found?.kind == "moment" ? StellarFormat.decimals : nil)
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
                // Never Swap: no venue routes a coin still on its curve. It trades on its launch page, bought and sold there,
                // as Monad's token page says (`launchAction`).
                Button(launchAction.title, systemImage: "arrow.up.right.circle") { openLaunchPage() }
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
        } footer: {
            if onCurve, let notice = launchAction.notice { Paragraph(verbatim: notice) }
        }
    }

    private var launchAction: LaunchAction { Self.launchAction(phase: launch.phase, retired: launch.retired, code: code) }

    /// A launch's coin not yet in its pool: its launch page's button and what the page says under it.
    struct LaunchAction: Equatable {
        let title: String
        let notice: String?
    }

    /// Where a launch's coin trades until it is in its pool, as Monad's token page says it (`CurveRoute.actionTitle` and
    /// `notice`): on its curve, bought and sold on its launch page, or sold only there on the retired v1 launchpad; with
    /// its curve full, nothing until it graduates. In refund mode (a v2 launch's), refunded there, at one fixed rate per
    /// coin for every holder: Monad's line ("sell it back into its curve… at the curve's price") doesn't fit a refund that
    /// is no curve sale, so it is Stellar's own. In a phase nothing says, its launch page, which serves every phase, and
    /// no line.
    static func launchAction(phase: String?, retired: Bool?, code: String) -> LaunchAction {
        switch phase {
        case "rescued":
            return LaunchAction(title: liteTr(LocalizedStringResource("Refund \(code) on its Launch page", table: "StellarToken", comment: "A Stellar launch coin's page, for a coin whose launch is in refund mode: opens its launch page, where holders give their coins back at a fixed rate. The value is the coin's ticker, never translated")),
                                notice: liteTr(LocalizedStringResource("This coin's launch is in refund mode: refund it on its Launch page, at one fixed rate per coin for every holder and with no fees.", table: "StellarToken", comment: "Under the button on a Stellar launch coin's page when its launch is in refund mode: its graduation failed, so every holder can give coins back on its launch page for the same fixed amount per coin, with no fees")))
        case "curve" where retired == true:
            return LaunchAction(title: liteTr(LocalizedStringResource("Sell \(code) on its Launch page", table: "StellarToken", comment: "A Stellar launch coin's page, for a coin on the retired launchpad's bonding curve: opens its launch page, where it can be sold but not bought. The value is the coin's ticker, never translated")),
                                notice: RetiredLaunchpad.sellOnLaunchPage)
        case "curve":
            return LaunchAction(title: liteTr(LocalizedStringResource("Trade \(code) on its Launch page", table: "StellarToken", comment: "A Stellar launch coin's page, for a coin still on its bonding curve: opens its launch page, where it is bought and sold. The value is the coin's ticker, never translated")),
                                notice: LaunchpadCurve.tradeOnLaunchPage)
        case "completed":
            return LaunchAction(title: openLaunchPageTitle(code), notice: retired == true ? RetiredLaunchpad.graduationPending : LaunchpadCurve.graduationPending)
        default:
            return LaunchAction(title: openLaunchPageTitle(code), notice: nil)
        }
    }

    private static func openLaunchPageTitle(_ code: String) -> String {
        liteTr(LocalizedStringResource("Open \(code)'s Launch page", table: "StellarToken", comment: "A Stellar launch coin's page, for a coin that can't be traded on its curve just now (its curve is full and waits to graduate): opens its launch page. The value is the coin's ticker, never translated"))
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

    /// Whether a market might list what the search found (`/v1/markets/:id`): a registry asset, a DyorHQ launch, or a
    /// graduated Moment's coin, priced in its pool as a graduated launch is, once the server lists it; never a classic
    /// asset outside the registry or any other token.
    static func mayHaveMarket(_ found: StellarAssetResult) -> Bool {
        found.kind == "registry" || found.kind == "launch" || found.kind == "moment"
    }

    /// Whether what the phone read already names `asset`, so its page shows at once while it reads: anything that isn't a
    /// token's contract (a registry id, a classic asset), a Top Tokens row, a launch the board or a launch page read, or
    /// one of the account's holdings; false for a contract nothing read tells about.
    static func isKnown(_ asset: String, markets: [StellarMarketRow], holdings: StellarHoldings?, launches: [StellarLaunch]) -> Bool {
        guard StrKey.isValid(.contract, asset) else { return true }
        return markets.contains { $0.id == asset || $0.contract == asset } || launches.contains { $0.token == asset }
            || holdings?.launch.contains { $0.token == asset } == true || holdings?.spot.contains { $0.contract == asset } == true
    }

    /// What the phone read of an asset as a DyorHQ launch's coin, each part from the first that says it: its market row
    /// (Top Tokens', or the page's own read), the launch as the board or a launch page read it, the account's holding of
    /// it, and the asset search; Home's record of the launchpads (`StellarLaunchGenerations`) for its launchpad.
    struct Launched {
        let row: StellarMarketRow?
        let read: StellarLaunch?
        let holding: StellarHoldings.LaunchHolding?
        let found: StellarAssetResult?
        let generations: [String: Int]

        /// A DyorHQ launch's coin (a look-alike included, which its warning names instead).
        var isLaunch: Bool { row?.kind == "launch" || read != nil || holding != nil || found?.kind == "launch" }

        /// "curve", "completed", "graduated" or "rescued"; nil when nothing says.
        var phase: String? {
            row?.launch?.phase ?? read.map { $0.phase ?? ($0.graduated ? "graduated" : $0.completed ? "completed" : "curve") }
                ?? holding?.phase ?? found?.phase
        }

        /// Not yet in its pool: it trades on its launch page only, never in Swap. A launch whose phase nothing says goes
        /// to its launch page too, which serves every phase.
        var onCurve: Bool { isLaunch && phase != "graduated" }

        var creator: String? { read?.creator ?? found?.creator }

        /// Launched on the retired v1 launchpad (true) or launchpad-v2 (false); nil until something says. A board row that
        /// doesn't say is the retired launchpad's, as the board reads it (`StellarLaunchGenerations.record`).
        var retired: Bool? {
            guard isLaunch else { return nil }
            let token = row?.id ?? read?.token ?? holding?.token ?? found?.id
            let generation = read.map { $0.generation ?? 1 } ?? found?.generation ?? token.flatMap { generations[$0] }
            return generation.map { $0 != 2 }
        }

        /// The search has what the page needs of the launch: its creator and its launchpad.
        var isComplete: Bool { creator != nil && retired != nil }
    }

    // MARK: Reading

    /// Reads the asset's market (`readMarket`), then its past 24 hours, and for a launch whose creator or launchpad
    /// nothing read says, the asset search beside them; an asset no market lists is named by the asset search instead. A
    /// Moment's coin's market is all its own page needs from here.
    private func load() async {
        guard let session else { return }
        if read != .reading { read = .reading }
        let market = await Self.readMarket(asset, found: found, holding: holding, session: session)
        if Task.isCancelled { return }
        switch market {
        case .listed(let market):
            detail = market
            read = .listed
            if market.isMomentCoin { return }
            loadingHistory = true
            async let lookedUp = launchLookUp(session)
            let points = (try? await session.publicReads.history(market.row.id, range: .day))?.points ?? []
            if Task.isCancelled { return }
            history = Self.chartPoints(points)
            loadingHistory = false
            if let named = await lookedUp, !Task.isCancelled { found = named }
        case .unlisted(let result):
            found = result ?? found
            read = .unlisted
            loadingHistory = false
        case .failed(let message):
            read = .failed(message)
            loadingHistory = false
        }
    }

    /// What the asset search says of a launch whose creator or launchpad nothing read says: nil for anything else, and
    /// when the search fails (the page then goes without those rows).
    private func launchLookUp(_ session: LiteSession) async -> StellarAssetResult? {
        guard launch.isLaunch, !launch.isComplete else { return nil }
        return try? await Self.lookUp(asset, session: session)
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
    /// `found` as a classic asset or another token has no market and is read no further; a contract or a classic asset
    /// nothing names yet (neither the search nor the account's `holding` of it) is searched for beside its market, never
    /// after its 404, and a market that lists it answers without waiting for that search. A search that failed beside a
    /// 404 fails the read (Retry), never reads as an asset nothing names; a held asset's holding names it.
    static func readMarket(_ asset: String, found: StellarAssetResult?, holding: StellarHoldings.SpotHolding? = nil,
                           session: LiteSession) async -> MarketRead {
        if let found, !mayHaveMarket(found) { return .unlisted(found) }
        let named = found != nil || holding != nil || !(StrKey.isValid(.contract, asset) || isClassicID(asset))
        let search = named ? nil : Task { try await lookUp(asset, session: session) }
        do {
            let market = try await session.publicReads.market(asset)
            search?.cancel()
            return .listed(market)
        } catch LiteAPIError.server(404, _, _, _) {
            do {
                return .unlisted(try await search?.value)
            } catch {
                return .failed(LiteErrorText.describe(error))
            }
        } catch {
            search?.cancel()
            return .failed(LiteErrorText.describe(error))
        }
    }

    /// What the asset search (`StellarSearchList.ask`) says `asset` is; nil when it finds nothing. Throws when the search
    /// couldn't be read.
    static func lookUp(_ asset: String, session: LiteSession) async throws -> StellarAssetResult? {
        let results = try await StellarSearchList.ask(asset, session: session)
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
