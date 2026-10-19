// Stellar Home's Top Tokens (docs/DESIGN-stellar-parity.md §8.2.5, §11): a row never grows past its card at any text
// size, its code stays whole beside its badge, a tab with no row says why, and every row opens its token page.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import SwiftUI
import UIKit
import XCTest

@MainActor
final class StellarTopTokensTests: XCTestCase {
    private let xlmContract = "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"
    /// The card's inner width on a 402 pt wide iPhone: 16 pt page margins and 16 pt card padding on each side.
    private let card: CGFloat = 402 - 64

    private func market(_ id: String, code: String, price: Double, change: Double?, badges: [String], isNew: Bool = false,
                        kind: String = "launch") throws -> StellarMarketRow {
        try JSONDecoder().decode(StellarMarketRow.self, from: Data("""
            {"id": "\(id)", "kind": "\(kind)", "contract": "\(xlmContract)", "classic": null, "code": "\(code)", "name": "\(code) name",
             "decimals": 7, "logo": null, "image": null, "verified": true, "badges": [\(badges.map { "\"\($0)\"" }.joined(separator: ", "))],
             "note": null, "priceUsd": \(price), "change24h": \(change.map { "\($0)" } ?? "null"), "isNew": \(isNew), "volume24hUsd": null,
             "marketCapUsd": null, "priceSource": {"kind": "reference", "market": "Kraken", "at": null}, "stale": false, "launch": null}
            """.utf8))
    }

