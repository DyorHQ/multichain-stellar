// A Moment's coin page (docs/DESIGN-stellar-parity.md §8.3, §8.11; docs/DESIGN-stellar-contracts-v2.md §21): the coin's
// market tells a Moment's coin from a launch's, a coin trades only once its Moment graduated and its pool is priced, the
// account's coins come from its balances, its vesting adds up both sides, the phase is Monad's words, the price line is
// the API's points, and the badge is Monad's "DyorHQ Moment", or its look-alike warning. A graduated Moment's page shows
// Monad's strip from the coin's market: its price in USDC a coin, its FDV and its change since the pool opened.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import SwiftUI
import XCTest

@MainActor
final class StellarMomentCoinTests: XCTestCase {
    private let coin = "CCFEDXIDE4Q4FDPWQKVXQE4JEEDK2NPYNNVEYZEJGUKIKBRJHUSX2PGG"
    private let nft = "CBST42B2T52VPY62AFOIZ6PCHBRXJODDD62PUDDAKTI2AF2657SQ6J7A"

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    /// `/v1/markets/<coin>` for a Moment's coin in `state`, priced or not: with a pool price when `pooled` (by default when
    /// priced in USD), with `badges`.
    private func market(state: String = "graduated", priceUsd: Double? = 2.59233e-7, pooled: Bool? = nil, code: String = "SGDD",
                        badges: [String] = ["moment"]) throws -> StellarMarketDetail {
        let source = !(pooled ?? (priceUsd != nil)) ? #"{"kind": "none", "at": null}"# : #"{"kind": "pool", "quote": "USDC", "quotePrice": "0.000000259259260987", "at": "2026-10-17T19:23:57.004Z"}"#
        let marks = badges.map { "\"\($0)\"" }.joined(separator: ", ")
        return try decode(StellarMarketDetail.self, """
            {"row": {"id": "\(coin)", "kind": "moment", "contract": "\(coin)", "classic": null, "code": "\(code)", "name": "Stellar Ghana Demo Day",
                     "decimals": 7, "logo": null, "image": null, "verified": \(!badges.contains("lookAlike")), "badges": [\(marks)], "note": null,
                     "priceUsd": \(priceUsd.map { "\($0)" } ?? "null"), "change24h": null, "isNew": true, "volume24hUsd": null, "marketCapUsd": null,
                     "priceSource": \(source), "stale": false, "launch": null},
             "about": {"contract": "\(coin)", "classic": null, "issuer": null, "decimals": 7, "homeDomain": null},
             "moment": {"generation": 2, "nft": "\(nft)", "number": 4, "creator": "GBMH746BTRG2GBEC6KAKDE4NZLXTGLF5553ECYPRYELGTSUSUKBB6MZW",
                        "uri": "", "name": "Stellar Ghana Demo Day", "symbol": "SGDD", "title": "Stellar Ghana Demo Day", "description": null,
                        "place": "Ghana", "takenOn": null, "mediaUrl": null, "mediaType": null, "posterUrl": null, "price": "100000000",
                        "quote": "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA", "quoteCode": "USDC", "priceUsd": 10,
                        "threshold": "100000000", "totalGross": "133333334", "reserve": "0", "progress": 1, "minted": 2, "collects": 2,
                        "collectors": 1, "creatorAllocBps": 1000, "platformBps": 500, "royaltyBps": 500, "deadline": "2026-11-16T13:58:57.000Z",
                        "state": "\(state)", "open": false, "coin": "\(coin)", "pool": null,
                        "durations": {"vestPeriod": 2592000, "stuckExpiry": 604800, "pendingBackstop": 2592000, "timelock": 172800,
                                      "timelockWindow": 604800, "minWindow": 3600, "maxWindow": 2592000, "harvestInterval": 3600},
                        "publishedAt": "2026-10-17T13:58:57.000Z", "completedAt": null, "graduatedAt": null, "expiredAt": null}}
            """)
    }

