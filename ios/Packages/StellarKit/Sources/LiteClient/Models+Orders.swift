import Foundation
import StellarCore

/// Limit orders: native offers on the Stellar DEX (GET /v1/orders; backend _shared/contract.ts "limit orders"). They
/// cost no DyorHQ fee: the user pays the network fee, and each open order keeps one base reserve locked.
public struct StellarOrders: Codable, Equatable, Sendable {
    /// One open order, as Horizon keeps it: `amount` of `selling` left, at `price` of `buying` per `selling`.
    public struct Order: Codable, Equatable, Sendable, Identifiable {
        public let offerId: String
        /// CODE:ISSUER or "native".
        public let selling: String
        public let buying: String
        /// Base units of `selling` left on the book.
        public let amount: String
        /// The exact fraction the network stores.
        public let price: Intent.Order.Price
        /// The price as a decimal, for display.
        public let priceShown: String
        /// What the rest brings in at its price, rounded down (base units of `buying`).
        public let receiveAtLeast: String
        /// Both assets are listed; an order placed elsewhere may not be, and then only a cancel is offered.
        public let listed: Bool
        public let updatedAt: String?

        public var id: String { offerId }
    }

    /// One trade of the account on the book.
    public struct Fill: Codable, Equatable, Sendable, Identifiable {
        public let id: String
        /// The user's own offer that traded; nil for a trade the account took.
        public let offerId: String?
        public let sold: String
        public let soldAmount: String
        public let bought: String
        public let boughtAmount: String
        public let at: String
    }

    public let orders: [Order]
    public let fills: [Fill]
    /// The most open orders the app places for one account.
    public let maxOpenOrders: Int
    /// What each open order keeps locked, in stroops.
    public let reserveStroops: String
}

extension LiteAPI {
    /// The account's open orders and recent fills.
    public func orders() async throws -> StellarOrders { try await request("GET", "orders") }

    /// A new limit order. `side` "sell": sell `amount` of `sell` at `price` of `buy` each; "buy": buy `amount` of `buy`
    /// at `price` of `sell` each. `sell` and `buy` are asset ids; `price` is the decimal the user typed. The answer is a
    /// plan (a trust step first when `buy` isn't enabled yet).
    public func placeLimitOrder(side: String, sell: String, buy: String, amount: Int64, price: String) async throws -> PlanView {
        struct Body: Encodable { let side: String; let sell: String; let buy: String; let amount: String; let price: String }
        return try await request("POST", "orders/limit", body: Body(side: side, sell: sell, buy: buy, amount: String(amount), price: price))
    }

    /// Takes down one of the account's open orders.
    public func cancelLimitOrder(offerId: String) async throws -> PlanView {
        try await request("POST", "orders/cancel", body: ["offerId": offerId])
    }

    /// Changes an open order to sell `amount` (base units of what it sells) at `price` (a decimal, bought per sold).
    public func editLimitOrder(offerId: String, amount: Int64, price: String) async throws -> PlanView {
        try await request("POST", "orders/edit", body: ["offerId": offerId, "amount": String(amount), "price": price])
    }
}
