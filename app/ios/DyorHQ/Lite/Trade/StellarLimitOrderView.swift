// Limit orders on the Stellar DEX, from Swap (DyorHQ on Stellar, plan step 3). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// A limit order for Swap's pair, and the account's open orders with a cancel each. Native offers on the Stellar DEX:
/// no DyorHQ fee, the network fee only, and each open order keeps one base reserve of XLM until it fills or is
/// cancelled. Every change is reviewed and signed like any other action: the review shows the plan, and the phone holds
/// the order the server built to the one typed here (`LiteStore.limitOrderPlan`, `PlanBindings.order`).
struct StellarLimitOrderView: View {
    @Environment(\.stellarSession) private var session
    @Environment(\.dismiss) private var dismiss
    /// Swap's pair: what the order gives up and what it gets.
    let sell: StellarSwapToken
    let buy: StellarSwapToken

    @State private var side: Side = .sell
    @State private var amountText = ""
    @State private var priceText = ""
    @State private var reviewing: Review?

    private var store: LiteStore? { session?.store }

    enum Side: String, CaseIterable, Identifiable {
        case sell, buy
        var id: String { rawValue }
    }

    /// One change under review: how to build it and the rows the review shows beside the plan.
    struct Review: Identifiable {
        struct Row: Identifiable {
            let id = UUID()
            let label: LocalizedStringResource
            let value: String
        }
        let id = UUID()
        let title: LocalizedStringResource
        let confirm: LocalizedStringResource
        let rows: [Row]
        let build: () async throws -> PreparedAction
    }

    /// Both sides are Stellar assets (trustlines or XLM): a DyorHQ coin lives only on Soroban and has no offers.
    private var classicPair: Bool { sell.classic != nil && buy.classic != nil && sell.id != buy.id }
    /// What the amount counts: the asset sold, or for a buy the asset bought.
    private var amountCode: String { side == .sell ? sell.code : buy.code }
    /// The price as the network reads it: bought per sold for a sell, paid per bought for a buy.
    private var priceUnit: LocalizedStringResource {
        side == .sell
            ? LocalizedStringResource("\(buy.code) per \(sell.code)", table: "StellarSwap", comment: "A limit order's price field, its unit: how much of the first asset one of the second brings (USDC per XLM). The values are asset codes, never translated")
            : LocalizedStringResource("\(sell.code) per \(buy.code)", table: "StellarSwap", comment: "A limit order's price field, its unit: how much of the first asset one of the second brings (USDC per XLM). The values are asset codes, never translated")
    }
    private var amount: Int64? { StellarAmount.parse(amountText).flatMap { $0 > 0 ? $0 : nil } }
    /// The price as the server reads it: digits and one point, whatever the keyboard's decimal mark.
    private var price: String? {
        let text = priceText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard text.range(of: #"^[0-9]{1,10}(\.[0-9]{1,14})?$"#, options: .regularExpression) != nil,
              let value = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")), value > 0 else { return nil }
        return text
    }

    var body: some View {
        NavigationStack {
            List {
                if classicPair {
                    orderSection
                } else {
                    Section {
                        Paragraph(LocalizedStringResource("Limit orders trade Stellar assets only. Pick two in Swap first.", table: "StellarSwap", comment: "In place of the limit order form when Swap's pair includes a DyorHQ coin, which can't be traded with an order on the Stellar DEX"))
                    }
                }
                openOrdersSection
            }
            .listStyle(.insetGrouped)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(Text(LocalizedStringResource("Limit Order", table: "StellarSwap", comment: "[tight] The title of the screen where a limit order is placed on the Stellar DEX, and of Swap's button that opens it")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Text("Done") }
                }
            }
            .keyboardDoneButton()
            .sheet(item: $reviewing) { review in
                StellarConfirmationSheet(title: review.title, confirmTitle: review.confirm, build: review.build,
                                         onDone: { reviewing = nil },
                                         onCompleted: { _ in Task { await store?.refreshOrders() } }) {
                    ForEach(review.rows) { row in DetailRow(Text(row.label), Text(verbatim: row.value)) }
                }
            }
            .task { await store?.refreshOrders() }
            .refreshable { await store?.refreshOrders() }
        }
    }

