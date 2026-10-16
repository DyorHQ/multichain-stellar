// The Stellar token page and search (docs/DESIGN-stellar-parity.md §8.3, §8.4): where a price comes from, a launch coin
// opening its launch page, the look-alike and Unverified warnings, XLM's locked and available parts, Swap's pair and the
// Earn tab it lands on, StellarExpert's pages, the search's lists (held first, unverified only when searched, a pasted
// contract as unverified, a coin on its curve never offered to Swap), and the source rules both files keep.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import XCTest

@MainActor
final class StellarTokenTests: XCTestCase {
    private let stellar = "GCLJGH5ZEKQ4G5FLKD6Z5667CUAWQZCNZRMDZLSZKARC6GMOTN46BNYH"
    private let issuer = "GCFIRY65OQE7DFP5KLNS2PF2LVZMUZYJX4OZIEQ36N2IQANUB5XVYOJR"
    private let circle = "GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5"
    private let xlmContract = "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"
    private let usdcContract = "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA"
    private let coin = "CBGQQP6JNUGWZAJVCWUAEEKIY7IR3PUBSKCYIZLE3DHVLLKRPYI33X2V"
    private let graduated = "CAKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBIFAUCQKBJRD5"
    /// A token's contract nothing read knows of.
    private let pasted = StrKey.encode(.contract, [UInt8](repeating: 9, count: 32))
    private let eurcContract = StrKey.encode(.contract, [UInt8](repeating: 5, count: 32))
    private let blendContract = StrKey.encode(.contract, [UInt8](repeating: 6, count: 32))

    private typealias Page = StellarTokenDetailView

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    private func text(_ value: String?) -> String { value.map { "\"\($0)\"" } ?? "null" }

