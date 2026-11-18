// Stellar copy of ios/DyorHQ/Home/TransferSheet.swift TransferSheet (42cd8c7 sha256:c9f43374241a)
// Transfer between Spot and Earn on Stellar (docs/DESIGN-stellar-parity.md §8.8.4). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import BigInt
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// Which way a transfer goes: from Spot into Earn, or back.
enum StellarTransferDirection {
    case toEarn, toSpot

    /// The direction switch's segment: "Spot → Earn" or "Earn → Spot".
    var label: String {
        switch self {
        case .toEarn: liteTr(LocalizedStringResource("Spot → Earn", table: "StellarWallet", comment: "[tight] Transfer on Stellar: a segment of the direction switch, moving an asset from the wallet (Spot) into a Blend lending market (Earn)"))
        case .toSpot: liteTr(LocalizedStringResource("Earn → Spot", table: "StellarWallet", comment: "[tight] Transfer on Stellar: a segment of the direction switch, withdrawing an asset from a Blend lending market (Earn) back to the wallet (Spot)"))
        }
    }
}

/// What stands in the way of a transfer, in words the user can act on.
enum StellarTransferProblem: Equatable {
    /// The pool is frozen: Blend takes no deposits in it.
    case frozen
    /// More than the wallet can move: its balance, or for XLM what its minimum balance leaves. `code`: the asset as the
    /// sheet names it (its code, or Blend's test USDC by name).
    case moreThanWallet(units: Int64, code: String, decimals: Int)
    case moreThanSupplied
    /// More than the pool has free (supplied less borrowed) right now.
    case notEnoughFree

    var text: String {
        switch self {
        case .frozen:
            return liteTr(LocalizedStringResource("Deposits are paused in this pool.", table: "StellarWallet", comment: "Transfer on Stellar, Spot → Earn: the Blend pool is frozen, so it takes no deposits; withdrawals still work"))
        case let .moreThanWallet(units, code, decimals):
            return tr("More than your \(StellarFormat.units(units, decimals: decimals)) \(code).")
        case .moreThanSupplied:
            return liteTr(LocalizedStringResource("More than you have supplied.", table: "StellarWallet", comment: "Transfer on Stellar, Earn → Spot: the amount is more than the user supplied to this market"))
        case .notEnoughFree:
            return liteTr(LocalizedStringResource("The pool doesn't have that much free to withdraw right now.", table: "StellarWallet", comment: "Transfer on Stellar, Earn → Spot: borrowers hold too much of the market's supply for this withdrawal right now"))
        }
    }
}

/// A transfer's rules: what Spot → Earn and Earn → Spot can move, and what stops them.
enum StellarTransferCheck {
    /// A pool Blend has frozen: no deposits (borrowing and withdrawals aside). A pool on ice still takes deposits.
    static func isFrozen(_ market: EarnMarket) -> Bool { market.poolStatus == "frozen" }

    /// What the pool has free to withdraw at once, in the asset's base units: supplied less borrowed.
    static func free(_ market: EarnMarket) -> Int64 {
        let utilization = min(max(market.utilization.isFinite ? market.utilization : 1, 0), 1)
        let whole = max(0, market.totalSupplied.isFinite ? market.totalSupplied : 0) * (1 - utilization)
        let units = (whole * pow(10, Double(market.decimals))).rounded(.down)
        return units >= Double(Int64.max) ? .max : Int64(units)
    }

    /// The problem with moving `amount` (base units) of `market`'s asset `direction`, from `wallet` (what Spot can move) or
    /// `supplied` (what the user supplied); nil when it can go. A frozen pool says so before any amount is typed. `name`:
    /// the asset as the sheet names it, the market's code when nil.
    static func problem(_ direction: StellarTransferDirection, amount: Int64, market: EarnMarket, wallet: Int64,
                        supplied: Int64, name: String? = nil) -> StellarTransferProblem? {
        switch direction {
        case .toEarn:
            if isFrozen(market) { return .frozen }
            guard amount > 0 else { return nil }
            return amount > wallet ? .moreThanWallet(units: wallet, code: name ?? market.code, decimals: market.decimals) : nil
        case .toSpot:
            guard amount > 0 else { return nil }
            if amount > supplied { return .moreThanSupplied }
            return amount > free(market) ? .notEnoughFree : nil
        }
    }

