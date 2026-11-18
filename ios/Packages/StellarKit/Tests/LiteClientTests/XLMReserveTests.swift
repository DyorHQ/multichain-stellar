import Foundation
@testable import LiteClient
import StellarCore
import XCTest

/// The minimum balance, spendable XLM and Max (DESIGN-stellar-parity §4.5; DESIGN-stellar-native §2.4), checked to the
/// stroop with a base reserve of 0.5 XLM. Max is everything spendable: DyorHQ pays the fee and sponsors new reserves.
final class XLMReserveTests: XCTestCase {
    private let halfXLM: Int64 = 5_000_000

    func testAFriendbotAccountWithUSDCEnabled() throws {
        // Balance 10,000, one subentry (the USDC trustline) of its own: 1.5 XLM kept, 9,998.5 spendable, and Max is all
        // of that: no fee is kept back.
        let account = XLMReserve(balance: 100_000_000_000, baseReserve: halfXLM, subentries: 1)
        XCTAssertEqual(account.minBalance, 15_000_000)
        XCTAssertEqual(account.spendable, 99_985_000_000)
        XCTAssertEqual(account.maxSend, 99_985_000_000)
    }

    func testTheAccountFixtureRecomputesToItsOwnFigures() throws {
        let position = try XCTUnwrap(ApiFixtures.decode("account", as: AccountView.self).xlm)
        let account = try XCTUnwrap(XLMReserve(position))
        XCTAssertEqual(account, XLMReserve(balance: 100_000_000_000, baseReserve: halfXLM, subentries: 1))
        XCTAssertEqual(String(account.minBalance), position.minBalance)
        XCTAssertEqual(String(account.spendable), position.spendable)
    }

    func testADyorHQSponsoredAccount() {
        // DyorHQ's setup: balance 0, one subentry, three reserves sponsored. Nothing kept, nothing to spend: a normal
        // account, which acts all the same since its fees are DyorHQ's.
        let account = XLMReserve(balance: 0, baseReserve: halfXLM, subentries: 1, sponsored: 3)
        XCTAssertEqual(account.minBalance, 0)
        XCTAssertEqual(account.spendable, 0)
        XCTAssertEqual(account.maxSend, 0)
    }

    func testASponsoredAccountSpendsEverythingItHolds() {
        // After the faucet's 10,000 XLM: all of it can go, to the stroop.
        let account = XLMReserve(balance: 100_000_000_000, baseReserve: halfXLM, subentries: 1, sponsored: 3)
        XCTAssertEqual(account.minBalance, 0)
        XCTAssertEqual(account.spendable, 100_000_000_000)
        XCTAssertEqual(account.maxSend, 100_000_000_000)
    }

    func testEnablingAnotherAssetHoldsNothingOfTheUsersOwn() {
        // A trustline DyorHQ sponsors adds a subentry and a sponsored reserve: the minimum balance doesn't move.
        let before = XLMReserve(balance: 100_000_000_000, baseReserve: halfXLM, subentries: 1, sponsored: 3)
        let after = XLMReserve(balance: 100_000_000_000, baseReserve: halfXLM, subentries: 2, sponsored: 4)
        XCTAssertEqual(after.minBalance, before.minBalance)
        XCTAssertEqual(after.maxSend, before.maxSend)
        XCTAssertEqual(before.reserves(1), 5_000_000)
        // One the account pays for itself still holds half an XLM.
        XCTAssertEqual(XLMReserve(balance: 100_000_000_000, baseReserve: halfXLM, subentries: 2).minBalance, 20_000_000)
    }

    func testLiabilitiesSponsoringAndTheFloors() {
        let offers = XLMReserve(balance: 30_000_000, baseReserve: halfXLM, subentries: 1, sellingLiabilities: 10_000_000)
        XCTAssertEqual(offers.spendable, 5_000_000)
        let sponsoring = XLMReserve(balance: 30_000_000, baseReserve: halfXLM, sponsoring: 2)
        XCTAssertEqual(sponsoring.minBalance, 20_000_000)
        let short = XLMReserve(balance: 10_000_000, baseReserve: halfXLM, subentries: 1)
        XCTAssertEqual(short.spendable, 0, "never below zero")
        XCTAssertEqual(short.maxSend, 0)
        XCTAssertEqual(XLMReserve(balance: .max, baseReserve: .max, subentries: .max, sponsoring: .max).spendable, 0, "no overflow")
    }

    func testAPositionThatIsntWholeStroopsIsRefused() throws {
        let json = #"{"balance":"1.5","minBalance":"0","sellingLiabilities":"0","spendable":"0","baseReserve":"5000000","reserves":{"base":2,"subentries":0,"sponsoring":0,"sponsored":0}}"#
        let position = try JSONDecoder().decode(StellarXLMPosition.self, from: Data(json.utf8))
        XCTAssertNil(XLMReserve(position))
    }
}
