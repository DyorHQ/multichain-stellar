import Foundation
import XCTest
@testable import LiteClient
@testable import StellarCore

/// `PlanBindings.order`: a limit order's step is held to what the user typed on the phone (the operation, the two assets,
/// the amount, the offer and the price within `priceTolerance`), whatever the server's intent says, and a plan that binds
/// an order must end with it. The intents are the shared verifier vectors' own.
final class LimitOrderBindingTests: XCTestCase {
    private let usdc = "USDC:GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5"
    private let eurc = "EURC:GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5"

    private func check(_ vector: SharedVectors.Vector, _ order: PlanBindings.OrderBinding?, last: Bool = true) throws {
        var check = PlanBindings.Check(PlanBindings(order: order), user: vector.user, pinned: vector.pinned)
        try check.step(vector.intent, spends: false, last: last)
    }

    private func refused(_ vector: SharedVectors.Vector, _ order: PlanBindings.OrderBinding?, last: Bool = true, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try check(vector, order, last: last), file: file, line: line) { error in
            guard case let .settings(reason) = error as? PlanBindings.Refusal else { return XCTFail("\(error)", file: file, line: line) }
            XCTAssertEqual(reason, PlanBindings.orderNotConfirmed, file: file, line: line)
        }
    }

    /// The sell vector stores 1/5 (0.2 USDC per XLM) for 10 XLM.
    private func sell(amount: Int64 = 100_000_000, price: String? = "0.2", buying: String? = nil, offerId: String? = nil) -> PlanBindings.OrderBinding {
        PlanBindings.OrderBinding(op: "manageSellOffer", selling: "native", buying: buying ?? usdc, amount: amount,
                                  price: price.map { Decimal(string: $0, locale: Locale(identifier: "en_US_POSIX"))! }, offerId: offerId)
    }

    func testTheOrderTheUserTypedPasses() throws {
        let v = try SharedVectors.named("limit sell order ok")
        XCTAssertNoThrow(try check(v, sell()))
        // A price the int32 fraction only approximates passes within the tolerance, and no further.
        XCTAssertNoThrow(try check(v, sell(price: "0.2000001")))
        refused(v, sell(price: "0.2000003"))
        // The buy vector stores 3/7 USDC per XLM bought; the user typed it to 14 places.
        let buy = try SharedVectors.named("limit buy order ok")
        let typed = PlanBindings.OrderBinding(op: "manageBuyOffer", selling: usdc, buying: "native", amount: 50_000_000,
                                              price: Decimal(string: "0.42857142857142", locale: Locale(identifier: "en_US_POSIX")), offerId: nil)
        XCTAssertNoThrow(try check(buy, typed))
    }

    func testAnythingElseIsRefused() throws {
        let v = try SharedVectors.named("limit sell order ok")
        refused(v, sell(price: "0.25"))
        refused(v, sell(amount: 100_000_001))
        refused(v, sell(buying: eurc))
        refused(v, sell(offerId: "12345"))
        refused(v, PlanBindings.OrderBinding(op: "manageBuyOffer", selling: "native", buying: usdc, amount: 100_000_000,
                                             price: Decimal(string: "0.2"), offerId: nil))
        // An order the action never bound is not part of it.
        refused(v, nil)
    }

    /// A cancel binds the offer and no price; it is held to amount 0 and that offer.
    func testACancelBindsTheOfferAndNoPrice() throws {
        let v = try SharedVectors.named("cancel of an order of an unlisted asset ok")
        let cancel = PlanBindings.OrderBinding(op: "manageSellOffer", selling: usdc, buying: eurc, amount: 0, price: nil, offerId: "12345")
        XCTAssertNoThrow(try check(v, cancel))
        refused(v, PlanBindings.OrderBinding(op: "manageSellOffer", selling: usdc, buying: eurc, amount: 0, price: nil, offerId: "12346"))
    }

    /// A plan that binds an order and ends on a step without one never ran the order the user confirmed.
    func testAPlanThatBindsAnOrderMustEndWithIt() throws {
        let trust = Intent(kind: "trust", summary: "", spend: [:], ops: ["changeTrust"], trust: [usdc])
        var first = PlanBindings.Check(PlanBindings(order: sell()), user: "G", pinned: try SharedVectors.named("limit sell order ok").pinned)
        XCTAssertNoThrow(try first.step(trust, spends: false, last: false))
        var last = PlanBindings.Check(PlanBindings(order: sell()), user: "G", pinned: try SharedVectors.named("limit sell order ok").pinned)
        XCTAssertThrowsError(try last.step(trust, spends: false, last: true))
    }

    /// Fails before the fix: each step carrying the order was checked on its own, so a plan with the confirmed order in
    /// two steps placed it twice and locked its amount twice. Only one step may carry it, and it must be the last.
    func testAPlanCarriesTheOrderOnceAndLast() throws {
        let v = try SharedVectors.named("limit sell order ok")
        var twice = PlanBindings.Check(PlanBindings(order: sell()), user: v.user, pinned: v.pinned)
        XCTAssertThrowsError(try twice.step(v.intent, spends: false, last: false))
        var again = PlanBindings.Check(PlanBindings(order: sell()), user: v.user, pinned: v.pinned)
        XCTAssertNoThrow(try again.step(v.intent, spends: false, last: true))
        XCTAssertThrowsError(try again.step(v.intent, spends: false, last: true)) { error in
            XCTAssertEqual(error as? PlanBindings.Refusal, .settings(reason: PlanBindings.orderNotConfirmed))
        }
    }

    func testTheOrdersListDecodes() throws {
        let json = """
        {"orders":[{"offerId":"12345","selling":"native","buying":"\(usdc)","amount":"100000000","price":{"n":1,"d":5},
          "priceShown":"0.2","receiveAtLeast":"20000000","listed":true,"updatedAt":"2026-12-05T10:00:00Z"}],
         "fills":[{"id":"9-1","offerId":null,"sold":"native","soldAmount":"10000000","bought":"\(usdc)","boughtAmount":"2000000",
          "at":"2026-12-05T10:01:00Z"}],
         "maxOpenOrders":20,"reserveStroops":"5000000"}
        """
        let orders = try JSONDecoder().decode(StellarOrders.self, from: Data(json.utf8))
        XCTAssertEqual(orders.orders.first?.id, "12345")
        XCTAssertEqual(orders.orders.first?.price.n, 1)
        XCTAssertNil(orders.fills.first?.offerId)
        XCTAssertEqual(orders.maxOpenOrders, 20)
    }
}
