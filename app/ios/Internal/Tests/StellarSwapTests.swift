// Stellar's Swap (docs/DESIGN-stellar-parity.md §8.6.1, §8.6.2, §4.5): the review builds the venue on screen and binds the
// minimum the screen shows, only the answer to the request on screen is shown or reviewed, a route the phone would
// refuse to sign is never offered, the review names the venue its plan goes through, quotes refresh every 15 seconds or
// at expiry, a custom slippage is capped to what a Stellar swap takes, Max and the percent buttons keep XLM's minimum
// balance back, a coin on its curve is never quoted, Swap History shows what each swap really brought in a read of its
// own, the review's rows in Monad's order with no "To" for the account itself, the source rules Swap keeps, and, against
// a Lite server on testnet, swaps that settle.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import XCTest

/// The account's store as Swap sees it, with every answer set by the test and every request counted.
@MainActor
private final class FakeSwapSource: StellarSwapSource {
    let address = "GCLJGH5ZEKQ4G5FLKD6Z5667CUAWQZCNZRMDZLSZKARC6GMOTN46BNYH"
    var config: LiteConfig?
    var account: AccountView?
    var holdings: StellarHoldings?
    var fees: StellarFees?
    var activity: [StellarActivityItem] = []
    var activityStatus: LiteReadStatus = .read
    /// The quotes to answer, in order; the last one answers every request after it.
    var quotes: [SwapQuote] = []
    private(set) var quoted: [(sell: String, buy: String, amount: Int64, slippageBps: Int)] = []
    private(set) var built: [String?] = []
    /// Whether each build asked for the user's high-impact override.
    private(set) var acceptedHighImpact: [Bool] = []
    private(set) var maxAsked: [(stepKind: String, newReserves: Int)] = []
    private(set) var activityAsked: [(section: String?, kind: String?, period: VolumePeriodKey?)] = []

    struct Built: Error {}
    struct NoRoute: Error {}

    /// As `LiteStore.maxAmount`: XLM's `XLMReserve.maxSend`, keeping what the step's fees keep back
    /// (`LiteStore.feeKeepBack`: on testnet twice each transaction's estimate, here the shipped defaults; an Enable step's
    /// for each new reserve) and the new reserves, which the user pays.
    func maxAmount(asset: String, stepKind: String, newReserves: Int) -> Int64 {
        maxAsked.append((stepKind, newReserves))
        guard let position = account?.xlm, let reserve = XLMReserve(position) else { return 0 }
        let kinds = [stepKind] + Array(repeating: "trust", count: newReserves)
        return reserve.maxSend(keeping: LiteStore.feeKeepBack(stepKinds: kinds, policy: PinnedContracts.testnet.feePolicy, estimates: nil), newReserves: newReserves)
    }

    func swapQuote(sell: String, buy: String, amount: Int64, slippageBps: Int) async throws -> SwapQuote {
        quoted.append((sell, buy, amount, slippageBps))
        guard let next = quotes.first else { throw NoRoute() }
        if quotes.count > 1 { quotes.removeFirst() }
        return next
    }

    /// Records the venue the review asked to build; the plan itself is the store's (`LiteStore.swapPlan`).
    func swapPlan(_ quote: SwapQuote, venue: String?, selling: LiteSpendAsset?, buying: LiteSpendAsset?, acceptHighImpact: Bool) async throws -> PreparedAction {
        built.append(venue)
        acceptedHighImpact.append(acceptHighImpact)
        throw Built()
    }

    func readActivity(section: String?, kind: String?, period: VolumePeriodKey?) async -> (items: [StellarActivityItem], status: LiteReadStatus) {
        activityAsked.append((section, kind, period))
        return (activityStatus == .read ? activity : [], activityStatus)
    }
}

