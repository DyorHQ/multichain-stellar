// The Stellar token page and search (docs/DESIGN-stellar-parity.md §8.3, §8.4): where a price comes from, a launch coin
// keeping its token page with where it was made and the way to its launch page, the look-alike, Unverified and Blend test
// warnings, XLM's locked and available parts, Swap's pair and the Earn tab it lands on, StellarExpert's pages, the
// search's lists (held first, unverified only when searched, a pasted contract as unverified, Blend's test USDC with its
// badge, a coin on its curve never offered to Swap), every form a search takes (a name or code, a contract, an issuer or
// CODE:G…, in any case; a Moment's coin, wearing its Moment's picture, a look-alike's warned of), a failed search said as
// one with Retry and one not answered yet as searching, never as no match, a page the search opened knowing its asset at
// once, and the source rules both files keep.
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
    /// Two graduated Moments' coins: Sunset's, called USDC (the Moments contract takes any ticker), and Dusk's, WPMOM.
    private let sunset = StrKey.encode(.contract, [UInt8](repeating: 21, count: 32))
    private let dusk = StrKey.encode(.contract, [UInt8](repeating: 22, count: 32))

    private typealias Page = StellarTokenDetailView

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    private func text(_ value: String?) -> String { value.map { "\"\($0)\"" } ?? "null" }

    /// A `/v1/markets` row: a registry asset priced by its reference market, or a launch on its curve or in its pool.
    private func market(_ id: String, kind: String = "registry", code: String, classic: String? = nil, badges: [String] = [],
                        verified: Bool = true, source: String = "reference", market: String? = "Kraken XLM/USD", quote: String? = nil,
                        phase: String? = nil, price: Double? = 0.19, change: Double? = -0.0123, imitates: String? = nil) throws -> StellarMarketRow {
        let launch = phase.map { #"{"phase": "\#($0)", "progress": 0.42, "pair": null}"# } ?? "null"
        return try decode(StellarMarketRow.self, """
            {"id": "\(id)", "kind": "\(kind)", "contract": "\(kind == "launch" ? id : xlmContract)", "classic": \(text(classic)), "code": "\(code)",
             "name": "\(code) name", "decimals": 7, "logo": null, "image": null, "verified": \(verified),
             "badges": [\(badges.map { "\"\($0)\"" }.joined(separator: ", "))], "imitates": \(text(imitates)), "note": null,
             "priceUsd": \(price.map { "\($0)" } ?? "null"),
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
    /// graduated one, then `moreLaunches` (each row after a comma), and the v2 Moments it has a stake in (`moments`, none
    /// by default).
    private func holdings(moreLaunches: String = "", moments: [String] = []) throws -> StellarHoldings {
        let stakes = moments.isEmpty ? "" : #", "holdings": [\#(moments.joined(separator: ", "))]"#
        return try decode(StellarHoldings.self, """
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
                "valueUsd": 0.5, "change24h": 0.01, "phase": "graduated", "progress": 1, "costBasisUsd": null, "pnlUsd": null, "stale": false}
               \(moreLaunches)],
             "moments": {"count": 0, "editions": []\(stakes)},
             "totals": {"spot": 44, "earn": 0, "launch": 0.87, "moments": 0, "total": 44.87, "complete": true},
             "change24h": {"usd": 0.1, "pct": 0.002, "complete": true}, "parts": {"spot": "ok", "earn": "ok", "launch": "ok", "moments": "ok"},
             "view": "public"}
            """)
    }

    /// A v2 Moment the account has a stake in, as its holdings list it: `balance` of its coin (`coin`, nil before it
    /// graduated) in the account, and whether its ticker reads as a reserved one (`lookAlike`, with the USDC it reads as)
    /// as a server with the flag says it; nil, from one without.
    private func momentStake(_ coin: String?, symbol: String, title: String, balance: String, lookAlike: Bool? = nil) -> String {
        let flag = lookAlike.map { "\"lookAlike\": \($0), \"imitates\": \($0 ? "\"USDC\"" : "null"), " } ?? ""
        return """
            {"nft": "\(StrKey.encode(.contract, [UInt8](repeating: UInt8(40 + title.count), count: 32)))", "number": 4, "title": "\(title)",
             "symbol": "\(symbol)", \(flag)"image": null, "mediaType": "image", "state": "\(coin == nil ? "collecting" : "graduated")",
             "progress": 1, "editions": [], "coin": \(text(coin)), "pool": null, "balance": "\(balance)", "owed": "0", "priceUsd": null,
             "change24h": null, "valueUsd": null, "stale": false}
            """
    }

    /// The account's balances' row of a Moment's coin, after a comma: unverified, naming the USDC it reads as, when
    /// `lookAlike`.
    private func momentRow(_ coin: String, symbol: String, balance: String, lookAlike: Bool) -> String {
        """
        , {"asset": "\(coin)", "code": "\(symbol)", "name": "\(symbol) Moment", "contract": "\(coin)", "classic": null, "decimals": 7,
           "balance": "\(balance)", "enabled": true, "note": null, "kind": "moment", "verified": \(!lookAlike), "logo": null,
           "imitates": \(lookAlike ? "\"USDC\"" : "null")}
        """
    }

    /// `/v1/account`: 100 XLM and 25 USDC, then `more` (each row after a comma).
    private func account(more: String = "") throws -> AccountView {
        try decode(AccountView.self, """
            {"address": "\(stellar)", "exists": true, "network": "testnet", "activation": "friendbot", "sponsor": "\(stellar)",
             "balances": [
               {"asset": "XLM", "code": "XLM", "name": "Stellar Lumens", "contract": "\(xlmContract)", "classic": "native", "decimals": 7,
                "balance": "1000000000", "enabled": true, "note": null, "kind": "native", "verified": true, "logo": "XLM"},
               {"asset": "USDC", "code": "USDC", "name": "USD Coin", "contract": "\(usdcContract)", "classic": "USDC:\(circle)",
                "decimals": 7, "balance": "250000000", "enabled": true, "note": null, "kind": "classic", "verified": true, "logo": "USDC"}
               \(more)],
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

    private func result(_ id: String, kind: String, code: String, contract: String, classic: String? = nil, verified: Bool,
                        phase: String? = nil, nft: String? = nil, decimals: Int? = nil, creator: String? = nil, generation: Int? = nil,
                        badges: [String]? = nil, image: String? = nil, imitates: String? = nil) throws -> StellarAssetResult {
        let badges = badges.map { "[\($0.map { "\"\($0)\"" }.joined(separator: ", "))]" } ?? "null"
        return try decode(StellarAssetResult.self, """
            {"id": "\(id)", "kind": "\(kind)", "code": "\(code)", "name": "\(code) name", "contract": "\(contract)", "classic": \(text(classic)),
             "image": \(text(image)), "imitates": \(text(imitates)),
             "verified": \(verified), "held": false, "phase": \(text(phase)), "nft": \(text(nft)), "decimals": \(decimals.map(String.init) ?? "null"),
             "creator": \(text(creator)), "generation": \(generation.map(String.init) ?? "null"), "badges": \(badges)}
            """)
    }

    /// A launch as the board or a launch page reads it (`GET /v1/launches`), made by `stellar` on launchpad `generation`.
    private func launchRead(_ token: String, phase: String?, graduated: Bool = false, generation: Int? = 2, lookAlike: Bool = false) throws -> StellarLaunch {
        try decode(StellarLaunch.self, """
            {"token": "\(token)", "creator": "\(stellar)", "quote": "\(xlmContract)", "name": "E2E Cat", "symbol": "ECAT", "uri": "",
             "supply": "10000000000000000", "quoteReserve": "0", "tokenReserve": "0", "realQuote": "0", "threshold": "43245553200",
             "progress": 0.42, "completed": \(graduated), "graduated": \(graduated), "volume": "0", "trades": 0, "createdAt": "2026-10-15T09:41:00Z",
             "phase": \(text(phase)), "generation": \(generation.map(String.init) ?? "null"), "lookAlike": \(lookAlike)}
            """)
    }

    // MARK: - The token page

    func testTheSourceLineSaysWhereEachPriceComesFrom() throws {
        // The English copy, whatever language the app on this simulator was left in.
        let saved = L10n.locale
        L10n.locale = Locale(identifier: "en")
        defer { L10n.locale = saved }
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

    func testALaunchCoinKeepsItsTokenPageWithWhereItWasMadeAndTheWayToItsLaunchPage() throws {
        let curve = try market(coin, kind: "launch", code: "ECAT", badges: ["launch"], source: "curve", market: nil, quote: "XLM", phase: "curve")
        let pool = try market(graduated, kind: "launch", code: "GRAD", badges: ["launch"], source: "pool", market: nil, quote: "XLM", phase: "graduated")
        func launched(row: StellarMarketRow? = nil, read: StellarLaunch? = nil, holding: StellarHoldings.LaunchHolding? = nil,
                      found: StellarAssetResult? = nil, generations: [String: Int] = [:]) -> Page.Launched {
            Page.Launched(row: row, read: read, holding: holding, found: found, generations: generations)
        }
        // Top Tokens' row of a coin on its curve: its page, with its Launch page in place of Swap.
        let onCurve = launched(row: curve)
        XCTAssertTrue(onCurve.isLaunch)
        XCTAssertTrue(onCurve.onCurve, "Trade ECAT on its Launch page, never Swap")
        XCTAssertEqual(onCurve.phase, "curve")
        XCTAssertNil(onCurve.creator, "nothing read says: the page asks the search")
        XCTAssertNil(onCurve.retired)
        XCTAssertFalse(onCurve.isComplete)
        // The search's answer completes it: its creator and launchpad.
        let found = try result(coin, kind: "launch", code: "ECAT", contract: coin, verified: true, phase: "curve", creator: issuer, generation: 2)
        let named = launched(row: curve, found: found)
        XCTAssertEqual(named.creator, issuer)
        XCTAssertEqual(named.retired, false, "launchpad-v2's: The DyorHQ launchpad on Stellar")
        XCTAssertTrue(named.isComplete)
        // A graduated coin swaps; a launch the board read says its own creator and launchpad.
        let graduate = launched(row: pool, read: try launchRead(graduated, phase: "graduated", graduated: true))
        XCTAssertFalse(graduate.onCurve, "Swap GRAD")
        XCTAssertEqual(graduate.phase, "graduated")
        XCTAssertEqual(graduate.creator, stellar)
        XCTAssertEqual(graduate.retired, false)
        // The retired v1 launchpad's: by the search, the board (a row that doesn't say is v1's) or Home's record.
        XCTAssertEqual(launched(found: try result(pasted, kind: "launch", code: "OLD", contract: pasted, verified: true, phase: "graduated", generation: 1)).retired, true)
        XCTAssertEqual(launched(read: try launchRead(pasted, phase: nil, graduated: true, generation: nil)).retired, true)
        XCTAssertEqual(launched(row: pool, generations: [graduated: 1]).retired, true)
        XCTAssertEqual(launched(read: try launchRead(pasted, phase: nil, graduated: true, generation: nil)).phase, "graduated", "a v1 row's phase by its flags")
        // My Holdings' coin, and a phase nothing says: its launch page, which serves every phase.
        let held = try XCTUnwrap(try holdings().launch.first { $0.token == coin })
        XCTAssertTrue(launched(holding: held).onCurve)
        XCTAssertTrue(launched(found: try result(pasted, kind: "launch", code: "OLD", contract: pasted, verified: true)).onCurve)
        XCTAssertTrue(launched(row: try market(coin, kind: "launch", code: "ECAT", badges: ["launch"], source: "curve", phase: "completed")).onCurve,
                      "graduating: still traded on its launch page")
        // Anything else is no launch.
        XCTAssertFalse(launched(row: try market("XLM", code: "XLM")).isLaunch)
        XCTAssertFalse(launched(found: try result(pasted, kind: "contract", code: "TKN", contract: pasted, verified: false)).isLaunch)
        XCTAssertFalse(launched(row: try market("XLM", code: "XLM")).onCurve)

        // A launch coin carries no warning: "Launched on DyorHQ" says where it was made. A look-alike keeps its warning.
        XCTAssertNil(Page.warning(row: curve, found: nil, holding: nil, unlisted: false, classic: false))
        let fake = try market(pasted, kind: "launch", code: "USDC", badges: ["launch", "lookAlike"], verified: false, source: "curve", phase: "curve")
        XCTAssertEqual(Page.warning(row: fake, found: nil, holding: nil, unlisted: false, classic: false), .imitation("USDC"))
        XCTAssertTrue(launched(row: fake).onCurve, "a look-alike on its curve: its Launch page too")
    }

    func testALaunchsPhaseIsSaidAsItsPageSaysIt() {
        let saved = L10n.locale
        L10n.locale = Locale(identifier: "en")
        defer { L10n.locale = saved }
        XCTAssertEqual(Page.phaseTitle("curve"), "On its curve")
        XCTAssertEqual(Page.phaseTitle("graduated"), "Graduated to Soroswap")
        XCTAssertEqual(Page.phaseTitle("completed"), LaunchPhase.migrating.title)
        XCTAssertEqual(Page.phaseTitle("rescued"), LaunchPhase.refund.title)
        XCTAssertNil(Page.phaseTitle("later"))
    }

    /// A coin not in its pool yet opens its launch page as Monad's token page does: on its curve, "Trade … on its Launch
    /// page", where it is bought and sold, never "Buy" alone; sold only on the retired launchpad; with its curve full,
    /// nothing until it graduates; each with Monad's line under it; in refund mode, refunded there, with Stellar's line.
    func testACoinNotInItsPoolOpensItsLaunchPageAsMonadsSaysIt() throws {
        let saved = L10n.locale
        L10n.locale = Locale(identifier: "en")
        defer { L10n.locale = saved }
        let trading = Page.launchAction(phase: "curve", retired: false, code: "ECAT")
        XCTAssertEqual(trading, Page.LaunchAction(title: "Trade ECAT on its Launch page", notice: LaunchpadCurve.tradeOnLaunchPage))
        XCTAssertTrue(try XCTUnwrap(trading.notice).contains("buy and sell it on its Launch page"))
        XCTAssertEqual(Page.launchAction(phase: "curve", retired: nil, code: "ECAT"), trading, "a launchpad nothing says yet: the live one's")
        XCTAssertEqual(Page.launchAction(phase: "curve", retired: true, code: "OLD"),
                       Page.LaunchAction(title: "Sell OLD on its Launch page", notice: RetiredLaunchpad.sellOnLaunchPage), "the retired launchpad sells only")
        XCTAssertEqual(Page.launchAction(phase: "completed", retired: false, code: "ECAT"),
                       Page.LaunchAction(title: "Open ECAT's Launch page", notice: LaunchpadCurve.graduationPending), "full: nothing trades until it graduates")
        XCTAssertEqual(Page.launchAction(phase: "completed", retired: true, code: "OLD").notice, RetiredLaunchpad.graduationPending)
        // Refund mode, as Monad's page names the way out of it with a line under it, in Stellar's words: a refund at one
        // fixed rate per coin is no sale back into a curve at its price. On 2026-10-19 the page had no line at all.
        let refund = Page.launchAction(phase: "rescued", retired: false, code: "ECAT")
        XCTAssertEqual(refund.title, "Refund ECAT on its Launch page")
        let line = try XCTUnwrap(refund.notice, "a holder in refund mode is told what to do")
        XCTAssertEqual(line, "This coin's launch is in refund mode: refund it on its Launch page, at one fixed rate per coin for every holder and with no fees.")
        XCTAssertNotEqual(line, LaunchpadCurve.refundOnLaunchPage, "no curve sale on Stellar")
        XCTAssertEqual(Page.launchAction(phase: nil, retired: nil, code: "ECAT"), Page.LaunchAction(title: "Open ECAT's Launch page", notice: nil))
        // Monad's own translations, in the page's table.
        L10n.locale = Locale(identifier: "ko")
        XCTAssertEqual(Page.launchAction(phase: "curve", retired: false, code: "ECAT").title, "런칭 페이지에서 ECAT 거래")
        XCTAssertEqual(Page.launchAction(phase: "rescued", retired: false, code: "ECAT").title, "런칭 페이지에서 ECAT 환불")
        L10n.locale = Locale(identifier: "fr")
        XCTAssertEqual(Page.launchAction(phase: "curve", retired: true, code: "OLD").title, "Vendre OLD sur sa page de lancement")
        let page = try Self.source("StellarTokenDetailView.swift")
        XCTAssertFalse(page.contains("Buy on its Launch Page"), "a coin on its curve is sold there too")
        XCTAssertTrue(page.contains("Button(launchAction.title, systemImage: \"arrow.up.right.circle\") { openLaunchPage() }"))
        XCTAssertTrue(page.contains("if onCurve, let notice = launchAction.notice { Paragraph(verbatim: notice) }"))
    }

    func testThePageOpensTheLaunchPageOnItsTab() throws {
        let router = Router()
        router.stellarTab = .home
        router.openStellar(.launch(token: coin))
        XCTAssertEqual(router.stellarTab, .launch)
        XCTAssertEqual(router.pendingStellar, .launch(token: coin), "the Launch tab pushes the coin's page")
        let page = try Self.source("StellarTokenDetailView.swift")
        XCTAssertTrue(page.contains("router.openStellar(.launch(token: id))"), "Open the Launch Page and Trade … on its Launch page")
        XCTAssertFalse(page.contains("StellarLaunchDetailView("), "never a launch page in place of the token page")
        // As Monad's token page: the launch page opens on its tab and this page stays on Home's stack; only Swap leaves it
        // (§8.3).
        XCTAssertEqual(page.components(separatedBy: "dismiss()").count - 1, 1, "one dismiss()")
        let swap = try XCTUnwrap(page.range(of: "Button(\"Swap \\(code)\""))
        let dismissed = try XCTUnwrap(page.range(of: "dismiss()"))
        XCTAssertTrue(swap.upperBound < dismissed.lowerBound && page.distance(from: swap.upperBound, to: dismissed.lowerBound) < 250, "Swap's")
    }

    func testWhatThePhoneReadNamesAnAssetSoItsPageShowsAtOnce() throws {
        let curve = try market(coin, kind: "launch", code: "ECAT", badges: ["launch"], source: "curve", phase: "curve")
        XCTAssertTrue(Page.isKnown("XLM", markets: [], holdings: nil, launches: []), "a registry id")
        XCTAssertTrue(Page.isKnown("FOO:\(issuer)", markets: [], holdings: nil, launches: []), "a classic asset")
        XCTAssertTrue(Page.isKnown(coin, markets: [curve], holdings: nil, launches: []), "Top Tokens' row")
        XCTAssertTrue(Page.isKnown(graduated, markets: [], holdings: try holdings(), launches: []), "My Holdings' coin")
        XCTAssertTrue(Page.isKnown(pasted, markets: [], holdings: try holdings(), launches: []), "a held token's contract")
        XCTAssertTrue(Page.isKnown(eurcContract, markets: [], holdings: nil, launches: [try launchRead(eurcContract, phase: "curve")]), "a launch read")
        XCTAssertFalse(Page.isKnown(blendContract, markets: [curve], holdings: try holdings(), launches: []), "a contract nothing read names")
    }

    func testTheWarningIsALookAlikesOrUnverifiedAndNoneForTheRegistry() throws {
        func warning(_ row: StellarMarketRow?, found: StellarAssetResult? = nil, holding: StellarHoldings.SpotHolding? = nil,
                     unlisted: Bool = false, classic: Bool = false) -> Page.Warning? {
            Page.warning(row: row, found: found, holding: holding, unlisted: unlisted, classic: classic)
        }
        XCTAssertNil(warning(try market("XLM", code: "XLM")))
        XCTAssertEqual(warning(try market("BUSDC", code: "USDC", badges: ["testAsset"])), .testAsset, "Blend's test USDC says what it is")
        let blend = try result("BUSDC", kind: "registry", code: "USDC", contract: blendContract, classic: "USDC:\(stellar)", verified: true, badges: ["testAsset"])
        XCTAssertEqual(warning(nil, found: blend), .testAsset, "as the search said it")
        XCTAssertNil(warning(nil, found: try result("USDC", kind: "registry", code: "USDC", contract: usdcContract, classic: "USDC:\(circle)", verified: true)))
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

    func testAboutSaysTheDecimalsOfATokenFoundByItsContract() throws {
        let token = try result(pasted, kind: "contract", code: "TKN", contract: pasted, verified: false, decimals: 6)
        XCTAssertEqual(Page.decimals(about: nil, row: nil, holding: nil, found: token, classic: nil), 6, "the token's own, as the search read them")
        XCTAssertNil(Page.decimals(about: nil, row: nil, holding: nil, found: try result(pasted, kind: "contract", code: "TKN", contract: pasted, verified: false),
                                   classic: nil), "a server that doesn't say: no row rather than a guess")
        XCTAssertEqual(Page.decimals(about: nil, row: nil, holding: nil, found: nil, classic: "FOO:\(issuer)"), 7, "every classic asset has 7")
        let moment = try result(graduated, kind: "moment", code: "WPMOM", contract: graduated, verified: true, nft: pasted, decimals: 7, creator: issuer)
        XCTAssertEqual(Page.decimals(about: nil, row: nil, holding: nil, found: moment, classic: nil), 7, "a Moment's coin, as the search said")
        XCTAssertEqual(Page.decimals(about: nil, row: nil, holding: nil, found: try result(graduated, kind: "moment", code: "WPMOM", contract: graduated, verified: true),
                                     classic: nil), 7, "and from a server that doesn't say: every Moment's coin has moment-coin's 7")
        XCTAssertEqual(moment.creator, issuer, "its Moment's creator, for the Creator row")
        let held = try XCTUnwrap(try holdings().spot.first { $0.code == "FOO" })
        XCTAssertEqual(Page.decimals(about: nil, row: try market("XLM", code: "XLM"), holding: held, found: token, classic: nil), 7, "a market's row first")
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

    /// Review 5, problem 1: a launch coin the account holds without having traded it on its curve (someone sent it, or it
    /// was bought in its pool) showed no Your Balance: the account's balances don't list it, its holdings do, and the page
    /// says Your Balance as Monad's does for any balance above zero.
    func testALaunchCoinTheBalancesDontListHasItsBalanceFromTheHoldings() throws {
        let account = try account()
        let holdings = try holdings()
        XCTAssertNil(account.balances.first { $0.asset == graduated }, "balances that don't list it: an older server's, which listed only the launches the account traded on their curve")
        let held = try XCTUnwrap(Page.balance(of: graduated, contract: graduated, isXLM: false, account: account, holdings: holdings))
        XCTAssertEqual(held.units, 5_000_000_000)
        XCTAssertEqual(held.decimals, 7, "every launch coin has 7")
        XCTAssertEqual(Page.balance(of: coin, contract: nil, isXLM: false, account: nil, holdings: holdings)?.units, 12_000_000_000_000,
                       "by its token alone, with the account unread")
        XCTAssertNil(Page.balance(of: graduated, contract: graduated, isXLM: false, account: account, holdings: nil), "nothing read holds it")
        // The fixture's look-alike under a contract of its own (`pasted` is also FOO's contract there).
        let sentCoin = StrKey.encode(.contract, [UInt8](repeating: 7, count: 32))
        let sent = try self.holdings(moreLaunches: lookAlikeHolding().replacingOccurrences(of: pasted, with: sentCoin))
        XCTAssertEqual(Page.balance(of: sentCoin, contract: sentCoin, isXLM: false, account: account, holdings: sent)?.units, 9_000_000_000,
                       "a look-alike someone sent the account: its page says what the account holds of it too")
    }

    /// A launch coin's page said Your Balance 100 GH0, the account's balances' figure (an older server's: the net of its
    /// curve trades), while the search and My Holdings said 700, its holdings' (every move of the coin). A DyorHQ coin's
    /// balance is its holding's, as they show it: a launch's, or a Moment coin's in the account. The account's row stands
    /// when the holdings don't list it.
    func testADyorHQCoinsBalanceIsItsHoldingsAsTheSearchAndMyHoldingsShowIt() throws {
        let account = try account(more: """
            , {"asset": "\(graduated)", "code": "GRAD", "name": "Graduate", "contract": "\(graduated)", "classic": null, "decimals": 7,
               "balance": "1000000000", "enabled": true, "note": null, "kind": "launch", "verified": true, "logo": null}
            """ + momentRow(sunset, symbol: "USDC", balance: "1000000000", lookAlike: true))
        let holdings = try holdings(moments: [momentStake(sunset, symbol: "USDC", title: "Sunset", balance: "5000000000", lookAlike: true),
                                              momentStake(dusk, symbol: "WPMOM", title: "Dusk", balance: "0", lookAlike: false)])
        XCTAssertEqual(Page.balance(of: graduated, contract: graduated, isXLM: false, account: account, holdings: holdings)?.units, 5_000_000_000,
                       "its holding's 500, as the search and My Holdings show it, never the balances' 100")
        XCTAssertEqual(Page.balance(of: sunset, contract: sunset, isXLM: false, account: account, holdings: holdings)?.units, 5_000_000_000,
                       "a Moment's coin: its holding's")
        XCTAssertEqual(Page.balance(of: graduated, contract: graduated, isXLM: false, account: account, holdings: nil)?.units, 1_000_000_000,
                       "the account's row while the holdings are unread")
        XCTAssertEqual(Page.balance(of: sunset, contract: sunset, isXLM: false, account: account, holdings: try self.holdings())?.units,
                       1_000_000_000, "and from holdings that don't list the account's Moments")
        XCTAssertNil(Page.balance(of: dusk, contract: dusk, isXLM: false, account: account, holdings: holdings),
                     "a Moment with none of its coin in the account (an edition, coins owed): no balance")
        XCTAssertEqual(Page.balance(of: "USDC", contract: usdcContract, isXLM: false, account: account, holdings: holdings)?.units, 250_000_000,
                       "any other asset: the account's row")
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
        XCTAssertEqual(StellarSearchList.unverified(others, query: "", excluding: []), [], "never without a search")
        XCTAssertEqual(StellarSearchList.unverified(others, query: "fo", excluding: []).map(\.id), ["FOO:\(issuer)"])
        XCTAssertEqual(StellarSearchList.unverified(others, query: "fo", excluding: ["FOO:\(issuer)"]), [], "a pasted address shows it already")
        XCTAssertEqual(StellarSearchList.unverified(others, query: "fo", excluding: []).first?.badge, .unverified)
        XCTAssertEqual(StellarSearchList.unverified(others, query: issuer.lowercased(), excluding: []).map(\.id), ["FOO:\(issuer)"], "by its issuer")
        XCTAssertEqual(others.first?.detail, StellarAccountID(issuer)?.short, "no name: its issuer")
    }

    /// A graduated launch coin someone sent the account (a launch token needs no trustline), called U5DC: its ticker reads
    /// as USDC. `flagged`: its holding says so (`lookAlike`, `imitates`), as a server with the flag does.
    private func lookAlikeHolding(flagged: Bool = true) -> String {
        """
        , {"token": "\(pasted)", "symbol": "U5DC", "name": "USD Coin", "image": null, "balance": "9000000000", "priceUsd": 0.001,
           "valueUsd": 0.9, "change24h": null, "phase": "graduated", "progress": 1, \(flagged ? #""lookAlike": true, "imitates": "USDC","# : "")
           "costBasisUsd": null, "pnlUsd": null, "stale": false}
        """
    }

    /// Owner bug 1: a look-alike launch coin the account held led the main list as "U5DC · DyorHQ Launch", vouched for, and
    /// pushed the server's own warning out of the search: every held launch was listed as verified.
    func testAHeldLookAlikeLaunchKeepsTheServersWarningAndLeavesTheMainList() throws {
        let holdings = try holdings(moreLaunches: lookAlikeHolding())
        let registry = StellarSearchList.registry(try registryAssets(), holdings: holdings, account: nil)
        let launches = StellarSearchList.heldLaunches(holdings)
        let fake = try XCTUnwrap(launches.first { $0.id == pasted })
        XCTAssertEqual(fake.badge, .imitation("USDC"), "the server's warning, naming the USDC it reads as")
        XCTAssertFalse(fake.verified)
        XCTAssertTrue(StellarSearchList.isWarned(fake))
        for query in ["", "usd", "u5dc", pasted] {
            XCTAssertFalse(StellarSearchList.main(registry: registry, launches: launches, query: query).contains { $0.id == pasted },
                           "never in the main list, held first: \(query)")
        }
        XCTAssertEqual(StellarSearchList.unverified(launches, query: "", excluding: []), [], "never without a search")
        XCTAssertEqual(StellarSearchList.unverified(launches, query: "u5dc", excluding: []).map(\.id), [pasted],
                       "with the account's unverified assets, when a search matches it")
        XCTAssertEqual(launches.first { $0.id == coin }?.badge, .launch, "any other held coin says where it was made")
        // The sheet lists what the main list leaves out with the unverified, and the server's own row for it isn't listed
        // again among the DyorHQ launches.
        let source = try Self.source("StellarSearchSheet.swift")
        XCTAssertTrue(source.contains("let held = others + heldLaunches"))
        XCTAssertTrue(source.contains("let unverified = StellarSearchList.unverified(held, query: query, excluding: Set(custom.map(\\.id)))"))
        XCTAssertTrue(source.contains("let listed = shown.union(custom.map(\\.id)).union(unverified.map(\\.id))"))
        let found = try result(pasted, kind: "launch", code: "U5DC", contract: pasted, verified: false, phase: "graduated", imitates: "USDC")
        XCTAssertEqual(StellarSearchList.launches([found], query: "u5dc", shown: [pasted]), [])
    }

    /// Review 5, problem 4: a held look-alike launch coin listed over a footer that said to check its issuer, which a launch
    /// coin (a contract) doesn't have. The footer says what to check of what the section lists, as the token page's
    /// Unverified card does: a classic asset's issuer, a token's contract (Monad's "Check the contract before you trade."),
    /// or both.
    func testTheUnverifiedFooterSaysToCheckATokensContractAndAClassicAssetsIssuer() throws {
        let holdings = try holdings(moreLaunches: lookAlikeHolding())
        let held = StellarSearchList.heldOthers(holdings, registry: ["XLM", "USDC"]) + StellarSearchList.heldLaunches(holdings)
        let classic = StellarSearchList.unverified(held, query: "fo", excluding: [])
        XCTAssertEqual(classic.map(\.id), ["FOO:\(issuer)"])
        XCTAssertEqual(StellarSearchList.check(classic), .issuer)
        let lookAlike = StellarSearchList.unverified(held, query: "u5dc", excluding: [])
        XCTAssertEqual(lookAlike.map(\.id), [pasted])
        XCTAssertEqual(StellarSearchList.check(lookAlike), .contract, "a launch coin has no issuer: its contract")
        let both = StellarSearchList.unverified(held, query: "o", excluding: [])
        XCTAssertEqual(both.map(\.id), ["FOO:\(issuer)", pasted])
        XCTAssertEqual(StellarSearchList.check(both), .both)
        XCTAssertTrue(StellarSearchSheet.unverifiedFooter(.issuer).key.hasSuffix("Check the issuer before you trade."))
        XCTAssertTrue(StellarSearchSheet.unverifiedFooter(.contract).key.hasSuffix("Check the contract before you trade."))
        XCTAssertTrue(StellarSearchSheet.unverifiedFooter(.both).key.hasSuffix("Check the issuer or the contract before you trade."))
        XCTAssertFalse(StellarSearchSheet.unverifiedFooter(.contract).key.contains("issue"), "nothing of an issuer under a token")
        for check in [StellarSearchList.Check.issuer, .contract, .both] {
            XCTAssertEqual(StellarSearchSheet.unverifiedFooter(check).table, "StellarToken")
        }
    }

    /// The hosted server's holdings don't say yet: the search's answer for the coin, or the launch board's, still warns.
    func testAHeldLaunchIsALookAlikeWhenTheSearchOrTheBoardSaysSoThoughItsHoldingDoesnt() throws {
        let holdings = try holdings(moreLaunches: lookAlikeHolding(flagged: false))
        func badge(results: [StellarAssetResult] = [], launches: [StellarLaunch] = []) -> StellarTokenBadge.Kind? {
            StellarSearchList.heldLaunches(holdings, results: results, launches: launches).first { $0.id == pasted }?.badge
        }
        XCTAssertEqual(badge(), .launch, "nothing the phone read says it")
        let found = try result(pasted, kind: "launch", code: "U5DC", contract: pasted, verified: false, phase: "graduated", imitates: "USDC")
        XCTAssertEqual(badge(results: [found]), .imitation("USDC"), "the search's answer for it")
        let unnamed = try result(pasted, kind: "launch", code: "U5DC", contract: pasted, verified: false, phase: "graduated")
        XCTAssertEqual(badge(results: [unnamed]), .imitation("U5DC"), "from a server that doesn't name what it imitates: its own code")
        XCTAssertEqual(badge(launches: [try launchRead(pasted, phase: "graduated", graduated: true, lookAlike: true)]), .imitation("U5DC"),
                       "the launch board's read of it")
        XCTAssertEqual(badge(results: [try result(coin, kind: "launch", code: "ECAT", contract: coin, verified: false)]), .launch,
                       "another coin's answer says nothing of this one")
        XCTAssertEqual(badge(launches: [try launchRead(pasted, phase: "graduated", graduated: true)]), .launch)
    }

    /// A Moment's coin the account held never listed with what it holds: a look-alike (a coin called USDC, which the
    /// Moments contract takes) was missing from the unverified assets and look-alikes, and the server's row for it said no
    /// balance. A held Moment coin lists as a held launch does: in the main list after the launches, or, a look-alike,
    /// with the unverified when a search matches it, never in the main list; the server's row for one it holds says what
    /// it holds.
    func testAHeldMomentCoinListsWithWhatItHoldsAndALookAlikeWithTheUnverified() throws {
        let holdings = try holdings(moments: [momentStake(sunset, symbol: "USDC", title: "Sunset", balance: "5000000000", lookAlike: true),
                                              momentStake(dusk, symbol: "WPMOM", title: "Dusk", balance: "3000000000", lookAlike: false),
                                              momentStake(nil, symbol: "SOON", title: "Not yet", balance: "0", lookAlike: false)])
        let moments = StellarSearchList.heldMoments(holdings)
        XCTAssertEqual(moments.map(\.id), [sunset, dusk], "a coin in the account only: never a Moment still collecting")
        XCTAssertEqual(moments.map(\.units), [5_000_000_000, 3_000_000_000])
        XCTAssertEqual(moments.map(\.detail), ["Sunset", "Dusk"], "named by its Moment")
        XCTAssertEqual(moments.map(\.badge), [.imitation("USDC"), .moment])
        XCTAssertEqual(moments.map(\.onCurve), [false, false], "a graduated Moment's coin swaps")

        let registry = StellarSearchList.registry(try registryAssets(), holdings: holdings, account: nil)
        let launches = StellarSearchList.heldLaunches(holdings)
        XCTAssertEqual(StellarSearchList.main(registry: registry, launches: launches + moments, query: "").map(\.id),
                       ["XLM", "USDC", coin, graduated, dusk, "EURC"], "held first, after the launches it holds; never the look-alike")
        for query in ["usd", "usdc", "sunset", sunset] {
            XCTAssertFalse(StellarSearchList.main(registry: registry, launches: launches + moments, query: query).contains { $0.id == sunset },
                           "never in the main list: \(query)")
        }
        let held = StellarSearchList.heldOthers(holdings, registry: Set(registry.map(\.id))) + launches + moments
        XCTAssertEqual(StellarSearchList.unverified(held, query: "", excluding: []), [], "never without a search")
        let found = StellarSearchList.unverified(held, query: "usdc", excluding: [])
        XCTAssertEqual(found.map(\.id), [sunset], "with the account's unverified assets and look-alikes")
        XCTAssertEqual(found.first?.units, 5_000_000_000, "saying what the account holds")
        XCTAssertEqual(StellarSearchList.check(found), .contract, "a Moment's coin has no issuer: its contract")
        XCTAssertEqual(StellarSearchList.unverified(held, query: "sunset", excluding: []).map(\.id), [sunset], "by its Moment's name")
        XCTAssertEqual(StellarSearchList.unverified(held, query: sunset.lowercased(), excluding: []).map(\.id), [sunset], "pasted")

        // The server's DyorHQ Moments: one the account holds is its own row, with what it holds.
        let answer = try result(dusk, kind: "moment", code: "WPMOM", contract: dusk, verified: true, nft: eurcContract)
        XCTAssertEqual(StellarSearchList.moments([answer], shown: [], held: moments).map(\.units), [3_000_000_000])
        XCTAssertEqual(StellarSearchList.moments([answer], shown: []).map(\.units), [0], "one it doesn't hold")

        let source = try Self.source("StellarSearchSheet.swift")
        XCTAssertTrue(source.contains("let main = StellarSearchList.main(registry: registry + others, launches: heldLaunches + heldMoments, query: query)"))
        XCTAssertTrue(source.contains("let held = others + heldLaunches + heldMoments"))
        XCTAssertTrue(source.contains("let moments = StellarSearchList.moments(current, shown: listed, held: heldMoments)"))
    }

    /// A server whose holdings don't say a Moment's coin is a look-alike: the account's balances or the search's answer
    /// for it still warn, naming what it reads as.
    func testAHeldMomentCoinIsALookAlikeWhenTheBalancesOrTheSearchSaySoThoughItsHoldingDoesnt() throws {
        let holdings = try holdings(moments: [momentStake(sunset, symbol: "USDC", title: "Sunset", balance: "5000000000")])
        func badge(results: [StellarAssetResult] = [], account: AccountView? = nil) -> StellarTokenBadge.Kind? {
            StellarSearchList.heldMoments(holdings, results: results, account: account).first?.badge
        }
        XCTAssertEqual(badge(), .moment, "nothing the phone read says it")
        XCTAssertEqual(badge(account: try account(more: momentRow(sunset, symbol: "USDC", balance: "5000000000", lookAlike: true))), .imitation("USDC"),
                       "the account's balances")
        let answer = try result(sunset, kind: "moment", code: "USDC", contract: sunset, verified: false, nft: eurcContract, imitates: "USDC")
        XCTAssertEqual(badge(results: [answer]), .imitation("USDC"), "the search's answer for it")
        XCTAssertEqual(badge(account: try account(more: momentRow(dusk, symbol: "USDC", balance: "1", lookAlike: true))), .moment,
                       "another coin's row says nothing of this one")
    }

    /// Review 4, problem 2: a folded look-alike was warned of under its own code ("Not the real U5DC"); its warning names
    /// the asset it reads as, as Monad's names the token it imitates.
    func testALookAlikeIsWarnedOfAsTheCodeItReadsAsNeverItsOwn() throws {
        let coinResult = try result(graduated, kind: "moment", code: "U5DC", contract: graduated, verified: false, nft: pasted, imitates: "USDC")
        XCTAssertEqual(StellarSearchList.moments([coinResult], shown: []).map(\.badge), [.imitation("USDC")], "under DyorHQ Moments")
        XCTAssertEqual(StellarSearchList.byAddress(graduated, results: [coinResult], shown: []).map(\.badge), [.imitation("USDC")], "pasted")
        let launch = try result(pasted, kind: "launch", code: "X1M", contract: pasted, verified: false, phase: "graduated", imitates: "XLM")
        XCTAssertEqual(StellarSearchList.launches([launch], query: "x1m", shown: []).map(\.badge), [.imitation("XLM")], "under DyorHQ launches")
        // Its page: by its market row, by the search before the market answers, or by the account's holding of it.
        let row = try market(pasted, kind: "launch", code: "X1M", badges: ["launch", "lookAlike"], verified: false, source: "pool", phase: "graduated",
                             imitates: "XLM")
        XCTAssertEqual(Page.warning(row: row, found: nil, holding: nil, unlisted: false, classic: false), .imitation("XLM"))
        XCTAssertEqual(Page.warning(row: nil, found: launch, holding: nil, unlisted: false, classic: false), .imitation("XLM"))
        let held = try XCTUnwrap(try holdings(moreLaunches: lookAlikeHolding()).launch.first { $0.token == pasted })
        XCTAssertEqual(Page.warning(row: nil, found: nil, holding: nil, unlisted: false, classic: false, launch: held), .imitation("USDC"))
        let vouched = try market(pasted, kind: "launch", code: "U5DC", badges: ["launch"], source: "pool", phase: "graduated")
        XCTAssertEqual(Page.warning(row: vouched, found: nil, holding: nil, unlisted: false, classic: false, launch: held), .imitation("USDC"),
                       "the holding's word warns whatever else was read")
        let plain = try XCTUnwrap(try holdings().launch.first { $0.token == coin })
        XCTAssertNil(Page.warning(row: nil, found: nil, holding: nil, unlisted: false, classic: false, launch: plain), "any other coin: none")
        // A Moment's coin's page.
        let momentRow = try market(graduated, kind: "moment", code: "U5DC", badges: ["moment", "lookAlike"], verified: false, source: "pool",
                                   imitates: "USDC")
        XCTAssertEqual(StellarMomentCoinText.imitated(momentRow), "USDC")
        let source = try Self.source("../Moments/StellarMomentCoinView.swift")
        XCTAssertTrue(source.contains("Text(\"Not the real \\(StellarMomentCoinText.imitated(row))\", tableName: \"StellarCommon\""))
        // A server that doesn't name it: its own code, as before.
        XCTAssertEqual(StellarTokenBadge.kind(badges: ["launch", "lookAlike"], verified: false, code: "USDC"), .imitation("USDC"))
        XCTAssertEqual(StellarMomentCoinText.imitated(try market(graduated, kind: "moment", code: "USDC", badges: ["moment", "lookAlike"],
                                                                 verified: false, source: "pool")), "USDC")
    }

    func testAPastedContractShowsByAddressAsUnverified() throws {
        let token = try result(pasted, kind: "contract", code: "TKN", contract: pasted, verified: false)
        let entry = try XCTUnwrap(StellarSearchList.byAddress(pasted, results: [token], shown: []).first)
        XCTAssertEqual(entry.id, pasted)
        XCTAssertEqual(entry.kind, .contract)
        XCTAssertEqual(entry.badge, .unverified)
        XCTAssertEqual(StellarSearchList.byAddress(" \(pasted.lowercased()) ", results: [token], shown: []).map(\.id), [pasted], "trimmed, any case")
        XCTAssertEqual(StellarSearchList.byAddress(pasted, results: [token], shown: [pasted]), [], "a list shows it already")
        XCTAssertEqual(StellarSearchList.byAddress("TKN", results: [token], shown: []), [], "only an address")
        let classic = try result("FOO:\(issuer)", kind: "classic", code: "FOO", contract: pasted, classic: "FOO:\(issuer)", verified: false)
        XCTAssertEqual(StellarSearchList.byAddress("FOO:\(issuer)", results: [classic], shown: []).map(\.kind), [.classic])
        XCTAssertEqual(StellarSearchList.byAddress("FOO:\(issuer.lowercased())", results: [classic], shown: []).map(\.kind), [.classic], "its issuer in any case")
        XCTAssertTrue(StellarSearchList.isAddress(pasted))
        XCTAssertTrue(StellarSearchList.isAddress(pasted.lowercased()))
        XCTAssertTrue(StellarSearchList.isAddress("FOO:\(issuer)"))
        XCTAssertTrue(StellarSearchList.isAddress(issuer), "an issuer")
        XCTAssertFalse(StellarSearchList.isAddress("FOO"))
    }

    func testBlendsTestUSDCFoundByItsAddressSaysBlendTest() throws {
        let blend = try result("BUSDC", kind: "registry", code: "USDC", contract: blendContract, classic: "USDC:\(stellar)", verified: true, badges: ["testAsset"])
        let entry = try XCTUnwrap(StellarSearchList.byAddress(blendContract, results: [blend], shown: []).first)
        XCTAssertEqual(entry.badge, .testAsset, "by its contract")
        XCTAssertEqual(StellarSearchList.byAddress(stellar, results: [blend], shown: []).first?.badge, .testAsset, "by its issuer")
        XCTAssertEqual(StellarSearchList.byAddress("USDC:\(stellar)", results: [blend], shown: []).first?.badge, .testAsset, "by its CODE:G…")
        XCTAssertFalse(StellarSearchList.isWarned(entry), "listed with its badge, never among the unverified")
        let usdc = try result("USDC", kind: "registry", code: "USDC", contract: usdcContract, classic: "USDC:\(circle)", verified: true)
        XCTAssertNil(StellarSearchList.entry(usdc).badge, "Circle's USDC: none")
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

    func testWhatIsSearchedIsAnAddressInCapitalsAndACodeAsTyped() {
        XCTAssertEqual(StellarSearchList.searchText("  \(pasted.lowercased()) "), pasted, "a pasted contract, in any case")
        XCTAssertEqual(StellarSearchList.searchText(issuer.lowercased()), issuer, "an issuer")
        XCTAssertEqual(StellarSearchList.searchText("FOO:\(issuer.lowercased())"), "FOO:\(issuer)", "a classic asset's issuer")
        XCTAssertEqual(StellarSearchList.searchText("usdc:\(circle)"), "usdc:\(circle)", "Stellar tells usdc and USDC apart")
        XCTAssertEqual(StellarSearchList.searchText(" e2e Cat "), "e2e Cat", "a name as typed")
        XCTAssertEqual(StellarSearchList.searchText(String(pasted.dropLast()) + "A"), String(pasted.dropLast()) + "A", "a failing checksum is no address")
    }

    func testAnIssuerFindsTheRegistrysAssetAndTheAssetsItIssues() throws {
        let registry = StellarSearchList.registry(try registryAssets(), holdings: nil, account: nil)
        XCTAssertEqual(StellarSearchList.main(registry: registry, launches: [], query: circle).map(\.id), ["USDC"], "the registry's asset, by its issuer")
        XCTAssertEqual(StellarSearchList.main(registry: registry, launches: [], query: circle.lowercased()).map(\.id), ["USDC"], "in any case")
        let bar = try result("BAR:\(issuer)", kind: "classic", code: "BAR", contract: pasted, classic: "BAR:\(issuer)", verified: false)
        let baz = try result("BAZ:\(issuer)", kind: "classic", code: "BAZ", contract: eurcContract, classic: "BAZ:\(issuer)", verified: false)
        let elsewhere = try result("FOO:\(circle)", kind: "classic", code: "FOO", contract: blendContract, classic: "FOO:\(circle)", verified: false)
        let found = StellarSearchList.byAddress(issuer, results: [bar, elsewhere, baz], shown: [])
        XCTAssertEqual(found.map(\.id), ["BAR:\(issuer)", "BAZ:\(issuer)"], "everything it issues, in the server's order; no other issuer's")
        XCTAssertEqual(found.map(\.badge), [.unverified, .unverified])
        XCTAssertEqual(StellarSearchList.byAddress(issuer, results: [bar, baz], shown: ["BAR:\(issuer)"]).map(\.id), ["BAZ:\(issuer)"], "never twice")
    }

    func testAMomentsCoinIsADyorHQMomentWithItsMomentAndNoUnverifiedCard() throws {
        let moment = try result(graduated, kind: "moment", code: "QAHOST", contract: graduated, verified: true, nft: pasted)
        let launch = try result(coin, kind: "launch", code: "ECAT", contract: coin, verified: true, phase: "curve")
        let rows = StellarSearchList.moments([moment, launch], shown: [])
        XCTAssertEqual(rows.map(\.id), [graduated], "Moment coins only")
        XCTAssertEqual(rows.first?.kind, .moment)
        XCTAssertEqual(rows.first?.badge, .moment)
        XCTAssertEqual(rows.first?.onCurve, false, "a graduated Moment's coin swaps")
        XCTAssertEqual(StellarSearchList.moments([moment], shown: [graduated]), [], "a list shows it already")
        XCTAssertEqual(StellarTokenBadge.kind(badges: StellarSearchList.badges(of: moment), verified: true, code: "QAHOST"), .moment)
        XCTAssertNil(Page.warning(row: nil, found: moment, holding: nil, unlisted: true, classic: false), "made on DyorHQ, not Unverified")
        XCTAssertEqual(StellarSearchList.byAddress(graduated.lowercased(), results: [moment], shown: []).map(\.kind), [.moment], "pasted")
        // Found by its Moment's address (the NFT, its page's Collection): listed with the DyorHQ Moments, as the server
        // matched it, never as that address's own token.
        XCTAssertEqual(StellarSearchList.byAddress(pasted, results: [moment], shown: []), [], "the NFT isn't the coin's own address")
        XCTAssertEqual(StellarSearchList.moments([moment], shown: []).map(\.id), [graduated], "its coin, under DyorHQ Moments")
        XCTAssertEqual(StellarSearchList.launches([moment, launch], query: "", shown: []).map(\.id), [coin], "never among the launches")
    }

    func testAMomentsCoinWithALookAlikeTickerSaysItIsntTheRealOneAsALaunchDoes() throws {
        // The Moments contract takes any ticker of 2 to 10 letters or digits; the search marks a look-alike unverified.
        let fake = try result(graduated, kind: "moment", code: "USDC", contract: graduated, verified: false, nft: pasted, creator: issuer)
        XCTAssertEqual(StellarSearchList.badges(of: fake), ["moment", "lookAlike"])
        let rows = StellarSearchList.moments([fake], shown: [])
        XCTAssertEqual(rows.map(\.badge), [.imitation("USDC")], "under DyorHQ Moments, saying it isn't the real USDC")
        XCTAssertEqual(StellarSearchList.byAddress(graduated, results: [fake], shown: []).map(\.badge), [.imitation("USDC")], "pasted")
        XCTAssertEqual(Page.warning(row: nil, found: fake, holding: nil, unlisted: true, classic: false), .imitation("USDC"),
                       "its page warns, in place of where it was made, as Monad's does")
        XCTAssertEqual(Page.warning(row: nil, found: fake, holding: nil, unlisted: false, classic: false), .imitation("USDC"),
                       "and while its market is read")
        XCTAssertTrue(Page.isMomentCoin(detail: nil, row: nil, found: fake), "its own page, which warns of it as Monad's does")
        let source = try Self.source("StellarTokenDetailView.swift")
        XCTAssertTrue(source.contains("if let warning {\n                warningSection(warning)\n            } else if launch.isLaunch {"),
                      "the warning comes first")
    }

    func testAMomentsCoinWearsItsMomentsPictureInTheSearchAndOnItsPage() throws {
        let picture = "https://example.supabase.co/storage/v1/object/public/lite-media/moments/dusk.jpg"
        let moment = try result(graduated, kind: "moment", code: "QAHOST", contract: graduated, verified: true, nft: pasted, image: picture)
        let fake = try result(coin, kind: "moment", code: "USDC", contract: coin, verified: false, nft: eurcContract, image: picture)
        XCTAssertEqual(StellarSearchList.moments([moment, fake], shown: []).map(\.image), [picture, picture], "each row, a look-alike's too")
        XCTAssertEqual(StellarSearchList.byAddress(graduated, results: [moment], shown: []).map(\.image), [picture], "pasted")
        let none = try result(pasted, kind: "contract", code: "WAVE", contract: pasted, verified: false)
        XCTAssertNil(StellarSearchList.entry(none).image, "a server that gives none: letters")
        XCTAssertEqual(Page.image(row: nil, found: moment), picture, "its page, opened from the search")
        XCTAssertNil(Page.image(row: try market("XLM", code: "XLM", classic: "native"), found: nil), "XLM: its bundled logo")
        let source = try Self.source("StellarTokenDetailView.swift")
        XCTAssertTrue(source.contains("StellarTokenLogo.init(symbol: code, classic: classic, image: Self.image(row: row, found: found), size: 44)"),
                      "the page's logo")
    }

    func testALaunchTheSearchFoundIsOnItsCurveByItsPhase() throws {
        let curve = try result(coin, kind: "launch", code: "ECAT", contract: coin, verified: true, phase: "curve")
        let pool = try result(graduated, kind: "launch", code: "GRAD", contract: graduated, verified: true, phase: "graduated")
        let unsaid = try result(pasted, kind: "launch", code: "OLD", contract: pasted, verified: true)
        XCTAssertEqual(StellarSearchList.launches([curve, pool, unsaid], query: "", shown: []).map(\.onCurve), [true, false, false],
                       "the server's phase; none said: Swap answers for itself")
        let phases = StellarSearchList.phases(markets: [try market(pasted, kind: "launch", code: "OLD", badges: ["launch"], phase: "completed")], launches: [])
        XCTAssertEqual(StellarSearchList.launches([unsaid], query: "", shown: [], phases: phases).map(\.onCurve), [true], "else Top Tokens' phase")
        func page(_ found: StellarAssetResult) -> Page.Launched { Page.Launched(row: nil, read: nil, holding: nil, found: found, generations: [:]) }
        XCTAssertTrue(page(curve).onCurve, "its page: its Launch page")
        XCTAssertFalse(page(pool).onCurve, "Swap GRAD")
        XCTAssertTrue(page(unsaid).onCurve, "a launch whose phase isn't said opens its launch page, never Swap")
        let source = try Self.source("StellarTokenDetailView.swift")
        XCTAssertFalse(source.contains("static func isOnCurve("), "the page decides by Launched.onCurve alone")
    }

    func testAPageTheSearchOpenedKnowsItsAssetAtOnce() throws {
        let saved = Page.searched
        defer { Page.searched = saved }
        Page.searched = [:]
        let eurc = try result("EURC:\(issuer)", kind: "classic", code: "EURC", contract: eurcContract, classic: "EURC:\(issuer)", verified: false)
        let launch = try result(coin, kind: "launch", code: "ECAT", contract: coin, verified: true, phase: "curve")
        Page.remember([eurc, launch])
        XCTAssertEqual(Page.searched["EURC:\(issuer)"], eurc, "by its id")
        XCTAssertEqual(Page.searched[eurcContract], eurc, "by its contract")
        XCTAssertEqual(Page.searched[coin], launch)
        XCTAssertFalse(Page.mayHaveMarket(eurc), "a classic asset outside the registry has no market to wait for")
        XCTAssertFalse(Page.mayHaveMarket(try result(pasted, kind: "contract", code: "TKN", contract: pasted, verified: false)))
        XCTAssertTrue(Page.mayHaveMarket(try result(graduated, kind: "moment", code: "QAHOST", contract: graduated, verified: true)),
                      "a graduated Moment's coin, priced in its pool once the server lists it")
        XCTAssertTrue(Page.mayHaveMarket(launch))
        XCTAssertTrue(Page.mayHaveMarket(try result("XLM", kind: "registry", code: "XLM", contract: xlmContract, classic: "native", verified: true)))
        Page.remember((0..<Page.searchedLimit).map { _ in eurc })
        XCTAssertLessThanOrEqual(Page.searched.count, 3, "it starts again rather than grow")
        let source = try Self.source("StellarTokenDetailView.swift")
        XCTAssertTrue(source.contains("_found = State(initialValue: Self.searched[asset])"), "the page starts from what the search found")
        XCTAssertTrue(source.contains("let market = await Self.readMarket(asset, found: found, holding: holding, session: session)"),
                      "and reads through readMarket, with the account's holding")
    }

    // MARK: - The page's read, against a Lite server

    /// The asset search's answer for `token`: a SEP-41 token no market lists, unverified.
    private func searchAnswer(_ token: String) -> String {
        #"{"results": [{"id": "\#(token)", "kind": "contract", "code": "TKN", "name": "Token", "contract": "\#(token)", "classic": null, "verified": false, "held": false}], "view": "public"}"#
    }

    /// A session with no account here (the public view), against `server`.
    private func publicSession(_ server: TokenServer) -> LiteSession {
        let session = LiteSession(env: server.env, stellarAddress: nil, monad: nil, keys: nil)
        addTeardownBlock {
            server.stop()
            withExtendedLifetime(session) {}
        }
        return session
    }

    func testAContractNoMarketListsWaitsForOneAnswerNotTwo() async throws {
        URLProtocol.registerClass(TokenStub.self)
        defer { URLProtocol.unregisterClass(TokenStub.self) }
        let saved = Page.searched
        defer { Page.searched = saved }
        let token = pasted
        let answer = searchAnswer(token)
        // Each answer takes a second: asked side by side, both are under way at once; one after the other, never.
        let server = TokenServer { path in
            if path == "/v1/markets/\(token)" { return (404, #"{"error": {"code": "not_found", "message": "Market not found."}}"#, 1) }
            if path == "/v1/assets?q=\(token)" { return (200, answer, 1) }
            return nil
        }
        let session = publicSession(server)
        let read = await Page.readMarket(token, found: nil, session: session)
        guard case .unlisted(let found?) = read else { return XCTFail("\(read)") }
        XCTAssertEqual(found.id, token, "named by the search")
        XCTAssertEqual(found.kind, "contract")
        XCTAssertEqual(Set(server.requests), ["/v1/markets/\(token)", "/v1/assets?q=\(token)"], "the public search: no account named")
        XCTAssertEqual(server.mostAtOnce, 2, "the search ran beside the market, not after its 404")
        XCTAssertEqual(Page.searched[token], found, "what it found is kept for the page")
    }

    func testAMarketThatListsTheAssetAnswersWithoutWaitingForTheSearch() async throws {
        URLProtocol.registerClass(TokenStub.self)
        defer { URLProtocol.unregisterClass(TokenStub.self) }
        let saved = Page.searched
        defer { Page.searched = saved }
        let row = """
            {"row": {"id": "USDC", "kind": "registry", "contract": "\(usdcContract)", "classic": "USDC:\(circle)", "code": "USDC", "name": "USD Coin",
             "decimals": 7, "logo": "USDC", "image": null, "verified": true, "badges": [], "note": null, "priceUsd": 1, "change24h": 0,
             "isNew": false, "volume24hUsd": null, "marketCapUsd": null,
             "priceSource": {"kind": "reference", "market": "Kraken USDC/USD", "quote": null, "quotePrice": null, "at": null}, "stale": false, "launch": null},
             "about": {"contract": "\(usdcContract)", "classic": "USDC:\(circle)", "issuer": "\(circle)", "decimals": 7, "homeDomain": null}}
            """
        let contract = usdcContract
        let server = TokenServer { path in
            if path == "/v1/markets/\(contract)" { return (200, row, 0.1) }
            if path.hasPrefix("/v1/assets") { return (200, #"{"results": [], "view": "public"}"#, 3) }
            return nil
        }
        let session = publicSession(server)
        let start = Date()
        let read = await Page.readMarket(contract, found: nil, session: session)
        guard case .listed(let market) = read else { return XCTFail("\(read)") }
        XCTAssertEqual(market.row.id, "USDC")
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "never held back by the slower search")
    }

    func testWhatTheSearchFoundOutsideTheMarketsIsReadNoFurther() async throws {
        URLProtocol.registerClass(TokenStub.self)
        defer { URLProtocol.unregisterClass(TokenStub.self) }
        let server = TokenServer { _ in nil }
        let session = publicSession(server)
        let eurc = try result("EURC:\(issuer)", kind: "classic", code: "EURC", contract: eurcContract, classic: "EURC:\(issuer)", verified: false)
        let token = try result(pasted, kind: "contract", code: "TKN", contract: pasted, verified: false)
        for found in [eurc, token] {
            guard case .unlisted(let kept?) = await Page.readMarket(found.contract, found: found, session: session) else { return XCTFail(found.id) }
            XCTAssertEqual(kept, found)
        }
        XCTAssertEqual(server.requests, [], "no request: its page shows at once")
        // A launch the search found reads its market, and no search again.
        let launch = try result(coin, kind: "launch", code: "ECAT", contract: coin, verified: false, phase: "curve")
        _ = await Page.readMarket(coin, found: launch, session: session)
        XCTAssertEqual(server.requests, ["/v1/markets/\(coin)"])
    }

    func testWithNoAccountYetTheSearchAsksThePublicSearchForAPastedAddressInCapitals() async throws {
        URLProtocol.registerClass(TokenStub.self)
        defer { URLProtocol.unregisterClass(TokenStub.self) }
        let token = pasted
        let answer = searchAnswer(token)
        let server = TokenServer { path in
            if path == "/v1/assets?q=\(token)" { return (200, answer, 0) }
            if path == "/v1/assets?q=ECAT" { return (500, #"{"error": {"code": "internal", "message": "Try again."}}"#, 0) }
            return nil
        }
        let session = publicSession(server)
        XCTAssertNil(session.store, "no account yet")
        let found = try await StellarSearchList.ask(StellarSearchList.searchText(" \(token.lowercased()) "), session: session)
        XCTAssertEqual(found.map(\.id), [token], "the server finds it with no account")
        XCTAssertEqual(server.requests, ["/v1/assets?q=\(token)"], "the public search, the address in capitals, no account named")
        do {
            let failed = try await StellarSearchList.ask("ECAT", session: session)
            XCTFail("a failed read never reads as no match: \(failed)")
        } catch {
            XCTAssertFalse(LiteErrorText.describe(error).isEmpty, "said, with Retry")
        }
    }

    func testAFailedSearchSaysSoWithRetryNeverNoMatch() {
        XCTAssertEqual(StellarSearchList.footer(noMatch: true, lookingUp: false, failure: nil), .noMatch)
        XCTAssertEqual(StellarSearchList.footer(noMatch: true, lookingUp: true, failure: nil), .lookingUp, "a pasted address being looked up")
        XCTAssertEqual(StellarSearchList.footer(noMatch: false, lookingUp: false, failure: nil), .none)
        XCTAssertEqual(StellarSearchList.footer(noMatch: true, lookingUp: false, failure: "No connection."), .failed("No connection."),
                       "never “No token matches” after a failed read")
        XCTAssertEqual(StellarSearchList.footer(noMatch: false, lookingUp: false, failure: "No connection."), .failed("No connection."),
                       "also beside what the phone's lists match: what the server would have found is missing")
        let source = (try? Self.source("StellarSearchSheet.swift")) ?? ""
        // A name the server hasn't answered for yet (the hosted search takes a second or more) is being searched, never
        // “No token matches”: only the server finds DyorHQ's launches and Moment coins by name.
        XCTAssertTrue(StellarSearchList.isPending("Roadster", searched: "Roadste"), "typed on, not answered yet")
        XCTAssertTrue(StellarSearchList.isPending("Roadster", searched: ""), "nothing answered yet")
        XCTAssertFalse(StellarSearchList.isPending("Roadster", searched: "Roadster"), "answered")
        XCTAssertFalse(StellarSearchList.isPending("R", searched: ""), "too short to ask: the phone's lists alone")
        XCTAssertEqual(StellarSearchList.footer(noMatch: true, lookingUp: true, failure: nil, address: false), .searching)
        XCTAssertEqual(StellarSearchList.footer(noMatch: false, lookingUp: true, failure: nil, address: false), .none, "the phone's lists match")
        XCTAssertTrue(source.contains("lookingUp: lookingUp || StellarSearchList.isPending(text, searched: searched)"), "the sheet says so")
        XCTAssertTrue(source.contains(".task(id: Asking(text: text, retries: retries, session: session.map(ObjectIdentifier.init)))"),
                      "asked again on Retry, and once the session is there")
        XCTAssertTrue(source.contains("Button(\"Retry\") { retries += 1 }"))
        XCTAssertTrue(source.contains("failure = LiteErrorText.describe(error)"))
    }

    func testAPageWhoseSearchFailedBesideA404SaysSoNeverAnAssetNothingNames() async throws {
        URLProtocol.registerClass(TokenStub.self)
        defer { URLProtocol.unregisterClass(TokenStub.self) }
        let saved = Page.searched
        defer { Page.searched = saved }
        let token = pasted
        let server = TokenServer { path in
            if path == "/v1/markets/\(token)" { return (404, #"{"error": {"code": "not_found", "message": "Market not found."}}"#, 0) }
            if path == "/v1/assets?q=\(token)" { return (500, #"{"error": {"code": "internal", "message": "Try again."}}"#, 0) }
            return nil
        }
        let session = publicSession(server)
        guard case .failed = await Page.readMarket(token, found: nil, session: session) else { return XCTFail("a failed search reads as no answer") }
    }

    func testAHeldAssetNoMarketListsIsNamedByItsHoldingWhateverTheSearchSays() async throws {
        URLProtocol.registerClass(TokenStub.self)
        defer { URLProtocol.unregisterClass(TokenStub.self) }
        let foo = "FOO:\(issuer)"
        let server = TokenServer { path in
            if path == "/v1/markets/\(foo)" { return (404, #"{"error": {"code": "not_found", "message": "Market not found."}}"#, 0) }
            if path.hasPrefix("/v1/assets") { return (500, #"{"error": {"code": "internal", "message": "Try again."}}"#, 0) }
            return nil
        }
        let session = publicSession(server)
        let holding = try XCTUnwrap(try holdings().spot.first { $0.id == foo })
        guard case .unlisted(nil) = await Page.readMarket(foo, found: nil, holding: holding, session: session) else {
            return XCTFail("No market, named by the holding")
        }
        XCTAssertEqual(server.requests, ["/v1/markets/\(foo)"], "nothing to search for")
        XCTAssertEqual(Page.warning(row: nil, found: nil, holding: holding, unlisted: true, classic: true), .unverified(classic: true),
                       "its Unverified card, from the holding")
        guard case .failed = await Page.readMarket(foo, found: nil, session: session) else { return XCTFail("unheld, the failed search says so") }
    }

    func testAMomentsCoinTheSearchFoundReadsItsMarketOnceAndNoSearch() async throws {
        URLProtocol.registerClass(TokenStub.self)
        defer { URLProtocol.unregisterClass(TokenStub.self) }
        let moment = try result(graduated, kind: "moment", code: "QAHOST", contract: graduated, verified: true, nft: pasted, creator: issuer)
        let address = graduated
        let unpriced = TokenServer { path in
            path == "/v1/markets/\(address)" ? (404, #"{"error": {"code": "not_found", "message": "Market not found."}}"#, 0) : nil
        }
        guard case .unlisted = await Page.readMarket(graduated, found: moment, session: publicSession(unpriced)) else {
            return XCTFail("no market yet: No market")
        }
        XCTAssertEqual(unpriced.requests, ["/v1/markets/\(graduated)"], "its market, and no search: the search named it")
        // Once the server prices its pool, the page shows its price and chart.
        let row = """
            {"row": {"id": "\(graduated)", "kind": "moment", "contract": "\(graduated)", "classic": null, "code": "QAHOST", "name": "DyorHQ Hosted Moment",
             "decimals": 7, "logo": null, "image": null, "verified": true, "badges": ["moment"], "note": null, "priceUsd": 0.0004, "change24h": 0.02,
             "isNew": false, "volume24hUsd": null, "marketCapUsd": null,
             "priceSource": {"kind": "pool", "market": null, "quote": "XLM", "quotePrice": "0.0021", "at": null}, "stale": false, "launch": null},
             "about": {"contract": "\(graduated)", "classic": null, "issuer": null, "decimals": 7, "homeDomain": null}}
            """
        let priced = TokenServer { path in path == "/v1/markets/\(address)" ? (200, row, 0) : nil }
        guard case .listed(let market) = await Page.readMarket(graduated, found: moment, session: publicSession(priced)) else {
            return XCTFail("its pool's price")
        }
        XCTAssertEqual(market.row.priceUsd, 0.0004)
        XCTAssertNil(Page.warning(row: market.row, found: moment, holding: nil, unlisted: false, classic: false), "made on DyorHQ, not Unverified")
        XCTAssertFalse(Page.Launched(row: market.row, read: nil, holding: nil, found: moment, generations: [:]).isLaunch, "its Moment, not a launch")
    }

    func testAMomentsCoinOpensItsOwnPageByItsMarketTopTokensOrTheSearch() throws {
        let found = try result(graduated, kind: "moment", code: "QAHOST", contract: graduated, verified: true, nft: pasted, creator: issuer)
        XCTAssertTrue(Page.isMomentCoin(detail: nil, row: nil, found: found), "the search found it: its own page at once")
        let detail = try decode(StellarMarketDetail.self, """
            {"row": {"id": "\(graduated)", "kind": "moment", "contract": "\(graduated)", "classic": null, "code": "QAHOST", "name": "DyorHQ Hosted Moment",
             "decimals": 7, "logo": null, "image": null, "verified": true, "badges": ["moment"], "note": null, "priceUsd": 0.0004, "change24h": 0.02,
             "isNew": false, "volume24hUsd": null, "marketCapUsd": null,
             "priceSource": {"kind": "pool", "market": null, "quote": "USDC", "quotePrice": "0.0004", "at": null}, "stale": false, "launch": null},
             "about": {"contract": "\(graduated)", "classic": null, "issuer": null, "decimals": 7, "homeDomain": null},
             "moment": {"generation": 2, "nft": "\(pasted)", "number": 4, "creator": "\(issuer)", "uri": "", "name": "DyorHQ Hosted Moment",
                        "symbol": "QAHOST", "title": "Accra at dusk", "description": null, "place": null, "takenOn": null, "mediaUrl": null,
                        "mediaType": null, "posterUrl": null, "price": "100000000", "quote": "\(usdcContract)", "quoteCode": "USDC", "priceUsd": 10,
                        "threshold": "100000000", "totalGross": "133333334", "reserve": "0", "progress": 1, "minted": 2, "collects": 2,
                        "collectors": 1, "creatorAllocBps": 1000, "platformBps": 500, "royaltyBps": 500, "deadline": "2026-11-16T13:58:57.000Z",
                        "state": "graduated", "open": false, "coin": "\(graduated)", "pool": null,
                        "durations": {"vestPeriod": 2592000, "stuckExpiry": 604800, "pendingBackstop": 2592000, "timelock": 172800,
                                      "timelockWindow": 604800, "minWindow": 3600, "maxWindow": 2592000, "harvestInterval": 3600},
                        "publishedAt": "2026-10-17T13:58:57.000Z", "completedAt": null, "graduatedAt": null, "expiredAt": null}}
            """)
        XCTAssertTrue(Page.isMomentCoin(detail: detail, row: nil, found: nil), "its market says it: a pasted coin nothing named")
        XCTAssertTrue(Page.isMomentCoin(detail: nil, row: detail.row, found: nil), "Top Tokens' row of it")
        let launch = try result(coin, kind: "launch", code: "ECAT", contract: coin, verified: true, phase: "curve")
        XCTAssertFalse(Page.isMomentCoin(detail: nil, row: try market(coin, kind: "launch", code: "ECAT", badges: ["launch"], phase: "curve"), found: launch),
                       "a launch keeps this page")
        XCTAssertFalse(Page.isMomentCoin(detail: nil, row: nil, found: nil), "nothing read yet: this page reads its market first")
        let source = try Self.source("StellarTokenDetailView.swift")
        XCTAssertTrue(source.contains("StellarMomentCoinView(coin: detail?.row.contract ?? found?.contract ?? asset, detail: detail)"),
                      "the market read here, handed over")
        XCTAssertTrue(source.contains("if market.isMomentCoin { return }"), "its chart is its own page's to read")
    }

    func testTheSearchAsksThePublicSearchWithOrWithoutTheAccountAndAPastedAddressAtOnce() throws {
        let source = try Self.source("StellarSearchSheet.swift")
        XCTAssertTrue(source.contains("let answer = try await StellarSearchList.ask(text, session: session)"))
        XCTAssertTrue(source.contains("try await session.publicReads.searchAssets(text)"), "the public search")
        XCTAssertFalse(source.contains("try? await session.publicReads.searchAssets"), "a failure is never swallowed as no match")
        for file in ["StellarSearchSheet.swift", "StellarTokenDetailView.swift"] {
            XCTAssertFalse(try Self.source(file).contains("store.searchAssets"),
                           "\(file): never the account's search, which reads the account and waits on an expired session's renewal")
        }
        XCTAssertTrue(source.contains("if !address {"), "a pasted address isn't waited out")
        XCTAssertTrue(source.contains("StellarTokenDetailView.remember(answer)"), "what it found opens its page at once")
        XCTAssertTrue(source.contains("guard StellarSearchList.asksServer(text), let session else {"))
    }

    func testTheServerIsAskedOnlyWhatASearchCanBeNeverAPastedSecret() {
        XCTAssertFalse(StellarSearchList.asksServer(""))
        XCTAssertFalse(StellarSearchList.asksServer("e"), "one character: the lists on the phone answer")
        XCTAssertTrue(StellarSearchList.asksServer("ec"))
        XCTAssertTrue(StellarSearchList.asksServer(pasted), "a contract")
        XCTAssertTrue(StellarSearchList.asksServer(issuer), "an issuer")
        XCTAssertTrue(StellarSearchList.asksServer("ABCDEFGHIJKL:\(issuer)"), "the longest CODE:G…")
        XCTAssertFalse(StellarSearchList.asksServer("ABCDEFGHIJKLM:\(issuer)"), "longer than the server reads")
        XCTAssertTrue(StellarSearchList.asksServer("DyorHQ Hosted Moment"), "a name")
        let secret = StrKey.encode(.seed, [UInt8](repeating: 7, count: 32))
        XCTAssertFalse(StellarSearchList.asksServer(secret), "a Stellar secret key")
        XCTAssertFalse(StellarSearchList.asksServer(StellarSearchList.searchText(" \(secret.lowercased()) ")), "in any case")
        let hex = String(repeating: "a1", count: 32)
        XCTAssertFalse(StellarSearchList.asksServer(hex), "a 64-digit hex key")
        XCTAssertFalse(StellarSearchList.asksServer("0x" + hex))
        XCTAssertTrue(StellarSearchList.asksServer(String(hex.dropLast(2))), "shorter hex is no key")
        XCTAssertFalse(StellarSearchList.asksServer("cat dog sun car big red hat run top cup map pen"), "twelve words: a recovery phrase")
        XCTAssertTrue(StellarSearchList.asksServer("cat dog sun car big red hat run top cup map"))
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
        XCTAssertTrue(search.contains("Text(verbatim: entry.code).font(.headline).lineLimit(1)")
                      && search.contains("StellarTokenBadge(badge).fixedSize()"), "a row's Unverified is read whole: a long code gives way")
        let page = try Self.source("StellarTokenDetailView.swift")
        XCTAssertTrue(page.contains("router.openStellarSwap(sell: pair.sell, buy: pair.buy)"))
        XCTAssertTrue(page.contains("dismiss()"))
    }
}

/// A Lite server for one of the page's read tests, on a host of its own under `.stellar-token.test`: what the test
/// answers for a request's path below the API's base, with its query ("/v1/assets?q=C…"), and how long it takes to;
/// 404 at once for anything else. It keeps every request's path, and the most requests it had under way at once.
private final class TokenServer: @unchecked Sendable {
    typealias Answer = @Sendable (String) -> (status: Int, body: String, delay: TimeInterval)?

    let host = "lite-\(UUID().uuidString.lowercased()).stellar-token.test"
    private let answer: Answer
    private let lock = NSLock()
    private var seen: [String] = []
    private var underWay = 0
    private var most = 0

    init(_ answer: @escaping Answer) {
        self.answer = answer
        TokenStub.serve(host: host) { [self] in respond($0) }
    }

    var env: LiteEnvironment { LiteEnvironment(apiURL: URL(string: "https://\(host)/lite")!, pinned: .testnet, buildNumber: 1000) }

    /// Every request's path, in order.
    var requests: [String] { lock.withLock { seen } }

    /// The most requests under way at once, each from its arrival until its answer goes out: 2 when two were asked side
    /// by side, 1 when the second was asked only after the first's answer, however slow the machine running the test.
    var mostAtOnce: Int { lock.withLock { most } }

    func stop() { TokenStub.serve(host: host, nil) }

    private func respond(_ path: String) -> TokenStub.Reply {
        lock.withLock {
            seen.append(path)
            underWay += 1
            most = max(most, underWay)
        }
        let answered: @Sendable () -> Void = { [self] in lock.withLock { underWay -= 1 } }
        guard let (status, body, delay) = answer(path) else {
            return (404, Data(#"{"error": {"code": "not_found", "message": "No such route."}}"#.utf8), 0, answered)
        }
        return (status, Data(body.utf8), delay, answered)
    }
}

/// Answers the requests to `.stellar-token.test` hosts (`URLSession.shared`, which `LiteAPI` uses, asks the registered
/// protocols), each with its host's server and after its delay, so that two requests under way overlap as they would on
/// the network; every other request goes out as usual. A reply's `answered` runs just before its answer goes out.
private final class TokenStub: URLProtocol {
    typealias Reply = (status: Int, body: Data, delay: TimeInterval, answered: @Sendable () -> Void)
    typealias Handler = @Sendable (String) -> Reply

    private static let lock = NSLock()
    private static var handlers: [String: Handler] = [:]

    static func serve(host: String, _ handler: Handler?) { lock.withLock { handlers[host] = handler } }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".stellar-token.test") ?? false
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        guard let handler = Self.lock.withLock({ Self.handlers[url.host ?? ""] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let path = String(url.path.dropFirst("/lite".count)) + (url.query.map { "?\($0)" } ?? "")
        let (status, body, delay, answered) = handler(path)
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
            answered()
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["content-type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}
