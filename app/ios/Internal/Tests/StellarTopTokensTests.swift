// Stellar Home's Top Tokens (docs/DESIGN-stellar-parity.md §8.2.5, §11): a row never grows past its card at any text
// size, its code stays whole with its badge beside it or under it, a tab with no row says why, and every row opens its
// token page. Also Home's balance card and allocation ring at the accessibility sizes (§8.2.2, §8.2.4).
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
        fitted(view, width).width
    }

    /// The size `view` takes when offered `width`.
    private func fitted(_ view: some View, _ width: CGFloat) -> CGSize {
        UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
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

    /// The code is always whole and its badge always shows: in full beside the code where it fits, cut to the room left
    /// beside it where only part of it does, down to "Dyor…", and under the code where not even that fits. A warning is
    /// never cut beside the code: it goes under it, whole.
    func testTheCodeStaysWholeAndItsBadgeIsBesideItOrUnderIt() {
        func line(_ badge: StellarTokenBadge.Kind?) -> some View {
            StellarCodeLine(code: "WP45ICON", badge: badge).environment(\.dynamicTypeSize, .large)
        }
        let code = width(Text(verbatim: "WP45ICON").font(.subheadline.weight(.semibold)).environment(\.dynamicTypeSize, .large))
        let full = width(StellarTokenBadge(.launch).environment(\.dynamicTypeSize, .large))
        let narrowest = 6 + StellarCodeLine.minimumBadgeWidth
        let oneLine = height(line(nil))
        XCTAssertEqual(width(line(.launch)), code + 6 + full, accuracy: 0.5, "room for all of it: the badge in full")
        for room in [narrowest, narrowest + 10, 6 + full - 1] {
            let cut = fitted(line(.launch), code + room)
            XCTAssertGreaterThanOrEqual(cut.width, code + narrowest - 0.5, "the badge, cut to the \(room - 6) pt left beside the code")
            XCTAssertLessThanOrEqual(cut.width, code + room + 0.5, "never wider than the room")
            XCTAssertEqual(cut.height, oneLine, accuracy: 0.5, "on the code's line")
        }
        for room in [narrowest - 1, 30, 0] {
            let under = fitted(line(.launch), code + room)
            XCTAssertGreaterThan(under.height, oneLine + 5, "no room for \"Dyor…\" beside the code (\(room) pt): the badge under it")
            XCTAssertLessThanOrEqual(under.width, code + room + 0.5, "never wider than the room")
        }
        XCTAssertEqual(width(line(.launch), code + narrowest - 1), full, accuracy: 0.5, "whole under the code, which is narrower")
        // A warning is never cut: where it doesn't fit beside the code whole, it goes under it whole.
        let warning = width(StellarTokenBadge(.unverified).environment(\.dynamicTypeSize, .large))
        let warned = fitted(line(.unverified), code + 6 + warning - 1)
        XCTAssertGreaterThan(warned.height, oneLine + 5, "under the code")
        XCTAssertEqual(warned.width, max(code, warning), accuracy: 0.5, "the code and the warning, each whole")
        XCTAssertTrue(StellarCodeLine.isWarning(.imitation("USDC")))
        XCTAssertFalse(StellarCodeLine.isWarning(.launch))
    }

    /// Every launch row of Top Tokens shows its badge, laid out in the row: beside its code where the row leaves room, and
    /// under it, the row a line taller, where it doesn't, at every text size. On 2026-10-19 at the default text size
    /// TESLA, WPHBR, WX39780 and WX42743 lost "DyorHQ Launch" beside a dust price and its change, and at AX-XL all but
    /// TESLA did, while My Holdings showed it: the code line was only ever measured on its own.
    func testEveryLaunchRowShowsItsBadge() throws {
        for size in [DynamicTypeSize.large, .xxxLarge, .accessibility1, .accessibility3, .accessibility5] {
            let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
            let rank = UIFontMetrics(forTextStyle: .footnote).scaledValue(for: 16, compatibleWith: traits)
            func row(_ market: StellarMarketRow) -> some View {
                StellarTokenListRow(rank: 6, row: market, rankWidth: rank).environment(\.dynamicTypeSize, size)
            }
            for code in ["TESLA", "WPHBR", "WX39780", "WX42743", "QT"] {
                for isNew in [false, true] {
                    let change = isNew ? nil : -0.0109
                    let launch = try market("C\(code)", code: code, price: 0.000000383, change: change, badges: ["launch"], isNew: isNew)
                    let plain = try market("C\(code)", code: code, price: 0.000000383, change: change, badges: [], isNew: isNew)
                    let label = "\(code)\(isNew ? " (New)" : "") at \(size)"
                    // The room the row gives its code line: its whole text column at the accessibility sizes, else the
                    // card less what the rest of the row takes.
                    let codeText = width(Text(verbatim: code).font(.subheadline.weight(.semibold)).environment(\.dynamicTypeSize, size))
                    let name = width(Text(verbatim: plain.name).font(.caption).environment(\.dynamicTypeSize, size))
                    let room = StellarTokenListRow.stacks(size) ? card - StellarTokenListRow.textInset(rankWidth: rank)
                        : card - (width(row(plain)) - max(codeText, name))
                    let alone = fitted(StellarCodeLine(code: code, badge: nil).environment(\.dynamicTypeSize, size), room)
                    let line = fitted(StellarCodeLine(code: code, badge: .launch).environment(\.dynamicTypeSize, size), room)
                    let grown = height(row(launch), card) - height(row(plain), card)
                    if line.height > alone.height + 5 {
                        XCTAssertGreaterThan(grown, 5, "\(label): the row holds the badge under the code")
                    } else {
                        XCTAssertGreaterThanOrEqual(line.width, alone.width + 6 + StellarCodeLine.minimumBadgeWidth - 0.5, "\(label): beside the code")
                        XCTAssertEqual(grown, 0, accuracy: 0.5, "\(label): on the code's line")
                    }
                    if size == .large, !isNew, code != "QT" {
                        XCTAssertGreaterThan(grown, 5, "\(label): beside a dust price and its change, under the code")
                    }
                }
            }
        }
    }

    /// The allocation ring reads whole at every text size: beside its legend, as Monad's, where every label and share
    /// fits there on one line, else over the legend, grown with the text; and the total always in the ring's hole. On
    /// 2026-10-19 at AX-XL the legend read "Launc / hpad", "Mo- / ment / s" and "97.5 / %", and "$2,096.97" ran across
    /// the ring.
    func testTheAllocationRingReadsWholeAtEveryTextSize() throws {
        let segments: [StellarAllocationDonut.Segment] = [
            .init(label: tr("Spot"), value: 2_044.62, color: .allocationSpot),
            .init(label: MenuItem.earnTitle, value: 35.65, color: .allocationPerps),
            .init(label: tr("Launchpad"), value: 18.87, color: .allocationLaunchpad),
        ]
        let total = 2_099.14
        XCTAssertEqual(height(StellarAllocationDonut(segments: segments, total: total).environment(\.dynamicTypeSize, .large), card),
                       StellarAllocationDonut.ring, accuracy: 0.5, "at the default text size, Monad's ring beside its legend")
        for size in [DynamicTypeSize.large, .xxLarge, .xxxLarge, .accessibility1, .accessibility3, .accessibility5] {
            let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
            let grown = min(UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: StellarAllocationDonut.ring, compatibleWith: traits),
                            StellarAllocationDonut.largestRing)
            let donut = StellarAllocationDonut(segments: segments, total: total).environment(\.dynamicTypeSize, size)
            let laid = fitted(donut, card)
            XCTAssertLessThanOrEqual(laid.width, card + 1, "\(size): within the card")
            // Beside the legend where the ring and the legend's whole lines fit the card (their ideal width), else over it.
            let beside = width(donut) <= card
            if size.isAccessibilitySize { XCTAssertFalse(beside, "\(size): no room beside the ring") }
            let line = height(Text(verbatim: "Launchpad").font(.subheadline).environment(\.dynamicTypeSize, size))
            if beside {
                XCTAssertLessThan(laid.height, grown + 16, "\(size): the ring beside its legend")
            } else {
                XCTAssertGreaterThanOrEqual(laid.height, grown + 16 + CGFloat(segments.count) * line + CGFloat(segments.count - 1) * 10 - 1,
                                            "\(size): the grown ring over its legend")
            }
            // Each label and share whole on one line: the dot and its gap, the label, and the share beside it or under it.
            let share = width(Text(verbatim: NumberStyle.percent(100, fractionDigits: 1, signed: false)).font(.subheadline.weight(.medium))
                .monospacedDigit().environment(\.dynamicTypeSize, size))
            let legend = beside ? card - StellarAllocationDonut.ring - 20 : card
            for segment in segments {
                let label = width(Text(segment.label).font(.subheadline).environment(\.dynamicTypeSize, size))
                XCTAssertLessThanOrEqual(17 + label + (beside ? 8 + share : 0), legend + 0.5, "\(size): \(segment.label) whole")
            }
            XCTAssertLessThanOrEqual(17 + share, legend + 0.5, "\(size): the share whole")
            // The total in the ring's hole, shrunk at most to its smallest: its width fits the hole where the bottom of its
            // line meets the round edge, under "Total". On 2026-10-19, before the margin grew with the text, "$2,096.97"
            // touched the edge at AX-XL.
            let ring = beside ? StellarAllocationDonut.ring : grown
            let margin = UIFontMetrics(forTextStyle: .caption2).scaledValue(for: StellarAllocationDonut.totalMargin, compatibleWith: traits)
            let room = StellarAllocationDonut.totalWidth(ring: ring, margin: margin)
            let amountText = Text(PriceFormat.usdValue(total)).font(.subheadline.weight(.semibold)).monospacedDigit()
                .environment(\.dynamicTypeSize, size)
            let amount = width(amountText)
            XCTAssertLessThanOrEqual(amount * StellarAllocationDonut.totalMinimumScale, room, "\(size): the total fits the hole")
            let scale = min(1, room / amount)
            let block = height(Text("Total").font(.caption2).environment(\.dynamicTypeSize, size)) + 1 + height(amountText) * scale
            let radius = ring * StellarAllocationDonut.hole / 2
            let chord = 2 * (radius * radius - block * block / 4).squareRoot()
            XCTAssertLessThanOrEqual(room, chord + 0.5, "\(size): the total's line inside the round hole")
        }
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
