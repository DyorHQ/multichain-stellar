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
    /// More than the wallet can move: its balance, or for XLM what its minimum balance leaves.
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
    /// `supplied` (what the user supplied); nil when it can go. A frozen pool says so before any amount is typed.
    static func problem(_ direction: StellarTransferDirection, amount: Int64, market: EarnMarket, wallet: Int64,
                        supplied: Int64) -> StellarTransferProblem? {
        switch direction {
        case .toEarn:
            if isFrozen(market) { return .frozen }
            guard amount > 0 else { return nil }
            return amount > wallet ? .moreThanWallet(units: wallet, code: market.code, decimals: market.decimals) : nil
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
}

/// Moves an asset between Spot (the wallet) and Earn (Blend's lending markets), as Monad's Transfer moves AUSD between Spot
/// and Perps: Spot → Earn supplies it to the market, Earn → Spot withdraws it back. The market is picked from Earn's
/// (its logo, code and supply APY). A frozen pool takes no deposits; a withdrawal is held to what was supplied and to what
/// the pool has free. A deposit short of the asset offers "Swap for %@" (Swap, on the Earn tab).
struct StellarTransferSheet: View {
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
    @State private var showConfirm = false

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
        return StellarTransferCheck.problem(direction, amount: raw, market: market, wallet: wallet, supplied: supplied)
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
                    StellarAmountField(title: "0" as String, text: $amountText, code: market?.code) {
                        Haptics.selection()
                        guard let market, let store else { return }
                        let wallet = direction == .toEarn
                            ? store.maxAmount(asset: market.asset, stepKind: "blend_submit_deposit")
                            : supplied
                        amountText = StellarFormat.plain(units: StellarTransferCheck.maximum(direction, market: market, wallet: wallet, supplied: supplied),
                                                         decimals: market.decimals)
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
                ToolbarItem(placement: .confirmationAction) { Button("Review") { showConfirm = true }.disabled(!ready) }
            }
            .task { await load() }
            .sheet(isPresented: $showConfirm) {
                if let market { review(market) }
            }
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
                        Text(verbatim: market.code).font(.headline).foregroundStyle(Color.primary)
                        Text(verbatim: "Blend · \(market.poolName)").font(.footnote).foregroundStyle(Color.secondary).lineLimit(1)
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
        Text("\(market.code) · \(NumberStyle.percent(market.supplyApyPercent, signed: false)) APY", tableName: "StellarWallet", comment: "[tight] Transfer on Stellar, the list of Earn's markets: an asset's code (XLM), then the yearly rate supplying it earns (3.10%). APY: annual percentage yield")
    }

    /// What Spot holds or Earn has supplied, then any problem, and for a deposit short of the asset, the swap for it.
    @ViewBuilder private var footer: some View {
        if loadError == nil, loaded, let market {
            VStack(alignment: .leading, spacing: 8) {
                if direction == .toEarn {
                    Text("In wallet: \(StellarFormat.units(wallet, decimals: market.decimals)) \(market.code)", tableName: "StellarWallet", comment: "Transfer on Stellar, Spot → Earn: what the wallet can move of the asset. The values are an amount, then the asset's code (XLM), never translated")
                } else {
                    Text("Supplied: \(StellarFormat.units(supplied, decimals: market.decimals)) \(market.code)", tableName: "StellarWallet", comment: "Transfer on Stellar, Earn → Spot: what the user supplied to the market. The values are an amount, then the asset's code (XLM), never translated")
                }
                if let problem {
                    Paragraph(verbatim: problem.text).foregroundStyle(Color.attention)
                }
                if shortfall > 0, problem != .frozen {
                    Button {
                        Haptics.tap()
                        let buy = swapID(of: market)
                        dismiss()
                        actions.openSwap(buy: buy)
                    } label: {
                        Text("Swap for \(market.code)", tableName: "StellarWallet", comment: "Transfer on Stellar, Spot → Earn, when the wallet holds less of the asset than the amount: opens Swap to buy it. %@ is the asset's code (USDC), never translated")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: Review

    /// Supply to Earn or Withdraw to Spot: the plan the server builds (Blend's submit, from and to this account, which the
    /// phone checks), with the market and its rate.
    private func review(_ market: EarnMarket) -> some View {
        let store = store
        let deposit = direction == .toEarn
        let amount = raw
        return StellarConfirmationSheet(
            title: deposit
                ? LocalizedStringResource("Supply to Earn", table: "StellarWallet", comment: "Transfer on Stellar, Spot → Earn: the header over the amount supplied to a Blend lending market; also the title of its review")
                : "Withdraw to Spot",
            confirmTitle: deposit ? "Deposit" : "Withdraw",
            build: {
                guard let store else { throw LiteAPIError.notSignedIn }
                return try await store.earnPlan(deposit: deposit, market: market, amount: amount)
            },
            onDone: { dismiss() }
        ) {
            DetailRow("Amount", verbatim: StellarFormat.amount(amount, code: market.code, decimals: market.decimals))
            DetailRow(deposit ? "To" : "From", verbatim: "Blend · \(market.poolName)") // not localized: Blend's pool, by its own name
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
}
#endif