    /// What Spot lacks for a deposit of `amount`: the part to swap for first ("Swap for %@"); 0 when it has enough, and
    /// for a withdrawal.
    static func shortfall(_ direction: StellarTransferDirection, amount: Int64, wallet: Int64) -> Int64 {
        direction == .toEarn && amount > wallet ? amount - wallet : 0
    }

    /// The most a transfer can move: for a deposit what Spot can send (for XLM, keeping the step's fee and the minimum
    /// balance: `LiteStore.maxAmount`), for a withdrawal what was supplied, as far as the pool has it free.
    static func maximum(_ direction: StellarTransferDirection, market: EarnMarket, wallet: Int64, supplied: Int64) -> Int64 {
        direction == .toEarn ? wallet : min(supplied, free(market))
    }

    /// The asset DyorHQ lists under the code of a market's own test asset: Circle's USDC beside the USDC Blend's testnet
    /// pool lends (BUSDC, which DyorHQ doesn't list, the server's "testAsset"). Nil for a market whose asset DyorHQ lists,
    /// or one the registry (`assets`) doesn't name.
    static func twin(of market: EarnMarket, in assets: [AssetInfo]) -> AssetInfo? {
        guard let own = assets.first(where: { $0.contract == market.asset }), own.listed != true else { return nil }
        return assets.first { $0.listed == true && $0.code == own.code && $0.id != own.id }
    }

    /// Whether a withdrawal of `amount` takes the whole position (`supplied`, as last read; Max when the pool has it all
    /// free): it then asks Blend for everything, with the interest earned until it goes through, as Earn's Withdraw does
    /// (`StellarEarnModel.takesEverything`), so no dust stays behind; `amount` stays the least it receives. Never a
    /// deposit.
    @MainActor static func takesEverything(_ direction: StellarTransferDirection, amount: Int64, supplied: Int64) -> Bool {
        StellarEarnModel.takesEverything(direction == .toEarn ? .deposit : .withdraw, amount: amount, supplied: supplied)
    }

    /// Max of a withdrawal that took the whole position: the market, and the amount it wrote in the field.
    struct WholePosition: Equatable {
        /// The market's id (`EarnMarket.id`).
        let market: String
        let amount: String
    }

    /// Max of a withdrawal, decided as it is tapped: the whole position (`supplied`, as read then) when the pool has it
    /// all free (`units`, what Max wrote as `text`); nil for a deposit or a Max held to what the pool has free. A later
    /// read raises the position by what it earned meanwhile (Earn and Home read it every 30 s) and never undoes this;
    /// an edit of the amount, another market or the other direction does (the sheet clears it).
    @MainActor static func wholePosition(_ direction: StellarTransferDirection, market: EarnMarket, units: Int64, text: String,
                                         supplied: Int64) -> WholePosition? {
        takesEverything(direction, amount: units, supplied: supplied) ? WholePosition(market: market.id, amount: text) : nil
    }

    /// The review, as Review is tapped: the direction, the market and the amount then, and whether it takes the whole
    /// position: Max decided so for this market and this amount (`max`), or the amount reaches the position as last read.
    /// Fixed then, as Earn's Review is, so a read that lands while it is open, or after it settles, changes neither what
    /// it shows nor what it plans.
    @MainActor static func review(_ direction: StellarTransferDirection, market: EarnMarket, amount: Int64, text: String, supplied: Int64,
                                  max: WholePosition?) -> StellarTransferSheet.Review {
        let atMax = direction == .toSpot && max == WholePosition(market: market.id, amount: text)
        return StellarTransferSheet.Review(direction: direction, market: market, amount: amount,
                                           all: atMax || takesEverything(direction, amount: amount, supplied: supplied))
    }

    /// What the route check's answer says of a swap from the wallet's USDC into a pool's own test asset, as Earn's ticket
    /// reads it (`StellarEarnModel.checkRoute`): a route when the best one brings something; none when no venue can
    /// fill it (`no_route`) or the best brings nothing; nil when the quote couldn't be had (a timeout, a session that
    /// couldn't be renewed, a server error), to be asked again.
    static func route(_ answer: Result<SwapQuote, Error>) -> Bool? {
        switch answer {
        case .success(let quote): return (Int64(quote.best.amountOut) ?? 0) > 0
        case .failure(let error as LiteAPIError) where error.code == "no_route": return false
        case .failure: return nil
        }
    }