    /// Owner bug: a Moment's coin opened a market page that didn't exist (404). Its market now says it is a Moment's coin,
    /// with its Moment, and the token page opens the coin's own page for it; a launch's coin isn't one.
    func testAMomentsCoinIsToldApartByItsMarket() throws {
        let detail = try market()
        XCTAssertTrue(detail.isMomentCoin)
        XCTAssertEqual(detail.moment?.nft, nft)
        let launch = try decode(StellarMarketDetail.self, """
            {"row": {"id": "\(coin)", "kind": "launch", "contract": "\(coin)", "classic": null, "code": "ECAT", "name": "Cat", "decimals": 7,
                     "logo": null, "image": null, "verified": true, "badges": ["launch"], "note": null, "priceUsd": 0.001, "change24h": null,
                     "isNew": false, "volume24hUsd": null, "marketCapUsd": null, "priceSource": {"kind": "curve", "quote": "XLM", "quotePrice": "0.01"},
                     "stale": false, "launch": {"phase": "curve", "progress": 0.4, "pair": null}},
             "about": {"contract": "\(coin)", "classic": null, "issuer": null, "decimals": 7, "homeDomain": null}}
            """)
        XCTAssertFalse(launch.isMomentCoin)
        XCTAssertNil(launch.moment)
    }

    func testACoinTradesOnlyOnceItsMomentGraduatedAndItsPoolIsPriced() throws {
        XCTAssertFalse(StellarMomentCoinText.notTradingYet(try market()))
        XCTAssertTrue(StellarMomentCoinText.notTradingYet(try market(state: "collecting", priceUsd: nil)))
        XCTAssertTrue(StellarMomentCoinText.notTradingYet(try market(state: "graduation_pending", priceUsd: nil)))
        XCTAssertTrue(StellarMomentCoinText.notTradingYet(try market(priceUsd: nil)), "a pool that couldn't be priced")
        XCTAssertFalse(StellarMomentCoinText.notTradingYet(nil), "nothing read yet: no verdict")
    }

    /// Reviewer: the coin page of a Moment that expired said it "trades once the Moment graduates", though it never will:
    /// its coin was never made. The page says so (`neverMade`), and lists no contract for it.
    func testAnExpiredMomentsCoinWasNeverMade() throws {
        XCTAssertTrue(StellarMomentCoinText.neverMade(try market(state: "expired", priceUsd: nil)))
        XCTAssertTrue(StellarMomentCoinText.notTradingYet(try market(state: "expired", priceUsd: nil)), "no market, no Buy or Sell")
        XCTAssertFalse(StellarMomentCoinText.neverMade(try market()))
        XCTAssertFalse(StellarMomentCoinText.neverMade(try market(state: "collecting", priceUsd: nil)), "still to graduate: it trades once it does")
        XCTAssertFalse(StellarMomentCoinText.neverMade(try market(state: "graduation_pending", priceUsd: nil)))
        XCTAssertFalse(StellarMomentCoinText.neverMade(nil), "nothing read yet: no verdict")
    }

    /// Reviewer: with USDC's reference price unknown, the server sends the pool's price in USDC with no USD price, and the
    /// page called the coin "Not trading yet" and hid Buy and Sell though its pool trades. It trades: the price shows in
    /// USDC.
    func testACoinWhosePoolIsPricedOnlyInUSDCStillTrades() throws {
        let detail = try market(priceUsd: nil, pooled: true)
        XCTAssertFalse(StellarMomentCoinText.notTradingYet(detail))
        XCTAssertEqual(detail.row.priceSource.quotePrice, "0.000000259259260987")
        XCTAssertTrue(StellarMomentCoinText.notTradingYet(try market(state: "collecting", priceUsd: nil, pooled: true)), "never before graduation")
    }