    /// A `/v1/markets` row: a registry asset priced by its reference market, or a launch on its curve or in its pool.
    private func market(_ id: String, kind: String = "registry", code: String, classic: String? = nil, badges: [String] = [],
                        verified: Bool = true, source: String = "reference", market: String? = "Kraken XLM/USD", quote: String? = nil,
                        phase: String? = nil, price: Double? = 0.19, change: Double? = -0.0123) throws -> StellarMarketRow {
        let launch = phase.map { #"{"phase": "\#($0)", "progress": 0.42, "pair": null}"# } ?? "null"
        return try decode(StellarMarketRow.self, """
            {"id": "\(id)", "kind": "\(kind)", "contract": "\(kind == "launch" ? id : xlmContract)", "classic": \(text(classic)), "code": "\(code)",
             "name": "\(code) name", "decimals": 7, "logo": null, "image": null, "verified": \(verified),
             "badges": [\(badges.map { "\"\($0)\"" }.joined(separator: ", "))], "note": null, "priceUsd": \(price.map { "\($0)" } ?? "null"),
             "change24h": \(change.map { "\($0)" } ?? "null"), "isNew": false, "volume24hUsd": null, "marketCapUsd": null,
             "priceSource": {"kind": "\(source)", "market": \(text(market)), "quote": \(text(quote)), "quotePrice": null, "at": null},
             "stale": false, "launch": \(launch)}
            """)
    }

    private func xlmPosition(balance: String = "1000000000", minBalance: String = "15000000", selling: String = "5000000",
                             spendable: String = "979000000") -> String {
        """
        {"balance": "\(balance)", "minBalance": "\(minBalance)", "sellingLiabilities": "\(selling)", "spendable": "\(spendable)",
         "baseReserve": "5000000", "reserves": {"base": 2, "subentries": 1, "sponsoring": 0, "sponsored": 0}}
        """
    }

    /// `/v1/holdings`: 100 XLM, 25 USDC, none of Blend's test USDC, an unverified classic asset, a coin on its curve and a
    /// graduated one.
    private func holdings() throws -> StellarHoldings {
        try decode(StellarHoldings.self, """
            {"address": "\(stellar)", "exists": true, "asOf": "2026-10-16T09:41:00.000Z",
             "pricing": {"kind": "reference", "source": "Kraken", "network": "mainnet", "note": null}, "xlm": \(xlmPosition()),
             "spot": [
               {"id": "XLM", "kind": "registry", "contract": "\(xlmContract)", "classic": "native", "code": "XLM", "name": "Stellar Lumens",
                "decimals": 7, "balance": "1000000000", "enabled": true, "verified": true, "badges": [], "note": null, "logo": "XLM",
                "priceUsd": 0.19, "valueUsd": 19, "change24h": -0.0123},
               {"id": "USDC", "kind": "registry", "contract": "\(usdcContract)", "classic": "USDC:\(circle)", "code": "USDC", "name": "USD Coin",
                "decimals": 7, "balance": "250000000", "enabled": true, "verified": true, "badges": [], "note": null, "logo": "USDC",
                "priceUsd": 1, "valueUsd": 25, "change24h": 0.0001},
               {"id": "FOO:\(issuer)", "kind": "classic", "contract": "\(pasted)", "classic": "FOO:\(issuer)", "code": "FOO", "name": null,
                "decimals": 7, "balance": "70000000", "enabled": true, "verified": false, "badges": ["unverified"], "note": null, "logo": null,
                "priceUsd": null, "valueUsd": null, "change24h": null}],
             "earn": [],
             "launch": [
               {"token": "\(coin)", "symbol": "ECAT", "name": "E2E Cat", "image": null, "balance": "12000000000000", "priceUsd": 0.00000003,
                "valueUsd": 0.37, "change24h": 0.12, "phase": "curve", "progress": 0.42, "costBasisUsd": null, "pnlUsd": null, "stale": false},
               {"token": "\(graduated)", "symbol": "GRAD", "name": "Graduate", "image": null, "balance": "5000000000", "priceUsd": 0.001,
                "valueUsd": 0.5, "change24h": 0.01, "phase": "graduated", "progress": 1, "costBasisUsd": null, "pnlUsd": null, "stale": false}],
             "moments": {"count": 0, "editions": []},
             "totals": {"spot": 44, "earn": 0, "launch": 0.87, "moments": 0, "total": 44.87, "complete": true},
             "change24h": {"usd": 0.1, "pct": 0.002, "complete": true}, "parts": {"spot": "ok", "earn": "ok", "launch": "ok", "moments": "ok"},
             "view": "public"}
            """)
    }

    private func account() throws -> AccountView {
        try decode(AccountView.self, """
            {"address": "\(stellar)", "exists": true, "network": "testnet", "activation": "friendbot", "sponsor": "\(stellar)",
             "balances": [
               {"asset": "XLM", "code": "XLM", "name": "Stellar Lumens", "contract": "\(xlmContract)", "classic": "native", "decimals": 7,
                "balance": "1000000000", "enabled": true, "note": null, "kind": "native", "verified": true, "logo": "XLM"},
               {"asset": "USDC", "code": "USDC", "name": "USD Coin", "contract": "\(usdcContract)", "classic": "USDC:\(circle)",
                "decimals": 7, "balance": "250000000", "enabled": true, "note": null, "kind": "classic", "verified": true, "logo": "USDC"}],
             "xlm": \(xlmPosition())}
            """)
    }

    private func registryAssets() throws -> [AssetInfo] {
        try decode([AssetInfo].self, """
            [{"id": "XLM", "code": "XLM", "name": "Stellar Lumens", "decimals": 7, "contract": "\(xlmContract)", "classic": "native",
              "note": null, "priceRef": "XLM", "logo": "XLM", "listed": true},
             {"id": "USDC", "code": "USDC", "name": "USD Coin", "decimals": 7, "contract": "\(usdcContract)", "classic": "USDC:\(circle)",
              "note": null, "priceRef": "USDC", "logo": "USDC", "listed": true},
             {"id": "EURC", "code": "EURC", "name": "Euro Coin", "decimals": 7, "contract": "\(eurcContract)", "classic": "EURC:\(issuer)",
              "note": null, "priceRef": null, "logo": null, "listed": true},
             {"id": "BUSDC", "code": "USDC", "name": "Blend test USDC", "decimals": 7, "contract": "\(blendContract)", "classic": "USDC:\(stellar)",
              "note": null, "priceRef": "USDC", "logo": null, "listed": false}]
            """)
    }

    private func result(_ id: String, kind: String, code: String, contract: String, classic: String? = nil, verified: Bool) throws -> StellarAssetResult {
        try decode(StellarAssetResult.self, """
            {"id": "\(id)", "kind": "\(kind)", "code": "\(code)", "name": "\(code) name", "contract": "\(contract)", "classic": \(text(classic)),
             "verified": \(verified), "held": false}
            """)
    }

    // MARK: - The token page

    func testTheSourceLineSaysWhereEachPriceComesFrom() throws {
        let xlm = try market("XLM", code: "XLM", classic: "native")
        XCTAssertEqual(Page.sourceLine(xlm, isTestnet: true), "Mainnet market price (Kraken XLM/USD). Testnet XLM has no value.")
        XCTAssertEqual(Page.sourceLine(xlm, isTestnet: false), "Market price (Kraken XLM/USD).")
        let usdc = try market("USDC", code: "USDC", classic: "USDC:\(circle)", market: "Kraken USDC/USD")
        XCTAssertEqual(Page.sourceLine(usdc, isTestnet: true), "Mainnet market price (Kraken USDC/USD). Testnet USDC has no value.")
        let curve = try market(coin, kind: "launch", code: "ECAT", badges: ["launch"], source: "curve", market: nil, quote: "XLM", phase: "curve")
        XCTAssertEqual(Page.sourceLine(curve, isTestnet: true), "Price on its DyorHQ curve, in XLM.")
        let pool = try market(graduated, kind: "launch", code: "GRAD", badges: ["launch"], source: "pool", market: nil, quote: "USDC", phase: "graduated")
        XCTAssertEqual(Page.sourceLine(pool, isTestnet: true), "Price on Soroswap, in USDC.")
        XCTAssertNil(Page.sourceLine(try market("XLM", code: "XLM", market: nil), isTestnet: true), "a row that doesn't say: no line")
    }

    func testEveryLaunchCoinOpensItsLaunchPageButALookAlike() throws {
        let curve = try market(coin, kind: "launch", code: "ECAT", badges: ["launch"], source: "curve", market: nil, quote: "XLM", phase: "curve")
        let pool = try market(graduated, kind: "launch", code: "GRAD", badges: ["launch"], source: "pool", market: nil, quote: "XLM", phase: "graduated")
        let fake = try market(pasted, kind: "launch", code: "USDC", badges: ["launch", "lookAlike"], verified: false, source: "curve",
                              market: nil, quote: "XLM", phase: "curve")
        XCTAssertTrue(Page.opensLaunchPage(curve), "a coin on its curve: its launch page")
        XCTAssertTrue(Page.opensLaunchPage(pool), "a graduated coin too: the page the Launch board opens")
        XCTAssertFalse(Page.opensLaunchPage(fake), "a look-alike keeps its warning on the token page")
        XCTAssertFalse(Page.opensLaunchPage(try market("XLM", code: "XLM")))

        let markets = [try market("XLM", code: "XLM"), curve]
        XCTAssertEqual(Page.knownLaunch(coin, markets: markets, holdings: nil, launches: []), true, "Top Tokens' row says")
        XCTAssertEqual(Page.knownLaunch("XLM", markets: markets, holdings: nil, launches: []), false)
        XCTAssertEqual(Page.knownLaunch("USDC", markets: [], holdings: nil, launches: []), false, "a registry id is never a launch")
        XCTAssertEqual(Page.knownLaunch(graduated, markets: [], holdings: try holdings(), launches: []), true, "My Holdings' coin")
        XCTAssertEqual(Page.knownLaunch(pasted, markets: [], holdings: try holdings(), launches: []), false, "a held token's contract")
        XCTAssertEqual(Page.knownLaunch(pasted, markets: [fake], holdings: nil, launches: []), false, "a look-alike")
        XCTAssertNil(Page.knownLaunch(coin, markets: [], holdings: nil, launches: []), "nothing read: the page reads its market first")
        XCTAssertTrue(Page.isOnCurve(curve))
        XCTAssertFalse(Page.isOnCurve(pool))
        XCTAssertTrue(Page.isOnCurve(try market(coin, kind: "launch", code: "ECAT", badges: ["launch"], source: "curve", phase: "completed")),
                      "graduating: still traded on its launch page")
    }

    func testTheWarningIsALookAlikesOrUnverifiedAndNoneForTheRegistry() throws {
        func warning(_ row: StellarMarketRow?, found: StellarAssetResult? = nil, holding: StellarHoldings.SpotHolding? = nil,
                     unlisted: Bool = false, classic: Bool = false) -> Page.Warning? {
            Page.warning(row: row, found: found, holding: holding, unlisted: unlisted, classic: classic)
        }
        XCTAssertNil(warning(try market("XLM", code: "XLM")))
        XCTAssertNil(warning(try market("BUSDC", code: "USDC", badges: ["testAsset"])), "Blend's test USDC is listed by DyorHQ")
        let fake = try market(pasted, kind: "launch", code: "USDC", badges: ["launch", "lookAlike"], verified: false, source: "curve", phase: "curve")
        XCTAssertEqual(warning(fake), .imitation("USDC"))
        let held = try XCTUnwrap(try holdings().spot.first { $0.code == "FOO" })
        XCTAssertEqual(warning(nil, holding: held, unlisted: true, classic: true), .unverified(classic: true), "a classic trustline outside the registry")
        let token = try result(pasted, kind: "contract", code: "TKN", contract: pasted, verified: false)
        XCTAssertEqual(warning(nil, found: token, unlisted: true), .unverified(classic: false), "a pasted contract shows as unverified")
        XCTAssertEqual(warning(nil, unlisted: true), .unverified(classic: false), "no market and nothing found: unverified")
        let lookAlike = try result(pasted, kind: "launch", code: "XLM", contract: pasted, verified: false)
        XCTAssertEqual(warning(nil, found: lookAlike, unlisted: true), .imitation("XLM"), "the search marks a look-alike launch unverified")
    }

    func testXLMSaysWhatTheMinimumBalanceKeepsAndWhatIsAvailable() throws {
        let position = try decode(StellarXLMPosition.self, xlmPosition())
        let split = try XCTUnwrap(Page.xlmSplit(position))
        XCTAssertEqual(split.locked, 20_000_000, "the minimum balance and what open offers hold")
        XCTAssertEqual(split.available, 979_000_000, "the spendable figure, as the server works it out")
        XCTAssertNil(Page.xlmSplit(try decode(StellarXLMPosition.self, xlmPosition(minBalance: "1.5"))), "never a guess from a figure that isn't whole")

        let account = try account()
        let holdings = try holdings()
        XCTAssertEqual(Page.balance(of: "XLM", contract: xlmContract, isXLM: true, account: account, holdings: nil)?.units, 1_000_000_000)
        XCTAssertEqual(Page.balance(of: "USDC", contract: usdcContract, isXLM: false, account: account, holdings: nil)?.units, 250_000_000)
        XCTAssertEqual(Page.balance(of: "XLM", contract: xlmContract, isXLM: true, account: nil, holdings: holdings)?.units, 1_000_000_000,
                       "the public view's holdings when the account isn't read")
        XCTAssertEqual(Page.balance(of: "FOO:\(issuer)", contract: pasted, isXLM: false, account: account, holdings: holdings)?.units, 70_000_000)
        XCTAssertEqual(Page.balance(of: "USDC", contract: nil, isXLM: false, account: nil, holdings: holdings)?.units, 250_000_000, "by id alone")
        XCTAssertNil(Page.balance(of: "EURC", contract: eurcContract, isXLM: false, account: account, holdings: nil))
    }

    func testSwapLandsOnTheEarnTabsSwapSideWithThePairSet() {
        XCTAssertTrue(Page.swapPair("XLM") == ("USDC", "XLM"))
        XCTAssertTrue(Page.swapPair("USDC") == ("XLM", "USDC"))
        XCTAssertTrue(Page.swapPair("FOO:\(issuer)") == ("USDC", "FOO:\(issuer)"))

        let router = Router()
        router.stellarTab = .home
        router.stellarTradeMode = .earn
        let pair = Page.swapPair("XLM")
        router.openStellarSwap(sell: pair.sell, buy: pair.buy)
        XCTAssertEqual(router.stellarTab, .earn)
        XCTAssertEqual(router.stellarTradeMode, .swap)
        XCTAssertEqual(router.pendingStellar, .swap(StellarSwapRequest(sell: "USDC", buy: "XLM")))
    }

    func testViewOnStellarExpertOpensTheAssetsOwnPage() {
        XCTAssertEqual(Page.explorerURL(classic: "native", contract: xlmContract, id: "XLM", network: .testnet)?.absoluteString,
                       "https://stellar.expert/explorer/testnet/asset/XLM")
        XCTAssertEqual(Page.explorerURL(classic: "USDC:\(circle)", contract: usdcContract, id: "USDC", network: .testnet)?.absoluteString,
                       "https://stellar.expert/explorer/testnet/asset/USDC-\(circle)")
        XCTAssertEqual(Page.explorerURL(classic: nil, contract: pasted, id: pasted, network: .testnet)?.absoluteString,
                       "https://stellar.expert/explorer/testnet/contract/\(pasted)")
        XCTAssertEqual(Page.explorerURL(classic: "USDC:\(circle)", contract: usdcContract, id: "USDC", network: .mainnet)?.absoluteString,
                       "https://stellar.expert/explorer/public/asset/USDC-\(circle)")
        XCTAssertNil(Page.explorerURL(classic: nil, contract: nil, id: "nonsense", network: .testnet))
    }

    func testTheChartKeepsOrderAndDropsWhatIsntAPrice() throws {
        let history = try decode(StellarPriceHistory.self, """
            {"id": "XLM", "range": "day", "intervalS": 900, "source": "Kraken", "complete": true, "points": [
              {"t": "2026-10-15T10:00:00Z", "usd": 0.19}, {"t": "2026-10-15T10:15:00.000Z", "usd": 0.191},
              {"t": "not a time", "usd": 0.2}, {"t": "2026-10-15T10:30:00Z", "usd": 0}]}
            """)
        let points = Page.chartPoints(history.points)
        XCTAssertEqual(points.map(\.usd), [0.19, 0.191])
        XCTAssertEqual(Set(points.map(\.block)).count, points.count, "every point its own id")
        XCTAssertLessThan(points[0].time, points[1].time)
    }

    func testClassicIdsAreCodeAndACheckedIssuer() {
        XCTAssertTrue(Page.isClassicID("USDC:\(circle)"))
        XCTAssertEqual(Page.classicCode("USDC:\(circle)"), "USDC")
        XCTAssertFalse(Page.isClassicID("native"))
        XCTAssertFalse(Page.isClassicID("TOOLONGCODE13:\(circle)"))
        XCTAssertFalse(Page.isClassicID("USDC:GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA6"), "a checksum that fails")
        XCTAssertNil(Page.classicCode("native"))
    }

    // MARK: - The search

    func testTheMainListIsTheRegistryAndHeldCoinsHeldFirst() throws {
        let holdings = try holdings()
        let registry = StellarSearchList.registry(try registryAssets(), holdings: holdings, account: nil)
        XCTAssertEqual(registry.map(\.id), ["XLM", "USDC", "EURC"], "Blend's test USDC only while held")
        let others = StellarSearchList.heldOthers(holdings, registry: Set(registry.map(\.id)))
        let main = StellarSearchList.main(registry: registry + others, launches: StellarSearchList.heldLaunches(holdings), query: "")
        XCTAssertEqual(main.map(\.id), ["XLM", "USDC", coin, graduated, "EURC"], "held first, each group in its order; never the unverified FOO")
        XCTAssertEqual(main.first { $0.id == coin }?.badge, .launch)
        XCTAssertEqual(StellarSearchList.main(registry: registry, launches: [], query: "usd").map(\.id), ["USDC"], "code or name, any case")
        XCTAssertEqual(StellarSearchList.main(registry: registry, launches: [], query: usdcContract).map(\.id), ["USDC"], "a pasted contract")
        XCTAssertEqual(StellarSearchList.main(registry: registry, launches: [], query: "Lumens").map(\.id), ["XLM"])

        // From Top Tokens' rows, before the configuration is read.
        let rows = [try market("XLM", code: "XLM", classic: "native"), try market(coin, kind: "launch", code: "ECAT", badges: ["launch"], phase: "curve")]
        XCTAssertEqual(StellarSearchList.registry(rows, holdings: holdings, account: nil).map(\.id), ["XLM"])
    }

    func testUnverifiedAssetsShowOnlyWhenASearchMatchesThem() throws {
        let holdings = try holdings()
        let others = StellarSearchList.heldOthers(holdings, registry: ["XLM", "USDC"])
        XCTAssertEqual(StellarSearchList.unverified(others, query: "", excluding: nil), [], "never without a search")
        XCTAssertEqual(StellarSearchList.unverified(others, query: "fo", excluding: nil).map(\.id), ["FOO:\(issuer)"])
        XCTAssertEqual(StellarSearchList.unverified(others, query: "fo", excluding: "FOO:\(issuer)"), [], "a pasted address shows it already")
        XCTAssertEqual(StellarSearchList.unverified(others, query: "fo", excluding: nil).first?.badge, .unverified)
        XCTAssertEqual(others.first?.detail, StellarAccountID(issuer)?.short, "no name: its issuer")
    }

    func testAPastedContractShowsByAddressAsUnverified() throws {
        let token = try result(pasted, kind: "contract", code: "TKN", contract: pasted, verified: false)
        let entry = try XCTUnwrap(StellarSearchList.byAddress(pasted, results: [token], shown: []))
        XCTAssertEqual(entry.id, pasted)
        XCTAssertEqual(entry.kind, .contract)
        XCTAssertEqual(entry.badge, .unverified)
        XCTAssertNotNil(StellarSearchList.byAddress(" \(pasted.lowercased()) ", results: [token], shown: []), "trimmed, any case")
        XCTAssertNil(StellarSearchList.byAddress(pasted, results: [token], shown: [pasted]), "a list shows it already")
        XCTAssertNil(StellarSearchList.byAddress("TKN", results: [token], shown: []), "only an address")
        let classic = try result("FOO:\(issuer)", kind: "classic", code: "FOO", contract: pasted, classic: "FOO:\(issuer)", verified: false)
        XCTAssertEqual(StellarSearchList.byAddress("FOO:\(issuer)", results: [classic], shown: [])?.kind, .classic)
        XCTAssertTrue(StellarSearchList.isAddress(pasted))
        XCTAssertTrue(StellarSearchList.isAddress("FOO:\(issuer)"))
        XCTAssertFalse(StellarSearchList.isAddress("FOO"))
    }

    func testTheServersLaunchesShowWhileSearchingWithTheirLabels() throws {
        let cat = try result(coin, kind: "launch", code: "ECAT", contract: coin, verified: true)
        let fake = try result(pasted, kind: "launch", code: "USDC", contract: pasted, verified: false)
        let registry = try result("XLM", kind: "registry", code: "XLM", contract: xlmContract, classic: "native", verified: true)
        let launches = StellarSearchList.launches([cat, fake, registry], query: "c", shown: [])
        XCTAssertEqual(launches.map(\.id), [coin, pasted], "launches only")
        XCTAssertEqual(launches.map(\.badge), [.launch, .imitation("USDC")], "a look-alike says it isn't the real one")
        XCTAssertEqual(StellarSearchList.launches([cat], query: "ecat", shown: [coin]), [], "held: in the main list already")
        XCTAssertEqual(StellarSearchList.badges(of: registry), [])
    }

    func testACoinOnItsCurveIsNeverOfferedToSwap() throws {
        let launches = StellarSearchList.heldLaunches(try holdings())
        XCTAssertEqual(launches.first { $0.id == coin }?.onCurve, true, "it trades on its Launch page")
        XCTAssertEqual(launches.first { $0.id == graduated }?.onCurve, false, "a graduated coin swaps")
        let source = try Self.source("StellarSearchSheet.swift")
        XCTAssertTrue(source.contains("purpose == .browse || !entry.onCurve"), "browsing opens its page; Swap's sides skip it")
    }

    // MARK: - Source rules

    /// The two files, read from this checkout.
    private static func source(_ name: String) throws -> String {
        var folder = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { folder.deleteLastPathComponent() } // StellarTokenTests.swift → Tests → Internal → ios
        return try String(contentsOf: folder.appendingPathComponent("DyorHQ/Lite/Home/\(name)"), encoding: .utf8)
    }

    func testThePagesAreMonadsCopiesWithNoSeamNoLegacyScreenAndNoSymbolLogo() throws {
        for name in ["StellarTokenDetailView.swift", "StellarSearchSheet.swift"] {
            let text = try Self.source(name)
            XCTAssertTrue(text.hasPrefix("// Stellar copy of ios/DyorHQ/"), "\(name): a copy names its source")
            for gone in ["SEAM(", "LiteLegacyScreens", "MarketLogo(", "AsyncImage", "UIPasteboard", "Lite look", "DyorLite.", "liteStyle"] {
                XCTAssertFalse(text.contains(gone), "\(name): \(gone)")
            }
            XCTAssertFalse(text.contains("TokenLogo(symbol:"), "\(name): DyorKit's lint reads a symbol-keyed logo call")
            XCTAssertTrue(text.contains("StellarTokenLogo.init(symbol:"), "\(name): logos by the asset's issuer or art")
            for line in text.components(separatedBy: "\n") where line.contains(".navigationTitle(") {
                XCTAssertTrue(line.contains("Text(verbatim:") || line.contains("tr("), "\(name): \(line)")
            }
        }
        let search = try Self.source("StellarSearchSheet.swift")
        XCTAssertTrue(search.contains(".searchable(text: $query, prompt: Text(\"Symbol, name or address\"))"))
        XCTAssertTrue(search.contains(".navigationTitle(tr(\"Choose a Token\"))"))
        XCTAssertTrue(search.contains("try? await Task.sleep(for: .milliseconds(250))"), "the server's search waits for typing to stop")
        let page = try Self.source("StellarTokenDetailView.swift")
        XCTAssertTrue(page.contains("StellarLaunchDetailView(token: launch, launch:"), "a launch coin opens the Launch board's page")
        XCTAssertTrue(page.contains("router.openStellarSwap(sell: pair.sell, buy: pair.buy)"))
        XCTAssertTrue(page.contains("dismiss()"))
    }
}