    /// The width `view` takes when offered `width` (unbounded: its ideal width).
    private func width(_ view: some View, _ width: CGFloat = .greatestFiniteMagnitude) -> CGFloat {
        UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).width
    }

    /// A row is never wider than its card, whatever the text size: at the accessibility sizes a badge held at a fixed
    /// minimum width beside the change capsule pushed the row, and with it every card on Home, past the screen's edges.
    func testATopTokensRowFitsItsCardAtEveryTextSize() throws {
        let rows = [
            try market("CLONG", code: "QALIVE337", price: 0.000000533, change: -0.0132, badges: ["launch"]),
            try market("CNEW", code: "WP45ICON", price: 0.000000355, change: nil, badges: ["launch"], isNew: true),
            try market("CUP", code: "TESLA", price: 0.000000383, change: 0.0849, badges: ["launch"]),
            try market("XLM", code: "XLM", price: 0.1741, change: -0.0109, badges: [], kind: "registry"),
        ]
        for size in [DynamicTypeSize.large, .xxxLarge, .accessibility1, .accessibility3, .accessibility5] {
            // Home's rank column (`StellarHomeView.rankWidth`): 16 pt grown with the footnote text.
            let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
            let rank = UIFontMetrics(forTextStyle: .footnote).scaledValue(for: 16, compatibleWith: traits)
            for row in rows {
                let fitted = width(StellarTokenListRow(rank: 6, row: row, rankWidth: rank).environment(\.dynamicTypeSize, size), card)
                // Within a point: the text widths round to whole pixels at 3x.
                XCTAssertLessThanOrEqual(fitted, card + 1, "\(row.code) at \(size)")
            }
        }
    }

    /// The code is always whole: its badge shows in full where it fits, cut to the room left beside the code where only
    /// part of it does, down to "Dyor…", and is left out where not even that fits. A warning is never left out: the code
    /// gives way.
    func testTheCodeStaysWholeAndItsBadgeTakesWhatIsLeft() {
        func line(_ badge: StellarTokenBadge.Kind) -> some View {
            StellarCodeLine(code: "WP45ICON", badge: badge).environment(\.dynamicTypeSize, .large)
        }
        let code = width(Text(verbatim: "WP45ICON").font(.subheadline.weight(.semibold)).environment(\.dynamicTypeSize, .large))
        let full = width(StellarTokenBadge(.launch).environment(\.dynamicTypeSize, .large))
        let narrowest = 6 + StellarCodeLine.minimumBadgeWidth
        XCTAssertEqual(width(line(.launch)), code + 6 + full, accuracy: 0.5, "room for all of it: the badge in full")
        for room in [narrowest, narrowest + 10, 6 + full - 1] {
            let cut = width(line(.launch), code + room)
            XCTAssertGreaterThanOrEqual(cut, code + narrowest - 0.5, "the badge, cut to the \(room - 6) pt left beside the code")
            XCTAssertLessThanOrEqual(cut, code + room + 0.5, "never wider than the room")
        }
        XCTAssertEqual(width(line(.launch), code + narrowest - 1), code, accuracy: 0.5, "no room for \"Dyor…\": the code alone, whole")
        XCTAssertEqual(width(line(.launch), code + 30), code, accuracy: 0.5)
        let warned = width(line(.unverified), code + 30)
        XCTAssertGreaterThan(warned, code + 6, "a warning stays beside the code, which gives way to it")
        XCTAssertLessThanOrEqual(warned, code + 30.5)
        XCTAssertTrue(StellarCodeLine.isWarning(.imitation("USDC")))
        XCTAssertFalse(StellarCodeLine.isWarning(.moment))
    }

    /// At the accessibility text sizes the price and its change go under the code and name, which then have the row's whole
    /// text column: on 2026-10-19 at AX-XL every row read "1 ·  $0.…" and "6 W V $0.0₆3… New", the code cut to a letter.
    /// The column holds a ten-character ticker (shrunk at most to its smallest) and the dust price, at every such size.
    func testAtTheAccessibilitySizesThePriceGoesUnderTheCodeWhichStaysWhole() throws {
        XCTAssertFalse(StellarTokenListRow.stacks(.large))
        XCTAssertFalse(StellarTokenListRow.stacks(.xxxLarge))
        for size in [DynamicTypeSize.accessibility1, .accessibility3, .accessibility5] { XCTAssertTrue(StellarTokenListRow.stacks(size), "\(size)") }
        let row = try market("CLONG", code: "QALIVE3370", price: 0.000000348188, change: nil, badges: ["launch"], isNew: true)
        for size in [DynamicTypeSize.accessibility1, .accessibility3, .accessibility5] {
            let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
            let rank = UIFontMetrics(forTextStyle: .footnote).scaledValue(for: 16, compatibleWith: traits)
            let column = card - StellarTokenListRow.textInset(rankWidth: rank)
            let code = width(Text(verbatim: row.code).font(.subheadline.weight(.semibold)).environment(\.dynamicTypeSize, size))
            let price = width(USDText(price: row.priceUsd, font: .subheadline.weight(.medium)).environment(\.dynamicTypeSize, size))
            XCTAssertLessThanOrEqual(code * StellarCodeLine.codeMinimumScale, column, "\(size): the code fits its column")
            // `USDText` shrinks to three quarters of its size before it cuts the price.
            XCTAssertLessThanOrEqual(price * 0.75, column, "\(size): so does the price")
            // Laid out in the card, the row is as tall as the code, the name and the price one under the other.
            let lines = [Text(verbatim: row.code).font(.subheadline.weight(.semibold)), Text(verbatim: row.name).font(.caption)]
                .map { height($0.environment(\.dynamicTypeSize, size)) }.reduce(0, +)
            let priceHeight = height(USDText(price: row.priceUsd, font: .subheadline.weight(.medium)).environment(\.dynamicTypeSize, size))
            let laidOut = height(StellarTokenListRow(rank: 6, row: row, rankWidth: rank).environment(\.dynamicTypeSize, size), card)
            XCTAssertGreaterThanOrEqual(laidOut, lines + priceHeight, "\(size): the price is under the code and name")
        }
    }

    /// The balance card at the accessibility sizes: its split goes two by two, each cell holding its whole label and
    /// figure, and every dollar figure stays on one line. On 2026-10-19 at AX-XL the split read "$2,0…", "Lau / nch",
    /// "Mo- / men / ts", and Total Volume and Avail. Balance broke inside their digits ("$139.2" over "8").
    func testTheBalanceCardSplitsTwoByTwoAndKeepsEachFigureOnOneLineAtTheAccessibilitySizes() throws {
        XCTAssertFalse(StellarHomeView.splitsInTwoRows(.large))
        XCTAssertFalse(StellarHomeView.splitsInTwoRows(.xxxLarge))
        for size in [DynamicTypeSize.accessibility1, .accessibility3, .accessibility5] {
            XCTAssertTrue(StellarHomeView.splitsInTwoRows(size), "\(size)")
            let cell = (card - 10) / 2 - 12 // the dot and its gap before the label
            for category in StellarHoldingCategory.allCases {
                let label = width(Text(verbatim: category.label).font(.caption).environment(\.dynamicTypeSize, size))
                XCTAssertLessThanOrEqual(label * 0.7, cell, "\(size): \(category.label) fits its cell")
            }
            let figure = width(Text(verbatim: PriceFormat.usdValue(12_345.67)).font(.subheadline.weight(.medium)).monospacedDigit()
                .environment(\.dynamicTypeSize, size))
            XCTAssertLessThanOrEqual(figure * StellarHomeView.figureMinimumScale, cell + 12, "\(size): a five-figure part fits its cell")
        }
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarTopTokensTests.swift → Tests → Internal → ios
        let view = try String(contentsOf: ios.appending(path: "DyorHQ/Lite/Home/StellarHomeView.swift"), encoding: .utf8)
        XCTAssertEqual(view.components(separatedBy: ".figureLine()").count - 1, 4, "the day's change, Total Volume, the stat columns, the split")
        XCTAssertTrue(view.contains("lineLimit(1).minimumScaleFactor(StellarHomeView.figureMinimumScale)"))
        // Total Volume beside the total, as Monad's, and under it at the accessibility sizes: beside it, the day's move
        // read "−0.7…".
        XCTAssertTrue(view.contains("total\n                totalVolume(alignment: .leading)"))
        XCTAssertTrue(view.contains("Spacer(minLength: 8)\n                totalVolume(alignment: .trailing)"))
        XCTAssertEqual(StellarHomeView.figureMinimumScale, 0.5)
    }

    /// The height `view` takes when offered `width` (unbounded: its ideal width).
    private func height(_ view: some View, _ width: CGFloat = .greatestFiniteMagnitude) -> CGFloat {
        UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }

    /// A ten-character ticker (the longest a launch takes) reads whole beside a dust price and its change at the default
    /// text size: the code shrinks a little before it is cut. On 2026-10-19 Losers and Hot showed "QALIVE3…".
    func testATenCharacterTickerReadsWholeBesideADustPrice() throws {
        let code = "QALIVE3370"
        let row = try market("CLONG", code: code, price: 0.000000531832, change: -0.0243, badges: [])
        let line = Text(verbatim: code).font(.subheadline.weight(.semibold)).environment(\.dynamicTypeSize, .large)
        let name = Text(verbatim: row.name).font(.caption).environment(\.dynamicTypeSize, .large)
        let column = max(width(line), width(name))
        // What the row gives its code and name: the card, less what the rest of the row takes at its ideal width.
        let rest = width(StellarTokenListRow(rank: 6, row: row, rankWidth: 16).environment(\.dynamicTypeSize, .large)) - column
        let room = card - rest
        XCTAssertLessThan(room, width(line), "the column is narrower than the code drawn at full size")
        XCTAssertLessThanOrEqual(width(line) * StellarCodeLine.codeMinimumScale, room, "shrunk, the code fits its column")
    }

    /// A tab with no row says why: Retry when no market could be read, "Loading markets…" until one is, and once they
    /// are, that the tab has none. On 2026-10-18 the hosted markets had no gainer (XLM and every launch priced in it down,
    /// USDC −0.01%), and Gainers said "Loading markets…" for good.
    func testATabWithNoRowSaysWhy() throws {
        let falling = [
            try market("XLM", code: "XLM", price: 0.1744, change: -0.0143, badges: [], kind: "registry"),
            try market("USDC", code: "USDC", price: 0.9998, change: -0.0001, badges: [], kind: "registry"),
        ]
        XCTAssertTrue(StellarHomeModel.topTokens(falling, tab: .gainers).isEmpty)
        XCTAssertEqual(StellarHomeView.topTokensState(markets: falling, failure: nil), .none, "read: the tab has none")
        XCTAssertEqual(StellarHomeView.topTokensState(markets: falling, failure: "offline"), .none, "markets read before stay read")
        XCTAssertEqual(StellarHomeView.topTokensState(markets: [], failure: nil), .loading)
        XCTAssertEqual(StellarHomeView.topTokensState(markets: [], failure: "offline"), .failed)
        XCTAssertEqual(StellarHomeView.noTopTokens(.gainers).key, "No token has risen in the past 24 hours.")
        XCTAssertEqual(StellarHomeView.noTopTokens(.losers).key, "No token has fallen in the past 24 hours.")
        XCTAssertEqual(StellarHomeView.noTopTokens(.popular).key, "No markets to show just now.")
        XCTAssertEqual(StellarHomeView.noTopTokens(.hot).key, "No markets to show just now.")
    }

    /// Every token page on Home is pushed by value on one path, whatever opens it: a Top Tokens or My Holdings row, or the
    /// search's pick. On 2026-10-19 no row opened anything: beside the value destination, an item destination of the same
    /// type (the search's) hid it, and SwiftUI said "A NavigationLink is presenting a value of type “StellarAssetPage” but
    /// there is no matching navigationDestination declaration visible from the location of the link." The path is
    /// type-erased, as a stack's own is: on a path typed `[StellarAssetPage]`, XLM's page, which pushes a value of another
    /// type, stopped the app (`AnyNavigationPath.Error.comparisonTypeMismatch`). The search's pick is pushed once the sheet
    /// has closed: pushed while it was going down, the page never showed.
    func testEveryRowAndTheSearchPushATokenPageOnOnePath() throws {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarTopTokensTests.swift → Tests → Internal → ios
        let view = try String(contentsOf: ios.appending(path: "DyorHQ/Lite/Home/StellarHomeView.swift"), encoding: .utf8)
        XCTAssertTrue(view.contains("NavigationStack(path: $pages)"), "one path for every token page")
        XCTAssertEqual(view.components(separatedBy: ".navigationDestination(").count - 1, 1, "one destination")
        XCTAssertTrue(view.contains(".navigationDestination(for: StellarAssetPage.self)"))
        XCTAssertFalse(view.contains(".navigationDestination(item:"), "no item destination beside the value one")
        XCTAssertGreaterThanOrEqual(view.components(separatedBy: "NavigationLink(value: ").count - 1, 2, "Top Tokens' and My Holdings' rows")
        XCTAssertTrue(view.contains("@State private var pages = NavigationPath()"), "type-erased: a page may push values of other types")
        XCTAssertTrue(view.contains(".sheet(isPresented: $showSearch, onDismiss: {"), "the pick is pushed once the search has closed")
        let pages = StellarHomeView.open("USDC", on: StellarHomeView.open("XLM", on: NavigationPath()))
        XCTAssertEqual(pages.count, 2, "the search's pick, pushed over what is there")
    }
}