    /// Reviewer: a graduated Moment's page kept its collecting stats (Per edition, Graduation FDV, Editions, Collects), and
    /// its Coin price row gave dollars. Monad's strip: the coin's price, USDC a coin, its FDV at that price over the whole
    /// supply, and its change since the pool opened at the graduation FDV; the row gives the price in USDC a coin too.
    func testAGraduatedMomentsStripIsTheCoinsPriceItsFDVAndItsChangeSinceOpen() throws {
        let price = try XCTUnwrap(StellarMomentText.usdcPerCoin(try market().row))
        XCTAssertEqual(price, 0.000000259259260987, accuracy: 1e-21)
        // 100M coins (the API's economics supply, in base units) at that price.
        let fdv = try XCTUnwrap(StellarMomentText.fdv(usdcPerCoin: price, supply: "1000000000000000"))
        XCTAssertEqual(fdv, 25.9259260987, accuracy: 1e-9)
        XCTAssertEqual(MomentsFormat.fdv(fdv), MomentsFormat.fdv(25.93))
        // The pool opened at the graduation FDV, 25.9259259 USDC for a 10 USDC threshold, 75% reserve and 10% allocation.
        let status = try StellarMomentsTests.status(reserve: "0", state: "graduated")
        XCTAssertEqual(try XCTUnwrap(StellarMomentText.changeSinceOpen(fdv: fdv, status: status)), 0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(StellarMomentText.changeSinceOpen(fdv: fdv * 1.5, status: status)), 50, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(StellarMomentText.changeSinceOpen(fdv: fdv * 0.8, status: status)), -20, accuracy: 0.001)
        // Priced in USDC with USDC's dollar price unknown: the price still stands.
        XCTAssertEqual(StellarMomentText.usdcPerCoin(try market(priceUsd: nil, pooled: true).row), price)
        // Nothing to show before graduation, before the market is read, or without the supply.
        XCTAssertNil(StellarMomentText.usdcPerCoin(try market(state: "collecting", priceUsd: nil).row))
        XCTAssertNil(StellarMomentText.usdcPerCoin(nil))
        XCTAssertNil(StellarMomentText.fdv(usdcPerCoin: price, supply: nil))
    }

    /// Reviewer: a Moment coin called USDC was served as a verified DyorHQ Moment. The server now badges it lookAlike; its
    /// page gives Monad's look-alike warning where a Moment's coin says where it was made.
    func testALookAlikeMomentCoinIsWarnedAbout() throws {
        XCTAssertTrue(StellarMomentCoinText.isImitation(try market(code: "USDC", badges: ["moment", "lookAlike"]).row))
        XCTAssertFalse(StellarMomentCoinText.isImitation(try market().row))
        XCTAssertEqual(StellarTokenBadge.kind(badges: ["moment", "lookAlike"], verified: false, code: "USDC"), .imitation("USDC"))
    }

    func testTheAccountsCoinsAndTheirValue() throws {
        let account = try decode(AccountView.self, """
            {"address": "GCLJGH5ZEKQ4G5FLKD6Z5667CUAWQZCNZRMDZLSZKARC6GMOTN46BNYH", "exists": true, "network": "testnet", "activation": "friendbot",
             "sponsor": "", "balances": [{"asset": "\(coin)", "code": "SGDD", "name": "Stellar Ghana Demo Day", "contract": "\(coin)", "classic": null,
             "decimals": 7, "balance": "308571430114285", "enabled": true, "kind": "moment", "verified": true, "logo": null}]}
            """)
        XCTAssertEqual(StellarMomentCoinText.balance(of: coin, in: account), 308_571_430_114_285)
        XCTAssertEqual(StellarMomentCoinText.balance(of: nft, in: account), 0)
        XCTAssertEqual(StellarMomentCoinText.balance(of: coin, in: nil), 0)
        XCTAssertEqual(try XCTUnwrap(StellarMomentCoinText.value(308_571_430_114_285, priceUsd: 2.59233e-7)), 7.999, accuracy: 0.001)
        XCTAssertNil(StellarMomentCoinText.value(1, priceUsd: nil))
    }