    /// How long the route check waits before it asks again after a quote that couldn't be had: Earn's own interval.
    @MainActor static let routeRetry = StellarEarnModel.pollInterval
}

/// Moves an asset between Spot (the wallet) and Earn (Blend's lending markets), as Monad's Transfer moves AUSD between Spot
/// and Perps: Spot → Earn supplies it to the market, Earn → Spot withdraws it back. The market is picked from Earn's
/// (its logo, code and supply APY). A frozen pool takes no deposits; a withdrawal is held to what was supplied and to what
/// the pool has free, and Max of the whole position takes it all, as Earn's Withdraw does, however much a later read
/// says it earned meanwhile. A deposit short of the asset offers "Swap for %@" (Swap, on the Earn tab). Blend's testnet
/// pool lends its own test USDC: its market is "Blend test USDC", where the amount is typed, in every row of the review
/// and in its steps' titles (and so the passkey prompt) too, says it isn't the USDC in the wallet, and offers the swap
/// for it only once a quote from the wallet's USDC found a route (§8.6.3). The pool is named as Earn names it.
struct StellarTransferSheet: View {
    /// A transfer under review: its direction, market and amount are fixed at the tap, as Earn's Review fixes them, so a
    /// read that lands meanwhile can't change what the review shows and the plan does. `all`: a withdrawal of the whole
    /// position, `amount` (what Max showed) the least it receives, with the interest earned until it goes through.
    struct Review: Identifiable {
        let id = UUID()
        let direction: StellarTransferDirection
        let market: EarnMarket
        let amount: Int64
        let all: Bool
    }

    @Environment(\.stellarSession) private var session
    @Environment(\.stellarActions) private var actions
    @Environment(\.dismiss) private var dismiss
    @State private var direction: StellarTransferDirection
    /// The market's id (`EarnMarket.id`), asset contract or code, as asked for; Blend's first when nil or not found.
    @State private var marketID: String?
    @State private var amountText = ""
    @State private var loaded = false
    /// A read that failed: nothing is planned on figures that couldn't be read.
    @State private var loadError: String?
    /// Max of a withdrawal that took the whole position, until the amount, the market or the direction changes.
    @State private var wholePosition: StellarTransferCheck.WholePosition?
    @State private var review: Review?
    /// Whether a swap from the wallet's USDC reaches a test asset's market, by the market's id, once a quote said so.
    @State private var routes: [String: Bool] = [:]

    init(direction: StellarTransferDirection, market: String?) {
        _direction = State(initialValue: direction)
        _marketID = State(initialValue: market)
    }

    private var store: LiteStore? { session?.store }
    private var markets: [EarnMarket] { store?.earnMarkets ?? [] }
    private var market: EarnMarket? {
        markets.first { $0.id == marketID || $0.asset == marketID } ?? markets.first { $0.code == marketID } ?? markets.first
    }
    private var raw: Int64 {
        guard let market else { return 0 }
        return Amount.parse(amountText, decimals: market.decimals).flatMap { Int64(exactly: $0) } ?? 0
    }

    /// The market's asset as the account lists it (the holdings, the account's rows, else the config): its classic form
    /// ("native" for XLM), for its logo and its minimum balance.
    private func classic(of market: EarnMarket) -> String? {
        store?.holdings?.spot.first { $0.contract == market.asset }?.classic
            ?? store?.account?.balances.first { $0.contract == market.asset }?.classic
            ?? store?.asset(market.asset)?.classic
    }

    /// The id Swap names the market's asset by: the registry's ("XLM", "USDC"), else its contract.
    private func swapID(of market: EarnMarket) -> String {
        store?.holdings?.spot.first { $0.contract == market.asset }?.id
            ?? store?.account?.balances.first { $0.contract == market.asset }?.asset
            ?? store?.asset(market.asset)?.id
            ?? market.asset
    }

    /// The listed asset the market's test asset shares its code with (Circle's USDC, for Blend's test USDC); nil for a
    /// market whose asset DyorHQ lists.
    private func twin(of market: EarnMarket) -> AssetInfo? {
        StellarTransferCheck.twin(of: market, in: store?.config?.assets ?? [])
    }

