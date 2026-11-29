@testable import DyorLite
import StellarKit
import XCTest

/// The pure helpers the Stellar screens render (docs/DESIGN-stellar-parity.md §7.2): Top Tokens' tabs, the
/// launchpad's figures, Activity's wording (never a stand-in name), the network fee row and the setup's
/// price, percents (R24), the media policy, StellarExpert links and the error copy of §6.13.
final class LiteHelpersTests: XCTestCase {
    private var saved: Locale!

    override func setUp() {
        saved = LiteL10n.locale
        LiteL10n.locale = Locale(identifier: "en_US")
    }

    override func tearDown() { LiteL10n.locale = saved }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    // MARK: - StellarPercent

    func testPercentsComeFromFractionsOnce() throws {
        XCTAssertTrue(StellarPercent(0.0123) == 1.23)
        XCTAssertEqual(StellarPercent(-0.013).value, -1.3)
        XCTAssertEqual(StellarPercent(0.031).value, 3.1)
        XCTAssertNil(StellarPercent(nil as Double?))
        XCTAssertNil(StellarPercent(Double.nan as Double?))
        let row = try decode(StellarMarketRow.self, Self.marketRow(id: "XLM", price: 0.19, change: -0.0123))
        XCTAssertEqual(row.change24hPercent, -1.23)
        XCTAssertNil(try decode(StellarMarketRow.self, Self.marketRow(id: "NEW", price: 0.1, change: nil)).change24hPercent)
        let market = try decode(EarnMarket.self, #"{"pool":"P","poolName":"Blend","asset":"A","code":"XLM","decimals":7,"supplyApy":0.031,"borrowApy":0.05,"utilization":0.42,"totalSupplied":1}"#)
        XCTAssertEqual(market.supplyApyPercent, 3.1)
        XCTAssertEqual(market.utilizationPercent, 42)
    }

    // MARK: - StellarMarketRanking

    static func marketRow(id: String, price: Double?, change: Double?) -> String {
        """
        {"id":"\(id)","kind":"registry","contract":"C\(id)","classic":null,"code":"\(id)","name":"\(id)","decimals":7,"logo":null,"image":null,
         "verified":true,"badges":[],"note":null,"priceUsd":\(price.map { "\($0)" } ?? "null"),"change24h":\(change.map { "\($0)" } ?? "null"),
         "isNew":\(change == nil),"volume24hUsd":null,"marketCapUsd":null,"priceSource":{"kind":"reference","market":null,"quote":null,"quotePrice":null,"at":null},
         "stale":false,"launch":null}
        """
    }

    func testTopTokensTabsSortAsMonadHomeDoes() throws {
        let specs: [(id: String, price: Double?, change: Double?)] = [("XLM", 0.19, -0.01), ("USDC", 1.0, 0.0001), ("ECAT", 0.0004, 0.12),
                                                                     ("DOG", 0.01, -0.2), ("NOPRICE", nil, 0.5), ("NEW", 0.2, nil)]
        let rows = try specs.map { try decode(StellarMarketRow.self, Self.marketRow(id: $0.id, price: $0.price, change: $0.change)) }
        func ids(_ tab: StellarMarketRanking.Tab) -> [String] { StellarMarketRanking.rows(rows, tab: tab).map(\.id) }
        XCTAssertEqual(ids(.popular), ["XLM", "USDC", "ECAT", "DOG", "NEW"], "the server's order; unpriced rows never show")
        XCTAssertEqual(ids(.hot), ["DOG", "ECAT", "XLM", "USDC", "NEW"], "by the size of the move either way; none counts as 0")
        XCTAssertEqual(ids(.gainers), ["ECAT", "USDC"])
        XCTAssertEqual(ids(.losers), ["DOG", "XLM"])
        XCTAssertEqual(StellarMarketRanking.Tab.allCases.map(\.rawValue), ["popular", "hot", "gainers", "losers"], "the app's HomeTokenTab raw values")
    }

    // MARK: - StellarLaunchMath

    static func launch(token: String, createdAt: String, progress: Double, cap: Double?, completed: Bool = false, graduated: Bool = false) -> String {
        """
        {"token":"\(token)","creator":"G","quote":"CQ","name":"\(token)","symbol":"\(token)","uri":"","supply":"1","quoteReserve":"1","tokenReserve":"1",
         "realQuote":"0","threshold":"1","progress":\(progress),"completed":\(completed),"graduated":\(graduated),"pair":null,"lastPrice":null,
         "volume":"0","trades":0,"createdAt":"\(createdAt)","marketCapUsd":\(cap.map { "\($0)" } ?? "null")}
        """
    }

    func testLaunchSortsProgressHoldersAndMinimum() throws {
        let specs: [(token: String, createdAt: String, progress: Double, cap: Double?)] = [
            ("AAA", "2026-10-14T09:00:00.000Z", 0.42, 3990.1),
            ("BBB", "2026-10-14T10:00:00.000Z", 0.9, nil),
            ("CCC", "2026-10-14T08:00:00.000Z", 0.1, 12_000.0),
            ("DDD", "2026-10-14T11:00:00.000Z", 0.42, nil),
        ]
        let launches = try specs.map { try decode(StellarLaunch.self, Self.launch(token: $0.token, createdAt: $0.createdAt, progress: $0.progress, cap: $0.cap)) }
        func order(_ sort: StellarLaunchMath.Sort) -> [String] { StellarLaunchMath.sorted(launches, by: sort).map(\.token) }
        XCTAssertEqual(order(.newest), ["DDD", "BBB", "AAA", "CCC"])
        XCTAssertEqual(order(.marketCap), ["CCC", "AAA", "DDD", "BBB"], "a cap with no USD price comes after every priced one")
        XCTAssertEqual(order(.nearGraduation), ["BBB", "DDD", "AAA", "CCC"], "equal progress: the newest first")
        XCTAssertEqual(StellarLaunchMath.Sort.marketCap.rawValue, "market_cap")

        let full = try decode(StellarLaunch.self, Self.launch(token: "F", createdAt: "x", progress: 0.97, cap: nil, completed: true))
        XCTAssertEqual(StellarLaunchMath.progress(full), 1)
        XCTAssertEqual(StellarLaunchMath.progressPercent(full), 100)
        let almost = try decode(StellarLaunch.self, Self.launch(token: "A", createdAt: "x", progress: 0.996, cap: nil))
        XCTAssertEqual(StellarLaunchMath.progressPercent(almost), 99, "never 100% before the curve is full")
        let odd = try decode(StellarLaunch.self, Self.launch(token: "O", createdAt: "x", progress: 1.7, cap: nil))
        XCTAssertEqual(StellarLaunchMath.progress(odd), 1)

        XCTAssertEqual(StellarLaunchMath.holdersText(5, complete: true), "5")
        XCTAssertEqual(StellarLaunchMath.holdersText(1234, complete: false), "1,234+")
        XCTAssertNil(StellarLaunchMath.holdersText(nil, complete: true))

        XCTAssertEqual(StellarLaunchMath.minOut(100), 99)
        XCTAssertEqual(StellarLaunchMath.minOut(18_938_032), 18_748_651)
        XCTAssertEqual(StellarLaunchMath.minOut(Int64.max), Int64.max / 100 * 99 + Int64.max % 100 * 99 / 100, "no overflow")
        XCTAssertEqual(StellarLaunchMath.minOut(0), 0)
    }

    // MARK: - StellarActivityPresenter

    private func item(_ json: String) throws -> StellarActivityItem { try decode(StellarActivityItem.self, json) }

    func testActivityWordsEveryKindAndNeverAStandIn() throws {
        let standIn = try XCTUnwrap(LiteFormat.standIns.sorted().first)
        let buy = try item(#"{"type":"tx","id":"h","kind":"launch_buy","summary":"Buy","status":"success","at":"2026-10-14T09:41:00.000Z","display":{"symbol":"\#(standIn)","quote":"XLM","amount":"20000000","minOut":"1"},"symbol":"\#(standIn)","ref":{"token":"CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"},"result":{"amountOut":"5000000000"},"feeCharged":"41210","feePayer":"user"}"#)
        let shown = StellarActivityPresenter.present(buy)
        XCTAssertEqual(shown.symbol, "arrow.down")
        XCTAssertEqual(shown.title, .bought(symbol: "CDLZ…CYSC"), "the short contract, never the stand-in")
        XCTAssertEqual(shown.subtitle, .trade(StellarActivityAmount(units: 5_000_000_000, code: "CDLZ…CYSC"), for: StellarActivityAmount(units: 20_000_000, code: "XLM")))
        XCTAssertEqual(shown.feeStroops, 41_210)
        XCTAssertFalse(shown.paidByDyorHQ)

        let swap = try item(#"{"type":"tx","id":"s","kind":"swap","summary":"Swap","status":"success","at":"2026-10-14T09:41:00.000Z","display":{"sell":"XLM","buy":"USDC","amountIn":"100000000","minOut":"18843341"},"result":{"amountOut":"18938032"},"feePayer":"sponsor","feeCharged":"100"}"#)
        let swapped = StellarActivityPresenter.present(swap)
        XCTAssertEqual(swapped.title, .swapped)
        XCTAssertEqual(swapped.subtitle, .swap(StellarActivityAmount(units: 100_000_000, code: "XLM"), to: StellarActivityAmount(units: 18_938_032, code: "USDC")))
        XCTAssertTrue(swapped.paidByDyorHQ)
        XCTAssertNil(swapped.feeStroops)

        // Friendbot's grant is Friendbot's own transaction (the server logs its payer "external"): its fee was never the
        // account's, and DyorHQ didn't pay it either, so the row shows no fee at all.
        let claim = try item(#"{"type":"tx","id":"f","kind":"faucet","summary":"Funded with Friendbot","status":"success","at":"2026-11-15T09:41:00.000Z","display":{"amount":"10000"},"feeCharged":"100","feePayer":"external"}"#)
        let claimed = StellarActivityPresenter.present(claim)
        XCTAssertEqual(claimed.title, .fundedWithFriendbot)
        XCTAssertNil(claimed.feeStroops, "Friendbot's fee, not the account's")
        XCTAssertFalse(claimed.paidByDyorHQ)

        let send = try item(#"{"type":"tx","id":"p","kind":"payment","summary":"Send","status":"success","at":"2026-10-14T09:41:00.000Z","display":{"asset":"XLM","amount":"10.5","to":"GABC"}}"#)
        XCTAssertEqual(StellarActivityPresenter.present(send).title, .sent(code: "XLM"))
        XCTAssertEqual(StellarActivityPresenter.present(send).subtitle, .to(address: "GABC", amount: StellarActivityAmount(units: 105_000_000, code: "XLM")))

        // A dispersal's batch: what it sent in all and to how many, its recipients from the item's own list.
        let dispersed = try item(#"{"type":"tx","id":"d","kind":"disperse","summary":"Send 405 USDC to 3 recipients","status":"success","at":"2026-11-15T09:41:00.000Z","display":{"asset":"USDC","total":"405","count":3,"batch":1,"batches":1},"payouts":[{"to":"GABC","amount":"1250000000"},{"to":"GDEF","amount":"2500000000"},{"to":"CABC","amount":"300000000"}]}"#)
        XCTAssertEqual(StellarActivityPresenter.present(dispersed).symbol, "arrow.up")
        XCTAssertEqual(StellarActivityPresenter.present(dispersed).title, .sent(code: "USDC"))
        XCTAssertEqual(StellarActivityPresenter.present(dispersed).subtitle, .words("405 USDC to 3 recipients"))
        XCTAssertEqual(dispersed.payouts?.count, 3)
        let unlisted = try item(#"{"type":"tx","id":"d","kind":"disperse","summary":"Send","status":"success","at":"2026-11-15T09:41:00.000Z","display":{"asset":"XLM","total":"12.5","count":20}}"#)
        XCTAssertEqual(StellarActivityPresenter.present(unlisted).subtitle, .words("12.5 XLM to 20 recipients"), "an item without its list says how many from its display")

        // A row of a kind this build no longer words (an earlier API logged it): the server's own title.
        let old = try item(#"{"type":"tx","id":"c","kind":"moment_collect","summary":"Collect 3 editions of Sunset","title":"Collected Sunset","status":"success","at":"2026-10-14T09:41:00.000Z","display":{"quantity":3,"total":"30000000","quote":"USDC","title":"Sunset"}}"#)
        XCTAssertEqual(StellarActivityPresenter.present(old).title, .other("Collected Sunset"))
        XCTAssertEqual(StellarActivityPresenter.present(old).symbol, "circle")

        let cases: [(String, String, StellarActivityPresentation.Title)] = [
            (#""kind":"launch_create","display":{"symbol":"ECAT","name":"E Cat"}"#, "flame.fill", .launched(symbol: "ECAT")),
            (#""kind":"launch_sell","display":{"symbol":"ECAT","quote":"XLM","amount":"5"}"#, "arrow.up", .sold(symbol: "ECAT")),
            (#""kind":"launch_claim","display":{"symbol":"ECAT"}"#, "dollarsign.circle.fill", .collectedCreatorFees(symbol: "ECAT")),
            (#""kind":"launch_graduate","display":{"symbol":"ECAT"}"#, "checkmark.seal.fill", .graduated(symbol: "ECAT")),
            (#""kind":"earn_deposit","display":{"asset":"USDC","amount":"1"}"#, "leaf", .supplied(code: "USDC")),
            (#""kind":"earn_withdraw","display":{"asset":"native","amount":"1"}"#, "leaf", .withdrew(code: "XLM")),
            (#""kind":"bridge_out","display":{"amount":"1"}"#, "point.3.connected.trianglepath.dotted", .bridged(code: "USDC")),
            (#""kind":"trust","display":{"asset":"USDC"}"#, "checkmark.circle", .enabled(code: "USDC")),
            (#""kind":"activate""#, "checkmark.circle", .setUpAccount),
            (#""kind":"restore""#, "checkmark.circle", .restoredData),
            (#""kind":"faucet","display":{"amount":"10000"}"#, "checkmark.circle", .fundedWithFriendbot),
            (#""kind":"faucet""#, "checkmark.circle", .fundedWithFriendbot),
            (#""kind":"blend_borrow","title":"Borrowed USDC""#, "circle", .other("Borrowed USDC")),
        ]
        for (fields, symbol, title) in cases {
            let shown = StellarActivityPresenter.present(try item(#"{"type":"tx","id":"x","summary":"s","status":"success","at":"2026-10-14T09:41:00.000Z",\#(fields)}"#))
            XCTAssertEqual(shown.symbol, symbol, fields)
            XCTAssertEqual(shown.title, title, fields)
        }
        let bridgeIn = try item(#"{"type":"bridge","id":"b","kind":"monad_to_stellar","summary":"Moved","amount":"12500000","status":"completed","at":"2026-10-14T09:41:00.000Z"}"#)
        XCTAssertEqual(StellarActivityPresenter.present(bridgeIn).subtitle, .route(from: "Monad", to: "Stellar"))
        // Friendbot's grant (decision 7) says how much it brought, in XLM.
        let friendbot = try item(#"{"type":"tx","id":"f","kind":"faucet","summary":"Funded with Friendbot","status":"success","at":"2026-10-14T09:41:00.000Z","display":{"amount":"10000"}}"#)
        XCTAssertEqual(StellarActivityPresenter.present(friendbot).subtitle, .amount(StellarActivityAmount(units: 100_000_000_000, code: "XLM")))
        // A cash transfer from before cash was removed until mainnet: the neutral title, with its amount.
        let cash = try item(#"{"type":"cash","id":"c1","kind":"withdraw","summary":"Cashed out native","title":"Cashed out XLM","amount":"50","display":{"asset":"native"},"status":"completed","at":"2026-10-14T09:41:00.000Z"}"#)
        XCTAssertEqual(StellarActivityPresenter.present(cash).title, .other("Transaction"))
        XCTAssertEqual(StellarActivityPresenter.present(cash).subtitle, .amount(StellarActivityAmount(units: 500_000_000, code: "XLM")))

        // Whatever an item holds, no word of the presentation is an old server's stand-in, and no name is empty.
        let kinds = ["launch_buy", "launch_sell", "launch_create", "launch_claim", "launch_graduate", "moment_collect", "swap",
                     "payment", "trust", "earn_deposit", "earn_withdraw", "blend_borrow", "launch_claim_rewards", "launch_claim_owed", "launch_refund",
                     "launch_graduate_fallback", "launch_mark_stuck", "launch_rescue", "launch_harvest", "launch_recipient_transfer",
                     "launch_recipient_execute", "launch_recipient_cancel", "deposit", "disperse"]
        for raw in LiteFormat.standIns.sorted() + [""] {
            for kind in kinds {
                let shown = StellarActivityPresenter.present(try item(#"{"type":"tx","id":"t","kind":"\#(kind)","summary":"Buy \#(raw) with 2 XLM","status":"success","at":"2026-10-14T09:41:00.000Z","title":"Bought \#(raw)","subtitle":"\#(raw)","symbol":"\#(raw)","name":"\#(raw)","display":{"symbol":"\#(raw)","asset":"\#(raw)","sell":"\#(raw)","buy":"\#(raw)","quote":"\#(raw)","amount":"1","amountIn":"1","price":"1","total":"1","name":"\#(raw)","title":"\#(raw)"},"result":{"amountOut":"3"}}"#))
                let words = "\(shown)"
                for standIn in LiteFormat.standIns { XCTAssertFalse(words.contains(standIn), "\(kind): \(shown)") }
                XCTAssertFalse(words.contains("\"\""), "an empty name: \(kind): \(shown)")
            }
        }
    }

    /// Reviewer: the phone worded five launch kinds and showed the server's English for launchpad v2's own (a server that
    /// took them for swaps said "Swapped"). Each is worded as the phone titles it when it settles (LaunchV2Store's
    /// translated LaunchV2 table), or with Monad's own words for a graduation and a pool fee collection, with the symbol
    /// Monad's activity gives its kind of action.
    func testActivityWordsLaunchpadV2sOwnKinds() throws {
        func shown(_ fields: String) throws -> StellarActivityPresentation {
            StellarActivityPresenter.present(try item(#"{"type":"tx","id":"x","summary":"Swap","title":"Swapped","status":"success","at":"2026-10-14T09:41:00.000Z",\#(fields)}"#))
        }
        let saved = LiteL10n.locale
        defer { LiteL10n.locale = saved }
        LiteL10n.locale = Locale(identifier: "en_US")
        let xlm = { (units: Int64) in StellarActivityAmount(units: units, code: "XLM") }
        let ecat = { (units: Int64) in StellarActivityAmount(units: units, code: "ECAT") }
        let recipient = "GDWUSKGGFDI4FRXK5EBTRECZSVQSSWJHHJOGH6JWG3AUMFFMQ435DIAG"
        let cases: [(String, String, StellarActivityPresentation.Title, StellarActivityPresentation.Subtitle?)] = [
            (#""kind":"launch_claim_rewards","display":{"symbol":"ECAT","quote":"XLM","pendingQuote":"3000000","pendingToken":"0"}"#,
             "arrow.down.circle.fill", .launchV2("Claimed ECAT holder rewards"), .amounts([xlm(3_000_000)])),
            (#""kind":"launch_claim_rewards","display":{"symbol":"ECAT","quote":"XLM","pendingQuote":"3000000","pendingToken":"12000000000"}"#,
             "arrow.down.circle.fill", .launchV2("Claimed ECAT holder rewards"), .amounts([xlm(3_000_000), ecat(12_000_000_000)])),
            (#""kind":"launch_claim_owed","display":{"asset":"USDC","amount":"25000000"}"#,
             "dollarsign.circle.fill", .launchV2("Collected creator fees owed to you"), .amount(StellarActivityAmount(units: 25_000_000, code: "USDC"))),
            (#""kind":"launch_refund","display":{"symbol":"ECAT","quote":"XLM","amount":"1000000000000","quoteOut":"100000"}"#,
             "arrow.up", .launchV2("Refunded ECAT"), .trade(ecat(1_000_000_000_000), for: xlm(100_000))),
            (#""kind":"launch_refund","display":{"symbol":"ECAT","quote":"XLM","amount":"1000000000000","quoteOut":"100000"},"result":{"amountOut":"100001"}"#,
             "arrow.up", .launchV2("Refunded ECAT"), .trade(ecat(1_000_000_000_000), for: xlm(100_001))),
            (#""kind":"launch_graduate_fallback","display":{"symbol":"ECAT","venue":"Soroswap"}"#, "checkmark.seal.fill", .graduated(symbol: "ECAT"), .venue("Soroswap")),
            (#""kind":"launch_mark_stuck","display":{"symbol":"ECAT"}"#, "checkmark.seal.fill", .launchV2("ECAT's graduation marked delayed"), nil),
            (#""kind":"launch_rescue","display":{"symbol":"ECAT"}"#, "checkmark.seal.fill", .launchV2("Refunds opened for ECAT"), nil),
            (#""kind":"launch_harvest","display":{"symbol":"ECAT","quote":"XLM"}"#, "dollarsign.circle.fill", .collectedPoolFees(symbol: "ECAT"), nil),
            (#""kind":"launch_recipient_transfer","display":{"symbol":"ECAT","newRecipient":"\#(recipient)"}"#,
             "dollarsign.circle.fill", .launchV2("Changed ECAT's fee recipient"), .to(address: recipient, amount: nil)),
            (#""kind":"launch_recipient_execute","display":{"symbol":"ECAT","newRecipient":"\#(recipient)"}"#,
             "dollarsign.circle.fill", .launchV2("Changed ECAT's fee recipient"), .to(address: recipient, amount: nil)),
            (#""kind":"launch_recipient_cancel","display":{"symbol":"ECAT","proposed":"\#(recipient)"}"#,
             "dollarsign.circle.fill", .launchV2("Vetoed the change of ECAT's fee recipient"), nil),
        ]
        for (fields, symbol, title, subtitle) in cases {
            let presented = try shown(fields)
            XCTAssertEqual(presented.symbol, symbol, fields)
            XCTAssertEqual(presented.title, title, fields)
            XCTAssertEqual(presented.subtitle, subtitle, fields)
        }
        // One that names no coin has the server's words, never a title with an empty name.
        XCTAssertEqual(try shown(#""kind":"launch_rescue","summary":"Open refunds""#).title, .other("Swapped"))

        // In the app's language, as the notification that settled it was.
        guard LiteL10n.bundle.url(forResource: "LaunchV2", withExtension: "strings", subdirectory: nil, localization: "fr") != nil else {
            throw XCTSkip("the catalog is compiled into the bundle by Xcode's build (xcodebuild), not by swift build")
        }
        LiteL10n.locale = Locale(identifier: "fr_FR")
        XCTAssertEqual(try shown(#""kind":"launch_claim_rewards","display":{"symbol":"ECAT"}"#).title, .launchV2("Récompenses de détenteur ECAT récupérées"))
        XCTAssertEqual(try shown(#""kind":"launch_refund","display":{"symbol":"ECAT"}"#).title, .launchV2("ECAT remboursé"))
        XCTAssertEqual(try shown(#""kind":"launch_claim_owed","display":{}"#).title, .launchV2("Frais de créateur dus récupérés"))
    }

    /// WP-43: Recent Activity lists the account's whole history. A payment on the ledger that DyorHQ didn't make (the
    /// server's `chain` items) reads as DyorHQ's own of its kind: a deposit from another wallet ("Received XLM", from
    /// whom), a send ("Sent USDC", to whom, a contract too), a swap.
    func testActivityWordsTheLedgersPayments() throws {
        func shown(_ fields: String, type: String = "tx") throws -> StellarActivityPresentation {
            StellarActivityPresenter.present(try item(#"{"type":"\#(type)","id":"x","summary":"Claim 12.3 vested coins","status":"success","at":"2026-10-19T09:41:00.000Z",\#(fields)}"#))
        }
        let saved = LiteL10n.locale
        defer { LiteL10n.locale = saved }
        LiteL10n.locale = Locale(identifier: "en_US")
        let friend = "GAMX62ZD4FWIKMWGVPEDR6WNL2TYTPQMO2ZJEAZUAON7VCZ5G2GWDF7W"
        let pool = "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"

        let deposit = try shown(#""kind":"deposit","feePayer":"external","symbol":"XLM","display":{"asset":"XLM","amount":"25","from":"\#(friend)"}"#, type: "chain")
        XCTAssertEqual([deposit.symbol], ["arrow.down"])
        XCTAssertEqual(deposit.title, .received(code: "XLM"))
        XCTAssertEqual(deposit.subtitle, .from(address: friend, amount: StellarActivityAmount(units: 250_000_000, code: "XLM")))
        XCTAssertNil(deposit.feeStroops, "the sender paid its fee")
        XCTAssertFalse(deposit.paidByDyorHQ)
        // A merge into the account: no amount on the ledger's record.
        XCTAssertEqual(try shown(#""kind":"deposit","display":{"asset":"XLM","amount":null,"from":"\#(friend)"}"#, type: "chain").subtitle, .from(address: friend, amount: nil))
        // Another issuer's look-alike, as the server names it: never the real code alone.
        XCTAssertEqual(try shown(#""kind":"deposit","display":{"asset":"USDC:GAMX…DF7W","amount":"100"}"#, type: "chain").title, .received(code: "USDC:GAMX…DF7W"))
        let sent = try shown(#""kind":"payment","feePayer":"user","display":{"asset":"USDC","amount":"3","to":"\#(pool)"}"#, type: "chain")
        XCTAssertEqual(sent.title, .sent(code: "USDC"))
        XCTAssertEqual(sent.subtitle, .to(address: pool, amount: StellarActivityAmount(units: 30_000_000, code: "USDC")), "to a contract too")
        let swap = try shown(#""kind":"swap","display":{"sell":"XLM","buy":"USDC","amountIn":"100000000"},"result":{"amountOut":"20000000"}"#, type: "chain")
        XCTAssertEqual(swap.subtitle, .swap(StellarActivityAmount(units: 100_000_000, code: "XLM"), to: StellarActivityAmount(units: 20_000_000, code: "USDC")))

    }

    /// An item a newer server words in a way this build doesn't know, or one that doesn't name what its words need: the
    /// server's own words while none of them is a stand-in, else "Transaction". Amounts carry a code or aren't shown.
    func testActivityFallsBackToCleanWords() throws {
        func shown(_ fields: String) throws -> StellarActivityPresentation {
            StellarActivityPresenter.present(try item(#"{"type":"tx","id":"x","status":"success","at":"2026-10-14T09:41:00.000Z",\#(fields)}"#))
        }
        XCTAssertEqual(try shown(#""kind":"blend_borrow","summary":"Borrow 5 USDC""#).title, .other("Borrow 5 USDC"))
        XCTAssertEqual(try shown(#""kind":"blend_borrow","summary":"Buy TOKEN with 2 XLM""#).title, .other("Transaction"), "an old server's stand-in in a sentence")
        XCTAssertEqual(try shown(#""kind":"blend_borrow","title":"Bought $TOKEN","summary":"Borrow 5 USDC""#).title, .other("Borrow 5 USDC"))
        XCTAssertNil(try shown(#""kind":"blend_borrow","summary":"s","subtitle":"for TOKEN""#).subtitle)

        // Known kinds that don't name their coin or asset.
        XCTAssertEqual(try shown(#""kind":"launch_buy","summary":"Buy with 2 XLM","display":{"amount":"20000000","quote":"XLM"}"#).title, .other("Buy with 2 XLM"))
        XCTAssertEqual(try shown(#""kind":"launch_create","summary":"Launch TOKEN","display":{"quote":"XLM"}"#).title, .other("Transaction"))
        XCTAssertEqual(try shown(#""kind":"payment","summary":"","display":{"amount":"1"}"#).title, .other("Transaction"))
        XCTAssertEqual(try shown(#""kind":"trust","summary":"Enable""#).title, .other("Enable"))

        // A swap's or a trade's amount whose asset isn't named isn't shown with an empty code.
        let swap = try shown(#""kind":"swap","summary":"Swap","display":{"amountIn":"100000000","minOut":"1"},"result":{"amountOut":"5"}"#)
        XCTAssertEqual(swap.title, .swapped)
        XCTAssertNil(swap.subtitle)
        let buy = try shown(#""kind":"launch_buy","summary":"Buy","display":{"symbol":"ECAT","amount":"20000000"},"result":{"amountOut":"5000000000"}"#)
        XCTAssertEqual(buy.title, .bought(symbol: "ECAT"))
        XCTAssertEqual(buy.subtitle, .amount(StellarActivityAmount(units: 5_000_000_000, code: "ECAT")), "what it cost has no quote named: only what it brought")
        // A swap never borrows the item's own symbol for a side it doesn't name.
        let oneSided = try shown(#""kind":"swap","summary":"Swap","symbol":"ECAT","display":{"sell":"XLM","amountIn":"10"},"result":{"amountOut":"5"}"#)
        XCTAssertNil(oneSided.subtitle)
        // A payment names its asset by the server's resolved symbol when the display has its contract.
        let token = "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"
        XCTAssertEqual(try shown(#""kind":"payment","summary":"Send","symbol":"ECAT","display":{"asset":"\#(token)","amount":"1"}"#).title, .sent(code: "ECAT"))
        XCTAssertEqual(try shown(#""kind":"payment","summary":"Send","display":{"asset":"\#(token)","amount":"1"}"#).title, .sent(code: "CDLZ…CYSC"))
    }

    // MARK: - StellarFeeSummary

    /// A verifier vector's transaction (StellarKit's shared vectors) as a built plan step.
    /// `roles`: the pins name each contract's role, as the vector's do (a router's swap is then of the swap class).
    private static func vector(_ name: String, roles: Bool = false) throws -> (step: String, pinned: PinnedContracts) {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { url.deleteLastPathComponent() }
        url.appendPathComponent("StellarKit/Tests/StellarCoreTests/Vectors/verifier.json")
        let vectors = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        let v = try XCTUnwrap(vectors.first { $0["name"] as? String == name })
        let step = v["step"] as? [String: Any] ?? [:]
        var json: [String: Any] = ["id": name, "label": name, "status": "built", "xdr": v["envelope"]!, "intent": v["intent"]!,
                                   "stepKind": (v["intent"] as? [String: Any])?["kind"] ?? "x"]
        json["feePayer"] = step["feePayer"]
        json["sponsorReason"] = step["sponsorReason"]
        let policy = v["feePolicy"] as! [String: String]
        let pinned = PinnedContracts(network: .testnet, sponsor: v["sponsor"] as! String, launchTokenWasmHash: v["launchTokenWasmHash"] as! String,
                                     roles: (roles ? v["roles"] as? [String: [String]] ?? [:] : [:]).merging(["all": v["allowed"] as! [String]]) { $1 },
                                     setupAsset: "",
                                     feePolicy: FeePolicy(maxFee: Int64(policy["maxFee"]!)!, maxInclusionFeePerOp: Int64(policy["maxInclusionPerOp"]!)!))
        return (String(data: try JSONSerialization.data(withJSONObject: json), encoding: .utf8)!, pinned)
    }

    private func fees(_ steps: [String], pinned: PinnedContracts) throws -> PlanFees {
        let plan = try decode(PlanView.self, #"{"planId":"p","kind":"k","expiresAt":"2030-01-01T00:00:00.000Z","steps":[\#(steps.joined(separator: ","))]}"#)
        return try PlanFees(plan: plan, pinned: pinned)
    }

    private let unbuiltSwap = #"{"id":"u","label":"Swap","status":"pending","stepKind":"swap_soroswap","maxFee":"500000"}"#

    // MARK: - The fee defaults

    /// The phone's fee estimates without history are the server's (fees.ts DEFAULT_ESTIMATES, written to classes.json by
    /// gen-vectors.ts): every kind, the same figure.
    func testTheFeeDefaultsAreTheServers() throws {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { url.deleteLastPathComponent() }
        url.appendPathComponent("StellarKit/Tests/StellarCoreTests/Vectors/classes.json")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let server = try XCTUnwrap(json["defaultEstimates"] as? [String: String])
        XCTAssertEqual(Set(server.keys), Set(StellarFeeDefaults.estimates.keys))
        for (kind, stroops) in server { XCTAssertEqual(StellarFeeDefaults.estimate(kind), Int64(stroops), kind) }
    }

    // MARK: - What a built plan may enable, before anything signs

    /// A plan whose built steps enable what the action doesn't need is refused before the review, whatever the order
    /// of its steps: a send whose last step enables a token never sends its payment first and then stops. Every built
    /// step's trustline is held to the bindings, at the maximum limit.
    func testABuiltPlanIsHeldToWhatItMayEnableBeforeAnythingSigns() throws {
        let (trust, pinned) = try Self.vector("user-paid trust ok")
        let trustJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(trust.utf8)) as? [String: Any])
        let intent = try XCTUnwrap(trustJSON["intent"] as? [String: Any])
        let spec = try XCTUnwrap((intent["trust"] as? [String])?.first)
        let usdc = try XCTUnwrap(LiteStore.assetContract(spec, network: .testnet))
        let user = "GDRXE2BQUC3AZNPVFSCEZ76NJ3WWL25FYFK6RGZGIEKWE4SOOHSUJUJ6" // the vectors' user
        let friend = "GCFIRY65OQE7DFP5KLNS2PF2LVZMUZYJX4OZIEQ36N2IQANUB5XVYOJR"
        let send = #"{"id":"s1","label":"Send","status":"built","xdr":"\#(TestEnvelope.payment(from: user, to: friend, stroops: 10_000_000))","intent":{"kind":"payment","summary":"Send 1 XLM","spend":{"XLM":"10000000"},"to":"\#(friend)"},"stepKind":"payment","maxFee":"100","feePayer":"user","reserveDelta":0}"#
        func plan(_ steps: [String]) throws -> PlanView {
            try decode(PlanView.self, #"{"planId":"p","kind":"payment","expiresAt":"2030-01-01T00:00:00.000Z","steps":[\#(steps.joined(separator: ","))]}"#)
        }
        // Every classic operation allowed, so the trustline is judged by what the action may enable alone.
        let toFriend = PlanBindings(destination: .confirmed(to: friend, memo: nil), classes: [.classic, .token, .restore], ops: Set(PlanBindings.Op.allCases))
        XCTAssertThrowsError(try LiteStore.checkBuilt(try plan([send, trust]), bindings: toFriend, user: user, pinned: pinned), "the Enable last") { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "user-paid trust ok", reason: "The transaction enables a token this action doesn't need."))
        }
        XCTAssertThrowsError(try LiteStore.checkBuilt(try plan([trust, send]), bindings: toFriend, user: user, pinned: pinned), "the Enable first") { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "user-paid trust ok", reason: "The transaction enables a token this action doesn't need."))
        }

        // The token the user chose to enable: its trustline at the maximum passes, one at a lower limit doesn't.
        let chosen = PlanBindings(enabling: [usdc], classes: [.classic], ops: [.changeTrust])
        XCTAssertNoThrow(try LiteStore.checkBuilt(try plan([trust]), bindings: chosen, user: user, pinned: pinned))
        let (capped, _) = try Self.vector("trust of the bound asset below the maximum")
        XCTAssertThrowsError(try LiteStore.checkBuilt(try plan([capped]), bindings: chosen, user: user, pinned: pinned)) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "trust of the bound asset below the maximum", reason: "A trustline's limit must be the maximum."))
        }
    }

    /// The review is held to the step binding the run is held to (`PlanBindings.checkPlan`, `Check.transaction`), so
    /// it never shows a plan the run would stop in: a path payment in a send or a deposit (classic, but not a classic
    /// operation either action holds), a step it holds unbuilt of no kind it knows, or a restore that serves no step
    /// right after it, or whose next step doesn't use what it brings back.
    func testTheReviewRefusesWhatTheStepBindingRefuses() throws {
        let (path, pinned) = try Self.vector("path payment ok")
        let (pay, _) = try Self.vector("payment ok")
        let payJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(pay.utf8)) as? [String: Any])
        let friend = try XCTUnwrap((payJSON["intent"] as? [String: Any])?["to"] as? String)
        let user = "GAQKCKSB3YEAQDIBZAVHMAL5PBFCPWIA52TKIUXYIBNSJRQIDVHQB4SF"
        func plan(_ steps: [String]) throws -> PlanView {
            try decode(PlanView.self, #"{"planId":"p","kind":"k","expiresAt":"2030-01-01T00:00:00.000Z","steps":[\#(steps.joined(separator: ","))]}"#)
        }
        let shape = LiteStore.sendShape(.classic("native"), to: friend, from: user, network: .testnet)
        let send = PlanBindings(destination: .confirmed(to: friend, memo: nil), classes: shape.classes, ops: shape.ops, calls: shape.calls)
        XCTAssertNoThrow(try LiteStore.checkBuilt(try plan([pay]), bindings: send, user: user, pinned: pinned))
        let deposit = PlanBindings(classes: [.earnDeposit, .restore], ops: [])
        for (action, bindings) in [("send", send), ("deposit", deposit)] {
            XCTAssertThrowsError(try LiteStore.checkBuilt(try plan([path, pay]), bindings: bindings, user: user, pinned: pinned), action) { error in
                XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "path payment ok", reason: PlanBindings.notThisAction), action)
            }
        }

        // A step held unbuilt: of a kind the phone knows and the action has, never a restore.
        for (kind, reason) in [(nil, PlanBindings.unknownKind), ("launch_mystery", PlanBindings.unknownKind), ("restore", PlanBindings.restoreServesNothing),
                               ("payment_token", PlanBindings.notThisAction)] as [(String?, String)] {
            let next = #"{"id":"s2","label":"Next","status":"pending","maxFee":"100","feePayer":"user"\#(kind.map { #","stepKind":"\#($0)""# } ?? "")}"#
            let after = #"{"id":"s3","label":"After","status":"pending","maxFee":"100","feePayer":"user","stepKind":"payment"}"#
            XCTAssertThrowsError(try LiteStore.checkBuilt(try plan([pay, next, after]), bindings: send, user: user, pinned: pinned), kind ?? "no kind") { error in
                XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "Next", reason: reason), kind ?? "no kind")
            }
        }

        // A restore serves the step right after it, which must use what it brings back.
        let (restore, _) = try Self.vector("restore ok")
        let (served, _) = try Self.vector("launch token transfer that uses the restored data ok")
        let (other, _) = try Self.vector("launch token transfer ok")
        let token = PlanBindings(destination: .confirmed(to: friend, memo: nil), classes: [.token, .restore], ops: [])
        XCTAssertNoThrow(try LiteStore.checkBuilt(try plan([restore, served]), bindings: token, user: user, pinned: pinned))
        XCTAssertThrowsError(try LiteStore.checkBuilt(try plan([restore, other]), bindings: token, user: user, pinned: pinned)) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "launch token transfer ok", reason: PlanBindings.restoreServesNothing))
        }
        XCTAssertThrowsError(try LiteStore.checkBuilt(try plan([served, restore]), bindings: token, user: user, pinned: pinned), "a restore last") { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "restore ok", reason: PlanBindings.restoreServesNothing))
        }
        // A classic send calls no contract: it has no restore at all.
        XCTAssertThrowsError(try LiteStore.checkBuilt(try plan([restore, pay]), bindings: send, user: user, pinned: pinned)) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "restore ok", reason: PlanBindings.notThisAction))
        }
        // A restore that brings back nothing, or names data it only reads, serves no step.
        for name in ["restore with an empty footprint", "restore of data it only reads"] {
            let (bad, _) = try Self.vector(name)
            XCTAssertThrowsError(try LiteStore.checkBuilt(try plan([bad, served]), bindings: token, user: user, pinned: pinned), name) { error in
                XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: name, reason: PlanBindings.restoreServesNothing), name)
            }
        }
    }

    /// The review never shows a figure that stands in front of the minimum enforced: a step not built yet with an
    /// intent of its own, or a second step naming an asset to receive that another names, is refused before the review.
    func testTheReviewRefusesAnUnbuiltIntentAndAnAssetReceivedTwice() throws {
        let (path, pinned) = try Self.vector("path payment ok")
        let user = "GDRXE2BQUC3AZNPVFSCEZ76NJ3WWL25FYFK6RGZGIEKWE4SOOHSUJUJ6"
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(path.utf8)) as? [String: Any])
        let intent = try XCTUnwrap(json["intent"] as? [String: Any])
        let usdc = try XCTUnwrap((intent["receive"] as? [String: Any])?.keys.first)
        func plan(_ steps: [String]) throws -> PlanView {
            try decode(PlanView.self, #"{"planId":"p","kind":"swap","expiresAt":"2030-01-01T00:00:00.000Z","steps":[\#(steps.joined(separator: ","))]}"#)
        }
        let sdex = PlanBindings(minimums: [usdc: 1], classes: [.classic], ops: [.changeTrust, .pathPaymentStrictSend])
        XCTAssertNoThrow(try LiteStore.checkBuilt(try plan([path]), bindings: sdex, user: user, pinned: pinned))
        // An unbuilt SDEX swap whose intent names 100: the review would show 100 while the run held the step to the bound.
        let unbuilt = #"{"id":"u","label":"Swap","status":"pending","stepKind":"swap_sdex","maxFee":"20000","feePayer":"user","intent":{"kind":"swap","summary":"","spend":{},"receive":{"\#(usdc)":"100"}}}"#
        XCTAssertThrowsError(try LiteStore.checkBuilt(try plan([unbuilt]), bindings: sdex, user: user, pinned: pinned)) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "Swap", reason: PlanBindings.unbuiltIntent))
        }
        // Two built steps naming the same asset (no starter): refused.
        let second = path.replacingOccurrences(of: #""id":"path payment ok""#, with: #""id":"second""#)
        XCTAssertThrowsError(try LiteStore.checkBuilt(try plan([path, second]), bindings: sdex, user: user, pinned: pinned)) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "path payment ok", reason: PlanBindings.receivedTwice))
        }
    }

    /// The review's half of the starter binding: a fee-0 starter swap the review holds built is held to the starter's
    /// minimum (the lesser figure), only in a plan bound as a starter; a user-paid swap built for the review is held to
    /// the picked route's.
    func testTheReviewHoldsABuiltStarterToTheStartersMinimumAndAUsersSwapToThePickedOne() throws {
        let (starter, pinned) = try Self.vector("starter swap with a fee of 0", roles: true)
        let (userPaid, _) = try Self.vector("swap within cap", roles: true)
        let user = "GDRXE2BQUC3AZNPVFSCEZ76NJ3WWL25FYFK6RGZGIEKWE4SOOHSUJUJ6"
        let usdc = "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA" // both bring 1 base unit
        func plan(_ step: String) throws -> PlanView {
            try decode(PlanView.self, #"{"planId":"p","kind":"swap","expiresAt":"2030-01-01T00:00:00.000Z","steps":[\#(step)]}"#)
        }
        let bound = PlanBindings(minimums: [usdc: 2], classes: [.classic, .swap, .restore], ops: [.changeTrust], starterMinimums: [usdc: 1])
        XCTAssertNoThrow(try LiteStore.checkBuilt(try plan(starter), bindings: bound, user: user, pinned: pinned), "the starter, at the starter's minimum")
        XCTAssertThrowsError(try LiteStore.checkBuilt(try plan(userPaid), bindings: bound, user: user, pinned: pinned), "the user's swap below the picked") { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .minimumNotConfirmed(step: "swap within cap"))
        }
        var unbound = bound
        unbound.starterMinimums = nil
        XCTAssertThrowsError(try LiteStore.checkBuilt(try plan(starter), bindings: unbound, user: user, pinned: pinned), "no starter bound") { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .minimumNotConfirmed(step: "starter swap with a fee of 0"))
        }
    }

    /// A starter can't stand behind a decoy: a built fee-0 starter swap at the starter's figure, beside a built step that
    /// names more of the same asset to receive (the picked route's figure, which the review would show in front of the
    /// starter's lesser one), is refused before the review, whichever of the two comes first.
    func testTheReviewRefusesABuiltStarterBesideADecoyNamingMoreOfTheSameAsset() throws {
        let (starter, pinned) = try Self.vector("starter swap with a fee of 0", roles: true)
        let (userPaid, _) = try Self.vector("swap within cap", roles: true)
        let user = "GDRXE2BQUC3AZNPVFSCEZ76NJ3WWL25FYFK6RGZGIEKWE4SOOHSUJUJ6"
        let usdc = "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA" // the starter brings 1 base unit
        func plan(_ steps: [String]) throws -> PlanView {
            try decode(PlanView.self, #"{"planId":"p","kind":"swap","expiresAt":"2030-01-01T00:00:00.000Z","steps":[\#(steps.joined(separator: ","))]}"#)
        }
        let bound = PlanBindings(minimums: [usdc: 2], classes: [.classic, .swap, .restore], ops: [.changeTrust], starterMinimums: [usdc: 1])
        XCTAssertNoThrow(try LiteStore.checkBuilt(try plan([starter]), bindings: bound, user: user, pinned: pinned), "the starter alone, at its figure")
        // The decoy: a user-paid swap, built, naming 2 of the same asset.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(userPaid.utf8)) as? [String: Any])
        var intent = try XCTUnwrap(json["intent"] as? [String: Any])
        intent["receive"] = [usdc: "2"]
        json["intent"] = intent
        json["id"] = "decoy"
        json["label"] = "Decoy"
        let decoy = try XCTUnwrap(String(data: try JSONSerialization.data(withJSONObject: json), encoding: .utf8))
        XCTAssertThrowsError(try LiteStore.checkBuilt(try plan([starter, decoy]), bindings: bound, user: user, pinned: pinned), "the decoy after") { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "Decoy", reason: PlanBindings.receivedTwice))
        }
        XCTAssertThrowsError(try LiteStore.checkBuilt(try plan([decoy, starter]), bindings: bound, user: user, pinned: pinned), "the decoy first") { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "starter swap with a fee of 0", reason: PlanBindings.receivedTwice))
        }
    }

    /// A token send is the token's own transfer, from the user to the address typed (`PlanBindings.calls`): a plan whose
    /// built step is the token's approve, the friend named as its destination, is refused before the review.
    func testATokenSendBuiltAsAnApproveIsRefusedBeforeTheReview() throws {
        let (transfer, pinned) = try Self.vector("SAC transfer ok")
        let (approve, _) = try Self.vector("an approve is refused")
        let transferJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(transfer.utf8)) as? [String: Any])
        let intent = try XCTUnwrap(transferJSON["intent"] as? [String: Any])
        let friend = try XCTUnwrap(intent["to"] as? String)
        let usdc = try XCTUnwrap((intent["spend"] as? [String: Any])?.keys.first)
        let user = "GDRXE2BQUC3AZNPVFSCEZ76NJ3WWL25FYFK6RGZGIEKWE4SOOHSUJUJ6"
        func plan(_ step: String) throws -> PlanView {
            try decode(PlanView.self, #"{"planId":"p","kind":"send","expiresAt":"2030-01-01T00:00:00.000Z","steps":[\#(step)]}"#)
        }
        let shape = LiteStore.sendShape(.token(contract: usdc, code: "USDC", decimals: 7), to: friend, from: user, network: .testnet)
        let send = PlanBindings(destination: .confirmed(to: friend, memo: nil), classes: shape.classes, ops: shape.ops, calls: shape.calls)
        XCTAssertNoThrow(try LiteStore.checkBuilt(try plan(transfer), bindings: send, user: user, pinned: pinned))
        XCTAssertThrowsError(try LiteStore.checkBuilt(try plan(approve), bindings: send, user: user, pinned: pinned)) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "an approve is refused", reason: PlanBindings.notThisAction))
        }
        // The transfer made twice, in two steps: each bound call is made once, so the second is refused.
        let again = transfer.replacingOccurrences(of: #""id":"SAC transfer ok""#, with: #""id":"again""#)
            .replacingOccurrences(of: #""label":"SAC transfer ok""#, with: #""label":"again""#)
        XCTAssertNotEqual(again, transfer)
        XCTAssertThrowsError(try LiteStore.checkBuilt(try plan("\(transfer),\(again)"), bindings: send, user: user, pinned: pinned)) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "again", reason: PlanBindings.notThisAction))
        }
    }

    /// What a send's steps may be, from what is sent and where (plans.ts `stepKindOf`): a classic asset to an account is
    /// a classic payment with no restore; a token, or anything to a contract, is the token's transfer, with a restore.
    func testASendsStepsFollowWhatItSendsAndWhere() throws {
        let account = "GCFIRY65OQE7DFP5KLNS2PF2LVZMUZYJX4OZIEQ36N2IQANUB5XVYOJR"
        let contract = "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"
        let user = "GDRXE2BQUC3AZNPVFSCEZ76NJ3WWL25FYFK6RGZGIEKWE4SOOHSUJUJ6"
        let classic = LiteStore.sendShape(.classic("native"), to: account, from: user, network: .testnet)
        XCTAssertEqual(classic.classes, [.classic])
        XCTAssertEqual(classic.ops, [.payment, .createAccount])
        XCTAssertNil(classic.calls, "a classic payment calls no contract")
        let xlm = try XCTUnwrap(LiteStore.assetContract("native", network: .testnet))
        for (asset, to, token) in [(LiteSpendAsset.classic("native"), contract, xlm), (.token(contract: contract, code: "ECAT", decimals: 7), account, contract)] {
            let shape = LiteStore.sendShape(asset, to: to, from: user, network: .testnet)
            XCTAssertEqual(shape.classes, [.token, .restore])
            XCTAssertEqual(shape.ops, [])
            XCTAssertEqual(shape.calls, [PlanBindings.Call(role: "token", fn: "transfer", args: [0: user, 1: to], contract: token, required: true)],
                           "the token's own transfer, from the user to the address typed, and only it")
        }
        XCTAssertEqual(LiteStore.sendShape(nil, to: account, from: user, network: .testnet).calls, [], "a token the phone can't name binds no call")
    }

    func testTheNetworkFeeRowSaysWhatThePhoneWorkedOut() throws {
        let (trust, pinned) = try Self.vector("user-paid trust ok")
        XCTAssertEqual(StellarFeeSummary(try fees([trust], pinned: pinned)).value, .upTo(stroops: 100))
        XCTAssertEqual(StellarFeeSummary(try fees([trust, unbuiltSwap], pinned: pinned)).value, .upToAndMore(stroops: 100, steps: 1))
        XCTAssertEqual(StellarFeeSummary(try fees([unbuiltSwap], pinned: pinned)).value, .pricedAsSigned)
        XCTAssertNil(StellarFeeSummary(try fees([trust], pinned: pinned)).sponsorReason)

        let (activate, sponsorPinned) = try Self.vector("activate ok")
        let setup = StellarFeeSummary(try fees([activate], pinned: sponsorPinned))
        XCTAssertEqual(setup.value, .paidByDyorHQ)
        XCTAssertEqual(setup.sponsorReason, .setup)
        XCTAssertTrue(try fees([activate], pinned: sponsorPinned).sponsorVerified)
        let both = StellarFeeSummary(try fees([activate, trust], pinned: sponsorPinned))
        XCTAssertEqual(both.value, .upTo(stroops: 100), "the user's own step is what the row prices")
        XCTAssertEqual(both.sponsorReason, .setup)

        // A mainnet starter swap, its own fee 0 for DyorHQ's fee-bump: the row says DyorHQ pays, and why.
        let (starter, starterPinned) = try Self.vector("starter swap with a fee of 0")
        let starterRow = StellarFeeSummary(try fees([starter], pinned: starterPinned))
        XCTAssertEqual(starterRow.value, .paidByDyorHQ)
        XCTAssertEqual(starterRow.sponsorReason, .starterSwap)
        // An unbuilt step the server says DyorHQ pays, at a ceiling of 0, is DyorHQ's too; one of the user's own and the
        // row prices that step.
        let promised = #"{"id":"p","label":"Swap","status":"pending","stepKind":"swap_soroswap","maxFee":"0","feePayer":"sponsor","sponsorReason":"starter_swap"}"#
        XCTAssertEqual(StellarFeeSummary(try fees([starter, promised], pinned: starterPinned)).value, .paidByDyorHQ)
        XCTAssertTrue(try fees([starter, promised], pinned: starterPinned).paidByDyorHQ)
        XCTAssertEqual(StellarFeeSummary(try fees([starter, unbuiltSwap], pinned: starterPinned)).value, .pricedAsSigned)
        XCTAssertFalse(try fees([starter, unbuiltSwap], pinned: starterPinned).paidByDyorHQ)
        // Any other check keeps its own words, and says nothing was sent: a resource fee out of range, a step DyorHQ is
        // said to pay that declares a fee of the user's own, a fee of 0 outside the setup and the starter swap.
        for name in ["resource fee above fee", "sponsored step that declares a fee", "a payment with a fee of 0"] {
            let (other, otherPinned) = try Self.vector(name)
            XCTAssertThrowsError(try fees([other], pinned: otherPinned), name) { error in
                XCTAssertTrue(LiteErrorText.describe(error).contains("Nothing was sent."), name)
            }
        }
        XCTAssertEqual(StellarFeeSummary.xlm(154_000), 0.0154)
    }

    /// The setup's Enable USDC runs at no more than the fee shown before the Set Up tap (§8.14).
    func testTheSetupRunsAtNoMoreThanTheFeeShownBeforeTheTap() throws {
        let (trust, pinned) = try Self.vector("user-paid trust ok")
        let unbuilt = { (fee: Int) in
            #"{"id":"trust","label":"Enable USDC","status":"pending","stepKind":"trust","maxFee":"\#(fee)","feePayer":"user","reserveDelta":1}"#
        }
        let plan = { (step: String) in
            try self.decode(PlanView.self, #"{"planId":"p","kind":"trust","expiresAt":"2030-01-01T00:00:00.000Z","steps":[\#(step)]}"#)
        }
        let shown = try fees([unbuilt(1_000)], pinned: pinned)

        // Not built yet: its ceiling comes down to the figure shown, and it must be built within it.
        let higher = try plan(unbuilt(50_000))
        XCTAssertEqual(try LiteSession.confirmed(try PlanFees(plan: higher, pinned: pinned), plan: higher, by: shown, pinned: pinned).maxFee("trust"), 1_000)
        let lower = try plan(unbuilt(500))
        XCTAssertEqual(try LiteSession.confirmed(try PlanFees(plan: lower, pinned: pinned), plan: lower, by: shown, pinned: pinned).maxFee("trust"), 500,
                       "a lower ceiling stays")

        // Built at once: its own fee (100 stroops) against the figure shown.
        let built = try plan(trust)
        let priced = try PlanFees(plan: built, pinned: pinned)
        XCTAssertEqual(try LiteSession.confirmed(priced, plan: built, by: shown, pinned: pinned), priced)
        XCTAssertThrowsError(try LiteSession.confirmed(priced, plan: built, by: try fees([unbuilt(99)], pinned: pinned), pinned: pinned)) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .feeAboveConfirmed(step: "user-paid trust ok"))
        }
    }

    /// A setup shown as DyorHQ's to pay stays DyorHQ's: a step the server now says the user pays is refused before
    /// anything is signed, as a change of payer (the same on every network), never as a fee that went up.
    func testASetupShownAsDyorHQsWithAStepOfTheUsersIsRefusedAsAChangeOfPayer() throws {
        let pinned = PinnedContracts.testnet
        let trust = { (payer: String, fee: Int) in
            #"{"id":"trust","label":"Enable USDC","status":"pending","stepKind":"trust","maxFee":"\#(fee)","feePayer":"\#(payer)","sponsorReason":"setup","reserveDelta":1}"#
        }
        let shown = try fees([trust("sponsor", 0)], pinned: pinned)
        XCTAssertTrue(shown.paidByDyorHQ)
        let plan = try decode(PlanView.self, #"{"planId":"p","kind":"activate","expiresAt":"2030-01-01T00:00:00.000Z","steps":[\#(trust("user", 1_000))]}"#)
        XCTAssertThrowsError(try LiteSession.confirmed(try PlanFees(plan: plan, pinned: pinned), plan: plan, by: shown, pinned: pinned)) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .payerNotConfirmed(step: "Enable USDC"))
        }
    }

    // MARK: - LiteMediaPolicy

    private let base = URL(string: "https://fmnjqrguvopusfufmirs.supabase.co/storage/v1/object/public/lite-media/")!
    private let render = URL(string: "https://fmnjqrguvopusfufmirs.supabase.co/storage/v1/render/image/public/lite-media/")!
    private let upload = "uploads/GDRXE2BQUC3AZNPVFSCEZ76NJ3WWL25FYFK6RGZGIEKWE4SOOHSUJUJ6/0f8fad5b-d9cb-469f-a165-70867728950e"

    func testOnlyDyorHQsOwnUploadsLoad() {
        let photo = base.absoluteString + upload + ".jpg"
        XCTAssertEqual(LiteMediaPolicy.imageSources(photo, base: base, renderBase: render, pixels: 300).map(\.absoluteString),
                       [render.absoluteString + upload + ".jpg?width=300&resize=contain&quality=70", photo])
        XCTAssertEqual(LiteMediaPolicy.imageSources(photo, base: base, renderBase: render, pixels: 1024).map(\.absoluteString), [photo], "above 768: the original")
        XCTAssertEqual(LiteMediaPolicy.imageSources(base.absoluteString + upload + ".gif", base: base, renderBase: render, pixels: 300).count, 1, "a gif isn't rendered")
        XCTAssertEqual(LiteMediaPolicy.imageSources(photo, base: base, renderBase: nil, pixels: 300).map(\.absoluteString), [photo], "Debug: originals only")

        let refused = [
            "https://evil.example/" + upload + ".jpg",
            "http://fmnjqrguvopusfufmirs.supabase.co/storage/v1/object/public/lite-media/" + upload + ".jpg",
            base.absoluteString + upload + ".jpg?x=1",
            base.absoluteString + upload + ".jpg#f",
            base.absoluteString + upload + ".svg",
            base.absoluteString + upload + ".mp4",
            base.absoluteString + "uploads/../" + upload + ".jpg",
            base.absoluteString + "uploads/GNOTANADDRESS/0f8fad5b-d9cb-469f-a165-70867728950e.jpg",
            base.absoluteString + "launches/GDRXE2BQUC3AZNPVFSCEZ76NJ3WWL25FYFK6RGZGIEKWE4SOOHSUJUJ6/0f8fad5b-d9cb-469f-a165-70867728950e.jpg",
            base.absoluteString + upload.uppercased() + ".jpg",
            base.absoluteString + upload + ".jpg/x",
            "https://user@fmnjqrguvopusfufmirs.supabase.co/storage/v1/object/public/lite-media/" + upload + ".jpg",
            "https://fmnjqrguvopusfufmirs.supabase.co:444/storage/v1/object/public/lite-media/" + upload + ".jpg",
            base.absoluteString + upload + ".jpg" + String(repeating: "a", count: 2100),
            "ipfs://bafy/" + upload + ".jpg",
            "",
        ]
        for uri in refused { XCTAssertEqual(LiteMediaPolicy.imageSources(uri, base: base, renderBase: render, pixels: 100), [], uri) }

        XCTAssertEqual(LiteMediaPolicy.videoURL(base.absoluteString + upload + ".mp4", base: base)?.absoluteString, base.absoluteString + upload + ".mp4")
        XCTAssertNotNil(LiteMediaPolicy.videoURL(base.absoluteString + upload + ".mov", base: base))
        XCTAssertNil(LiteMediaPolicy.videoURL(photo, base: base))

        // Debug's loopback stand-in over plain http; plain http to anywhere else never.
        let local = URL(string: "http://127.0.0.1:8000/lite/v1/local-media/lite-media/")!
        XCTAssertEqual(LiteMediaPolicy.imageSources(local.absoluteString + upload + ".png", base: local, renderBase: nil, pixels: nil).count, 1)
        XCTAssertEqual(LiteMediaPolicy.imageSources("http://127.0.0.1:9000/lite/v1/local-media/lite-media/" + upload + ".png", base: local, renderBase: nil, pixels: nil), [], "another port")
        let plain = URL(string: "http://media.example/lite-media/")!
        XCTAssertEqual(LiteMediaPolicy.imageSources(plain.absoluteString + upload + ".png", base: plain, renderBase: nil, pixels: nil), [])
    }

    // MARK: - StellarExplorer

    func testExplorerLinksAreBuiltFromThePinnedNetwork() {
        let hash = String(repeating: "ab", count: 32)
        XCTAssertEqual(StellarExplorer.transaction(hash, network: .testnet)?.absoluteString, "https://stellar.expert/explorer/testnet/tx/\(hash)")
        XCTAssertEqual(StellarExplorer.transaction(hash.uppercased(), network: .mainnet)?.absoluteString, "https://stellar.expert/explorer/public/tx/\(hash)")
        XCTAssertNil(StellarExplorer.transaction("abc", network: .testnet))
        XCTAssertNil(StellarExplorer.transaction(String(repeating: "zz", count: 32), network: .testnet))
        XCTAssertEqual(StellarExplorer.account(TestAccount.passkeyAddress, network: .testnet)?.absoluteString,
                       "https://stellar.expert/explorer/testnet/account/\(TestAccount.passkeyAddress)")
        XCTAssertNil(StellarExplorer.account("GABC", network: .testnet), "a checksum that fails")
        let contract = "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"
        XCTAssertEqual(StellarExplorer.contract(contract, network: .testnet)?.absoluteString, "https://stellar.expert/explorer/testnet/contract/\(contract)")
        XCTAssertNil(StellarExplorer.contract(TestAccount.passkeyAddress, network: .testnet))
        XCTAssertEqual(StellarExplorer.asset("XLM", network: .testnet)?.absoluteString, "https://stellar.expert/explorer/testnet/asset/XLM")
        XCTAssertEqual(StellarExplorer.asset("USDC:\(TestAccount.passkeyAddress)", network: .testnet)?.absoluteString,
                       "https://stellar.expert/explorer/testnet/asset/USDC-\(TestAccount.passkeyAddress)")
        XCTAssertEqual(StellarExplorer.asset(contract, network: .testnet)?.absoluteString, "https://stellar.expert/explorer/testnet/contract/\(contract)")
        XCTAssertNil(StellarExplorer.asset("US/DC:\(TestAccount.passkeyAddress)", network: .testnet))
    }

    // MARK: - LiteErrorText

    func testEveryErrorCodeHasItsCopy() {
        func copy(_ code: String, _ detail: [String: String] = [:], status: Int = 409) -> String {
            LiteErrorText.describe(LiteAPIError.server(status: status, code: code, message: "the server's words", detail: detail))
        }
        XCTAssertEqual(copy("not_enough_xlm_for_fee"), "Not enough XLM for the network fee. Swap some of what you hold for XLM first.")
        // The starter swap's own refusals: trying again is the user's own swap.
        XCTAssertEqual(copy("starter_used"), "DyorHQ already paid for your first swap into XLM. Nothing was sent. Try again to pay its network fee yourself.")
        XCTAssertEqual(copy("starter_unavailable"), "DyorHQ's free first swap into XLM isn't available right now. Nothing was sent. Try again to pay its network fee yourself.")
        // Worded for their case: a swap short of XLM for its own fee isn't sent to a swap, and an account that can't pay
        // the starter's fee itself is told to add XLM.
        XCTAssertEqual(copy("not_enough_xlm_for_fee", ["action": "swap", "need": "100", "spendable": "0"]),
                       "Not enough XLM for this swap's network fee. Add XLM to your account first.")
        XCTAssertEqual(copy("starter_used", ["canPay": "false"], status: 409),
                       "DyorHQ already paid for your first swap into XLM. Nothing was sent. Add XLM to your account to swap.")
        XCTAssertEqual(copy("starter_unavailable", ["canPay": "false"], status: 429),
                       "DyorHQ's free first swap into XLM isn't available right now. Nothing was sent. Add XLM to your account to swap.")
        XCTAssertEqual(copy("starter_unavailable", ["canPay": "true"], status: 429),
                       "DyorHQ's free first swap into XLM isn't available right now. Nothing was sent. Try again to pay its network fee yourself.")
        XCTAssertEqual(copy("sponsor_limit"), "DyorHQ's free setup is busy today. Try again tomorrow.", "a setup's limit stays its own")
        XCTAssertEqual(copy("tx_rejected", ["code": "tx_insufficient_fee"]), "Not enough XLM for the network fee. Swap some of what you hold for XLM first.")
        XCTAssertEqual(copy("tx_rejected", ["code": "tx_insufficient_balance"]), "Not enough XLM for the network fee. Swap some of what you hold for XLM first.")
        XCTAssertEqual(copy("not_enough_xlm_for_reserve"), "Not enough XLM for Stellar's minimum balance.")
        XCTAssertEqual(copy("tx_rejected", ["code": "op_low_reserve"]), "Not enough XLM for Stellar's minimum balance.")
        XCTAssertEqual(copy("tx_rejected", ["code": "CHANGE_TRUST_LOW_RESERVE"]), "Not enough XLM for Stellar's minimum balance.")
        XCTAssertEqual(copy("not_enough_xlm", ["minBalance": "15000000"]), "Not enough XLM. 1.5 XLM stays in your account.")
        XCTAssertEqual(copy("tx_rejected", ["code": "op_underfunded", "minBalance": "15000000"]), "Not enough funds for this.", "which asset, only the run knows")
        XCTAssertEqual(copy("not_enough_xlm"), "Not enough XLM.")
        XCTAssertEqual(copy("fee_too_high", ["fee": "31000000", "max": "30000000"], status: 422),
                       "Not signed: the network fee is unusually high right now (3.1 XLM). Nothing was sent. Try again in a minute.")
        XCTAssertEqual(copy("price_impact_too_high", ["impactBps": "1863", "maxBps": "1500"], status: 422),
                       "This buy would move the price 18.63%, more than 15%. Nothing was sent. Swap a smaller amount.", "never the server's English")
        XCTAssertEqual(copy("price_impact_too_high", status: 422), "This buy would move the price too much. Nothing was sent. Swap a smaller amount.")
        XCTAssertEqual(copy("price_impact_too_high", ["impactBps": "-4", "maxBps": "1500"], status: 422),
                       "This buy would move the price too much. Nothing was sent. Swap a smaller amount.", "a figure that can't be an impact")
        XCTAssertEqual(copy("fee_above_ceiling", ["fee": "40000100", "max": "1010000"], status: 422),
                       "Not signed: this transaction needs a larger network fee than the app allows for it. Nothing was sent.",
                       "its own size, not the network's rate: no try again")
        XCTAssertEqual(copy("fee_above_advertised", ["fee": "60000", "max": "50000"], status: 422),
                       "Not signed: this step's network fee is higher than the one you confirmed. Nothing was sent. Try again shortly.",
                       "above the ceiling its plan showed, within its kind's: it can pass later")
        XCTAssertEqual(copy("sponsor_limit", status: 429), "DyorHQ's free setup is busy today. Try again tomorrow.")
        XCTAssertEqual(copy("already_set_up"), "Your account is already set up.")
        XCTAssertEqual(copy("unsupported_asset", status: 400), "DyorHQ doesn't support that token on Stellar.")
        XCTAssertEqual(copy("look_alike_symbol", status: 400), "That ticker looks like another token's. Choose another.")
        XCTAssertEqual(copy("muxed_unsupported", status: 400), "Muxed (M…) addresses aren't supported. Use the G… address and the memo you were given.")
        XCTAssertEqual(copy("recipient_missing", ["assetCode": "USDC"]), "This account doesn't exist yet, so it can't receive USDC.")
        XCTAssertEqual(copy("recipient_missing"), "This account doesn't exist yet, so it can't receive this token.", "never a made-up asset")
        for standIn in LiteFormat.standIns {
            XCTAssertEqual(copy("recipient_missing", ["assetCode": standIn]), "This account doesn't exist yet, so it can't receive this token.", "never a stand-in")
        }
        XCTAssertEqual(copy("recipient_no_trust", ["asset": "EURC"]), "This account hasn't enabled EURC, so it can't receive it.", "the id when there's no code")
        XCTAssertEqual(copy("recipient_no_trust"), "This account hasn't enabled this token, so it can't receive it.")
        XCTAssertEqual(copy("recipient_no_trust", ["assetCode": "EURC"]), "This account hasn't enabled EURC, so it can't receive it.")
        XCTAssertEqual(copy("launch.slippage", status: 422), "The price moved past your 1% limit. Nothing was sent. Review again for a new price.")
        XCTAssertEqual(copy("launch.closed", status: 422), "This curve isn't taking trades now.")
        XCTAssertEqual(copy("launch.disabled", status: 422), "New launches are paused.")
        XCTAssertEqual(copy("launch.nothing_to_claim", status: 422), "Nothing to claim yet.")
        XCTAssertEqual(copy("trust.missing", ["assetCode": "USDC"], status: 422), "Enable USDC first.")
        XCTAssertEqual(copy("trust.missing", status: 422), "Enable this token first.", "XLM needs no trustline: never \"Enable XLM first.\"")
        XCTAssertEqual(copy("trust.missing", ["asset": "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"], status: 422), "Enable CDLZ…CYSC first.")
        // An upload's budget, by the limit it reached (detail.reason): the account's own day keeps the daily words, and so
        // does a reason this build doesn't know or none (an older server sends none).
        let daily = "You've uploaded a lot today. Try again tomorrow."
        XCTAssertEqual(copy("upload_budget", ["reason": "address"], status: 429), daily, "the account's own daily budget")
        XCTAssertEqual(copy("upload_budget", ["reason": "open"], status: 429), "Your earlier uploads haven't finished yet. Try again later.",
                       "uploads not settled yet: never tomorrow, and never minutes (a link never used frees its place about 2 hours on)")
        XCTAssertEqual(copy("upload_budget", ["reason": "bucket"], status: 429), "DyorHQ's uploads are full for everyone today. Try again later or tomorrow.",
                       "every user's uploads are full: never the user's doing")
        XCTAssertEqual(copy("upload_budget", status: 429), daily, "no reason: an older server")
        XCTAssertEqual(copy("upload_budget", ["reason": "something_new"], status: 429), daily, "a reason this build doesn't know")
        XCTAssertEqual(copy("upload_budget", ["reason": ""], status: 429), daily, "an empty reason")
        XCTAssertEqual(copy("tx_rejected", ["code": "op_no_destination"], status: 422), "the server's words", "Stellar's other refusals: the server's words")
        XCTAssertEqual(copy("refresh_reused", status: 401), "Sign in on Stellar to continue.")
        XCTAssertEqual(copy("something_new"), "the server's words")

        XCTAssertEqual(LiteErrorText.describe(LiteAPIError.transport("offline")), "No connection. Check your network and try again.")
        XCTAssertEqual(LiteErrorText.describe(LiteAPIError.decoding("the sign-in challenge")), "The sign-in didn't pass this iPhone's checks. Nothing was signed.")
        XCTAssertEqual(LiteErrorText.describe(PlanRunner.Failure.feeAboveConfirmed(step: "Swap")),
                       "Not signed: the network fee for Swap went up since you confirmed. Nothing was sent.")
        // A change of payer has its own words: on testnet no fee is held to the review's, so "went up" would be untrue.
        XCTAssertEqual(LiteErrorText.describe(PlanRunner.Failure.payerNotConfirmed(step: "Swap")),
                       "Not signed: who pays the network fee for Swap isn't who you confirmed. Nothing was sent.")
        XCTAssertEqual(LiteErrorText.describe(PlanRunner.Failure.overLimit(asset: "C")), "Not signed: this would spend more than you confirmed. Nothing was sent.")
        XCTAssertEqual(LiteErrorText.describe(PlanRunner.Failure.refused(step: "Swap", reason: "The memo is not the one you confirmed.")),
                       "Not signed: Swap didn't pass the checks (The memo is not the one you confirmed.). Nothing was sent.")
        // Stellar's result once it applied a step (WP-10's TxStatus.error): an operation's code exists only then.
        func onChain(_ code: String?) -> String { LiteErrorText.describe(PlanRunner.Failure.failedOnChain(step: "Swap", hash: "h", error: code)) }
        XCTAssertEqual(onChain("op_low_reserve"), "Not enough XLM for Stellar's minimum balance.")
        XCTAssertEqual(onChain("CHANGE_TRUST_LOW_RESERVE"), "Not enough XLM for Stellar's minimum balance.")
        XCTAssertEqual(onChain("tx_insufficient_balance"), "Not enough XLM for the network fee. Swap some of what you hold for XLM first.")
        XCTAssertEqual(onChain("tx_insufficient_fee"), "Not enough XLM for the network fee. Swap some of what you hold for XLM first.")
        XCTAssertEqual(onChain("op_underfunded"), "Not enough funds for this.")
        XCTAssertEqual(onChain("op_no_trust"), "Swap failed on the network (op_no_trust).", "a code with no words of its own")
        XCTAssertEqual(onChain(nil), "Swap failed on the network.")
        XCTAssertEqual(LiteErrorText.describe(PlanRunner.Failure.timedOut(step: "Swap", hash: "h")), "Swap was sent; confirmation not seen yet.")
        XCTAssertEqual(LiteErrorText.describe(LiteSession.Failure.cancelled), "Not finished. Try again.")
        XCTAssertEqual(LiteErrorText.describe(CancellationError()), "Not finished. Try again.")
        // Friendbot's one claim (decision 7) and a v1 ticker the server refuses, in the phone's own words.
        XCTAssertEqual(LiteErrorText.describe(LiteAPIError.server(status: 429, code: "faucet_used", message: "You already claimed your test XLM.")),
                       "You already claimed your test XLM.")
        XCTAssertEqual(LiteErrorText.describe(LiteAPIError.server(status: 422, code: "bad_symbol", message: "x")), "Use 2 to 10 letters or digits for the symbol.")
    }

    /// A step that failed on the network for want of funds names what the run spends: XLM's own words (§6.13), another
    /// asset by its code, and neither when the run spends several.
    func testAShortfallOnTheNetworkNamesWhatTheRunSpends() throws {
        let plan = try decode(PlanView.self, FakeLite.plan(id: "p", steps: [("s1", "payment", "Send", 10_000)]))
        let fees = try PlanFees(plan: plan, pinned: .testnet)
        func action(spending codes: [String]) -> PreparedAction {
            PreparedAction(plan: plan, limits: [:], title: "Send", titles: [:], section: .spot, reference: nil, fees: fees,
                           summary: .send(amount: 1, code: "XLM", to: "G"), spends: codes)
        }
        let underfunded = PlanRunner.Failure.failedOnChain(step: "Send", hash: "h", error: "op_underfunded")
        XCTAssertEqual(LiteErrorText.describe(underfunded, for: action(spending: ["XLM"])), "Not enough XLM.")
        XCTAssertEqual(LiteErrorText.describe(underfunded, for: action(spending: ["USDC"])), "Not enough USDC.")
        XCTAssertEqual(LiteErrorText.describe(underfunded, for: action(spending: ["USDC", "XLM"])), "Not enough funds for this.")
        XCTAssertEqual(LiteErrorText.describe(PlanRunner.Failure.failedOnChain(step: "Send", hash: "h", error: "op_low_reserve"), for: action(spending: ["USDC"])),
                       "Not enough XLM for Stellar's minimum balance.", "the reserve is always XLM")
        XCTAssertEqual(LiteErrorText.describe(LiteAPIError.transport("x"), for: action(spending: ["XLM"])), "No connection. Check your network and try again.")

        // A swap short of XLM for its own fee, refused at the send or failed by the network: never sent to a swap for it.
        let swap = PreparedAction(plan: plan, limits: [:], title: "Swap", titles: [:], section: .spot, reference: nil, fees: fees,
                                  summary: .swap(amountIn: 1, sell: "USDC", buy: "XLM", quotedOut: 1), spends: ["USDC"])
        let swapShort = "Not enough XLM for this swap's network fee. Add XLM to your account first."
        for code in ["tx_insufficient_fee", "tx_insufficient_balance"] {
            XCTAssertEqual(LiteErrorText.describe(LiteAPIError.server(status: 422, code: "tx_rejected", message: "x", detail: ["code": code]), for: swap), swapShort, code)
            XCTAssertEqual(LiteErrorText.describe(PlanRunner.Failure.failedOnChain(step: "Swap", hash: "h", error: code), for: swap), swapShort, code)
            XCTAssertEqual(LiteErrorText.describe(PlanRunner.Failure.failedOnChain(step: "Send", hash: "h", error: code), for: action(spending: ["XLM"])),
                           "Not enough XLM for the network fee. Swap some of what you hold for XLM first.", "\(code): any other action")
        }
    }

    /// StellarKit refuses a fee above the pinned caps with its own English and no fee; §4.6 words every such refusal as a
    /// fee that is unusually high right now, without the step's server label. Run through StellarKit's own checks (the
    /// shared vectors), so the words matched stay StellarKit's.
    func testAFeeAboveTheCapsIsUnusuallyHigh() throws {
        let unusual = "Not signed: the network fee is unusually high right now. Nothing was sent. Try again in a minute."
        for name in ["soroban fee over the cap", "inclusion over the cap", "soroban inclusion over the cap"] {
            let (step, pinned) = try Self.vector(name)
            XCTAssertThrowsError(try fees([step], pinned: pinned), name) { error in
                XCTAssertEqual(LiteErrorText.describe(error), unusual, "\(name): \(error)")
            }
        }
        // A step not built yet, whose ceiling is above the pinned cap (where the network has ceilings: mainnet's pins).
        let unbuilt = #"{"id":"u","label":"Swap","status":"pending","stepKind":"swap_soroswap","maxFee":"40000000"}"#
        XCTAssertThrowsError(try fees([unbuilt], pinned: LiteStoreTests.mainnetPins)) { error in
            XCTAssertEqual(LiteErrorText.describe(error), unusual)
        }
        XCTAssertNoThrow(try fees([unbuilt], pinned: .testnet), "testnet has no user fee ceilings")
        // Any other check keeps its own words: a resource fee out of range, and a step DyorHQ is said to pay that
        // declares a fee of the user's own (the server's word against the transaction's).
        for name in ["resource fee above fee", "setup flag on a user's transaction"] {
            let (other, otherPinned) = try Self.vector(name)
            XCTAssertThrowsError(try fees([other], pinned: otherPinned), name) { error in
                XCTAssertNotEqual(LiteErrorText.describe(error), unusual, name)
                XCTAssertTrue(LiteErrorText.describe(error).contains("Nothing was sent."), name)
            }
        }
    }

    /// The copy in every language the package ships (the catalog compiled into the bundle by Xcode's build).
    func testErrorCopyIsTranslated() throws {
        guard LiteL10n.bundle.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: "fr") != nil else {
            throw XCTSkip("the catalog is compiled into the bundle by Xcode's build (xcodebuild), not by swift build")
        }
        LiteL10n.locale = Locale(identifier: "fr_FR")
        XCTAssertEqual(LiteErrorText.describe(LiteAPIError.server(status: 409, code: "not_enough_xlm_for_fee", message: "x")), "Pas assez de XLM pour les frais de réseau. Échangez d'abord une partie de vos actifs contre des XLM.")
        XCTAssertEqual(LiteErrorText.describe(LiteAPIError.server(status: 429, code: "upload_budget", message: "x", detail: ["reason": "open"])),
                       "Vos téléversements précédents ne sont pas encore terminés. Réessayez plus tard.")
        XCTAssertEqual(LiteErrorText.describe(LiteAPIError.server(status: 429, code: "upload_budget", message: "x", detail: ["reason": "bucket"])),
                       "La limite de téléversements de DyorHQ est atteinte pour tout le monde aujourd'hui. Réessayez plus tard ou demain.")
        LiteL10n.locale = Locale(identifier: "es_ES")
        XCTAssertEqual(LiteErrorText.describe(LiteAPIError.server(status: 409, code: "not_enough_xlm", message: "x", detail: ["minBalance": "15000000"])),
                       "No hay suficiente XLM. 1,5 XLM se quedan en tu cuenta.")
        // Spain writes a percentage with a space before the sign, a no-break one or a narrow one by OS version.
        XCTAssertEqual(LiteErrorText.describe(LiteAPIError.server(status: 422, code: "price_impact_too_high", message: "x", detail: ["impactBps": "1863", "maxBps": "1500"]))
                           .replacingOccurrences(of: "\u{00A0}", with: " ").replacingOccurrences(of: "\u{202F}", with: " "),
                       "Esta compra movería el precio un 18,63 %, más del 15 %. No se envió nada. Cambia una cantidad menor.")
        LiteL10n.locale = Locale(identifier: "ko_KR")
        XCTAssertEqual(LiteSession.Failure.cancelled.errorDescription, "완료되지 않았습니다. 다시 시도하십시오.")
        LiteL10n.locale = Locale(identifier: "zh-Hans_CN")
        XCTAssertEqual(LiteErrorText.describe(LiteAPIError.server(status: 422, code: "launch.disabled", message: "x")), "新发射已暂停。")
    }
}