@MainActor
final class StellarSwapTests: XCTestCase {
    private let xlmContract = "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"
    private let usdcContract = "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA"
    private let usdcClassic = "USDC:GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5"
    private let eurcContract = "CCUUDM434BMZMYWYDITHFXHDMIVTGGD6T2I5UKNX5BSLXLW7HVR4MCGZ"
    private let eurcClassic = "EURC:GB3Q6QDZYTHWT7E5PVS3W7FUT5GVAFC5KSZFFLPU25GO7VTC3NM2ZTVO"
    private let coin = "CBGQQP6JNUGWZAJVCWUAEEKIY7IR3PUBSKCYIZLE3DHVLLKRPYI33X2V"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private struct Stop: Error {}

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    private func temporaryDefaults() throws -> UserDefaults {
        let suite = "stellar-swap-tests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    /// `/v1/account`: `xlm` stroops of XLM, a base reserve of 0.5 XLM, and USDC enabled (one subentry) or not.
    private func account(xlm: Int64 = 100_000_000_000, usdc: Int64 = 0, usdcEnabled: Bool = true, eurc: Int64? = nil) throws -> AccountView {
        let subentries = (usdcEnabled ? 1 : 0) + (eurc == nil ? 0 : 1)
        let minBalance = Int64(2 + subentries) * 5_000_000
        let usdcRow = usdcEnabled ? """
            , {"asset": "USDC", "code": "USDC", "name": "USD Coin", "contract": "\(usdcContract)", "classic": "\(usdcClassic)", "decimals": 7,
               "balance": "\(usdc)", "enabled": true, "kind": "classic", "verified": true}
            """ : ""
        let eurcRow = eurc.map { """
            , {"asset": "EURC", "code": "EURC", "name": "EURC", "contract": "\(eurcContract)", "classic": "\(eurcClassic)", "decimals": 7,
               "balance": "\($0)", "enabled": true, "kind": "classic", "verified": true}
            """ } ?? ""
        return try decode(AccountView.self, """
            {"address": "GCLJGH5ZEKQ4G5FLKD6Z5667CUAWQZCNZRMDZLSZKARC6GMOTN46BNYH", "exists": true, "network": "testnet", "activation": "friendbot",
             "sponsor": "", "balances": [{"asset": "XLM", "code": "XLM", "name": "Stellar Lumens", "contract": "\(xlmContract)", "classic": "native",
             "decimals": 7, "balance": "\(xlm)", "enabled": true, "kind": "native", "verified": true}\(usdcRow)\(eurcRow)],
             "xlm": {"balance": "\(xlm)", "minBalance": "\(minBalance)", "sellingLiabilities": "0", "spendable": "\(max(0, xlm - minBalance))",
                     "baseReserve": "5000000", "reserves": {"base": \(2 + subentries), "subentries": \(subentries), "sponsoring": 0, "sponsored": 0}}}
            """)
    }

    /// `/v1/fees` with the server's default estimates: 0.001 XLM on the Stellar DEX, 0.05 XLM through Soroban.
    private func fees() throws -> StellarFees {
        try decode(StellarFees.self, """
            {"network": "testnet", "baseReserve": "5000000", "baseFee": "100", "inclusionFee": {"classic": "100", "soroban": "100"},
             "estimates": {"swap_sdex": "10000", "swap_soroswap": "500000", "swap_aquarius": "500000", "trust": "10000"}, "estimateBasis": {}}
            """)
    }

    /// `/v1/config`'s registry: XLM and USDC by their ids, contracts and classic assets (EURC isn't one of them).
    private func config() throws -> LiteConfig {
        let asset = { (id: String, contract: String, classic: String) in
            "{\"id\": \"\(id)\", \"code\": \"\(id)\", \"name\": \"\(id)\", \"decimals\": 7, \"contract\": \"\(contract)\", \"classic\": \"\(classic)\"}"
        }
        return try decode(LiteConfig.self, """
            {"network": "testnet", "passphrase": "Test SDF Network ; September 2015", "rpcUrl": "https://soroban-testnet.stellar.org",
             "horizonUrl": "https://horizon-testnet.stellar.org", "activation": "friendbot", "sponsor": "",
             "assets": [\(asset("XLM", xlmContract, "native")), \(asset("USDC", usdcContract, usdcClassic))],
             "contracts": {"soroswapRouter": "CCJUD55AG6W5HAI5LRVNKAE5WDP5XGZBUDS5WNTIVDU7O264UZZE7BRD", "blendPools": []},
             "allowlist": {}, "bridge": {"routes": []}, "flags": {"enabled": true}, "minBuild": 1}
            """)
    }

    /// A Top Tokens row: a registry asset, or a DyorHQ coin in `phase`.
    private func row(_ id: String, code: String, contract: String, classic: String?, price: Double? = nil, phase: String? = nil) throws -> StellarMarketRow {
        try decode(StellarMarketRow.self, """
            {"id": "\(id)", "kind": "\(phase == nil ? "registry" : "launch")", "contract": "\(contract)", "classic": \(classic.map { "\"\($0)\"" } ?? "null"),
             "code": "\(code)", "name": "\(code) name", "decimals": 7, "logo": null, "image": null, "verified": true,
             "badges": \(phase == nil ? "[]" : "[\"launch\"]"), "note": null, "priceUsd": \(price.map { "\($0)" } ?? "null"), "change24h": null,
             "isNew": false, "volume24hUsd": null, "marketCapUsd": null, "priceSource": {"kind": "reference"}, "stale": false,
             "launch": \(phase.map { "{\"phase\": \"\($0)\", \"progress\": 0.4}" } ?? "null")}
            """)
    }

    private func markets() throws -> [StellarMarketRow] {
        [try row("XLM", code: "XLM", contract: xlmContract, classic: "native", price: 0.25),
         try row("USDC", code: "USDC", contract: usdcContract, classic: usdcClassic, price: 1),
         try row("EURC", code: "EURC", contract: eurcContract, classic: eurcClassic, price: 1.1)]
    }

    /// `/v1/swap/quote` for 10 XLM → USDC at 1% (or what `sell`, `buy`, `amountIn` and `slippageBps` say): each route's
    /// venue, amount out, minimum, and whether it is the best; a route's path when `paths` names one for its venue (XLM →
    /// USDC direct otherwise).
    private func quote(_ routes: [(venue: String, out: Int64, minOut: Int64)], expiresIn: TimeInterval = 60, needsEnable: [String] = [],
                       paths: [String: [String]] = [:], impacts: [String: Int] = ["soroswap": 42], sell: String = "XLM", buy: String = "USDC",
                       amountIn: Int64 = 100_000_000, slippageBps: Int = 100, starter: Bool = false) throws -> SwapQuote {
        let rows = routes.enumerated().map { index, route in
            let path = paths[route.venue] ?? (route.venue == "sdex" ? ["native", usdcClassic] : [xlmContract, usdcContract])
            return """
            {"venue": "\(route.venue)", "amountOut": "\(route.out)", "minOut": "\(route.minOut)", "priceImpactBps": \(impacts[route.venue].map(String.init) ?? "null"),
             "path": [\(path.map { "\"\($0)\"" }.joined(separator: ", "))], "best": \(index == 0)}
            """
        }
        let best = try XCTUnwrap(routes.first)
        return try decode(SwapQuote.self, """
            {"quoteId": "\(UUID().uuidString.lowercased())", "sell": "\(sell)", "buy": "\(buy)", "amountIn": "\(amountIn)", "slippageBps": \(slippageBps),
             "best": {"venue": "\(best.venue)", "amountOut": "\(best.out)", "path": [], "minOut": "\(best.minOut)"}, "alternatives": [],
             "expiresAt": "\(iso(now.addingTimeInterval(expiresIn)))", "routes": [\(rows.joined(separator: ", "))],
             "needsEnable": [\(needsEnable.map { "\"\($0)\"" }.joined(separator: ", "))]\(starter ? ", \"starterSwap\": {\"eligible\": true, \"reason\": null}" : "")}
            """)
    }

    /// A model on `source`, with the account and Top Tokens read.
    private func model(_ source: FakeSwapSource) throws -> StellarSwapModel {
        let model = StellarSwapModel(defaults: try temporaryDefaults())
        source.account = try source.account ?? account()
        source.fees = try source.fees ?? fees()
        model.attach(source)
        model.markets = try markets()
        return model
    }

    /// One round of quoting: the pause after the edit, the quote, then a stop at the first refresh.
    private func quoteOnce(_ model: StellarSwapModel) async {
        await model.quote(sleep: { wait in if wait != .milliseconds(400) { throw Stop() } }, now: { self.now })
    }

    // MARK: - Venues

    /// The best route is the one shown and the one built, whichever venue it is, and a requote that finds another venue
    /// better moves the screen and the review with it: there is no venue to pick.
    func testTheBestVenueIsShownAndBuiltAndARequoteMovesIt() async throws {
        let source = FakeSwapSource()
        source.quotes = [try quote([("sdex", 18_938_032, 18_748_651), ("soroswap", 18_900_000, 18_711_000)]),
                         try quote([("soroswap", 18_990_000, 18_800_100), ("sdex", 18_938_032, 18_748_651)])]
        let model = try model(source)
        model.amountText = "10"
        await quoteOnce(model)
        XCTAssertEqual(source.quoted.map(\.amount), [100_000_000])
        XCTAssertEqual(model.routes.map(\.venue), ["sdex", "soroswap"], "every venue's route, the best first")
        XCTAssertEqual(model.shownRoute?.venue, "sdex", "the best is the one shown")

        // Review builds the best, named: never the server's choice at build time.
        let best = try XCTUnwrap(model.review)
        XCTAssertEqual(best.route.venue, "sdex")
        _ = try? await model.plan(for: best)
        XCTAssertEqual(source.built, ["sdex"])

        // The next quote finds Soroswap better: the screen follows it, and so does the review it opens.
        await quoteOnce(model)
        XCTAssertEqual(model.shownRoute?.venue, "soroswap")
        let next = try XCTUnwrap(model.review)
        XCTAssertEqual(next.route.venue, "soroswap")
        XCTAssertEqual(next.route.minimum, 18_800_100, "the minimum the footer shows, which the store binds")
        XCTAssertEqual(next.amountIn, 100_000_000)
        _ = try? await model.plan(for: next)
        XCTAssertEqual(source.built, ["sdex", "soroswap"], "the venue shown is the one built")
    }

    /// Owner bug 1a: testnet's Aquarius quoted XLM → USDC best through AQUA and USDT, tokens off the allowlist, so Review
    /// built a route both verifiers refuse and every swap failed. Swap never offers such a route, whichever venue quotes
    /// it: the best left is the one shown and built.
    func testARouteThroughATokenThePhoneWouldRefuseIsNeverOffered() async throws {
        let aqua = "CDNVQW44C3HALYNVQ4SOBXY5EWYTGVYXX6JPESOLQDABJI5FC5LTRRUE"
        let usdt = "CBL6KD2LFMLAUKFFWNNXWOXFN73GAXLEA4WMJRLQ5L76DMYTM3KWQVJN"
        let source = FakeSwapSource()
        source.quotes = [try quote([("soroswap", 76_955_448, 76_185_893), ("sdex", 44_593_109, 44_147_177)],
                                   paths: ["soroswap": [xlmContract, aqua, usdt, usdcContract]], amountIn: 500_000_000)]
        let model = try model(source)
        model.amountText = "50"
        await quoteOnce(model)
        XCTAssertEqual(model.routes.map(\.venue), ["sdex"], "Soroswap's route goes through AQUA and USDT")
        XCTAssertEqual(model.routes.map(\.best), [true], "the best left is the best")
        XCTAssertEqual(model.shownRoute?.venue, "sdex", "and is preselected")
        let review = try XCTUnwrap(model.review)
        XCTAssertEqual(review.route.minimum, 44_147_177)
        _ = try? await model.plan(for: review)
        XCTAssertEqual(source.built, ["sdex"], "never the route the verifiers refuse")

        // A chain on pinned tokens only stays offered, and the Stellar DEX's path never counts: it runs no token code.
        let pinned = PinnedContracts.testnet.allContracts
        XCTAssertTrue(StellarSwapModel.signable(venue: "aquarius", path: [xlmContract, usdcContract], listed: pinned))
        XCTAssertTrue(StellarSwapModel.signable(venue: "soroswap", path: [xlmContract, "CAQCFVLOBK5GIULPNZRGATJJMIZL5BSP7X5YJVMGCPTUEPFM4AVSRCJU", coin], listed: pinned),
                      "through a pinned token to the coin chosen")
        XCTAssertFalse(StellarSwapModel.signable(venue: "soroswap", path: [xlmContract, coin, usdcContract], listed: pinned))
        XCTAssertTrue(StellarSwapModel.signable(venue: "sdex", path: ["native", eurcClassic, usdcClassic], listed: pinned))
    }

    /// Aquarius is one of Swap's venues: when its route brings the most, it is the one shown, with its own price impact,
    /// and the one built. Max doesn't price an Aquarius step yet: it keeps back the Stellar DEX's and Soroswap's.
    func testAquariusIsShownAndBuiltWhenItBringsTheMost() async throws {
        let source = FakeSwapSource()
        source.quotes = [try quote([("aquarius", 32_244_608_678, 31_922_162_591), ("sdex", 31_000_000_000, 30_690_000_000),
                                    ("soroswap", 3_000_000_000, 2_970_000_000)], impacts: ["aquarius": 85, "soroswap": 42],
                                   amountIn: 50_000_000_000)]
        let model = try model(source)
        model.amountText = "5000"
        await quoteOnce(model)
        XCTAssertEqual(model.routes.map(\.venue), ["aquarius", "sdex", "soroswap"])
        XCTAssertEqual(model.shownRoute?.venue, "aquarius")
        XCTAssertEqual(model.shownRoute?.priceImpactBps, 85, "its own impact")
        let review = try XCTUnwrap(model.review)
        XCTAssertEqual(review.route.minimum, 31_922_162_591)
        _ = try? await model.plan(for: review)
        XCTAssertEqual(source.built, ["aquarius"])
        XCTAssertEqual(StellarSwapModel.venues, ["sdex", "soroswap", "aquarius"])
        XCTAssertEqual(StellarSwapModel.swapStepKinds, ["swap_sdex", "swap_soroswap"], "Max as it was, until it moves to estimated fees")

        // An older server's answer whose only route is Aquarius's offers it.
        let legacy = try decode(SwapQuote.self, """
            {"quoteId": "q", "sell": "XLM", "buy": "USDC", "amountIn": "100000000", "slippageBps": 100,
             "best": {"venue": "aquarius", "amountOut": "19000000", "path": ["\(xlmContract)", "\(usdcContract)"], "minOut": "18810000"},
             "alternatives": [], "expiresAt": "\(iso(now))"}
            """)
        XCTAssertEqual(StellarSwapModel.routes(legacy, listed: PinnedContracts.testnet.allContracts).map(\.venue), ["aquarius"])
    }

    /// A mainnet starter swap whose own route's fee-bump doesn't fit DyorHQ's cap goes out as the quote's Stellar DEX
    /// route. The review then names the venue the built transaction calls, with that venue's route and amount from the
    /// same quote, never the one reviewed; before the plan is built, and when it goes the way reviewed, the reviewed one.
    func testTheReviewNamesTheVenueItsBuiltSwapGoesThrough() async throws {
        let source = FakeSwapSource()
        source.quotes = [try quote([("aquarius", 20_000_000, 19_800_000), ("sdex", 18_938_032, 18_748_651)])]
        let model = try model(source)
        model.amountText = "10"
        await quoteOnce(model)
        let review = try XCTUnwrap(model.review)
        XCTAssertEqual(review.route.venue, "aquarius")
        XCTAssertEqual(review.routes.map(\.venue), ["aquarius", "sdex"], "the quote's routes, frozen with it")

        /// The swap step, built as `xdr` (nil: not built yet).
        func plan(_ xdr: String?) throws -> PlanView {
            let built = xdr.map { ", \"status\": \"built\", \"xdr\": \"\($0)\"" } ?? ", \"status\": \"pending\""
            return try decode(PlanView.self, """
                {"planId": "p1", "kind": "swap", "expiresAt": "\(iso(now))", "steps": [{"id": "s1", "label": "Swap via Aquarius",
                 "stepKind": "swap_aquarius", "maxFee": "0", "feePayer": "sponsor", "reserveDelta": 0\(built)}]}
                """)
        }
        // A path payment, as the Stellar DEX route is built, and a call to the pinned Aquarius router.
        let pathPayment = "AAAAAgAAAADqSmxj4pxSCr71UHsTLsX5lUd2rr6+e5JCHuppFEbSLAAAAAAAAAAAAAAAZQAAAAEAAAAAAAAAAAAAAABq/b6uAAAAAAAAAAEAAAAAAAAADQAAAAFVU0RDAAAAAEI+fQXy7K+/7BkrIVo/G+lq7bjY5wJUq+NBPgIH3layAAAAAAX14QAAAAAA6kpsY+KcUgq+9VB7Ey7F+ZVHdq6+vnuSQh7qaRRG0iwAAAAAAAAAAB3NZQAAAAAAAAAAAAAAAAA="
        let aquariusCall = "AAAAAgAAAADqSmxj4pxSCr71UHsTLsX5lUd2rr6+e5JCHuppFEbSLAABhqAAAAAAAAAAZQAAAAEAAAAAAAAAAAAAAABq/b6uAAAAAAAAAAEAAAAAAAAAGAAAAAAAAAABRFnCTxhAjPo+emCpQspqrH1BFdo4n+pHsFCtgHGIGdAAAAAMc3dhcF9jaGFpbmVkAAAAAQAAABIAAAAAAAAAAOpKbGPinFIKvvVQexMuxfmVR3auvr57kkIe6mkURtIsAAAAAAAAAAAAAAAA"
        let pins = PinnedContracts.testnet

        let fallback = review.shown(built: try plan(pathPayment), pinned: pins)
        XCTAssertEqual(fallback.venue, "sdex", "the venue the transaction calls, whatever the step's label says")
        XCTAssertEqual(fallback.route?.amountOut, 18_938_032, "You receive: the Stellar DEX route's amount")
        XCTAssertEqual(fallback.route.map(model.pathText), "XLM → USDC")

        XCTAssertEqual(review.shown(built: try plan(aquariusCall), pinned: pins).route, review.route, "built the way reviewed")
        XCTAssertEqual(review.shown(built: try plan(nil), pinned: pins).route, review.route, "not built yet")
        XCTAssertEqual(review.shown(built: nil, pinned: pins).venue, "aquarius", "before the plan is built")

        // A venue the quote has no route for: named, with no route or amount of the reviewed one.
        let alone = StellarSwapReview(quote: review.quote, route: review.route, routes: [review.route], sell: review.sell, buy: review.buy,
                                      amountIn: review.amountIn, slippageBps: review.slippageBps)
        let unknown = alone.shown(built: try plan(pathPayment), pinned: pins)
        XCTAssertEqual(unknown.venue, "sdex")
        XCTAssertNil(unknown.route)

        // The sheet's Venue, Route and You receive rows read it, from the plan it built.
        let view = try XCTUnwrap(try swapSources().first { $0.name == "StellarSwapView.swift" }).text
        XCTAssertTrue(view.contains("let shown = review.shown(built: built, pinned: LiteGate.pinned)"))
        XCTAssertTrue(view.contains("DetailRow(\"Venue\", verbatim: StellarSwapRoute.name(shown.venue))"))
        XCTAssertTrue(view.contains("DetailRow(\"Route\", verbatim: shown.route.map(pathText) ?? \"—\")"))
        XCTAssertTrue(view.contains("built = action.plan"))
    }

    // MARK: - Price impact

    /// The tiers by impact: under 3% plain, from 3% notable, from 5% a warning, from 10% the hold, above 15% a buy is
    /// blocked unless the override is on. A sell (anything but XLM or USDC sold) is never blocked. Unknown stays unknown.
    func testThePriceImpactTiers() {
        typealias I = StellarSwapImpact
        XCTAssertEqual([0, 299, 300, 499, 500, 999, 1_000, 1_500].map { I.of(impactBps: $0, isBuy: true, override: false) },
                       [.low, .low, .notable, .notable, .warning, .warning, .confirm, .confirm])
        XCTAssertEqual(I.of(impactBps: 1_501, isBuy: true, override: false), .blocked, "a buy above 15%")
        XCTAssertEqual(I.of(impactBps: 1_501, isBuy: true, override: true), .confirm, "the override: held, not blocked")
        XCTAssertEqual(I.of(impactBps: 9_000, isBuy: false, override: false), .confirm, "a sell is never blocked")
        XCTAssertEqual(I.of(impactBps: nil, isBuy: true, override: false), .unknown)
        XCTAssertEqual([I.isBuy(sell: "XLM"), I.isBuy(sell: "USDC"), I.isBuy(sell: "BUSDC"), I.isBuy(sell: coin)], [true, true, false, false])
        XCTAssertTrue(I.confirm.holdsToConfirm)
        XCTAssertFalse(I.warning.holdsToConfirm)
        XCTAssertEqual([I.unknown.holdsToConfirm, I.unknown.warns], [true, true], "unknown: warned and held, never a single tap")
        XCTAssertEqual(I.of(impactBps: nil, isBuy: false, override: false), .unknown, "a sell too")
        XCTAssertEqual([I.blockBps, I.confirmBps, I.warningBps, I.notableBps], [1_500, 1_000, 500, 300])
        // Never read as zero.
        XCTAssertEqual(StellarSwapWords.impact(nil), "Price impact unknown")
        XCTAssertEqual(StellarSwapWords.impactFigure(nil), "Unknown")
        XCTAssertEqual(StellarSwapWords.impact(1_169), "Price impact \(NumberStyle.basisPoints(1_169))")
        XCTAssertEqual(StellarSwapWords.valueLine(167.86, lossBps: 8_321), "\(PriceFormat.usdValue(167.86)) (−\(NumberStyle.basisPoints(8_321)))")
        XCTAssertEqual(StellarSwapWords.valueLine(10, lossBps: -250), "\(PriceFormat.usdValue(10)) (+\(NumberStyle.basisPoints(250)))")
        XCTAssertEqual(StellarSwapWords.valueLine(10, lossBps: nil), PriceFormat.usdValue(10))
    }

    /// A buy above 15% has no review until the override is on; with it, the review asks the build for the override,
    /// which it never does otherwise. A sell at the same impact reviews without it.
    func testABlockedBuyCantBeReviewedAndTheOverrideIsAskedForOnlyWhenOn() async throws {
        let defaults = try temporaryDefaults()
        let source = FakeSwapSource()
        source.quotes = [try quote([("soroswap", 18_900_000, 18_711_000)], impacts: ["soroswap": 2_400])]
        let model = StellarSwapModel(defaults: defaults)
        source.account = try account()
        source.fees = try fees()
        model.attach(source)
        model.markets = try markets()
        model.amountText = "10"
        await quoteOnce(model)
        XCTAssertEqual(model.impact, .blocked)
        XCTAssertNil(model.review, "no review for a blocked buy")
        XCTAssertEqual(StellarSwapWords.action(model), "Price Impact Too High")

        defaults.set(true, forKey: StellarSwapImpact.overrideKey)
        model.readSettings()
        XCTAssertEqual(model.impact, .confirm, "the override: held, not blocked")
        let review = try XCTUnwrap(model.review)
        XCTAssertTrue(review.acceptHighImpact)
        _ = try? await model.plan(for: review)
        XCTAssertEqual(source.acceptedHighImpact, [true])
        XCTAssertEqual(StellarSwapWords.action(model), "Swap Anyway")

        // Below the block the override is never asked for, on or off.
        source.quotes = [try quote([("soroswap", 18_900_000, 18_711_000)], impacts: ["soroswap": 700])]
        model.amountText = "11"
        source.quotes = [try quote([("soroswap", 18_900_000, 18_711_000)], impacts: ["soroswap": 700], amountIn: 110_000_000)]
        await quoteOnce(model)
        let warned = try XCTUnwrap(model.review)
        XCTAssertFalse(warned.acceptHighImpact)
        XCTAssertEqual(model.impact, .warning)
        _ = try? await model.plan(for: warned)
        XCTAssertEqual(source.acceptedHighImpact, [true, false])
    }

    /// The new route figures are read when the server sends them, and an older server's quote still reads without them.
    func testARoutesValuesAndMaximumAreReadAndOptional() throws {
        let withValues = try decode(SwapQuote.self, """
            {"quoteId": "q", "sell": "XLM", "buy": "USDC", "amountIn": "100000000", "slippageBps": 100,
             "best": {"venue": "soroswap", "amountOut": "19000000", "path": [], "minOut": "18810000"}, "alternatives": [],
             "expiresAt": "\(iso(now))", "routes": [{"venue": "soroswap", "amountOut": "19000000", "minOut": "18810000",
             "priceImpactBps": 2400, "path": ["\(xlmContract)", "\(usdcContract)"], "best": true, "valueInUsd": 1.26,
             "valueOutUsd": 1.9, "totalLossBps": -5079, "maxAmountAtImpact": "20000000"}]}
            """)
        let route = try XCTUnwrap(StellarSwapModel.routes(withValues, listed: PinnedContracts.testnet.allContracts).first)
        XCTAssertEqual([route.valueInUsd, route.valueOutUsd], [1.26, 1.9])
        XCTAssertEqual(route.totalLossBps, -5_079)
        XCTAssertEqual(route.maxAmountAtImpact, 20_000_000)
        let older = try quote([("soroswap", 19_000_000, 18_810_000)])
        let plain = try XCTUnwrap(StellarSwapModel.routes(older, listed: PinnedContracts.testnet.allContracts).first)
        XCTAssertNil(plain.valueInUsd)
        XCTAssertNil(plain.maxAmountAtImpact)
    }

    /// The screen and the review say the impact in one place each, unknown included; the review's Confirm is held from
    /// 10%; the testnet note is on both; the override lives in Trading Preferences, off by default.
    func testTheScreenAndTheReviewSayTheImpactAndHoldAtTenPercent() throws {
        let view = try XCTUnwrap(try swapSources().first { $0.name == "StellarSwapView.swift" }?.text)
        XCTAssertTrue(view.contains("Text(verbatim: StellarSwapWords.impact(route.priceImpactBps))"), "the screen's row, unknown included")
        XCTAssertFalse(view.contains("if let impact = route.priceImpactBps {"), "never left out when unknown")
        XCTAssertTrue(view.contains("DetailRow(Text(verbatim: StellarSwapWords.impactLabel), Text(verbatim: StellarSwapWords.impactFigure(impactBps)))"),
                      "the figure the hold names")
        XCTAssertTrue(view.contains("holdToConfirm: holds ? StellarSwapWords.holdQuestion(impactBps) : nil"))
        XCTAssertTrue(view.contains("let impactBps = review.reviewImpactBps(builtVenue: StellarSwapReview.builtVenue(built, pinned: LiteGate.pinned))"),
                      "the stricter route's until built, then the built one's")
        XCTAssertTrue(view.contains("let tier = StellarSwapImpact.of(impactBps: impactBps,"))
        XCTAssertTrue(view.contains("let valued = shown.route ?? review.route"), "the Value row follows the built route, as You receive does")
        XCTAssertTrue(view.contains("valueRow(valueIn, valueOut, lossBps: valued.totalLossBps)"))
        XCTAssertTrue(view.contains("let holds = tier.holdsToConfirm || tier == .blocked"), "a route past the block is held, never sent on a tap")
        XCTAssertTrue(view.contains("you get about \\(NumberStyle.basisPoints(model.impactBps ?? 0)) less"), "the screen's warning names the figure its tier reads")
        XCTAssertEqual(view.components(separatedBy: "StellarSwapWords.testnetNote").count - 1, 2, "under You Receive and on the review")
        XCTAssertTrue(view.contains("PrimaryButton(title: StellarSwapWords.action(model)"))
        var lite = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { lite.deleteLastPathComponent() }
        let sheet = try String(contentsOf: lite.appending(path: "DyorHQ/Lite/Wallet/StellarConfirmationSheet.swift"), encoding: .utf8)
        XCTAssertTrue(sheet.contains("if let holdToConfirm {\n                            HoldToConfirmButton("))
        XCTAssertTrue(sheet.contains(".onLongPressGesture(minimumDuration: Self.duration"))
        XCTAssertEqual(HoldToConfirmButton.duration, 1.5)
        let settings = try String(contentsOf: lite.appending(path: "DyorHQ/Lite/Trade/StellarSwapSettingsView.swift"), encoding: .utf8)
        XCTAssertTrue(settings.contains("@AppStorage(StellarSwapImpact.overrideKey) private var allowHighImpact = false"), "off by default")
        let defaults = try temporaryDefaults()
        XCTAssertFalse(StellarSwapModel(defaults: defaults).allowsHighImpact)
        // Watched by the screen, so turning it on in Trading Preferences reaches Swap at once.
        XCTAssertTrue(view.contains("@AppStorage(StellarSwapImpact.overrideKey) private var allowHighImpact = false"))
        XCTAssertTrue(view.contains(".onChange(of: allowHighImpact, initial: true) { _, _ in model.readSettings() }"))
        defaults.set(true, forKey: StellarSwapImpact.overrideKey)
        XCTAssertTrue(StellarSwapModel(defaults: defaults).allowsHighImpact, "read when made")
        XCTAssertEqual(StellarSwapImpact.overrideKey, LiteStore.highImpactOverrideKey, "the store checks the same setting before it sends")
    }

    /// A buy whose impact the server couldn't read: never blocked, but warned ("Swap Anyway", the note) and held on the
    /// review, with its own question; the override is never asked for. A sell the same.
    func testAnUnknownImpactIsWarnedAndHeldNeverBlocked() async throws {
        let source = FakeSwapSource()
        source.quotes = [try quote([("soroswap", 18_900_000, 18_711_000)], impacts: [:])]
        let model = try model(source)
        model.amountText = "10"
        await quoteOnce(model)
        XCTAssertTrue(model.isBuy)
        XCTAssertNil(model.shownRoute?.priceImpactBps)
        XCTAssertEqual(model.impact, .unknown)
        XCTAssertEqual(StellarSwapWords.action(model), "Swap Anyway")
        let review = try XCTUnwrap(model.review, "never blocked")
        XCTAssertFalse(review.acceptHighImpact)
        let tier = StellarSwapImpact.of(impactBps: review.reviewImpactBps(builtVenue: nil), isBuy: true, override: review.acceptHighImpact)
        XCTAssertTrue(tier.holdsToConfirm, "held")
        XCTAssertEqual(StellarSwapWords.holdQuestion(nil), "This swap's price impact couldn't be read. Swap anyway?")
        _ = try? await model.plan(for: review)
        XCTAssertEqual(source.acceptedHighImpact, [false])
        // The screen's note and the review's warning, and the row in the warning's colour.
        let view = try XCTUnwrap(try swapSources().first { $0.name == "StellarSwapView.swift" }?.text)
        XCTAssertTrue(view.contains("case .unknown:\n                Label {\n                    Paragraph(StellarSwapWords.unknownWarning)"))
        XCTAssertTrue(view.contains("if impactBps == nil {"), "the review warns too")
        XCTAssertTrue(view.contains(".foregroundStyle(own == .low ? Color.secondary : Color.attention)"), "unknown in the warning's colour")
        XCTAssertEqual(String(localized: StellarSwapWords.unknownWarning), "We couldn't read this swap's price impact. Check what you receive before you swap.")
    }

    /// A sell at 24% (EURC for USDC: neither XLM nor USDC spent): never blocked, so it has a review, held to confirm,
    /// and never asks for the override.
    func testASellAboveTheBlockIsReviewedAndHeldWithoutTheOverride() async throws {
        let source = FakeSwapSource()
        source.quotes = [try quote([("soroswap", 18_900_000, 18_711_000)], impacts: ["soroswap": 2_400], sell: "EURC", buy: "USDC")]
        source.account = try account(eurc: 200_000_000)
        let model = try model(source)
        model.sell = "EURC"
        model.buy = "USDC"
        model.amountText = "10"
        await quoteOnce(model)
        XCTAssertFalse(model.insufficient, "20 EURC held")
        XCTAssertFalse(model.isBuy)
        XCTAssertEqual(model.impact, .confirm, "held, never blocked")
        let review = try XCTUnwrap(model.review, "a sell above the block has its review")
        XCTAssertTrue(StellarSwapImpact.of(impactBps: review.holdImpactBps, isBuy: false, override: false).holdsToConfirm)
        XCTAssertFalse(review.acceptHighImpact)
        XCTAssertEqual(StellarSwapWords.action(model), "Swap Anyway")
        _ = try? await model.plan(for: review)
        XCTAssertEqual(source.acceptedHighImpact, [false], "the override never sent for a sell")
    }

    /// A starter swap that may go out as the quote's Stellar DEX route is held to the stricter of the two impacts, and
    /// asks for the override when the fallback is past the block; another swap is held to its own route only.
    func testAStartersReviewHoldsToTheStricterOfItsTwoRoutes() throws {
        let routes = [("soroswap", Int64(18_900_000), Int64(18_711_000)), ("sdex", Int64(18_800_000), Int64(18_612_000))]
        let sides = try model(FakeSwapSource())
        func review(_ impacts: [String: Int], starter: Bool) throws -> StellarSwapReview {
            let quote = try quote(routes, impacts: impacts, sell: "USDC", buy: "XLM", starter: starter)
            let shown = StellarSwapModel.routes(quote, listed: PinnedContracts.testnet.allContracts)
            return StellarSwapReview(quote: quote, route: try XCTUnwrap(shown.first), routes: shown, sell: sides.token("USDC"), buy: sides.token("XLM"),
                                     amountIn: 100_000_000, slippageBps: 100)
        }
        XCTAssertEqual(try review(["soroswap": 200, "sdex": 1_200], starter: true).holdImpactBps, 1_200, "the fallback's 12%: held")
        XCTAssertEqual(try review(["soroswap": 200, "sdex": 1_200], starter: false).holdImpactBps, 200, "no fallback: its own")
        XCTAssertEqual(try review(["soroswap": 1_100, "sdex": 300], starter: true).holdImpactBps, 1_100)
        XCTAssertNil(try review(["sdex": 400], starter: true).holdImpactBps, "the picked route unknown: unknown, warned and held")
        XCTAssertNil(try review(["soroswap": 400], starter: true).holdImpactBps, "the fallback unknown: the same")
        XCTAssertEqual(try review(["sdex": 1_200], starter: true).holdImpactBps, 1_200, "a known one held anyway keeps its figure")
        XCTAssertEqual(try review(["sdex": 400], starter: false).holdImpactBps, nil, "no fallback: its own unknown")
        // The fallback past the block: with the override it goes out too, so the review holds to it; without it the server
        // drops the fallback, so the review holds to the picked route alone, never "blocked" with no hold at all.
        var past = try review(["soroswap": 1_200, "sdex": 2_000], starter: true)
        XCTAssertEqual(past.holdImpactBps, 1_200, "no override: the fallback is dropped")
        XCTAssertTrue(StellarSwapImpact.of(impactBps: past.holdImpactBps, isBuy: true, override: past.acceptHighImpact).holdsToConfirm, "12%: held")
        XCTAssertNil(past.countedFallback, "a fallback the server drops never counts")
        past.acceptHighImpact = true
        XCTAssertEqual(past.holdImpactBps, 2_000)
        XCTAssertEqual(past.countedFallback?.venue, "sdex")
        XCTAssertTrue(StellarSwapImpact.of(impactBps: past.holdImpactBps, isBuy: true, override: true).holdsToConfirm)

        // The review's one figure: the stricter until the swap step is built, then the built route's own.
        let starter = try review(["soroswap": 200, "sdex": 1_200], starter: true)
        XCTAssertEqual(starter.reviewImpactBps(builtVenue: nil), 1_200, "not built: the stricter of the two")
        XCTAssertEqual(starter.reviewImpactBps(builtVenue: "soroswap"), 200, "built as reviewed: its own")
        XCTAssertEqual(starter.reviewImpactBps(builtVenue: "sdex"), 1_200, "built as the fallback: the fallback's")
        // The quote said no starter, but the server built the Stellar DEX route after all: the built route's figure.
        let unflagged = try review(["soroswap": 200, "sdex": 1_200], starter: false)
        XCTAssertNil(unflagged.countedFallback)
        XCTAssertEqual(unflagged.reviewImpactBps(builtVenue: nil), 200)
        XCTAssertEqual(unflagged.reviewImpactBps(builtVenue: "sdex"), 1_200, "held to what goes out")
        XCTAssertEqual(unflagged.reviewImpactBps(builtVenue: "aquarius"), 200, "a venue the quote has no route for: the stricter known")
        let unknownFallback = try review(["soroswap": 200], starter: true)
        XCTAssertNil(unknownFallback.reviewImpactBps(builtVenue: "sdex"), "built as a route whose impact is unknown: Unknown, never the picked route's")
        XCTAssertNil(StellarSwapReview.stricter([nil, 300]), "unknown is stricter than a known figure under 10%")
        XCTAssertNil(StellarSwapReview.stricter([999, nil]))
        XCTAssertEqual(StellarSwapReview.stricter([nil, 1_000]), 1_000, "from 10% the figure, held either way")
        XCTAssertEqual(StellarSwapReview.stricter([300, 1_600]), 1_600)
        XCTAssertEqual(StellarSwapReview.stricter([300]), 300)
        XCTAssertNil(StellarSwapReview.stricter([nil]))
        XCTAssertNil(StellarSwapReview.stricter([nil, nil]))
    }

    /// The model asks the build for the override when only a starter's fallback is past the block, and only with it on.
    func testTheOverrideIsAskedForWhenOnlyAStartersFallbackIsPastTheBlock() async throws {
        let defaults = try temporaryDefaults()
        let source = FakeSwapSource()
        source.quotes = [try quote([("soroswap", 1_890_000_000, 1_871_100_000), ("sdex", 1_880_000_000, 1_861_200_000)], impacts: ["soroswap": 200, "sdex": 2_000],
                                   sell: "USDC", buy: "XLM", starter: true)]
        source.account = try account(usdc: 1_000_000_000)
        let model = StellarSwapModel(defaults: defaults)
        source.fees = try fees()
        model.attach(source)
        model.markets = try markets()
        model.sell = "USDC"
        model.buy = "XLM"
        model.amountText = "10"
        await quoteOnce(model)
        let off = try XCTUnwrap(model.review)
        XCTAssertEqual([off.acceptHighImpact ? 1 : 0, off.holdImpactBps ?? -1], [0, 200], "off: the fallback is dropped, nothing held")
        XCTAssertEqual([model.impactBps ?? -1], [200], "the screen's tier: the dropped fallback doesn't count")
        XCTAssertEqual(model.impact, .low)
        defaults.set(true, forKey: StellarSwapImpact.overrideKey)
        model.readSettings()
        let on = try XCTUnwrap(model.review)
        XCTAssertTrue(on.acceptHighImpact, "on: asked, so the fallback stays")
        XCTAssertEqual(on.holdImpactBps, 2_000)
        XCTAssertEqual(model.impactBps, 2_000, "the screen's tier counts the fallback")
        XCTAssertEqual(model.impact, .confirm, "past the block with the override: held")
    }

    /// The screen's warning counts a starter's fallback within the block: picked 2%, fallback 12%.
    func testTheScreensWarningCountsAStartersFallback() async throws {
        let source = FakeSwapSource()
        source.quotes = [try quote([("soroswap", 1_890_000_000, 1_871_100_000), ("sdex", 1_880_000_000, 1_861_200_000)], impacts: ["soroswap": 200, "sdex": 1_200],
                                   sell: "USDC", buy: "XLM", starter: true)]
        source.account = try account(usdc: 1_000_000_000)
        let model = try model(source)
        model.sell = "USDC"
        model.buy = "XLM"
        model.amountText = "10"
        await quoteOnce(model)
        XCTAssertEqual(model.impactBps, 1_200)
        XCTAssertEqual(model.impact, .confirm, "12%: the warning and the hold")
        XCTAssertEqual(StellarSwapWords.action(model), "Swap Anyway")
        XCTAssertEqual(model.review?.reviewImpactBps(builtVenue: nil), 1_200, "the review says the same before it is built")
        let view = try XCTUnwrap(try swapSources().first { $0.name == "StellarSwapView.swift" }?.text)
        XCTAssertTrue(view.contains("let own = StellarSwapImpact.of(impactBps: route.priceImpactBps, isBuy: model.isBuy, override: model.allowsHighImpact)"),
                      "the route's own figure, coloured by its own tier")
        XCTAssertTrue(view.contains("if model.impactBps != route.priceImpactBps {"), "the note names the fallback when the warning is its")
    }

    /// A starter whose picked route or counted fallback has an unknown impact: the screen warns ("Swap Anyway", the
    /// note) and the review holds, whatever the other route's figure under 10%.
    func testAStartersUnknownRouteIsWarnedAndHeldOverAKnownLowOne() async throws {
        for impacts in [["sdex": 400], ["soroswap": 200]] {
            let source = FakeSwapSource()
            source.quotes = [try quote([("soroswap", 1_890_000_000, 1_871_100_000), ("sdex", 1_880_000_000, 1_861_200_000)], impacts: impacts,
                                       sell: "USDC", buy: "XLM", starter: true)]
            source.account = try account(usdc: 1_000_000_000)
            let model = try model(source)
            model.sell = "USDC"
            model.buy = "XLM"
            model.amountText = "10"
            await quoteOnce(model)
            XCTAssertNil(model.impactBps, "\(impacts)")
            XCTAssertEqual(model.impact, .unknown, "\(impacts)")
            XCTAssertEqual(StellarSwapWords.action(model), "Swap Anyway", "\(impacts)")
            let review = try XCTUnwrap(model.review, "never blocked: \(impacts)")
            XCTAssertNil(review.reviewImpactBps(builtVenue: nil), "\(impacts)")
            XCTAssertTrue(StellarSwapImpact.of(impactBps: review.reviewImpactBps(builtVenue: nil), isBuy: true, override: false).holdsToConfirm, "\(impacts)")
        }
    }

    /// VoiceOver's action on Hold to Swap asks first and sends nothing; only the question's own button confirms, once.
    func testHoldToConfirmsVoiceOverActionAsksThenConfirms() throws {
        var flow = HoldToConfirmFlow()
        flow.voiceOverActivate(enabled: true)
        XCTAssertTrue(flow.asking, "asks first")
        XCTAssertTrue(flow.answer(confirm: true, enabled: true), "the question's button confirms")
        XCTAssertFalse(flow.asking)
        XCTAssertFalse(flow.answer(confirm: true, enabled: true), "once")
        flow.voiceOverActivate(enabled: true)
        flow.asking = false // SwiftUI closes the dialog before the button's action runs
        XCTAssertTrue(flow.answer(confirm: true, enabled: true), "still the answer to what was asked")
        flow.voiceOverActivate(enabled: true)
        XCTAssertFalse(flow.answer(confirm: false, enabled: true), "cancel")
        flow.voiceOverActivate(enabled: false)
        XCTAssertFalse(flow.asking, "disabled or busy: nothing asked")
        XCTAssertFalse(flow.answer(confirm: true, enabled: true))
        flow.voiceOverActivate(enabled: true)
        XCTAssertFalse(flow.answer(confirm: true, enabled: false), "busy by the time it is answered")
        XCTAssertTrue(flow.held(enabled: true))
        XCTAssertFalse(flow.held(enabled: false))
        var lite = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { lite.deleteLastPathComponent() }
        let sheet = try String(contentsOf: lite.appending(path: "DyorHQ/Lite/Wallet/StellarConfirmationSheet.swift"), encoding: .utf8)
        XCTAssertTrue(sheet.contains(".accessibilityAction { flow.voiceOverActivate(enabled: !isDisabled && !isBusy) }"))
        XCTAssertTrue(sheet.contains("isPresented: $flow.asking"))
        XCTAssertTrue(sheet.contains("Button(title) { if flow.answer(confirm: true, enabled: !isDisabled && !isBusy) { action() } }"))
        // Enabled: the brand's full fill; disabled: PrimaryButton's neutral one.
        XCTAssertTrue(sheet.contains("Capsule().fill(unavailable ? Color(.systemGray5) : Color.brand)"))
    }

    /// The screen shows the best route only, "via" its venue, with its minimum: no list of venues, no venue to pick.
    func testThereIsNoVenueToPick() throws {
        let view = try XCTUnwrap(try swapSources().first { $0.name == "StellarSwapView.swift" }).text
        XCTAssertFalse(view.contains("model.pick("), "no picker")
        XCTAssertFalse(view.contains("ForEach(model.routes)"), "no list of venues")
        XCTAssertFalse(view.contains("Text(\"Best\")"), "no Best badge")
        XCTAssertTrue(view.contains("Text(\"via \\(StellarSwapRoute.name(route.venue))\", tableName: \"StellarSwap\""), "where the best goes")
        XCTAssertTrue(view.contains("if model.curveToken == nil, model.amountIn > 0, let route = model.shownRoute {"))
        let model = try XCTUnwrap(try swapSources().first { $0.name == "StellarSwapModel.swift" }).text
        XCTAssertFalse(model.contains("func pick("))
        XCTAssertFalse(model.contains("StellarVenueSelection"))
    }

    func testTheMinimumIsTheRoutesNeverBelowTheQuoteLessSlippage() {
        XCTAssertEqual(StellarSwapModel.minimum(quoted: 18_938_032, minOut: 18_000_000, slippageBps: 100), 18_748_651, "the slippage floor")
        XCTAssertEqual(StellarSwapModel.minimum(quoted: 18_938_032, minOut: 18_800_000, slippageBps: 100), 18_800_000, "the route's own when higher")
        XCTAssertEqual(StellarSwapModel.minimum(quoted: 0, minOut: nil, slippageBps: 100), 0, "nothing quoted: nothing the store would accept")
        XCTAssertEqual(StellarSwapModel.minimum(quoted: .max, minOut: nil, slippageBps: 100), Int64.max / 10_000 * 9_900 + (Int64.max % 10_000) * 9_900 / 10_000)
    }

    /// A quoted impact is shown as its size, at most 100%: the smallest Int has no positive counterpart, and the quote rows
    /// would trap taking its magnitude.
    func testAQuotedImpactIsItsSizeAtMostAHundredPercent() throws {
        func impact(_ bps: Int) throws -> Int? {
            StellarSwapModel.routes(try quote([("soroswap", 2, 1)], impacts: ["soroswap": bps]), listed: PinnedContracts.testnet.allContracts).first?.priceImpactBps
        }
        XCTAssertEqual(try impact(.min), 10_000)
        XCTAssertEqual(try impact(-450), 450)
        XCTAssertEqual(try impact(42), 42)
        XCTAssertEqual(try impact(2_000_000), 10_000)
        let view = try XCTUnwrap(try swapSources().first { $0.name == "StellarSwapView.swift" }).text
        XCTAssertFalse(view.contains("abs(impact)"), "the rows show the route's own size, never negate the server's")
    }

    func testAnOlderServersQuoteOffersOnlyItsBestRoute() throws {
        let legacy = try decode(SwapQuote.self, """
            {"quoteId": "q", "sell": "XLM", "buy": "USDC", "amountIn": "100000000", "slippageBps": 100,
             "best": {"venue": "sdex", "amountOut": "19000000", "path": ["native", "\(usdcClassic)"], "minOut": "18810000"},
             "alternatives": [{"venue": "soroswap", "amountOut": "18000000", "path": []}], "expiresAt": "\(iso(now))"}
            """)
        let routes = StellarSwapModel.routes(legacy, listed: PinnedContracts.testnet.allContracts)
        XCTAssertEqual(routes.map(\.venue), ["sdex"], "without routes the store binds the best route's minimum only")
        XCTAssertEqual(routes.first?.minimum, 18_810_000)
    }

    // MARK: - Refreshing

    func testQuotesRefreshEvery15SecondsOrAtExpiry() async throws {
        let source = FakeSwapSource()
        source.quotes = [try quote([("sdex", 18_938_032, 18_748_651)], expiresIn: 60), try quote([("sdex", 18_950_000, 18_760_500)], expiresIn: 5)]
        let model = try model(source)
        model.amountText = "10"
        var waits: [Duration] = []
        await model.quote(sleep: { wait in
            waits.append(wait)
            if waits.count == 3 { throw Stop() }
        }, now: { self.now })
        XCTAssertEqual(waits, [.milliseconds(400), .seconds(15), .seconds(5)], "after an edit, then every 15 s, or at expiry when sooner")
        XCTAssertEqual(source.quoted.count, 2)
        XCTAssertEqual(model.shownRoute?.amountOut, 18_950_000, "the refresh replaced the answer")

        XCTAssertEqual(StellarSwapModel.refreshDelay(expiresAt: iso(now.addingTimeInterval(-3)), now: now), .seconds(1), "expired: at once, not in a loop")
        XCTAssertEqual(StellarSwapModel.refreshDelay(expiresAt: "soon", now: now), .seconds(15))
    }

    func testAnEditHidesTheOldAnswerUntilItsOwnLands() async throws {
        let source = FakeSwapSource()
        source.quotes = [try quote([("sdex", 18_938_032, 18_748_651)])]
        let model = try model(source)
        model.amountText = "10"
        await quoteOnce(model)
        XCTAssertNotNil(model.review)
        model.amountText = "11"
        XCTAssertNil(model.currentResult, "an answer to 10 XLM is never shown for 11")
        XCTAssertNil(model.review)
        XCTAssertTrue(model.awaitingQuote)
    }

    /// The review binds the answer's amount as the spend and its route's minimum (`LiteStore.swapPlan`), so only the
    /// answer to the request on screen counts: an answer for another amount, direction, asset or slippage is never shown
    /// or reviewed, and the next refresh asks again.
    func testOnlyTheAnswerForTheRequestOnScreenIsShownOrReviewed() async throws {
        let routes: [(venue: String, out: Int64, minOut: Int64)] = [("sdex", 94_690_160, 93_743_258)]
        let wrong = [
            ("another amount", try quote(routes)), // 10 XLM, for the 50 typed
            ("the other direction", try quote(routes, sell: "USDC", buy: "XLM", amountIn: 500_000_000)),
            ("another asset", try quote(routes, buy: "EURC", amountIn: 500_000_000)),
            ("another slippage", try quote(routes, amountIn: 500_000_000, slippageBps: 1_000)),
        ]
        for (what, answer) in wrong {
            let source = FakeSwapSource()
            source.quotes = [answer]
            let model = try model(source)
            model.amountText = "50"
            var waits: [Duration] = []
            await model.quote(sleep: { wait in
                waits.append(wait)
                if waits.count == 2 { throw Stop() }
            }, now: { self.now })
            XCTAssertEqual(source.quoted.map(\.amount), [500_000_000], what)
            XCTAssertNil(model.currentResult, what)
            XCTAssertTrue(model.routes.isEmpty, what)
            XCTAssertNil(model.shownRoute, "\(what): no amount under You Receive")
            XCTAssertNil(model.review, "\(what): nothing to review")
            XCTAssertEqual(model.currentError, StellarSwapModel.unanswered, what)
            XCTAssertEqual(waits, [.milliseconds(400), .seconds(15)], "\(what): asked again at the next refresh")
        }

        // The same request, with each side named as the server names it: its registry id for a contract or a CODE:ISSUER,
        // and a classic asset the registry doesn't list by CODE:ISSUER for its contract.
        let source = FakeSwapSource()
        source.config = try config()
        let model = try model(source)
        model.select(usdcContract, for: .receive)
        model.amountText = "50"
        source.quotes = [try quote(routes, amountIn: 500_000_000)]
        await quoteOnce(model)
        XCTAssertEqual(source.quoted.last?.buy, usdcContract)
        XCTAssertNotNil(model.review, "USDC's contract, answered as USDC")
        model.select(usdcClassic, for: .receive)
        await quoteOnce(model)
        XCTAssertNotNil(model.review, "USDC's CODE:ISSUER, answered as USDC")
        model.select(eurcContract, for: .receive)
        source.quotes = [try quote(routes, buy: eurcClassic, amountIn: 500_000_000)]
        await quoteOnce(model)
        XCTAssertNotNil(model.review, "EURC's contract, answered as EURC:ISSUER")
        XCTAssertFalse(model.answers(try quote(routes, buy: eurcClassic, amountIn: 500_000_000), sell: "XLM", buy: usdcContract, amount: 500_000_000,
                                     slippageBps: 100))

        // A review is built only from the answer to its own request.
        let review = try XCTUnwrap(model.review)
        let stale = StellarSwapReview(quote: try quote(routes, buy: eurcClassic), route: review.route, sell: review.sell, buy: review.buy,
                                      amountIn: review.amountIn, slippageBps: review.slippageBps)
        do {
            _ = try await model.plan(for: stale)
            XCTFail("a plan for another amount")
        } catch {
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: tr("Swap"), reason: "the quote isn't for the amount you typed"))
        }
        XCTAssertTrue(source.built.isEmpty, "never asked to build it")
    }

    func testAFailedQuoteSaysWhyAndCantBeReviewed() async throws {
        let source = FakeSwapSource()
        let model = try model(source)
        model.amountText = "10"
        await quoteOnce(model)
        XCTAssertNotNil(model.currentError)
        XCTAssertNil(model.review)
        XCTAssertTrue(model.routes.isEmpty)
    }

    /// A server that answers only with routes the phone would refuse to sign (before it kept to the allowlist itself, a
    /// venue alone could answer a pair through AQUA and USDT) has offered no route: Swap says so in Monad's
    /// words, offers nothing to review, and asks again at the next refresh. The server's own "no route" reads the same.
    func testAnAnswerWithNoRouteThePhoneWouldSignReadsAsNoRoute() async throws {
        let aqua = "CDNVQW44C3HALYNVQ4SOBXY5EWYTGVYXX6JPESOLQDABJI5FC5LTRRUE"
        let usdt = "CBL6KD2LFMLAUKFFWNNXWOXFN73GAXLEA4WMJRLQ5L76DMYTM3KWQVJN"
        let source = FakeSwapSource()
        source.quotes = [try quote([("soroswap", 76_955_448, 76_185_893)], paths: ["soroswap": [xlmContract, aqua, usdt, usdcContract]],
                                   amountIn: 500_000_000)]
        let model = try model(source)
        model.amountText = "50"
        var waits: [Duration] = []
        await model.quote(sleep: { wait in
            waits.append(wait)
            if waits.count == 2 { throw Stop() }
        }, now: { self.now })
        XCTAssertEqual(model.currentError, StellarSwapModel.noRoute)
        XCTAssertTrue(model.routes.isEmpty)
        XCTAssertNil(model.shownRoute)
        XCTAssertNil(model.review, "nothing to review")
        XCTAssertFalse(model.awaitingQuote, "the answer is in: no spinner")
        XCTAssertEqual(waits, [.milliseconds(400), .seconds(15)], "asked again at the next refresh")
        XCTAssertTrue(source.built.isEmpty)

        let none = LiteAPIError.server(status: 404, code: "no_route", message: "No route from XLM to USDC right now.")
        XCTAssertEqual(StellarSwapModel.describe(none), StellarSwapModel.noRoute)
        let offline = LiteAPIError.transport("offline")
        XCTAssertEqual(StellarSwapModel.describe(offline), LiteErrorText.describe(offline))
    }

    // MARK: - Max, percents and the amount

    func testMaxOfXLMKeepsTheMinimumBalanceAndTheFee() async throws {
        let source = FakeSwapSource()
        let model = try model(source)
        // 10,000 XLM with USDC enabled: 1.5 XLM is kept, and what the swap's fee keeps back (twice its estimate, 0.1 XLM:
        // testnet has no fee ceilings), which the user pays (docs/DESIGN-stellar-native.md §2.4).
        model.applyMax()
        XCTAssertEqual(Set(source.maxAsked.map(\.stepKind)), Set(StellarSwapModel.swapStepKinds))
        XCTAssertEqual(source.maxAsked.map(\.newReserves), [0, 0], "USDC is enabled: nothing to hold back for it")
        XCTAssertEqual(model.maxIn, 99_984_000_000, "9,998.5 XLM spendable (§4.5), less 0.1 XLM: twice the swap's estimate")
        XCTAssertEqual(model.amountText, "9998.4")
        XCTAssertFalse(model.insufficient)
        XCTAssertEqual(model.actionTitle, tr("Review Swap"))
        XCTAssertEqual(model.lockedXLM, 15_000_000, "1.5 XLM locked, under the balance")

        model.amountText = "9998.51"
        XCTAssertTrue(model.insufficient, "more than Max is more than can be swapped, though less than the balance")
        XCTAssertEqual(model.actionTitle, tr("Insufficient \("XLM")"))
        model.amountText = ""
        XCTAssertEqual(model.actionTitle, tr("Enter an Amount"))
    }

    func testMaxHoldsBackTheFeeAndTheReserveOfAnAssetToEnable() throws {
        let source = FakeSwapSource()
        let model = try model(source)
        model.select("EURC", for: .receive)
        XCTAssertTrue(model.needsEnable, "EURC isn't enabled: its trustline is part of the review")
        let reserve = try XCTUnwrap(model.baseReserve)
        XCTAssertEqual(reserve, 5_000_000)
        let max = try XCTUnwrap(model.maxIn)
        XCTAssertEqual(source.maxAsked.last?.newReserves, 1)
        XCTAssertEqual(max, 99_978_980_000, "twice the swap's and the Enable's estimates and the trustline's 0.5 XLM reserve are the user's")
        let position = try XCTUnwrap(model.xlmReserve)
        XCTAssertGreaterThanOrEqual(position.balance - max, position.minBalance, "the account keeps its minimum balance")

        // USDC is enabled already.
        model.select("USDC", for: .receive)
        XCTAssertFalse(model.needsEnable)
    }

    /// A classic asset nothing names, picked by its CODE:ISSUER (pasted into the search), is that classic asset before any
    /// quote: its trustline is part of the review at once, and Max is asked with it (DyorHQ pays its fee and reserve, so
    /// nothing is held back). No market is asked for it: `/v1/markets/:id` answers a CODE:ISSUER 404, whatever the asset.
    func testAPastedClassicAssetIsEnabledInTheReviewBeforeAnyQuote() async throws {
        let source = FakeSwapSource()
        let model = try model(source)
        var lookedUp: [String] = []
        model.attach(source) { id in
            lookedUp.append(id)
            throw FakeSwapSource.NoRoute()
        }
        model.markets = try markets().filter { $0.id != "EURC" }
        model.select(eurcClassic, for: .receive)
        await model.learnSides()
        XCTAssertEqual(lookedUp, [], "no market lists a classic asset by its CODE:ISSUER")
        XCTAssertEqual(model.tokenOut.code, "EURC")
        XCTAssertEqual(model.tokenOut.classic, eurcClassic, "its logo and its trustline, by what it is")
        XCTAssertEqual(model.tokenOut.contract, eurcContract, "its Stellar Asset Contract")
        XCTAssertFalse(model.tokenOut.verified)
        // A registry asset by its CODE:ISSUER is the registry's, whether Top Tokens and the account list it or not: the
        // registry names it by its id and contract, never by its classic form.
        let markets = model.markets
        let account = source.account
        model.markets = []
        source.account = try self.account(usdcEnabled: false)
        source.config = try config()
        let usdc = model.token(usdcClassic)
        XCTAssertEqual([usdc.code, usdc.name, usdc.contract], ["USDC", "USDC", usdcContract], "the registry's entry")
        XCTAssertTrue(usdc.verified)
        model.markets = markets
        source.account = account
        XCTAssertTrue(model.needsEnable, "EURC isn't enabled: its trustline is part of the review")
        model.applyMax()
        XCTAssertEqual(model.maxIn, 99_978_980_000, "what's spendable, less what the steps' fees keep back and the trustline's reserve, all the user's")
        XCTAssertEqual(source.maxAsked.last?.newReserves, 1)

        // The quote for that amount says EURC is enabled in the review too: the Max filled still fits.
        source.quotes = [try quote([("sdex", 900_000_000_000, 891_000_000_000)], needsEnable: [eurcClassic], paths: ["sdex": ["native", eurcClassic]],
                                   buy: eurcClassic, amountIn: model.amountIn)]
        await quoteOnce(model)
        XCTAssertNotNil(model.currentResult)
        XCTAssertFalse(model.insufficient)
        XCTAssertEqual(model.actionTitle, tr("Review Swap"))
        XCTAssertNotNil(model.review)
    }

    /// Only a code Stellar allows (1 to 12 ASCII letters and digits) with an issuer's G… makes a CODE:ISSUER a classic
    /// asset with a Stellar Asset Contract. Any other is named by what it says, with neither, and never derived: a code of
    /// more than 12 bytes has no contract to derive.
    func testOnlyAStellarAssetCodeMakesAClassicAsset() throws {
        let model = try model(FakeSwapSource())
        let issuer = String(try XCTUnwrap(usdcClassic.split(separator: ":").last))
        XCTAssertTrue(StellarSwapModel.isClassic(eurcClassic))
        for id in ["ÉÉÉÉÉÉÉ:\(issuer)", "US-D:\(issuer)", "ABCDEFGHIJKLM:\(issuer)", "EURC:GNOTANISSUER", ":\(issuer)"] {
            XCTAssertFalse(StellarSwapModel.isClassic(id), id)
            let token = model.token(id)
            XCTAssertNil(token.classic, id)
            XCTAssertNil(token.contract, id)
            XCTAssertFalse(token.verified, id)
        }
    }

    func testPercentsAreSharesOfTheSpendableXLMAndOfOtherBalances() throws {
        let source = FakeSwapSource()
        source.account = try account(usdc: 250_000_000)
        let model = try model(source)
        model.applyPercent(50)
        XCTAssertEqual(model.amountText, "4999.25", "half of 9,998.5 spendable XLM, never of the balance")
        model.applyPercent(100)
        XCTAssertEqual(model.amountText, "9998.4", "100% is Max")
        model.select("USDC", for: .pay)
        model.applyPercent(25)
        XCTAssertEqual(model.amountText, "6.25")
        model.applyMax()
        XCTAssertEqual(model.amountText, "25", "any other asset: its whole balance, exact")
    }

    // MARK: - Entries and the curve

    func testAnEntrySetsEitherSideAndNeverTheSameAssetTwice() throws {
        let model = try model(FakeSwapSource())
        model.apply(StellarSwapRequest(sell: nil, buy: "XLM"))
        XCTAssertEqual([model.sell, model.buy], ["USDC", "XLM"], "buying what was sold swaps the sides")
        model.apply(StellarSwapRequest(sell: "EURC", buy: nil))
        XCTAssertEqual([model.sell, model.buy], ["EURC", "XLM"])
    }

    func testFlipCarriesTheQuotedAmount() async throws {
        let source = FakeSwapSource()
        source.quotes = [try quote([("sdex", 18_938_032, 18_748_651)])]
        let model = try model(source)
        model.amountText = "10"
        await quoteOnce(model)
        model.flip()
        XCTAssertEqual([model.sell, model.buy], ["USDC", "XLM"])
        XCTAssertEqual(model.amountText, "1.8938", "the quoted output, rounded down")
        XCTAssertNil(model.currentResult)
    }

    func testACoinOnItsCurveIsNeverQuoted() async throws {
        let source = FakeSwapSource()
        source.quotes = [try quote([("soroswap", 1, 1)], paths: ["soroswap": [xlmContract, coin]], buy: coin)]
        let model = try model(source)
        model.markets += [try row(coin, code: "ECAT", contract: coin, classic: nil, phase: "curve")]
        model.select(coin, for: .receive)
        model.amountText = "10"
        await quoteOnce(model)
        XCTAssertTrue(source.quoted.isEmpty, "no venue routes a curve")
        XCTAssertEqual(model.curveToken?.code, "ECAT")
        XCTAssertNil(model.review)
        XCTAssertFalse(model.awaitingQuote)

        model.markets[model.markets.count - 1] = try row(coin, code: "ECAT", contract: coin, classic: nil, phase: "graduated")
        XCTAssertNil(model.curveToken)
        await quoteOnce(model)
        XCTAssertEqual(source.quoted.count, 1, "a graduated coin trades on Swap")
        XCTAssertNotNil(model.review)
        XCTAssertFalse(model.needsEnable, "a coin lives on Soroban: no trustline")
    }

    func testTheSidesShowWhatTheSectionReadAboutThem() throws {
        let model = try model(FakeSwapSource())
        model.amountText = "10"
        XCTAssertEqual(model.tokenIn.classic, "native", "XLM's mark, by what it is")
        XCTAssertEqual(try XCTUnwrap(model.payUSD), 2.5, accuracy: 1e-9)
        XCTAssertEqual(model.token(usdcContract).code, "USDC", "a registry asset by its contract")
        XCTAssertEqual(model.token(eurcClassic).code, "EURC")
        let unknown = model.token("CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526")
        XCTAssertEqual(unknown.code, "CAAQ…C526", "nothing read about it: its short id")
        XCTAssertFalse(unknown.verified)
        XCTAssertEqual(StellarSwapModel.shortCode("native"), "XLM")
        XCTAssertEqual(StellarSwapRoute.name("sdex"), "Stellar DEX")
        XCTAssertEqual(StellarSwapRoute.name("soroswap"), "Soroswap")
    }

    /// A graduated look-alike launch coin someone sent the account (called U5DC, it reads as USDC), named by its holding
    /// while its market isn't read: Swap keeps the server's warning, naming the USDC it reads as (review 5, problem 2: it
    /// said "Not the real U5DC"), as it does any other held coin's label.
    func testAHeldLookAlikeLaunchKeepsItsWarningInSwap() throws {
        let source = FakeSwapSource()
        func holdings(lookAlike: Bool, imitates: String? = nil) throws -> StellarHoldings {
            try decode(StellarHoldings.self, """
                {"address": "\(source.address)", "exists": true, "asOf": "2026-10-16T09:41:00.000Z",
                 "pricing": {"kind": "reference", "source": "Kraken", "network": "mainnet", "note": null}, "xlm": null, "spot": [], "earn": [],
                 "launch": [{"token": "\(coin)", "symbol": "U5DC", "name": "USD Coin", "image": null, "balance": "9000000000", "priceUsd": 0.001,
                             "valueUsd": 0.9, "change24h": null, "phase": "graduated", "progress": 1, "lookAlike": \(lookAlike),
                             \(imitates.map { #""imitates": "\#($0)","# } ?? "") "costBasisUsd": null, "pnlUsd": null, "stale": false}],
                 "totals": {"spot": 0, "earn": 0, "launch": 0.9, "total": 0.9, "complete": true},
                 "change24h": {"usd": null, "pct": null, "complete": false}, "parts": {"spot": "ok", "earn": "ok", "launch": "ok"}}
                """)
        }
        source.holdings = try holdings(lookAlike: true, imitates: "USDC")
        let model = try model(source)
        let fake = model.token(coin)
        XCTAssertEqual(fake.badges, ["launch", "lookAlike"])
        XCTAssertFalse(fake.verified)
        XCTAssertEqual(fake.imitates, "USDC")
        XCTAssertEqual(fake.badge, .imitation("USDC"), "the side's row names the asset it reads as, never its own code")
        source.holdings = try holdings(lookAlike: true)
        XCTAssertEqual(model.token(coin).badge, .imitation("U5DC"), "from a server that doesn't name it: its own code")
        source.holdings = try holdings(lookAlike: false, imitates: "USDC")
        let held = model.token(coin)
        XCTAssertEqual(held.badge, .launch, "any other coin: DyorHQ Launch")
        XCTAssertNil(held.imitates, "only a look-alike names what it reads as")
        // The row Swap draws is the side's badge.
        let view = try XCTUnwrap(try swapSources().first { $0.name == "StellarSwapView.swift" }?.text)
        XCTAssertTrue(view.contains("if let badge = token.badge { StellarTokenBadge(badge) }"))
        XCTAssertFalse(view.contains("StellarTokenBadge.kind("), "never a badge worked out apart from the side's")
    }

    /// Review 5, problem 2: from a look-alike's token page, "Swap U5DC" opened Swap on a side named by its market, which
    /// answers `imitates`, and the side read "U5DC · Not the real U5DC". Its warning names the USDC it reads as.
    func testALookAlikeLookedUpByItsMarketIsWarnedOfAsTheAssetItReadsAs() async throws {
        let source = FakeSwapSource()
        source.account = try account()
        source.fees = try fees()
        let model = StellarSwapModel(defaults: try temporaryDefaults())
        let market = try decode(StellarMarketRow.self, """
            {"id": "\(coin)", "kind": "launch", "contract": "\(coin)", "classic": null, "code": "U5DC", "name": "USD Coin", "decimals": 7,
             "logo": null, "image": null, "verified": false, "badges": ["launch", "lookAlike"], "imitates": "USDC", "note": null, "priceUsd": 0.001,
             "change24h": null, "isNew": false, "volume24hUsd": null, "marketCapUsd": null, "priceSource": {"kind": "pool", "quote": "XLM"},
             "stale": false, "launch": {"phase": "graduated", "progress": 1}}
            """)
        model.attach(source) { _ in market }
        model.markets = try markets()
        model.apply(StellarSwapRequest(sell: "USDC", buy: coin))
        await model.learnSides()
        XCTAssertEqual(model.tokenOut.code, "U5DC")
        XCTAssertEqual(model.tokenOut.badge, .imitation("USDC"))
    }

    /// Review 5, problem 3: a side named only by the account's balances (Top Tokens doesn't list it, it isn't looked up yet,
    /// and the holdings, or their launch part, aren't read) read "U5DC · DyorHQ Launch": the badge was written in, whatever
    /// the server said. A DyorHQ coin the server doesn't vouch for keeps its warning, naming what it reads as.
    func testASideNamedByTheAccountsBalancesKeepsTheServersWarning() throws {
        let source = FakeSwapSource()
        func balances(_ kind: String, code: String, verified: Bool, imitates: String? = nil) throws -> AccountView {
            try decode(AccountView.self, """
                {"address": "\(source.address)", "exists": true, "network": "testnet", "activation": "friendbot", "sponsor": "",
                 "balances": [{"asset": "\(coin)", "code": "\(code)", "name": "\(code) name", "contract": "\(coin)", "classic": null, "decimals": 7,
                               "balance": "9000000000", "enabled": true, "kind": "\(kind)", "verified": \(verified), "logo": null,
                               "imitates": \(imitates.map { "\"\($0)\"" } ?? "null")}]}
                """)
        }
        let model = try model(source)
        source.account = try balances("launch", code: "U5DC", verified: false, imitates: "USDC")
        XCTAssertEqual(model.token(coin).badges, ["launch", "lookAlike"])
        XCTAssertEqual(model.token(coin).badge, .imitation("USDC"))
        source.account = try balances("launch", code: "ECAT", verified: true)
        XCTAssertEqual(model.token(coin).badge, .launch)
        XCTAssertNil(model.token(coin).imitates)
        source.account = try balances("launch", code: "U5DC", verified: false)
        XCTAssertEqual(model.token(coin).badge, .imitation("U5DC"), "from a server that doesn't name it: its own code")
        let text = try XCTUnwrap(try swapSources().first { $0.name == "StellarSwapModel.swift" }?.text)
        XCTAssertFalse(text.contains(#"badges: row.kind == "launch" ? ["launch"] : []"#), "never a badge written in")
    }

    /// A side Top Tokens doesn't list (a coin pasted into the search) is looked up once, then read again on Top Tokens'
    /// cadence: its price follows its pool, and a coin that graduates while Swap is on screen is quoted from then on.
    func testASideLookedUpIsReadAgainSoItsPriceAndPhaseFollowTheMarket() async throws {
        let source = FakeSwapSource()
        source.quotes = [try quote([("soroswap", 1, 1)], paths: ["soroswap": [xlmContract, coin]], buy: coin)]
        let model = StellarSwapModel(defaults: try temporaryDefaults())
        source.account = try account()
        source.fees = try fees()
        var answers = [try row(coin, code: "ECAT", contract: coin, classic: nil, price: 0.002, phase: "curve"),
                       try row(coin, code: "ECAT", contract: coin, classic: nil, price: 0.003, phase: "graduated")]
        var lookedUp: [String] = []
        model.attach(source) { id in
            lookedUp.append(id)
            return answers.count > 1 ? answers.removeFirst() : answers[0]
        }
        model.markets = try markets()
        model.select(coin, for: .receive)
        model.amountText = "10"
        await model.learnSides()
        XCTAssertEqual(model.tokenOut.code, "ECAT")
        XCTAssertEqual(model.tokenOut.priceUsd, 0.002)
        XCTAssertEqual(model.curveToken?.code, "ECAT")
        await model.learnSides()
        XCTAssertEqual(lookedUp, [coin], "learnSides looks a side up once")

        await model.refreshFound()
        XCTAssertEqual(lookedUp, [coin, coin], "only the side that was looked up, read again")
        XCTAssertEqual(model.tokenOut.priceUsd, 0.003)
        XCTAssertNil(model.curveToken, "graduated since: Swap quotes it")
        await quoteOnce(model)
        XCTAssertEqual(source.quoted.count, 1)
    }

    func testTheRoutesAssetsReadByCode() async throws {
        let source = FakeSwapSource()
        source.quotes = [try quote([("sdex", 2, 1), ("soroswap", 2, 1)])]
        let model = try model(source)
        model.amountText = "10"
        await quoteOnce(model)
        XCTAssertEqual(model.routes.map(model.pathText), ["XLM → USDC", "XLM → USDC"])
    }

    // MARK: - Slippage

    /// Owner bug: a custom 15% (or 0.004%) made every quote fail, and Swap stayed broken each time it opened, the value
    /// being saved. A Stellar swap takes 0.01% to 10%: Monad's sheet, given that range, caps a custom value to it (and says
    /// so), takes the rest as Monad does, and a value an earlier build saved outside it is never used.
    func testACustomSlippageIsCappedToWhatAStellarSwapTakes() async throws {
        let range = StellarSwapModel.slippageRange
        XCTAssertEqual(range, 1...1_000, "/v1/swap/quote takes 1 to 1,000 bps")
        XCTAssertEqual(SlippageSheet.customBps("15", range: range), 1_000, "above 10%: 10%")
        XCTAssertEqual(SlippageSheet.customBps("0.004", range: range), 1, "under 0.01%: 0.01%")
        XCTAssertEqual(SlippageSheet.customBps("0.5", range: range), 50, "inside the range, as Monad takes it")
        XCTAssertEqual(SlippageSheet.customBps("10", range: range), 1_000)
        // Every value above 0 is capped, as the sheet says: 60% was ignored (the slippage stayed at the 6% its first digit
        // set), 75% read as 7% and 99% as 9%.
        for above in ["60", "75", "99", "50.5", "1000", "1e30"] { XCTAssertEqual(SlippageSheet.customBps(above, range: range), 1_000, above) }
        // The decimal pad types the region's separator: "2,5" (fr, es) is 2.5%, not nothing.
        XCTAssertEqual(SlippageSheet.customBps("2,5", range: range), 250)
        XCTAssertEqual(SlippageSheet.customBps("0,5", range: range), 50)
        XCTAssertEqual(SlippageSheet.customBps("15,5", range: range), 1_000)
        for ignored in ["0", "0,0", "-1", "", "abc", "inf", "nan", "1,2,3"] { XCTAssertNil(SlippageSheet.customBps(ignored, range: range), ignored) }
        XCTAssertEqual(SlippageSheet.customBps("15", range: nil), 1_500, "Monad's sheet is unchanged")
        XCTAssertEqual(SlippageSheet.customBps("0.004", range: nil), 0)
        XCTAssertNil(SlippageSheet.customBps("60", range: nil), "Monad's sheet takes at most 50%")
        XCTAssertNil(SlippageSheet.customBps("2,5", range: nil))

        // A value saved outside the range by an earlier build reads as the default, and the quote asks for that.
        let defaults = try temporaryDefaults()
        let source = FakeSwapSource()
        for (saved, read) in [(1_500, 100), (0, 100), (-5, 100), (1_000, 1_000), (1, 1)] {
            defaults.set(saved, forKey: StellarSwapModel.slippageKey(source.address))
            XCTAssertEqual(StellarSwapModel.storedSlippage(for: source.address, defaults: defaults), read, "saved \(saved)")
        }
        defaults.set(1_500, forKey: StellarSwapModel.slippageKey(source.address))
        source.account = try account()
        source.fees = try fees()
        source.quotes = [try quote([("sdex", 18_938_032, 18_748_651)])]
        let model = StellarSwapModel(defaults: defaults)
        model.attach(source)
        model.markets = try markets()
        model.amountText = "10"
        await quoteOnce(model)
        XCTAssertEqual(source.quoted.map(\.slippageBps), [100])
        XCTAssertNotNil(model.review)

        // The highest a swap takes is quoted and reviewed like any other.
        model.slippageBps = try XCTUnwrap(SlippageSheet.customBps("15", range: range))
        source.quotes = [try quote([("sdex", 18_938_032, 17_044_228)], slippageBps: 1_000)]
        await quoteOnce(model)
        XCTAssertEqual(source.quoted.last?.slippageBps, 1_000)
        XCTAssertEqual(model.review?.route.minimum, 17_044_228)
        XCTAssertEqual(model.review?.slippageBps, 1_000)
    }

    /// A custom 0, or the field emptied, is Monad's rule on Stellar: Monad's sheet takes a custom value only above 0
    /// (SwapView.swift's `pct > 0`), so the tolerance picked before stays, a preset's checkmark with it. Stellar's sheet,
    /// as its field's change does it, keeps it the same way for every way of typing nothing or zero.
    func testACustomZeroOrAnEmptyFieldKeepsTheToleranceAsMonadsDoes() {
        for range in [nil, StellarSwapModel.slippageRange] as [ClosedRange<Int>?] {
            for picked in [10, 50, 100, 250] {
                for text in ["", "0", "00", "0.0", "0.", ".0", "0,0", "0,", "-0"] {
                    var slippage = picked
                    if let bps = SlippageSheet.customBps(text, range: range) { slippage = bps }
                    XCTAssertEqual(slippage, picked, "\(range == nil ? "Monad" : "Stellar"): \"\(text)\" after \(picked) bps")
                }
            }
        }
    }

    func testSlippageIsKeptPerAddressUnderLite() throws {
        let defaults = try temporaryDefaults()
        let source = FakeSwapSource()
        let model = StellarSwapModel(defaults: defaults)
        model.attach(source)
        XCTAssertEqual(model.slippageBps, 100, "1% until the person picks another")
        model.slippageBps = 300
        model.saveSlippage()
        let again = StellarSwapModel(defaults: defaults)
        again.attach(source)
        XCTAssertEqual(again.slippageBps, 300)
        XCTAssertTrue(StellarSwapModel.slippageKey(source.address).hasPrefix("lite."), "every Lite default starts with lite. (§3.10 rule 9)")
        XCTAssertTrue(StellarSwapModel.slippageKey(source.address).hasSuffix(source.address), "per address")
    }

    // MARK: - Swap History

    private func item(_ id: String, status: String = "success", at: String, sell: String = "XLM", buy: String = "USDC", amountOut: String? = "18938032") throws -> StellarActivityItem {
        try decode(StellarActivityItem.self, """
            {"type": "tx", "id": "\(id)", "kind": "swap", "summary": "Swap 10 XLM for at least 1.8843341 USDC", "status": "\(status)", "at": "\(at)",
             "display": {"venue": "soroswap", "sell": "\(sell)", "buy": "\(buy)", "amountIn": "100000000", "minOut": "18843366"}, "section": "spot",
             "hash": "\(id)", "feeCharged": "41210", "feePayer": "user", "result": \(amountOut.map { "{\"amountOut\": \"\($0)\"}" } ?? "null")}
            """)
    }

    func testSwapHistoryShowsWhatEachSwapReallyBrought() async throws {
        let source = FakeSwapSource()
        let hash = String(repeating: "c3", count: 32)
        source.activity = [
            try item("a1", at: "2026-10-14T09:11:00.000Z", amountOut: nil),
            try item(hash, at: "2026-10-15T09:11:00.000Z"),
            try item("f1", status: "failed", at: "2026-10-15T10:11:00.000Z"),
            try item("p1", status: "pending", at: "2026-10-15T11:11:00.000Z"),
            try item("s1", at: "2026-10-13T09:11:00Z", sell: "USDC", buy: coin),
        ]
        let model = try model(source)
        model.markets += [try row(coin, code: "ECAT", contract: coin, classic: nil, phase: "graduated")]
        await model.loadHistory(.week)
        XCTAssertEqual(source.activityAsked.count, 1, "a read of its own: the shared Activity list is never Swap History's")
        XCTAssertNil(source.activityAsked.first?.section, "every swap, a graduated coin's included")
        XCTAssertEqual(source.activityAsked.first?.kind, "swap")
        XCTAssertEqual(source.activityAsked.first?.period, .week)
        XCTAssertEqual(model.history.map(\.id), [hash, "a1", "s1"], "settled swaps only, newest first")
        let real = StellarFormat.amount(18_938_032, code: "USDC", compact: true)
        XCTAssertEqual(model.history.first?.text, "\(StellarFormat.amount(100_000_000, code: "XLM", compact: true)) → \(real)", "the real amount out")
        XCTAssertFalse(model.history.contains { $0.text.contains(StellarFormat.amount(18_843_366, code: "USDC", compact: true)) }, "never the minimum")
        XCTAssertEqual(model.history[1].text, "\(StellarFormat.amount(100_000_000, code: "XLM", compact: true)) → USDC", "a result not read: no amount, never 0")
        XCTAssertTrue(model.history[2].text.hasSuffix("ECAT"), "a coin by its symbol, never its contract")
        XCTAssertEqual(model.history.first?.hash, hash)

        // A failed read keeps the range's own answer, and never shows it for another range.
        source.activityStatus = .failed
        await model.loadHistory(.week)
        XCTAssertEqual(model.historyStatus, .failed)
        XCTAssertEqual(model.history.count, 3)
        await model.loadHistory(.month)
        XCTAssertTrue(model.history.isEmpty)

        source.activityStatus = .needsSignIn
        let fresh = try self.model(source)
        await fresh.loadHistory(.day)
        XCTAssertEqual(fresh.historyStatus, .needsSignIn, "a passkey account with no session: the sign-in row, and no prompt")
        XCTAssertTrue(fresh.history.isEmpty)
    }

    // MARK: - Against a Lite server on testnet

    /// Owner bug 1a end to end, against a Lite server on testnet (TEST_RUNNER_LITE_API, a package's local stack). A fresh
    /// account is set up as the app does it (a silent sign-in, Friendbot, Enable USDC), then Swap's model on the account's
    /// own store, as the screen drives it, swaps XLM → USDC and back (the whole USDC balance), and last a Max XLM → USDC:
    /// each quoted, planned for the venue on screen with the minimum the screen showed bound, verified, signed and sent,
    /// and settled with what it brought, its fee paid by the user (Horizon's fee_account). After the Max the account
    /// keeps its minimum balance, its balances moved by what the swap spent, brought and paid, and Swap History shows the
    /// swap with its real amount while the shared Activity list stays as it was. With TEST_RUNNER_LITE_SWAP_COIN (a
    /// graduated DyorHQ coin's contract), Swap buys the coin with XLM and the store sells it back, as Swap's review
    /// builds it. It spends Friendbot's test XLM on an account it makes itself.
    func testSwapsSettleOnTestnet() async throws {
        let variables = ProcessInfo.processInfo.environment
        guard let base = variables["LITE_API"].flatMap(URL.init(string:)) else { throw XCTSkip("LITE_API not set") }
        let (session, store, address) = try await liveAccount(base: base)
        let horizon = try XCTUnwrap(store.config?.horizonUrl)
        // The account pays its own network fees (docs/DESIGN-stellar-native.md §2.4): Horizon names it.
        let payer = address
        let reads = session.publicReads

        let model = StellarSwapModel(defaults: try temporaryDefaults())
        model.attach(store) { try await reads.market($0).row }
        model.markets = reads.markets
        XCTAssertEqual([model.sell, model.buy], ["XLM", "USDC"])

        // 10 XLM for USDC, then all of that USDC back: both directions, each venue the best on screen.
        model.amountText = "10"
        var account = try XCTUnwrap(store.account)
        let (_, toUSDC) = try await swapOnTestnet(model, store: store)
        try await expectFeePaidBy(payer, hash: toUSDC.hash, horizon: horizon)
        account = try await settledAccount(store, after: account)
        model.flip()
        XCTAssertEqual([model.sell, model.buy], ["USDC", "XLM"])
        model.applyMax()
        XCTAssertEqual(model.amountIn, account.balance("USDC"), "Max of USDC: the whole balance")
        let (_, toXLM) = try await swapOnTestnet(model, store: store)
        try await expectFeePaidBy(payer, hash: toXLM.hash, horizon: horizon)
        account = try await settledAccount(store, after: account)
        XCTAssertEqual(account.balance("USDC"), 0, "all of it swapped")

        if let coin = variables["LITE_SWAP_COIN"], StrKey.isValid(.contract, coin) {
            // A graduated coin, bought with 10 XLM on Swap: Soroswap routes it.
            model.select("XLM", for: .pay)
            model.select(coin, for: .receive)
            XCTAssertEqual([model.sell, model.buy], ["XLM", coin])
            model.amountText = "10"
            await model.learnSides()
            if model.tokenOut.code == StellarSwapModel.shortCode(coin) {
                // A --no-loop stack indexes no launches, so nothing it answers names the coin: Top Tokens names it here as
                // a backend that lists it does, so the review's rows are checked against a symbol, not the short id.
                model.markets.append(try row(coin, code: "COIN", contract: coin, classic: nil, phase: "graduated"))
            }
            XCTAssertNotEqual(model.tokenOut.code, StellarSwapModel.shortCode(coin))
            XCTAssertNil(model.curveToken, "a graduated coin trades on Swap")
            let (coinReview, bought) = try await swapOnTestnet(model, store: store)
            XCTAssertEqual(coinReview.route.venue, "soroswap")
            let coins = try XCTUnwrap(bought.result?.amountOut.flatMap { Int64($0) })
            try await expectFeePaidBy(payer, hash: bought.hash, horizon: horizon)

            // Sold back through the store, as Swap's review builds it: its best route, the minimum it quotes bound.
            let back = try await store.swapQuote(sell: coin, buy: "XLM", amount: coins, slippageBps: 300)
            let route = try XCTUnwrap(StellarSwapModel.routes(back, listed: PinnedContracts.testnet.allContracts).first)
            let action = try await store.swapPlan(back, venue: route.venue)
            XCTAssertEqual(action.bindings.minimums.values.first, route.minimum)
            let results = try await store.run(action, reason: "Confirm Swap")
            let sold = try XCTUnwrap(results.last)
            XCTAssertEqual([sold.status, sold.feePayer], ["success", "user"])
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(sold.result?.amountOut.flatMap { Int64($0) }), route.minimum)
            try await expectFeePaidBy(payer, hash: sold.hash, horizon: horizon)
            account = try await settledAccount(store, after: account)
        }

        // Max XLM → USDC: what the account can swap and still pay the fee and keep its minimum balance.
        model.select("XLM", for: .pay)
        model.select("USDC", for: .receive)
        let before = account
        model.applyMax()
        let max = try XCTUnwrap(model.maxIn)
        XCTAssertGreaterThan(model.amountIn, 0)
        XCTAssertLessThanOrEqual(model.amountIn, max)
        let (review, swapped) = try await swapOnTestnet(model, store: store)
        XCTAssertEqual(review.amountIn, model.amountIn)
        let usdcOut = try XCTUnwrap(swapped.result?.amountOut.flatMap { Int64($0) })
        try await expectFeePaidBy(payer, hash: swapped.hash, horizon: horizon)

        let after = try await settledAccount(store, after: before)
        let position = try XCTUnwrap(after.xlm)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(Int64(position.balance)), try XCTUnwrap(Int64(position.minBalance)), "the account keeps its minimum balance")
        XCTAssertEqual(after.balance("USDC") - before.balance("USDC"), usdcOut, "what the swap brought, in the balance")
        let fee = try XCTUnwrap(swapped.feeCharged.flatMap { Int64($0) })
        XCTAssertEqual(before.balance("XLM") - after.balance("XLM"), review.amountIn + fee, "the XLM swapped and the network fee, nothing else")

        // Swap History: the swap with what it really brought, in a read of its own.
        let shared = store.activity
        let sharedStatus = store.status(.activity)
        await model.loadHistory(.day)
        XCTAssertEqual(model.historyStatus, .read)
        let row = try XCTUnwrap(model.history.first { $0.hash == swapped.hash }, "\(model.history)")
        XCTAssertEqual(row.text, "\(StellarFormat.amount(review.amountIn, code: "XLM", compact: true)) → \(StellarFormat.amount(usdcOut, code: "USDC", compact: true))")
        XCTAssertTrue(model.history.contains { $0.hash == toUSDC.hash } && model.history.contains { $0.hash == toXLM.hash }, "every swap of the day")
        XCTAssertEqual(store.activity, shared)
        XCTAssertEqual(store.status(.activity), sharedStatus)
    }

    /// Swap's other assets end to end, against a Lite server on testnet (TEST_RUNNER_LITE_API), each of
    /// TEST_RUNNER_LITE_SWAP_ASSETS (comma-separated: a classic asset outside the registry by its CODE:ISSUER, a graduated
    /// DyorHQ coin by its contract): bought with 10 XLM on Swap as the search picks it, named by its
    /// code, enabled in the same review when it is a classic asset, then all of it sold back for XLM with Max once the
    /// account lists it (a coin once DyorHQ's index has the swap: run the stack's indexer meanwhile); each swap through the
    /// venue on screen, settled and paid by the account, and Swap History lists both by the asset's code. It spends
    /// Friendbot's test XLM on an account it makes itself.
    func testOtherAssetsSwapBothWaysOnTestnet() async throws {
        let variables = ProcessInfo.processInfo.environment
        guard let base = variables["LITE_API"].flatMap(URL.init(string:)) else { throw XCTSkip("LITE_API not set") }
        let assets = (variables["LITE_SWAP_ASSETS"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !assets.isEmpty else { throw XCTSkip("LITE_SWAP_ASSETS not set") }
        let (session, store, address) = try await liveAccount(base: base)
        let horizon = try XCTUnwrap(store.config?.horizonUrl)
        // The account pays its own network fees (docs/DESIGN-stellar-native.md §2.4): Horizon names it.
        let payer = address
        let reads = session.publicReads
        let model = StellarSwapModel(defaults: try temporaryDefaults())
        model.attach(store) { try await reads.market($0).row }
        model.markets = reads.markets
        var evidence: [String] = []
        for asset in assets {
            // 10 XLM for it, picked as the search picks it.
            model.select("XLM", for: .pay)
            model.select(asset, for: .receive)
            model.amountText = "10"
            await model.learnSides()
            let code = model.tokenOut.code
            XCTAssertNotEqual(code, StellarAccountID(asset)?.short, "\(asset): named by its code, never its short id")
            XCTAssertNil(model.curveToken, "\(code) trades on Swap")
            XCTAssertEqual(model.needsEnable, asset.contains(":"), "\(code): a classic asset (CODE:ISSUER) is enabled in the same review")
            var account = try XCTUnwrap(store.account)
            let (bought, buy) = try await swapOnTestnet(model, store: store)
            XCTAssertEqual(bought.buy.code, code)
            try await expectFeePaidBy(payer, hash: buy.hash, horizon: horizon)
            account = try await settledAccount(store, after: account)

            // All of it back to XLM: Max is the whole balance.
            model.select(asset, for: .pay)
            model.select("XLM", for: .receive)
            let held = try await heldBalance(asset, model: model, store: store)
            XCTAssertGreaterThanOrEqual(held, bought.route.minimum, "\(code): what the swap brought, in the balance")
            model.applyMax()
            XCTAssertEqual(model.amountIn, held, "Max of \(code): the whole balance")
            let (_, sell) = try await swapOnTestnet(model, store: store)
            try await expectFeePaidBy(payer, hash: sell.hash, horizon: horizon)
            account = try await settledAccount(store, after: account)
            XCTAssertEqual(model.balance(asset), 0, "\(code): all of it sold")

            // Swap History: both, by the asset's code.
            await model.loadHistory(.day)
            let rows = model.history.filter { [buy.hash, sell.hash].contains($0.hash) }
            XCTAssertEqual(rows.count, 2, "\(model.history)")
            XCTAssertTrue(rows.allSatisfy { $0.text.contains(code) }, "\(rows.map(\.text))")
            evidence.append("\(code) buy \(buy.hash) sell \(sell.hash)")
        }
        print("WP55-EVIDENCE swap account \(address) \(evidence.joined(separator: "; "))")
    }

    /// The starter swap (docs/DESIGN-stellar-native.md §2.4), against a Lite server that rehearses mainnet's
    /// (TEST_RUNNER_LITE_API_SPONSORED, a local stack started with LITE_STARTER_SWAP=1). DyorHQ sets a fresh account up
    /// with no XLM of its own; a funder of the test's own (Friendbot made it) buys USDC on Swap and sends it 3. Swap sells
    /// the whole USDC balance for XLM: its review reads "Paid by DyorHQ" only because the phone proved it, and the sponsor
    /// pays that one swap on chain. The next swap is the account's own, from the XLM it now holds.
    func testAnAccountWithNoXLMSwapsOnceOnDyorHQThenPaysItsOwnFees() async throws {
        let variables = ProcessInfo.processInfo.environment
        guard let base = variables["LITE_API_SPONSORED"].flatMap(URL.init(string:)) else { throw XCTSkip("LITE_API_SPONSORED not set") }
        let (session, store, address) = try await liveAccount(base: base)
        let config = try XCTUnwrap(store.config)
        XCTAssertEqual(config.activation, "sponsored")
        XCTAssertEqual(store.account?.xlm?.spendable, "0", "DyorHQ set the account up: no XLM of its own")

        let (funderSession, funder, _) = try await liveAccount(base: base, friendbot: true)
        let bought = StellarSwapModel(defaults: try temporaryDefaults())
        bought.attach(funder)
        bought.markets = funderSession.publicReads.markets
        bought.amountText = "40"
        _ = try await swapOnTestnet(bought, store: funder)
        let send = try await funder.sendPlan(asset: "USDC", to: address, amount: 30_000_000, memo: nil)
        let sent = try await funder.run(send, reason: "Confirm Send")
        XCTAssertEqual(sent.last?.status, "success")
        await store.refreshAccount()
        XCTAssertEqual(store.account?.balance("USDC"), 30_000_000)

        // USDC for XLM, the whole balance, with no XLM to pay a fee from.
        let model = StellarSwapModel(defaults: try temporaryDefaults())
        model.attach(store)
        model.markets = session.publicReads.markets
        model.apply(StellarSwapRequest(sell: "USDC", buy: "XLM"))
        model.applyMax()
        XCTAssertEqual(model.amountIn, 30_000_000, "Max sells all of it")
        await model.quote(sleep: { wait in if wait != .milliseconds(400) { throw Stop() } })
        let review = try XCTUnwrap(model.review, "no review: \(model.currentError ?? "no quote")")
        let starter = try await model.plan(for: review)
        XCTAssertTrue(starter.sponsorVerified, "the phone proved DyorHQ pays it")
        XCTAssertEqual(StellarFormat.feeSummary(StellarFeeSummary(starter.fees)), StellarFormat.sponsoredFee, "Max network fee: Paid by DyorHQ")
        XCTAssertEqual(StellarFeeSummary(starter.fees).sponsorReason, .starterSwap)
        let firstRun = try await store.run(starter, reason: "Confirm Swap")
        let first = try XCTUnwrap(firstRun.last)
        XCTAssertEqual([first.status, first.feePayer], ["success", "sponsor"])
        try await expectFeePaidBy(config.sponsor, hash: first.hash, horizon: config.horizonUrl)

        // The next swap, 1 XLM for USDC: the account's own, now it has XLM.
        await store.refreshAccount()
        XCTAssertGreaterThan(Int64(store.account?.xlm?.spendable ?? "0") ?? 0, 10_000_000)
        model.select("XLM", for: .pay)
        model.select("USDC", for: .receive)
        model.amountText = "1"
        await model.quote(sleep: { wait in if wait != .milliseconds(400) { throw Stop() } })
        let next = try XCTUnwrap(model.review, "no review: \(model.currentError ?? "no quote")")
        let own = try await model.plan(for: next)
        XCTAssertFalse(own.sponsorVerified, "one starter swap per account")
        XCTAssertNotEqual(StellarFormat.feeSummary(StellarFeeSummary(own.fees)), StellarFormat.sponsoredFee)
        let secondRun = try await store.run(own, reason: "Confirm Swap")
        let second = try XCTUnwrap(secondRun.last)
        XCTAssertEqual([second.status, second.feePayer], ["success", "user"])
        try await expectFeePaidBy(address, hash: second.hash, horizon: config.horizonUrl)
    }

    /// A fresh account on the Lite server at `base`, set up as the app sets one up: a silent sign-in, the account (Friendbot
    /// on testnet, DyorHQ where activation is sponsored) and Enable USDC; then its figures and Top Tokens read. With
    /// `friendbot`, Friendbot makes the account first, as an imported wallet's is already there. Removed from this iPhone
    /// when the test ends.
    private func liveAccount(base: URL, friendbot: Bool = false) async throws -> (LiteSession, LiteStore, String) {
        let seed = (0..<32).map { _ in UInt8.random(in: 0...255) }
        let address = try StellarSigner(seed: seed).address
        let activated = LiteSession.activatedKey(address)
        let signedOut = LiteSession.signedOutKey(address)
        addTeardownBlock {
            StellarKeychain.erase(account: address)
            UserDefaults.standard.removeObject(forKey: activated)
            UserDefaults.standard.removeObject(forKey: signedOut)
        }
        if friendbot {
            let (_, response) = try await URLSession.shared.data(from: try XCTUnwrap(URL(string: "https://friendbot.stellar.org/?addr=\(address)")))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "Friendbot")
        }
        let keys = GatedSeedKeyProvider(address: address, methodLabel: "Email & Password", network: "testnet", seed: { seed }, ownerCheck: StellarOwnerCheck(canAuthenticate: { true }, authenticate: { _ in true }))
        let session = LiteSession(env: LiteEnvironment(apiURL: base, pinned: .testnet, buildNumber: 1_000_000), stellarAddress: address,
                                  keys: keys)
        await session.run()
        XCTAssertEqual(session.state, .waiting(.setUp))
        await session.setUp(invite: nil)
        XCTAssertEqual(session.state, .ready, "steps: \(session.steps)")
        let store = try XCTUnwrap(session.store)
        async let account: Void = store.refreshAccount()
        async let fees: Void = store.refreshFees()
        await session.publicReads.refreshMarkets()
        _ = await (account, fees)
        return (session, store, address)
    }

    /// What Review and Confirm do with what is on screen: one quote, the plan for the venue shown (the minimum the quotes
    /// footer showed is the one bound), and the run, settled.
    private func swapOnTestnet(_ model: StellarSwapModel, store: LiteStore) async throws -> (StellarSwapReview, TxStatus) {
        await model.quote(sleep: { wait in if wait != .milliseconds(400) { throw Stop() } })
        let position = store.account?.xlm.map { "balance \($0.balance), spendable \($0.spendable), min \($0.minBalance)" } ?? "no XLM position"
        let review = try XCTUnwrap(model.review, "no review: \(model.currentError ?? "no quote") \(model.actionTitle); amount \(model.amountIn), max \(model.maxIn.map(String.init) ?? "nil"), enable \(model.needsEnable), \(position)")
        let action = try await model.plan(for: review)
        XCTAssertEqual(Array(action.bindings.minimums.values), [review.route.minimum], "the minimum shown is the one bound")
        XCTAssertEqual(action.limits.values.first, review.amountIn, "the amount typed is the one spent")
        let intents = action.plan.steps.compactMap(\.intent)
        XCTAssertNil(StellarBoundRows.recipient(action.bindings, intents: intents), "no To row: it pays the account")
        // You pay and Minimum received name the sides as Swap showed them (a coin by its symbol, not its contract).
        for asset in action.limits.keys {
            XCTAssertEqual(StellarBoundRows.name(asset, store: store, named: review.named, intents: intents).code, review.sell.code, "You pay")
        }
        for asset in (intents.last?.receive ?? [:]).keys {
            XCTAssertEqual(StellarBoundRows.name(asset, store: store, named: review.named, intents: intents).code, review.buy.code, "Minimum received")
        }
        XCTAssertEqual(action.plan.steps.last.map { $0.label }, "Swap via \(review.route.venue == "sdex" ? "SDEX" : StellarSwapRoute.name(review.route.venue))",
                       "the venue on screen is the one built")
        let results = try await store.run(action, reason: "Confirm Swap")
        let settled = try XCTUnwrap(results.last)
        XCTAssertEqual(settled.status, "success")
        XCTAssertEqual(settled.feePayer, "user")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(settled.result?.amountOut.flatMap { Int64($0) }), review.route.minimum, "at least the minimum")
        return (review, settled)
    }

    /// The account as the server reads it once a settled swap shows in it: its XLM balance no longer `previous`'s. Horizon,
    /// which `/v1/account` reads, can be a ledger behind the transaction the run saw settle.
    private func settledAccount(_ store: LiteStore, after previous: AccountView) async throws -> AccountView {
        for _ in 0..<15 {
            await store.refreshAccount()
            if let account = store.account, account.balance("XLM") != previous.balance("XLM") { return account }
            try await Task.sleep(for: .seconds(1))
        }
        return try XCTUnwrap(store.account)
    }

    /// The account's balance of `asset` once `/v1/account` lists it: a classic asset's at once (its trustline), a DyorHQ
    /// coin once DyorHQ's index has the swap that brought it (`lite.token_balances`, which the indexer brings up to date
    /// every minute; a --no-loop stack only when its indexer is run by hand).
    private func heldBalance(_ asset: String, model: StellarSwapModel, store: LiteStore) async throws -> Int64 {
        for _ in 0..<40 {
            if let held = model.balance(asset), held > 0 { return held }
            try await Task.sleep(for: .seconds(3))
            await store.refreshAccount()
        }
        return try XCTUnwrap(model.balance(asset))
    }

    /// Horizon says `address` paid the transaction's fee.
    private func expectFeePaidBy(_ address: String, hash: String, horizon: String) async throws {
        let url = try XCTUnwrap(URL(string: "\(horizon)/transactions/\(hash)"))
        let (data, _) = try await URLSession.shared.data(from: url)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["fee_account"] as? String, address, "Horizon's fee_account")
    }

    // MARK: - The review

    /// The review's "To" row is for a plan that pays an address the user typed or confirmed. A swap's plan is held to the
    /// account itself (`.own`: the run refuses any other address), so its review lists no "To" with the user's own G….
    func testTheReviewShowsNoToRowForAPlanHeldToTheAccountItself() throws {
        let me = FakeSwapSource().address
        let friend = "GDQNY3PBOJOKYZSRMK2S7LHHGWZIUISD4QORETLMXEWXBI7KFZZMKTL3"
        let swap = try decode(Intent.self, """
            {"kind": "swap", "summary": "Swap 10 XLM for at least 1.8 USDC", "spend": {"\(xlmContract)": "100000000"},
             "receive": {"\(usdcContract)": "18000000"}, "to": "\(me)"}
            """)
        let send = try decode(Intent.self, """
            {"kind": "payment", "summary": "Send 5 USDC", "spend": {"\(usdcContract)": "50000000"}, "to": "\(friend)"}
            """)
        XCTAssertNil(StellarBoundRows.recipient(PlanBindings(minimums: [usdcContract: 18_000_000]), intents: [swap]), "a swap pays the account itself")
        XCTAssertEqual(StellarBoundRows.recipient(PlanBindings(destination: .confirmed(to: friend, memo: nil)), intents: [send]), friend,
                       "a send shows the address typed, whole")
        XCTAssertEqual(StellarBoundRows.recipient(PlanBindings(destination: .unchecked), intents: [send]), friend)
    }

    /// The review's "To" row draws only a G… or C… address whose checksum holds, whole: the only kind a Stellar transaction
    /// pays and the only kind a form confirms. Anything else a step's intent names (a 0x… hex address, a mistyped key) is
    /// never drawn as the address the plan pays, and the sheet keeps no other way to draw one.
    func testTheReviewsToRowShowsOnlyACheckedStellarAddress() throws {
        let friend = "GDQNY3PBOJOKYZSRMK2S7LHHGWZIUISD4QORETLMXEWXBI7KFZZMKTL3"
        let hex = "0x52908400098527886E0F7030069857D2E4169EE7"
        func send(to: String) throws -> Intent {
            try decode(Intent.self, """
                {"kind": "payment", "summary": "Send 5 USDC", "spend": {"\(usdcContract)": "50000000"}, "to": "\(to)"}
                """)
        }
        XCTAssertEqual(StellarBoundRows.recipientAddress(PlanBindings(destination: .confirmed(to: friend, memo: nil)), intents: [try send(to: friend)]),
                       StellarAccountID(friend), "the address typed, checked")
        XCTAssertEqual(StellarBoundRows.recipient(PlanBindings(destination: .unchecked), intents: [try send(to: hex)]), hex, "what the intent names")
        XCTAssertNil(StellarBoundRows.recipientAddress(PlanBindings(destination: .unchecked), intents: [try send(to: hex)]), "never drawn as an address")
        XCTAssertNil(StellarBoundRows.recipientAddress(PlanBindings(destination: .unchecked), intents: [try send(to: String(friend.dropLast()) + "4")]),
                     "a key whose checksum fails")

        var folder = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { folder.deleteLastPathComponent() }
        let sheet = try String(contentsOf: folder.appendingPathComponent("DyorHQ/Lite/Wallet/StellarConfirmationSheet.swift"), encoding: .utf8)
        XCTAssertTrue(sheet.contains("if let to = Self.recipientAddress(action.bindings, intents: intents) {"), "the To row reads the checked address")
        XCTAssertFalse(sheet.contains("Text(verbatim: to)"), "no fallback that draws any other string as the address")
        XCTAssertFalse(sheet.contains("a bridge's"), "nothing on Stellar pays a bridge's address")
    }

    /// The review's "Minimum received" is the least the phone enforces for the asset, from the user's form alone, whatever
    /// the steps' intents claim: the bound minimum the quotes footer showed, built or not, or for a plan bound as a starter
    /// the lesser starter figure a built starter step is held to. A step's own higher figure is never shown: the run
    /// doesn't hold every step to it.
    func testTheReviewShowsTheLeastMinimumThePhoneEnforces() throws {
        let me = FakeSwapSource().address
        let trust = try decode(Intent.self, """
            {"kind": "trust", "summary": "Enable EURC", "spend": {}, "trust": ["\(eurcClassic)"], "to": "\(me)"}
            """)
        let swap = try decode(Intent.self, """
            {"kind": "swap", "summary": "Swap 10 XLM for at least 89.1000005 EURC", "spend": {"\(xlmContract)": "100000000"},
             "receive": {"\(eurcContract)": "891000005"}, "to": "\(me)"}
            """)
        let eurc: [String: StellarBoundRows.Name] = [eurcContract: StellarBoundRows.Name(code: "EURC")]
        let bindings = PlanBindings(minimums: [eurcContract: 891_000_000])
        XCTAssertEqual(StellarBoundRows.minimums(bindings), [eurcContract: 891_000_000], "the bound minimum, built or not")
        XCTAssertEqual(StellarBoundRows.minimumRows(bindings, store: nil, named: eurc, intents: [trust], spent: [:]),
                       [StellarBoundRows.MinimumRow(asset: eurcContract, text: StellarFormat.amount(891_000_000, code: "EURC"))], "the swap isn't built yet")
        XCTAssertEqual(StellarBoundRows.minimumRows(bindings, store: nil, named: eurc, intents: [trust, swap], spent: [:]).map(\.text),
                       [StellarFormat.amount(891_000_000, code: "EURC")], "built, still the minimum enforced, never the step's higher figure")
        var starter = bindings
        starter.starterMinimums = [eurcContract: 1]
        XCTAssertEqual(StellarBoundRows.minimums(starter), [eurcContract: 1],
                       "bound as a starter: the starter's lesser figure, which a built starter step is held to")
        XCTAssertEqual(StellarBoundRows.minimums(.none), [:])
        XCTAssertEqual(StellarBoundRows.minimumRows(.none, store: nil, named: eurc, intents: [trust, swap], spent: [:]), [], "a form that binds no minimum shows none")
    }

    /// A launch's developer buy is bound for whatever the create brings (`PlanBindings.anyAsset`: the coin has no contract
    /// until it is launched). The run holds what the step receives to the figure, but nothing ties the asset a step's
    /// intent keys it by to the call, so the review's "Minimum" names the coin the form launches (Create's ticker), or
    /// shows the figure alone: never the asset an intent names, even a listed one, nor that asset's figure. It comes from
    /// the form, so it shows before any step is built as well as after.
    func testAMinimumForWhateverACreateBringsNamesTheFormsCoinNeverAnIntentsAsset() throws {
        let me = FakeSwapSource().address
        // A create whose intent keys its developer buy's minimum by USDC's contract, at a higher figure than the form's.
        let create = try decode(Intent.self, """
            {"kind": "launch_create", "summary": "Launch ECAT", "spend": {"\(xlmContract)": "1000000000"},
             "receive": {"\(usdcContract)": "5000000000"}, "to": "\(me)", "display": {"token": "\(usdcContract)", "symbol": "USDC"}}
            """)
        let any = PlanBindings(minimums: [PlanBindings.anyAsset: 4_000_000_000])
        XCTAssertEqual(StellarBoundRows.minimums(any), [PlanBindings.anyAsset: 4_000_000_000], "the form's figure, under no asset a step names")
        let launched = StellarCreateLaunchView.reviewNames(ticker: "ECAT")
        XCTAssertEqual(StellarBoundRows.minimumRows(any, store: nil, named: launched, intents: [], spent: [:]),
                       [StellarBoundRows.MinimumRow(asset: PlanBindings.anyAsset, text: StellarFormat.amount(4_000_000_000, code: "ECAT"))],
                       "shown whenever the form binds it, before any step is built")
        XCTAssertEqual(StellarBoundRows.minimumRows(any, store: nil, named: launched, intents: [create], spent: [:]),
                       [StellarBoundRows.MinimumRow(asset: PlanBindings.anyAsset, text: StellarFormat.amount(4_000_000_000, code: "ECAT"))],
                       "the coin Create launches, by its ticker")
        XCTAssertEqual(StellarBoundRows.minimumRows(any, store: nil, named: [:], intents: [create], spent: [:]).map(\.text),
                       [StellarFormat.units(4_000_000_000)], "no coin named: the figure alone")
        // Even where the screen names the asset the intent keys it by, the row never takes that name.
        let usdc: [String: StellarBoundRows.Name] = [usdcContract: StellarBoundRows.Name(code: "USDC")]
        let texts = StellarBoundRows.minimumRows(any, store: nil, named: usdc, intents: [create], spent: [:]).map(\.text)
        XCTAssertEqual(texts, [StellarFormat.units(4_000_000_000)])
        XCTAssertFalse(texts.contains { $0.contains("USDC") })

        // Create's review hands the sheet the coin it launches.
        var folder = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { folder.deleteLastPathComponent() }
        let screen = try String(contentsOf: folder.appendingPathComponent("DyorHQ/Lite/Launch/StellarCreateLaunchView.swift"), encoding: .utf8)
        XCTAssertTrue(screen.contains("named: Self.reviewNames(ticker: ticker)"), "the review names the developer buy's minimum by the ticker")
    }

    /// Monad's review rows in Monad's order (§8.6.1, SwapView.swift's SwapConfirmation): You pay, You receive, Minimum
    /// received, Venue, Route, Slippage. You pay and Minimum received are the plan's own rows (`receives` puts them).
    func testTheReviewListsMonadsRowsInMonadsOrder() throws {
        var folder = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { folder.deleteLastPathComponent() }
        let sheet = try String(contentsOf: folder.appendingPathComponent("DyorHQ/Lite/Wallet/StellarConfirmationSheet.swift"), encoding: .utf8)
        let order = ["parts: [.spends]", "DetailRow(\"You receive\", verbatim: receives)", "parts: [.minimums], minimumReceived: true", "details",
                     "parts: [.destination]"]
        let start = try XCTUnwrap(sheet.range(of: "if let receives {"))
        var at = start.upperBound
        for part in order {
            let found = try XCTUnwrap(sheet.range(of: part, range: at..<sheet.endIndex), part)
            at = found.upperBound
        }
        XCTAssertTrue(sheet.contains("minimumReceived ? Text(\"Minimum received\") : Text(\"Minimum\")"), "Monad's label for the bound minimum")
        let view = try XCTUnwrap(try swapSources().first { $0.name == "StellarSwapView.swift" }?.text)
        let receives = try XCTUnwrap(view.range(of: "receives: shown.route.map { StellarFormat.amount($0.amountOut, code: review.buy.code, decimals: review.buy.decimals) } ?? \"—\","))
        let confirmation = try XCTUnwrap(view.range(of: "holdToConfirm: holds ? StellarSwapWords.holdQuestion(impactBps) : nil) {", range: receives.upperBound..<view.endIndex))
        let rest = view[confirmation.upperBound...]
        let venue = try XCTUnwrap(rest.range(of: "DetailRow(\"Venue\""))
        let route = try XCTUnwrap(rest.range(of: "DetailRow(\"Route\""))
        let slippage = try XCTUnwrap(rest.range(of: "DetailRow(\"Slippage\", NumberStyle.basisPoints(review.slippageBps))"))
        XCTAssertTrue(venue.lowerBound < route.lowerBound && route.lowerBound < slippage.lowerBound)
        XCTAssertFalse(rest.prefix(upTo: slippage.upperBound).contains("You receive"), "You receive is the sheet's, after You pay")
    }

    /// Monad's review names both sides by symbol in You pay, You receive and Minimum received. You pay and Minimum
    /// received are the plan's rows, keyed by contract: for a side the registry doesn't list (a graduated DyorHQ coin, a
    /// pasted classic asset) they read the short contract ("CBGQ…3X2V") while You receive said "ECAT". They read what Swap
    /// showed, by the id and the contract the phone derives from it, never a plan's display strings.
    func testTheReviewNamesBothSidesAsSwapShowedThem() async throws {
        let source = FakeSwapSource()
        source.config = try config()
        source.quotes = [try quote([("soroswap", 4_000_000_000, 3_960_000_000)], paths: ["soroswap": [xlmContract, coin]], buy: coin)]
        let model = try model(source)
        model.markets += [try row(coin, code: "ECAT", contract: coin, classic: nil, phase: "graduated")]
        model.select(coin, for: .receive)
        model.amountText = "10"
        await quoteOnce(model)
        let review = try XCTUnwrap(model.review)
        // The plan's step, as /v1/swap/build names it (backend swap.ts swapIntent): spends and receives by contract, and a
        // display with the server's codes, which the rows never read.
        let buy = try decode(Intent.self, """
            {"kind": "swap", "summary": "Swap 10 XLM for at least 396 ECAT", "spend": {"\(xlmContract)": "100000000"},
             "receive": {"\(coin)": "3960000000"}, "to": "\(source.address)",
             "display": {"venue": "soroswap", "sell": "XLM", "buy": "SERVER", "amountIn": "100000000", "minOut": "3960000000"}}
            """)
        XCTAssertEqual(StellarBoundRows.name(coin, store: nil, named: [:], intents: [buy]).code, "CBGQ…3X2V", "what the review showed before")
        XCTAssertEqual(StellarBoundRows.name(coin, store: nil, named: review.named, intents: [buy]), StellarBoundRows.Name(code: "ECAT", decimals: 7),
                       "Minimum received names the coin as You receive does")
        XCTAssertEqual(StellarBoundRows.name("XLM", store: nil, named: review.named, intents: [buy]).code, "XLM")

        // Sold back: You pay names the coin by the contract the plan's limit is keyed by, its id (`LiteStore.limit`).
        let sale = StellarSwapReview(quote: review.quote, route: review.route, sell: review.buy, buy: review.sell, amountIn: 4_000_000_000,
                                     slippageBps: review.slippageBps)
        XCTAssertEqual(StellarBoundRows.name(coin, store: nil, named: sale.named, intents: []).code, "ECAT", "You pay names the coin")

        // A classic asset the registry doesn't list, by its CODE:ISSUER: the plan keys what it brings by the asset's Stellar
        // Asset Contract, which the phone derives as the store binds it.
        let pasted = StellarSwapReview(quote: review.quote, route: review.route, sell: review.sell, buy: model.token(eurcClassic), amountIn: review.amountIn,
                                       slippageBps: review.slippageBps)
        XCTAssertEqual(LiteStore.assetContract(eurcClassic, network: .testnet), eurcContract)
        XCTAssertEqual(StellarBoundRows.name(eurcContract, store: nil, named: pasted.named, intents: []).code, "EURC")
        XCTAssertEqual(StellarBoundRows.name(eurcClassic, store: nil, named: pasted.named, intents: []).code, "EURC")
        XCTAssertEqual(StellarBoundRows.name("CAAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQCAIBAEAQC526", store: nil, named: pasted.named, intents: []).code,
                       "CAAQ…C526", "an asset neither side is: its short id")
    }

    // MARK: - Source rules

    /// Swap's sources (ios/DyorHQ/Lite/Trade), read from this checkout.
    private func swapSources() throws -> [(name: String, text: String)] {
        var folder = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { folder.deleteLastPathComponent() } // StellarSwapTests.swift → Tests → Internal → ios
        folder.appendPathComponent("DyorHQ/Lite/Trade")
        let names = ["StellarSwapView.swift", "StellarSwapModel.swift", "StellarSwapHistory.swift"]
        return try names.map { ($0, try String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8)) }
    }

    func testSwapIsNoLongerASeamAndUsesTheAppsOwnScreens() throws {
        let sources = try swapSources()
        for (name, text) in sources {
            XCTAssertFalse(text.contains("SEAM("), name)
            for gone in ["LiteLegacyScreens", "LiteChrome", "LiteStyle", "liteStyle", "ActivityLog", "Activity.record", "env.history", "UIPasteboard"] {
                XCTAssertFalse(text.contains(gone), "\(name): \(gone)")
            }
        }
        let view = try XCTUnwrap(sources.first { $0.name == "StellarSwapView.swift" }?.text)
        for part in ["StellarConfirmationSheet(title: \"Review Swap\", confirmTitle: \"Swap\"", "SlippageSheet(slippageBps:", "StellarSearchSheet(purpose:",
                     "AmountField(title:", ".navigationTitle(TradeMode.swap.label)"] {
            XCTAssertTrue(view.contains(part), part)
        }
        let model = try XCTUnwrap(sources.first { $0.name == "StellarSwapModel.swift" }?.text)
        XCTAssertTrue(model.contains("source.swapPlan(review.quote, venue: review.route.venue, selling: review.sell.spend, buying: review.buy.spend,"),
                      "the review builds the venue it shows, for the two sides it shows")
        // Prices follow the market while Swap is on screen, as Home polls (§8.2.7).
        XCTAssertEqual(StellarSwapView.pricesInterval, .seconds(30))
        XCTAssertTrue(view.contains("""
                                do { try await Task.sleep(for: Self.pricesInterval) } catch { return }
                                await reads.refreshMarkets()
                                await model.refreshFound()
            """), "Top Tokens and the sides it doesn't list, every 30 s")
    }

    /// No Stellar screen opens the legacy swap sheet: Swap mode is this port, and every Swap entry (Home's search and
    /// add-funds card, a token page, a graduated coin, Portfolio, the side menu's Spot) opens it through
    /// `Router.openStellarSwap`. Only the token page's seam still hosts the old sheet, until its own port (WP-30) opens
    /// Swap mode instead.
    func testNoStellarScreenOpensTheLegacySwapSheet() throws {
        var lite = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { lite.deleteLastPathComponent() } // StellarSwapTests.swift → Tests → Internal → ios
        lite.appendPathComponent("DyorHQ/Lite")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: lite, includingPropertiesForKeys: nil))
        var read = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            read += 1
            guard text.contains("LiteLegacyScreens.swap(") else { continue }
            XCTAssertTrue(text.contains("SEAM(WP-30)"), "\(file.lastPathComponent) opens the legacy swap sheet")
        }
        XCTAssertGreaterThan(read, 50, "every Stellar screen was read")
    }

    func testCoinValueRules() throws {
        let coinValue = try NSRegularExpression(pattern: #"priceNumber|LaunchpadMath\.marketCap\(|\b(launch|\$0|\$1)\.(price|marketCap)\b"#)
        for (name, text) in try swapSources() {
            XCTAssertNil(coinValue.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), name)
        }
    }
}
