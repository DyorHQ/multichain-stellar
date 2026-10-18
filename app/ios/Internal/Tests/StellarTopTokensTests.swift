// Stellar Home's Top Tokens (docs/DESIGN-stellar-parity.md §8.2.5, §11): a row never grows past its card at any text
// size, its code stays whole beside its badge, and a tab with no row says why.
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

    /// The code is always whole: its badge shows in full where it fits, cut to its first word and a letter ("DyorHQ L…")
    /// where only that fits, and is left out where even that doesn't. A warning is never left out: the code gives way.
    func testTheCodeStaysWholeAndItsBadgeTakesWhatIsLeft() {
        func line(_ badge: StellarTokenBadge.Kind) -> some View {
            StellarCodeLine(code: "WP45ICON", badge: badge).environment(\.dynamicTypeSize, .large)
        }
        let code = width(Text(verbatim: "WP45ICON").font(.subheadline.weight(.semibold)).environment(\.dynamicTypeSize, .large))
        let compact: CGFloat = 6 + 66
        XCTAssertGreaterThan(width(line(.launch)), code + compact, "room for all of it: the badge in full")
        XCTAssertEqual(width(line(.launch), code + compact + 1), code + compact, accuracy: 0.5, "the badge cut to \"DyorHQ L…\"")
        XCTAssertEqual(width(line(.launch), code + 30), code, accuracy: 0.5, "no room for the badge: the code alone, whole")
        let warned = width(line(.unverified), code + 30)
        XCTAssertGreaterThan(warned, code + 6, "a warning stays beside the code, which gives way to it")
        XCTAssertLessThanOrEqual(warned, code + 30.5)
        XCTAssertTrue(StellarCodeLine.isWarning(.imitation("USDC")))
        XCTAssertFalse(StellarCodeLine.isWarning(.moment))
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
}
