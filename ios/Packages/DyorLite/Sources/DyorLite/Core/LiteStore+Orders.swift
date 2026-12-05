import Foundation
import StellarKit

/// Limit orders: native offers on the Stellar DEX (DyorHQ on Stellar, plan step 3). No DyorHQ fee: the user pays the
/// network fee, and each open order keeps one base reserve of XLM until it fills or is cancelled.
///
/// Each change is a plan like any other action, checked on the phone before it is signed: the verifiers hold each
/// transaction to its intent's order, and `PlanBindings.order` holds that order to what the user typed here (the two
/// assets, the amount, the offer and the price), so the server can't trade something else behind the review. A plan may
/// first enable the asset bought, and that one only.
extension LiteStore {
    /// The account's open orders and recent fills, again.
    public func refreshOrders() async {
        do {
            try await ensureSession()
            orders = try await api.orders()
        } catch {
            report(error)
        }
    }

    /// A new limit order. `side` "sell": sell `amount` (base units) of `sell` at `price` of `buy` each; "buy": buy `amount`
    /// of `buy` at `price` of `sell` each. `sell` and `buy` are registry ids of listed classic assets; `price` is the
    /// decimal the user typed.
    public func limitOrderPlan(side: String, sell: String, buy: String, amount: Int64, price: String) async throws -> PreparedAction {
        let step = side == "buy" ? tr("Limit buy") : tr("Limit sell")
        guard side == "sell" || side == "buy" else { throw PlanRunner.Failure.refused(step: step, reason: "the order's side isn't sell or buy") }
        let (selling, buying) = try orderAssets(sell: sell, buy: buy, step: step)
        let typed = try Self.orderPrice(price, step: step)
        guard amount > 0 else { throw PlanRunner.Failure.refused(step: step, reason: "the order's amount isn't positive") }
        try await ensureSession()
        let plan = try await api.placeLimitOrder(side: side, sell: sell, buy: buy, amount: amount, price: price)
        let op = side == "buy" ? "manageBuyOffer" : "manageSellOffer"
        let order = PlanBindings.OrderBinding(op: op, selling: selling, buying: buying, amount: amount, price: typed, offerId: nil)
        // The asset bought may be enabled first (its trustline holds the user's reserve), and no other.
        let enabling: Set<String> = buying == "native" ? [] : Set([Self.assetContract(buying, network: env.pinned.network)].compactMap { $0 })
        let sellCode = LiteSpendAsset.code(ofClassic: selling)
        let buyCode = LiteSpendAsset.code(ofClassic: buying)
        let written = StellarAmount.format(amount, maxFraction: 7)
        let body = side == "buy" ? tr("Buy \(written) \(buyCode) at \(price) \(sellCode) each") : tr("Sell \(written) \(sellCode) at \(price) \(buyCode) each")
        return try prepare(plan, limits: [:], bindings: PlanBindings(enabling: enabling, order: order), classes: [.classic],
                           ops: [.changeTrust, side == "buy" ? .manageBuyOffer : .manageSellOffer], title: step,
                           section: .spot, reference: "stellar:swap", summary: .order(kind: "limit_order", title: tr("Order placed"), body: body))
    }

    /// Takes down one of the account's open orders (`orders`), as it stands.
    public func cancelOrderPlan(_ order: StellarOrders.Order) async throws -> PreparedAction {
        let step = tr("Cancel order")
        try await ensureSession()
        let plan = try await api.cancelLimitOrder(offerId: order.offerId)
        let binding = PlanBindings.OrderBinding(op: "manageSellOffer", selling: order.selling, buying: order.buying, amount: 0, price: nil, offerId: order.offerId)
        return try prepare(plan, limits: [:], bindings: PlanBindings(order: binding), classes: [.classic], ops: [.manageSellOffer], title: step,
                           section: .spot, reference: "stellar:swap",
                           summary: .order(kind: "limit_cancel", title: tr("Order cancelled"), body: LiteSpendAsset.code(ofClassic: order.selling)))
    }

    /// Changes an open order to sell `amount` (base units of what it sells) at `price` (a decimal: bought per sold). Only
    /// an order of listed assets: one placed elsewhere can only be cancelled here.
    public func editOrderPlan(_ order: StellarOrders.Order, amount: Int64, price: String) async throws -> PreparedAction {
        let step = tr("Edit order")
        guard order.listed else { throw PlanRunner.Failure.refused(step: step, reason: "the order trades an asset this app doesn't list") }
        let typed = try Self.orderPrice(price, step: step)
        guard amount > 0 else { throw PlanRunner.Failure.refused(step: step, reason: "the order's amount isn't positive") }
        try await ensureSession()
        let plan = try await api.editLimitOrder(offerId: order.offerId, amount: amount, price: price)
        let binding = PlanBindings.OrderBinding(op: "manageSellOffer", selling: order.selling, buying: order.buying, amount: amount, price: typed, offerId: order.offerId)
        let sellCode = LiteSpendAsset.code(ofClassic: order.selling)
        let buyCode = LiteSpendAsset.code(ofClassic: order.buying)
        let body = tr("Sell \(StellarAmount.format(amount, maxFraction: 7)) \(sellCode) at \(price) \(buyCode) each")
        return try prepare(plan, limits: [:], bindings: PlanBindings(order: binding), classes: [.classic], ops: [.manageSellOffer], title: step,
                           section: .spot, reference: "stellar:swap", summary: .order(kind: "limit_edit", title: tr("Order changed"), body: body))
    }

    /// The two sides of a new order as the phone pins them: listed classic assets (`spendAsset(id:)` derives each one's
    /// contract and finds it among the pinned tokens), never the server's word, and never the same asset twice.
    func orderAssets(sell: String, buy: String, step: String) throws -> (selling: String, buying: String) {
        guard case let .classic(selling)? = spendAsset(id: sell), case let .classic(buying)? = spendAsset(id: buy) else {
            throw PlanRunner.Failure.refused(step: step, reason: "the order trades an asset this app doesn't list")
        }
        guard selling != buying else { throw PlanRunner.Failure.refused(step: step, reason: "the order sells and buys the same asset") }
        return (selling, buying)
    }

    /// A typed price as a positive decimal: digits with at most one point, as the server reads it (orders.ts priceArg).
    nonisolated static func orderPrice(_ text: String, step: String) throws -> Decimal {
        guard text.range(of: #"^[0-9]{1,10}(\.[0-9]{1,14})?$"#, options: .regularExpression) != nil,
              let value = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")), value > 0 else {
            throw PlanRunner.Failure.refused(step: step, reason: "the order's price isn't a positive number")
        }
        return value
    }
}