    private var orderSection: some View {
        Section {
            Picker(selection: $side) {
                Text(LocalizedStringResource("Sell \(sell.code)", table: "StellarSwap", comment: "[tight] A limit order's side: sell the asset (its code, never translated) at a price you set")).tag(Side.sell)
                Text(LocalizedStringResource("Buy \(buy.code)", table: "StellarSwap", comment: "[tight] A limit order's side: buy the asset (its code, never translated) at a price you set")).tag(Side.buy)
            } label: {
                EmptyView()
            }
            .pickerStyle(.segmented)
            LabeledContent {
                TextField("0" as String, text: $amountText).keyboardType(.decimalPad).multilineTextAlignment(.trailing)
            } label: {
                Text(LocalizedStringResource("Amount (\(amountCode))", table: "StellarSwap", comment: "[tight] A limit order's amount field: how much of the asset (its code, never translated) the order sells or buys"))
            }
            LabeledContent {
                TextField("0" as String, text: $priceText).keyboardType(.decimalPad).multilineTextAlignment(.trailing)
            } label: {
                Text(priceUnit)
            }
            PrimaryButton(title: Text(LocalizedStringResource("Review Order", table: "StellarSwap", comment: "[tight] The button that opens the review of a new limit order")),
                          isDisabled: amount == nil || price == nil || store == nil) { review() }
        } footer: {
            if let reserve = store?.orders.flatMap({ Int64($0.reserveStroops) }) {
                Paragraph(LocalizedStringResource("No DyorHQ fee. Each open order keeps \(StellarFormat.units(reserve, decimals: 7)) XLM until it fills or you cancel it.", table: "StellarSwap", comment: "Under the limit order form: DyorHQ charges nothing for an order on the Stellar DEX, and the network keeps this much of the account's XLM (0.5) for each open order. XLM and DyorHQ are never translated"))
            }
        }
    }

    private var openOrdersSection: some View {
        Section {
            let orders = store?.orders?.orders ?? []
            if orders.isEmpty {
                Paragraph(LocalizedStringResource("No open orders.", table: "StellarSwap", comment: "In place of the list of the account's open limit orders when it has none")).foregroundStyle(.secondary)
            }
            ForEach(orders) { order in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "\(StellarFormat.amount(Int64(order.amount) ?? 0, code: LiteSpendAsset.code(ofClassic: order.selling), decimals: 7))")
                        Text(LocalizedStringResource("at \(order.priceShown) \(LiteSpendAsset.code(ofClassic: order.buying)) each", table: "StellarSwap", comment: "Under an open limit order's amount: the price it sells at, per unit, and the asset it is paid in (its code, never translated)"))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive) { cancel(order) } label: {
                        Text(LocalizedStringResource("Cancel", table: "StellarSwap", comment: "[tight] The button beside an open limit order that takes it off the Stellar DEX"))
                    }
                    .buttonStyle(.borderless)
                }
            }
        } header: {
            Text(LocalizedStringResource("Open Orders", table: "StellarSwap", comment: "[tight] The header of the list of the account's limit orders still on the Stellar DEX"))
        }
    }

    private func review() {
        guard let store, let amount, let price else { return }
        let side = self.side
        let sell = self.sell
        let buy = self.buy
        let rows = [
            Review.Row(label: LocalizedStringResource("Amount (\(amountCode))", table: "StellarSwap", comment: "[tight] A limit order's amount field: how much of the asset (its code, never translated) the order sells or buys"),
                       value: StellarFormat.units(amount, decimals: 7)),
            Review.Row(label: priceUnit, value: price),
        ]
        reviewing = Review(title: LocalizedStringResource("Review Order", table: "StellarSwap", comment: "[tight] The button that opens the review of a new limit order"),
                           confirm: LocalizedStringResource("Place Order", table: "StellarSwap", comment: "[tight] The review's button that signs and sends a new limit order"),
                           rows: rows,
                           build: { @MainActor in
                               try await store.limitOrderPlan(side: side.rawValue, sell: sell.id, buy: buy.id, amount: amount, price: price)
                           })
    }

    private func cancel(_ order: StellarOrders.Order) {
        guard let store else { return }
        reviewing = Review(title: LocalizedStringResource("Cancel Order", table: "StellarSwap", comment: "[tight] The title of the review that takes an open limit order off the Stellar DEX"),
                           confirm: LocalizedStringResource("Cancel Order", table: "StellarSwap", comment: "[tight] The title of the review that takes an open limit order off the Stellar DEX"),
                           rows: [Review.Row(label: LocalizedStringResource("Amount (\(LiteSpendAsset.code(ofClassic: order.selling)))", table: "StellarSwap", comment: "[tight] A limit order's amount field: how much of the asset (its code, never translated) the order sells or buys"),
                                             value: StellarFormat.units(Int64(order.amount) ?? 0, decimals: 7))],
                           build: { @MainActor in try await store.cancelOrderPlan(order) })
    }
}
#endif