    /// The account's coins as a collector and as the creator, together: what was promised, claimed, and still vests after
    /// what can be claimed now.
    func testTheCoinsOwedAddUpBothSides() throws {
        let vesting = try decode(StellarMomentVestingV2.self, """
            {"generation": 2, "nft": "\(nft)", "account": "GBMH746BTRG2GBEC6KAKDE4NZLXTGLF5553ECYPRYELGTSUSUKBB6MZW", "coin": "\(coin)",
             "state": "graduated", "vests": true, "vestPeriodSecs": 2592000, "startsAt": "2026-10-17T14:01:07.000Z", "periodsElapsed": 0,
             "claimable": {"collector": "0", "creator": "0", "total": "0"},
             "collector": {"total": "514285716857142", "claimed": "308571430114285", "claimable": "0", "vested": "308571430114285", "tranches": [],
                           "nextAt": null, "fullAt": null},
             "creator": {"total": "100000000000000", "claimed": "20000000000000", "claimable": "0", "vested": "20000000000000", "tranches": [],
                         "nextAt": null, "fullAt": null}}
            """)
        let owed = try XCTUnwrap(StellarMomentCoinText.owed(vesting))
        XCTAssertEqual(owed.total, "614285716857142")
        XCTAssertEqual(owed.claimed, "328571430114285")
        XCTAssertEqual(owed.vesting, "285714286742857")
        let none = try decode(StellarMomentVestingV2.self, """
            {"generation": 2, "nft": "\(nft)", "account": "GCLJGH5ZEKQ4G5FLKD6Z5667CUAWQZCNZRMDZLSZKARC6GMOTN46BNYH", "coin": "\(coin)",
             "state": "graduated", "vests": true, "vestPeriodSecs": 2592000, "startsAt": null, "periodsElapsed": null,
             "claimable": {"collector": "0", "creator": "0", "total": "0"}, "collector": null, "creator": null}
            """)
        XCTAssertNil(StellarMomentCoinText.owed(none), "promised nothing: no section")
    }

    func testThePhaseIsMonadsWords() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(StellarMomentCoinText.phase("graduated"), "Graduated")
        XCTAssertEqual(StellarMomentCoinText.phase("graduation_pending"), "Graduation pending")
        XCTAssertEqual(StellarMomentCoinText.phase("expired"), "Expired")
        XCTAssertEqual(StellarMomentCoinText.phase("collecting", deadline: now.addingTimeInterval(60), now: now), "Collecting")
        XCTAssertEqual(StellarMomentCoinText.phase("collecting", deadline: now, now: now), "Window closed")
    }

    func testThePriceLineIsTheAPIsPoints() throws {
        let history = try decode(StellarPriceHistory.self, """
            {"id": "\(coin)", "range": "all", "intervalS": 86400, "source": "pool", "complete": false,
             "points": [{"t": "2026-10-17T14:01:07.000Z", "usd": 2.59233e-7}, {"t": "2026-10-17T19:24:17.661Z", "usd": 2.4e-7}]}
            """)
        let points = StellarMomentCoinText.points(history)
        XCTAssertEqual(points.map(\.usd), [2.59233e-7, 2.4e-7])
        XCTAssertEqual(points.first?.time, StellarFormat.date("2026-10-17T14:01:07.000Z"))
        XCTAssertEqual(StellarMomentCoinText.tint(points), .negative, "down since the pool opened")
        XCTAssertEqual(StellarMomentCoinText.tint([]), .positive)
        XCTAssertEqual(StellarMomentCoinText.quotePrice("0.000000259259260987"), NumberStyle.number(0.000000259259260987))
    }

    func testAMomentsCoinCarriesMonadsBadge() {
        XCTAssertEqual(StellarTokenBadge.kind(badges: ["moment"], verified: true, code: "SGDD"), .moment)
        XCTAssertEqual(StellarTokenBadge.kind(badges: ["moment", "lookAlike"], verified: true, code: "USDC"), .imitation("USDC"), "a look-alike first")
        XCTAssertEqual(TokenBadge.dyorMoment.title, "DyorHQ Moment")
    }
}