    /// The market's asset as the sheet names it: its code, or "Blend test USDC" for Blend's own test USDC, which shares
    /// the code of the USDC in the wallet.
    private func name(of market: EarnMarket) -> String {
        guard twin(of: market) != nil else { return market.code }
        return liteTr(LocalizedStringResource("Blend test \(market.code)", table: "StellarWallet", comment: "Transfer on Stellar: Blend's own test token, which only its testnet lending pool uses and which shares the code of Circle's USDC. %@ is that code (USDC). Blend and USDC are never translated"))
    }

    /// What Spot can move of the market's asset: for XLM what its minimum balance leaves, else the balance.
    private var wallet: Int64 {
        guard let market, let store else { return 0 }
        if classic(of: market) == "native" {
            return (store.account?.xlm ?? store.holdings?.xlm).flatMap { XLMReserve($0) }?.spendable ?? 0
        }
        if let row = store.holdings?.spot.first(where: { $0.contract == market.asset }) { return row.units }
        return store.account?.balances.first { $0.contract == market.asset }?.units ?? 0
    }

    /// What the user supplied to the market.
    private var supplied: Int64 {
        guard let market else { return 0 }
        let position = store?.holdings?.earn.first { $0.pool == market.pool && $0.asset == market.asset }
        return position.flatMap { Int64($0.supplied) } ?? 0
    }

    private var problem: StellarTransferProblem? {
        guard loaded, let market else { return nil }
        return StellarTransferCheck.problem(direction, amount: raw, market: market, wallet: wallet, supplied: supplied,
                                            name: name(of: market))
    }

    /// The test asset's market to ask a route for, while the sheet supplies to it and holds a session: a quote needs one,
    /// and opening Transfer never asks for the passkey. Nil for any other market, which needs no route check.
    private var routeCheck: String? {
        guard direction == .toEarn, session?.access == .session, let market, twin(of: market) != nil else { return nil }
        return market.id
    }

    private var shortfall: Int64 { loaded ? StellarTransferCheck.shortfall(direction, amount: raw, wallet: wallet) : 0 }

    private var ready: Bool { raw > 0 && loaded && loadError == nil && market != nil && problem == nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Direction", selection: $direction) {
                        ForEach([StellarTransferDirection.toEarn, .toSpot], id: \.self) { Text(verbatim: $0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    .sensoryFeedback(.selection, trigger: direction)
                }
                if let loadError {
                    Section {
                        InlineError(message: loadError)
                        Button("Try Again", systemImage: "arrow.clockwise") { Task { await load() } }
                    }
                }
                Section {
                    marketRow
                    StellarAmountField(title: "0" as String, text: $amountText, code: market.map { name(of: $0) }) {
                        Haptics.selection()
                        guard let market, let store else { return }
                        let wallet = direction == .toEarn
                            ? store.maxAmount(asset: market.asset, stepKind: "blend_submit_deposit")
                            : supplied
                        let units = StellarTransferCheck.maximum(direction, market: market, wallet: wallet, supplied: supplied)
                        amountText = StellarFormat.plain(units: units, decimals: market.decimals)
                        wholePosition = StellarTransferCheck.wholePosition(direction, market: market, units: units, text: amountText, supplied: supplied)
                    }
                    .disabled(market == nil)
                } header: {
                    if direction == .toEarn {
                        Text("Supply to Earn", tableName: "StellarWallet", comment: "Transfer on Stellar, Spot → Earn: the header over the amount supplied to a Blend lending market; also the title of its review")
                    } else {
                        Text("Withdraw to Spot")
                    }
                } footer: {
                    footer
                }
            }
            .navigationTitle(tr("Transfer"))
            .navigationBarTitleDisplayMode(.inline)
            .keyboardDoneButton()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Review") {
                        guard let market else { return }
                        review = StellarTransferCheck.review(direction, market: market, amount: raw, text: amountText, supplied: supplied, max: wholePosition)
                    }
                    .disabled(!ready)
                }
            }
            .onChange(of: amountText) { _, text in
                if wholePosition?.amount != text { wholePosition = nil }
            }
            .onChange(of: direction) { _, _ in wholePosition = nil }
            .onChange(of: marketID) { _, _ in wholePosition = nil }
            .task { await load() }
            .task(id: routeCheck) { await checkRoute() }
            .sheet(item: $review) { review in reviewSheet(review) }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: Rows

    /// The market, as a menu over Earn's: its logo, code, pool and supply APY. A spinner until the markets are read.
    @ViewBuilder private var marketRow: some View {
        if let market {
            Menu {
                ForEach(markets) { option in
                    Button {
                        Haptics.selection()
                        marketID = option.id
                    } label: {
                        if option.id == market.id {
                            Label { apyText(option) } icon: { Image(systemName: "checkmark") }
                        } else {
                            apyText(option)
                        }
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    // By its issuer (`classic`), never by its code; through `init`, as on Send (DyorCoinWiringTests).
                    StellarTokenLogo.init(symbol: market.code, classic: classic(of: market), size: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        // Concrete colours: a menu's label draws its hierarchical styles in the tint.
                        HStack(spacing: 6) {
                            Text(verbatim: market.code).font(.headline).foregroundStyle(Color.primary)
                            if twin(of: market) != nil { StellarTokenBadge(.testAsset) }
                        }
                        Text(verbatim: StellarEarnModel.poolLabel(market.poolName)).font(.footnote).foregroundStyle(Color.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Text("\(NumberStyle.percent(market.supplyApyPercent, signed: false)) APY", tableName: "StellarWallet", comment: "[tight] Transfer on Stellar, beside a Blend lending market: the yearly rate supplying it earns. %@ is a percentage (3.10%). APY: annual percentage yield")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.brand)
                        .monospacedDigit()
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color(.tertiaryLabel))
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .accessibilityHint(Text("Changes the market.", tableName: "StellarWallet", comment: "VoiceOver hint on Transfer's market row on Stellar: it opens the list of Earn's markets"))
        } else if loadError == nil {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Reading your balances…").foregroundStyle(.secondary)
            }
        }
    }

    private func apyText(_ market: EarnMarket) -> Text {
        Text("\(name(of: market)) · \(NumberStyle.percent(market.supplyApyPercent, signed: false)) APY", tableName: "StellarWallet", comment: "[tight] Transfer on Stellar, the list of Earn's markets: an asset's code (XLM) or Blend's test USDC by name, then the yearly rate supplying it earns (3.10%). APY: annual percentage yield")
    }

    /// What Spot holds or Earn has supplied, then any problem; for Blend's test USDC, that it isn't the wallet's USDC; and
    /// for a deposit short of the asset, the swap for it (for a test asset, only once a route was found).
    @ViewBuilder private var footer: some View {
        if loadError == nil, loaded, let market {
            let usdc = twin(of: market)
            let label = name(of: market)
            VStack(alignment: .leading, spacing: 8) {
                if direction == .toEarn {
                    Text("In wallet: \(StellarFormat.units(wallet, decimals: market.decimals)) \(label)", tableName: "StellarWallet", comment: "Transfer on Stellar, Spot → Earn: what the wallet can move of the asset. The values are an amount, then the asset's code (XLM, never translated) or Blend's test USDC by name")
                } else {
                    Text("Supplied: \(StellarFormat.units(supplied, decimals: market.decimals)) \(label)", tableName: "StellarWallet", comment: "Transfer on Stellar, Earn → Spot: what the user supplied to the market. The values are an amount, then the asset's code (XLM, never translated) or Blend's test USDC by name")
                }
                if let problem {
                    Paragraph(verbatim: problem.text).foregroundStyle(Color.attention)
                }
                if let usdc {
                    Paragraph(LocalizedStringResource("On testnet, Blend's pool uses its own test \(market.code), not the \(usdc.code) in your wallet.", table: "StellarWallet", comment: "Transfer on Stellar's test network, under Blend's test USDC market: Blend's testnet pool lends a test token of its own that shares the code of the USDC the wallet holds (Circle's). Both values are that code (USDC). Blend and USDC are never translated"))
                        .foregroundStyle(.secondary)
                }
                if shortfall > 0, problem != .frozen, usdc == nil || routes[market.id] == true {
                    Button {
                        Haptics.tap()
                        let buy = swapID(of: market)
                        dismiss()
                        actions.openSwap(sell: usdc?.id, buy: buy)
                    } label: {
                        Text("Swap for \(label)", tableName: "StellarWallet", comment: "Transfer on Stellar, Spot → Earn, when the wallet holds less of the asset than the amount: opens Swap to buy it. %@ is the asset's code (USDC, never translated) or Blend's test USDC by name")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: Review

    /// Supply to Earn or Withdraw to Spot, as `review` fixed it at the tap: the plan the server builds (Blend's submit,
    /// from and to this account, which the phone checks), with the market and its rate, in Earn's review rows. A
    /// withdrawal of the whole position asks for everything, as Earn's does. The plan's own rows (You pay, Minimum), its
    /// steps' titles (the Progress rows, the passkey prompt) and its notification name the asset as this sheet does:
    /// Blend's test USDC by that name, never as the wallet's USDC.
    private func reviewSheet(_ review: Review) -> some View {
        let store = store
        let deposit = review.direction == .toEarn
        let market = review.market
        // Its decimals as the build pins the asset, which the plan's cap is keyed by (the plan is refused unless they are
        // the market's); the name, Blend's test USDC's own where it shares Circle's code.
        let shown = StellarBoundRows.Name(code: name(of: market), decimals: store?.pinnedName(market.asset)?.decimals ?? market.decimals)
        return StellarConfirmationSheet(
            title: deposit
                ? LocalizedStringResource("Supply to Earn", table: "StellarWallet", comment: "Transfer on Stellar, Spot → Earn: the header over the amount supplied to a Blend lending market; also the title of its review")
                : "Withdraw to Spot",
            confirmTitle: deposit ? "Deposit" : "Withdraw",
            build: {
                guard let store else { throw LiteAPIError.notSignedIn }
                return try await store.earnPlan(deposit: deposit, market: market, amount: review.amount, all: review.all, name: shown.code)
            },
            onDone: { dismiss() },
            named: [market.asset: shown]
        ) {
            DetailRow("Amount", verbatim: StellarFormat.amount(review.amount, code: shown.code, decimals: shown.decimals))
            if review.all {
                Text("Your whole position, with what it earns until the withdrawal goes through.", tableName: "StellarEarn", comment: "Stellar Earn's withdrawal review, under the amount, when the whole position is withdrawn: the amount shown is the least that arrives, and the interest earned in the meantime comes too")
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            DetailRow(deposit ? "To" : "From", verbatim: StellarEarnModel.poolLabel(market.poolName)) // not localized: Blend is a protocol's name, the pool's is its own
            DetailRow(Text("Supply APY", tableName: "StellarWallet", comment: "The Stellar review of a transfer to or from Earn: the yearly rate supplying the Blend market earns. APY: annual percentage yield"),
                      Text(verbatim: NumberStyle.percent(market.supplyApyPercent, signed: false)))
        }
    }

    // MARK: Reading

    /// Earn's markets, the holdings (what was supplied) and the account (its XLM position), side by side. A read that
    /// failed is an error with Try Again, never zero: nothing is planned on figures that couldn't be read.
    private func load() async {
        guard let store else { return }
        loadError = nil
        async let earn: Void = store.refreshEarn()
        async let holdings: Void = store.refreshHoldings()
        async let account: Void = store.refreshAccount()
        _ = await (earn, holdings, account)
        if store.earnMarkets.isEmpty || store.status(.spot) == .failed || store.status(.earn) == .failed {
            loadError = liteTr(LocalizedStringResource("Couldn't read Earn's markets or your balances, so nothing can be planned yet. Check your connection and try again.", table: "StellarWallet", comment: "Transfer on Stellar: the markets, the wallet's balances or what the user supplied couldn't be read"))
        }
        loaded = true
    }

    /// Whether Swap can buy the test asset with the wallet's USDC: a quote of one whole USDC for it (`swapQuote`, which
    /// answers no_route when no venue can fill it). Until a quote finds a route, or when none can fill it, only the
    /// footer shows: the swap is offered only where it can fill. A quote that couldn't be had says nothing either way: it
    /// is asked again while the sheet is open (`StellarTransferCheck.route`), as Earn's ticket asks.
    private func checkRoute() async {
        guard let id = routeCheck, let store, let market, let usdc = twin(of: market) else { return }
        let one = Int64(pow(10, Double(min(max(usdc.decimals, 0), 18))))
        while !Task.isCancelled, routes[id] == nil {
            let answer: Result<SwapQuote, Error>
            do {
                answer = .success(try await store.swapQuote(sell: usdc.id, buy: swapID(of: market), amount: one, slippageBps: 100))
            } catch {
                answer = .failure(error)
            }
            guard !Task.isCancelled else { return }
            if let found = StellarTransferCheck.route(answer) {
                routes[id] = found
                return
            }
            try? await Task.sleep(for: StellarTransferCheck.routeRetry)
        }
    }
}
#endif
