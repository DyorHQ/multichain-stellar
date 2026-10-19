// Stellar copy of ios/DyorHQ/Home/HomeView.swift HomeAction (42cd8c7 sha256:3e32e86f1b75)
// Stellar copy of ios/DyorHQ/Home/HomeView.swift TokenListRow (42cd8c7 sha256:3288ec203a87)
// Stellar copy of ios/DyorHQ/Home/HomeView.swift HoldingRow (42cd8c7 sha256:82ba4f912a22)
// Stellar copy of ios/DyorHQ/Home/HomeView.swift LaunchHoldingRow (42cd8c7 sha256:ec989ee1a371)
// Stellar copy of ios/DyorHQ/Home/HomeView.swift PositionSummaryRow (42cd8c7 sha256:5aedeb469e1d)
// Stellar copy of ios/DyorHQ/Home/HomeView.swift MomentHoldingRow (42cd8c7 sha256:e69fe20eac3c)
// Stellar copy of ios/DyorHQ/Home/HomeView.swift AllocationDonut (42cd8c7 sha256:482109effd1d)
// Stellar copy of ios/DyorHQ/Design/Components.swift ChangeBadge (42cd8c7 sha256:f82993ba2554)
// Stellar Home's building blocks: its tiles, the allocation ring, Top Tokens' rows and My Holdings' four tabs
// (docs/DESIGN-stellar-parity.md §8.2.2, §8.2.4, §8.2.5, §8.2.6). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import BigInt
import Charts
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// My Holdings' four tabs on Stellar, which the balance card's split names too: Monad's Spot, Launch and Moments, with
/// Earn in Perps' place, as the Earn tab sits in Trade's.
enum StellarHoldingCategory: String, CaseIterable, Identifiable {
    case spot, earn, launch, moments
    var id: String { rawValue }

    /// The category's name where four share Home's card, as Monad's `HoldingCategory` names its own: Earn's is a key of
    /// its own, short like the others.
    var label: String {
        switch self {
        case .spot: return HoldingCategory.spot.label
        case .earn: return liteTr(LocalizedStringResource("homeCategory.earn", defaultValue: "Earn", table: "StellarHome", comment: "[tight] Stellar Home, one of four categories sharing the card's width: a segment of My Holdings' switch and a label over the balance card's split. Lending XLM or USDC to earn interest, in the place Perps has on Monad"))
        case .launch: return HoldingCategory.launchpad.label
        case .moments: return HoldingCategory.moments.label
        }
    }

    /// The part of the account it shows, as Home reads it (`HomeReadState`): Earn is read in Perps' place.
    var part: HomeReadState.Part {
        switch self {
        case .spot: return .spot
        case .earn: return .perps
        case .launch: return .launch
        case .moments: return .moments
        }
    }
}

/// A Stellar asset's logo (`StellarTokenLogo`): chosen by its issuer (`classic`) or its uploaded art, its code giving only
/// the letters drawn when there is neither. Written through `init` because DyorKit's DyorCoinWiringTests refuses the text
/// of a symbol-keyed Monad logo call, which a direct call of this one's initializer reads as.
private func stellarLogo(code: String, classic: String?, image: String?, size: CGFloat) -> StellarTokenLogo {
    StellarTokenLogo.init(symbol: code, classic: classic, image: image, size: size)
}

/// One of Home's actions: an SF Symbol over a label, filling its share of the row. Faded while it can't be used
/// (Home not ready yet, or an account that can't sign on this iPhone), so the card above says why.
struct StellarHomeAction: View {
    let title: LocalizedStringKey
    let symbol: String
    let action: () -> Void
    /// One height for every symbol, so the tiles and their labels line up: Transfer's arrows stand taller.
    @ScaledMetric(relativeTo: .body) private var symbolHeight: CGFloat = 24
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.body.weight(.semibold)).frame(height: symbolHeight)
                Text(title).font(.caption).fontWeight(.medium).lineLimit(1).minimumScaleFactor(0.8)
            }
            .opacity(isEnabled ? 1 : 0.4)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .foregroundStyle(.primary)
    }
}

/// The allocation ring, as Monad's: a donut of the value split with a centered total and a legend of shares beside it.
/// Where the legend doesn't fit beside the ring whole, as at the accessibility text sizes, it goes under a ring grown
/// with the text: beside it at AX-XL, Monad's broke its labels and shares ("Launc / hpad", "97.5 / %") and its total ran
/// across the ring. Every label and share stays on one line, and the total stays in the ring's hole.
struct StellarAllocationDonut: View {
    typealias Segment = AllocationDonut.Segment

    let segments: [Segment]
    let total: Double
    /// The ring's size over the legend: Monad's, grown with the text up to `largestRing`.
    @ScaledMetric(relativeTo: .subheadline) private var grownRing: CGFloat = Self.ring
    /// What the total keeps clear of the hole's edge, grown with the text: a taller total meets the round edge sooner.
    @ScaledMetric(relativeTo: .caption2) private var totalMargin: CGFloat = Self.totalMargin

    /// The ring's size beside the legend, Monad's.
    static let ring: CGFloat = 128
    /// The largest the ring grows to over the legend.
    static let largestRing: CGFloat = 240
    /// The hole's part of the ring's width (the sectors' inner radius).
    static let hole: CGFloat = 0.66
    /// The smallest the total is drawn before it is cut, as a part of its size.
    static let totalMinimumScale: CGFloat = 0.5
    /// `totalMargin` at the default text size, where the total fits the 128 pt ring's hole as Monad's does.
    static let totalMargin: CGFloat = 8

    /// The width the total has in the hole of a ring `ring` wide, `margin` clear of its edge.
    static func totalWidth(ring: CGFloat, margin: CGFloat) -> CGFloat { ring * hole - margin }

    private var hasValue: Bool { total > 0 && segments.contains { $0.value > 0 } }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 20) {
                donut(Self.ring)
                legend
            }
            VStack(spacing: 16) {
                donut(min(grownRing, Self.largestRing))
                legend
            }
        }
    }

    private func donut(_ size: CGFloat) -> some View {
        Chart(hasValue ? segments : placeholder) { segment in
            SectorMark(angle: .value("Value", segment.value), innerRadius: .ratio(Self.hole), angularInset: 1.5)
                .cornerRadius(3)
                .foregroundStyle(segment.color)
        }
        .chartLegend(.hidden)
        .frame(width: size, height: size)
        .overlay {
            VStack(spacing: 1) {
                Text("Total").font(.caption2).foregroundStyle(.secondary)
                Text(PriceFormat.usdValue(total)).font(.subheadline.weight(.semibold)).monospacedDigit()
                    .minimumScaleFactor(Self.totalMinimumScale).lineLimit(1)
            }
            .frame(width: Self.totalWidth(ring: size, margin: totalMargin))
        }
    }

    /// Each share's dot, label and percent on one line where they fit, else the percent under the label.
    private var legend: some View {
        VStack(spacing: 10) {
            ForEach(segments) { segment in
                let label = Text(segment.label).font(.subheadline).lineLimit(1)
                let share = Text(NumberStyle.percent(hasValue ? segment.value / total * 100 : 0, fractionDigits: 1, signed: false))
                    .font(.subheadline.weight(.medium)).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        dot(segment.color)
                        label
                        Spacer(minLength: 8)
                        share
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            dot(segment.color)
                            label.minimumScaleFactor(0.7)
                        }
                        share.padding(.leading, 17)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func dot(_ color: Color) -> some View {
        Circle().fill(color).frame(width: 9, height: 9)
    }

    private var placeholder: [Segment] {
        segments.map { Segment(label: $0.label, value: 1, color: $0.color.opacity(0.28)) }
    }
}

/// A ranked market row for Top Tokens: rank, logo, code with its badge, name, the price and its 24h change ("New" for a
/// coin under a day old, which has none yet). The change stays on one line, written compactly (`StellarChangeBadge`),
/// and the code is always whole, its badge beside it where there is room and under it where there isn't
/// (`StellarCodeLine`): the name column takes the squeeze, and the row never grows wider than the card at any text size.
/// At the accessibility text sizes the price and its change go under the name (`stacks`): beside them the code and the
/// price were cut to a letter and "$0…".
struct StellarTokenListRow: View {
    let rank: Int
    let row: StellarMarketRow
    /// The rank column's width (`StellarHomeView.rankWidth`).
    let rankWidth: CGFloat
    @Environment(\.dynamicTypeSize) private var typeSize

    private static let spacing: CGFloat = 12
    private static let logoSize: CGFloat = 34

    /// Where the row's text starts, for the divider under it: rank, gap, logo, gap (74 pt at the default text size).
    static func textInset(rankWidth: CGFloat) -> CGFloat { rankWidth + spacing + logoSize + spacing }

    /// Whether the price and its change go under the code and name, at `typeSize`: at the accessibility sizes.
    static func stacks(_ typeSize: DynamicTypeSize) -> Bool { typeSize.isAccessibilitySize }

    var body: some View {
        Group {
            if Self.stacks(typeSize) {
                HStack(alignment: .top, spacing: Self.spacing) {
                    rankText
                    logo
                    VStack(alignment: .leading, spacing: 4) {
                        names
                        // The price and its change, side by side where they fit, else one under the other.
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) { price; change }
                            VStack(alignment: .leading, spacing: 4) { price; change }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                HStack(spacing: Self.spacing) {
                    rankText
                    logo
                    names
                    Spacer(minLength: 8)
                    price.layoutPriority(1) // the price keeps its width; the name truncates first
                    change
                }
            }
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var rankText: some View {
        Text(verbatim: "\(rank)").font(.footnote.monospacedDigit()).foregroundStyle(.tertiary).frame(width: rankWidth, alignment: .center)
    }

    private var logo: some View {
        stellarLogo(code: row.code, classic: row.classic, image: row.image, size: Self.logoSize)
    }

    private var names: some View {
        VStack(alignment: .leading, spacing: 1) {
            StellarCodeLine(code: row.code, badge: StellarTokenBadge.kind(badges: row.badges, verified: row.verified, code: row.code))
            Text(verbatim: row.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private var price: some View {
        USDText(price: row.priceUsd, font: .subheadline.weight(.medium))
    }

    private var change: some View {
        Group {
            if row.isNew {
                StellarTokenBadge(.new)
            } else {
                StellarChangeBadge(value: row.change24hPercent)
            }
        }
        .lineLimit(1)
        .fixedSize()
    }
}

/// A code and its badge, as Monad's rows show a symbol's badge beside it: the code always whole, and beside it the badge
/// in full, else cut to the room left ("DyorHQ L…", "Dyor…"); where not even "Dyor…" fits, the badge goes under the
/// code, whole where the column holds it. A badge is never left out: on 2026-10-19 every launch row of Top Tokens beside
/// a dust price and its change lost its "DyorHQ Launch" (TESLA, WPHBR, WX39780), which My Holdings showed. Never a hard
/// width that squeezes the code to a letter or pushes the row past its card. A warning (Unverified, a look-alike) is
/// never cut beside the code: it goes under it whole. A code longer than its column shrinks a little before it is cut,
/// so a ten-character ticker beside a dust price reads whole ("QALIVE337", never "QALIVE3…").
struct StellarCodeLine: View {
    let code: String
    let badge: StellarTokenBadge.Kind?
    /// The narrowest a badge is cut to beside the code: its first letters, "Dyor…", at the default text size.
    @ScaledMetric(relativeTo: .caption2) private var minimumBadgeWidth: CGFloat = Self.minimumBadgeWidth

    /// `minimumBadgeWidth` at the default text size.
    static let minimumBadgeWidth: CGFloat = 44

    var body: some View {
        if let badge {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { codeText; StellarTokenBadge(badge) }
                if !Self.isWarning(badge) {
                    // Fits where the code and the narrowest badge do (its ideal width is that minimum); laid out, the
                    // code keeps its width and the badge takes the rest of the line, cut to it.
                    HStack(spacing: 6) {
                        codeText.layoutPriority(1)
                        StellarTokenBadge(badge).frame(minWidth: minimumBadgeWidth, idealWidth: minimumBadgeWidth, alignment: .leading)
                    }
                }
                // No room beside the code: the badge under it, cut only where the column is narrower than the badge.
                VStack(alignment: .leading, spacing: 2) { codeText; StellarTokenBadge(badge) }
            }
        } else {
            codeText
        }
    }

    /// The smallest a code is drawn before it is cut, as a part of its size.
    static let codeMinimumScale: CGFloat = 0.75

    private var codeText: some View {
        Text(verbatim: code).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(Self.codeMinimumScale)
    }

    /// A badge that warns about the asset, which a row never cuts beside its code.
    static func isWarning(_ badge: StellarTokenBadge.Kind) -> Bool {
        switch badge {
        case .unverified, .imitation: true
        case .launch, .moment, .testAsset, .new: false
        }
    }
}

/// Monad's 24h change capsule, written compactly so it never needs a second line: two decimals under 100%, whole percents
/// from there ("+775%"), and thousands past 10,000% ("+12K%").
struct StellarChangeBadge: View {
    let value: Double?

    var body: some View {
        if let raw = value {
            let value = abs(raw) < 0.005 ? 0 : raw
            Text(verbatim: Self.text(value))
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background((value < 0 ? Color.negative : value > 0 ? Color.positive : Color.secondary).opacity(0.14), in: Capsule())
                .foregroundStyle(value < 0 ? Color.negative : value > 0 ? Color.positive : Color.secondary)
        }
    }

    /// The change in percent as the capsule writes it: "+2.01%", "−0.30%", "+775%", "+12K%".
    static func text(_ percent: Double) -> String {
        guard percent.isFinite else { return "—" }
        let size = abs(percent)
        if size < 100 { return NumberStyle.percent(percent) }
        if size < 10_000 { return NumberStyle.percent(percent, fractionDigits: 0) }
        let sign = percent < 0 ? "−" : "+"
        return "\(sign)\(NumberStyle.number(size, compact: true))%"
    }
}

/// A Spot holding, as Monad's Spot rows show every token in the wallet: logo, code with its badge (a DyorHQ coin's
/// DyorHQ Launch or DyorHQ Moment, Blend's test USDC, an Unverified classic asset) and the amount; its value, price and
/// 24h change. A Moment's coin is the coins in the account, at its pool's price, with its coin's 24h change (none in its
/// first day after graduation).
struct StellarHoldingRow: View {
    let asset: StellarPortfolioModel.Asset

    var body: some View {
        HStack(spacing: 12) {
            stellarLogo(code: asset.code, classic: classic, image: image, size: 34)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(verbatim: asset.code).font(.subheadline.weight(.semibold))
                    badge
                }
                // An amount with its code, nothing to translate: shown as it is, never the key "%@ %@".
                Text(verbatim: "\(StellarFormat.units(balance, decimals: decimals, compact: true)) \(asset.code)")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 1) {
                USDText(value: asset.valueUsd, font: .subheadline.weight(.medium))
                // Always the per-unit price next to the 24h change, even for a small balance.
                HStack(spacing: 5) {
                    USDText(price: price, font: .caption2).foregroundStyle(.secondary)
                    ChangeText(value: asset.change24hPercent, style: .caption2)
                }
            }
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    /// A launch coin's badge: DyorHQ Launch, or the server's warning for a look-alike someone sent the account, naming
    /// what it reads as, as the search and Swap show it.
    static func badge(of coin: StellarHoldings.LaunchHolding) -> StellarTokenBadge.Kind {
        StellarTokenBadge.kind(badges: coin.lookAlike == true ? ["launch", "lookAlike"] : ["launch"], verified: coin.lookAlike != true,
                               code: coin.symbol, imitates: coin.imitates) ?? .launch
    }

    /// A DyorHQ coin's badge as Monad's rows show it, or what the server says of an asset.
    @ViewBuilder private var badge: some View {
        switch asset {
        case .spot(let row):
            if let badge = StellarTokenBadge.kind(badges: row.badges, verified: row.verified, code: row.code) { StellarTokenBadge(badge) }
        case .coin(let coin):
            StellarTokenBadge(Self.badge(of: coin))
        case .momentCoin:
            TokenBadgeView(.dyorMoment)
        }
    }

    private var classic: String? {
        if case .spot(let row) = asset { return row.classic }
        return nil
    }

    /// A DyorHQ coin's art: a launch's, a Moment's picture.
    private var image: String? {
        switch asset {
        case .spot: return nil
        case .coin(let coin): return coin.image
        case .momentCoin(let moment): return moment.image
        }
    }

    private var balance: String {
        switch asset {
        case .spot(let row): return row.balance
        case .coin(let coin): return coin.balance
        case .momentCoin(let moment): return moment.balance
        }
    }

    private var decimals: Int {
        if case .spot(let row) = asset { return row.decimals }
        return StellarFormat.decimals
    }

    private var price: Double? {
        switch asset {
        case .spot(let row): return row.priceUsd
        case .coin(let coin): return coin.priceUsd
        case .momentCoin(let moment): return moment.priceUsd
        }
    }
}

/// A launch coin the account holds: its artwork, the amount, and its value at the coin's price, then how far its curve
/// is toward graduation, or where it is past it.
struct StellarLaunchHoldingRow: View {
    let coin: StellarHoldings.LaunchHolding

    var body: some View {
        HStack(spacing: 12) {
            StellarArtwork(symbol: coin.symbol, image: coin.image, pointSize: 34)
                .frame(width: 34, height: 34)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: coin.symbol).font(.subheadline.weight(.semibold))
                Text(verbatim: "\(StellarFormat.units(coin.balance, compact: true)) \(coin.symbol)")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 1) {
                USDText(value: coin.valueUsd, font: .subheadline.weight(.medium))
                phase.font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    /// On its curve: how far toward graduation; past it, the phase as Monad's launch rows name it.
    private var phase: Text {
        switch coin.phase {
        case "graduated": return Text(verbatim: LaunchPhase.graduated.title)
        case "completed": return Text(verbatim: LaunchPhase.migrating.title)
        default: return Text("\(Self.percent(coin))% to graduation")
        }
    }

    /// The whole percent toward graduation, floored, so that 99.6% doesn't read 100% before the curve is full.
    static func percent(_ coin: StellarHoldings.LaunchHolding) -> Int {
        guard coin.phase == "curve" else { return 100 }
        guard coin.progress.isFinite else { return 0 }
        return min(99, max(0, Int((coin.progress * 100).rounded(.down))))
    }
}

/// An Earn position: no logo (as Monad's perps rows have none), the asset with its supply rate, the amount supplied, and
/// what it has earned in dollars, unknown ("—") in the public view, which has none of DyorHQ's records.
struct StellarEarnPositionRow: View {
    let position: EarnPosition
    /// Blend's markets as last read, which price the earnings.
    @Environment(\.stellarSession) private var session

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: position.code).font(.subheadline.weight(.semibold))
                    if let apy = position.supplyApyPercent {
                        Text("\(NumberStyle.percent(apy, signed: false)) APY", tableName: "StellarHome", comment: "[tight] Stellar Home, My Holdings' Earn tab: a chip with the yearly rate a position earns. %@ is a percentage (3.10%). APY: annual percentage yield")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.brand.opacity(0.15), in: Capsule())
                            .foregroundStyle(Color.brand)
                    }
                }
                Text("\(StellarFormat.units(position.supplied, compact: true)) \(position.code) supplied", tableName: "StellarHome", comment: "Stellar Home, My Holdings' Earn tab, under a position: how much is lent. The values are an amount (1,250.5), then the asset's code (XLM), never translated")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 1) {
                if let earned = Self.earnedUsd(position, markets: session?.store?.earnMarkets ?? []) {
                    Text(PriceFormat.usdValue(earned, signed: true))
                        .font(.subheadline.weight(.medium)).monospacedDigit()
                        .foregroundStyle(earned < 0 ? Color.negative : earned > 0 ? Color.positive : Color.primary)
                } else {
                    Text(verbatim: "—").font(.subheadline.weight(.medium)).foregroundStyle(.tertiary)
                }
                Text("Earned", tableName: "StellarHome", comment: "[tight] Stellar Home, My Holdings' Earn tab: under the interest a position has earned so far, in dollars").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    /// What the position has earned, in dollars at its market's price; nil when DyorHQ has no record of it (the public
    /// view), when the record misses a deposit, or nothing prices it: Earn's own figure (`StellarEarnModel.earnedUsd`).
    static func earnedUsd(_ position: EarnPosition, markets: [EarnMarket]) -> Double? {
        StellarEarnModel.earnedUsd(position, market: StellarEarnModel.market(of: position, in: markets))
    }
}

/// A Moment the account has a stake in, as Monad's Moments rows show one: its picture, its title, its editions and, for a
/// v2 Moment, its coins (held and owed); then what they are worth at its pool's price, or "Not trading yet" before it
/// graduates, over its phase. A retired v1 Moment has no coin and no market: "No market", over whether its window is
/// still open, once the Moment's board row says.
struct StellarMomentHoldingRow: View {
    let row: StellarHomeModel.MomentHolding

    var body: some View {
        HStack(spacing: 12) {
            StellarMomentArtwork(image: row.image, name: row.title ?? "#\(row.momentId)")
                .frame(width: 34, height: 34)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                title.font(.subheadline.weight(.semibold)).lineLimit(1)
                Group {
                    if let coins = row.coins {
                        // Monad's line: the editions, then the coins with their ticker, shown as they are.
                        Text(verbatim: "\(tr("\(row.editions) editions")) · \(StellarFormat.units(Self.coins(coins).description, compact: true)) \(coins.symbol)")
                    } else {
                        Text("\(row.editions) editions")
                    }
                }
                .font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 1) {
                if let coins = row.coins {
                    if Self.isNotTradingYet(coins) {
                        Text("Not trading yet").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    } else {
                        USDText(value: coins.valueUsd, font: .subheadline.weight(.medium))
                    }
                    phase(coins).font(.caption2).foregroundStyle(coins.state == "graduated" ? Color.positive : .secondary)
                } else {
                    Text("No market", tableName: "StellarHome", comment: "[tight] Stellar Home, My Holdings' Moments tab, where a value would be: a Stellar Moment's editions have no market, so no price")
                        .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    if let state = row.state {
                        (state.isCollecting
                            ? Text("Open", tableName: "StellarHome", comment: "[tight] Stellar Home, My Holdings' Moments tab: the Moment's collecting window is open, so editions can still be collected (an adjective)")
                            : Text("Closed", tableName: "StellarHome", comment: "[tight] Stellar Home, My Holdings' Moments tab: the Moment's collecting window has closed or it sold out, so no more editions can be collected (an adjective)"))
                            .font(.caption2).foregroundStyle(state.isCollecting ? Color.positive : .secondary)
                    }
                }
            }
        }
        .padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    private var title: Text {
        if let name = row.title { return Text(verbatim: name) }
        return Text("Moment #\(row.momentId)", tableName: "StellarHome", comment: "Stellar Home, My Holdings' Moments tab: a Moment with no title, named by its number. %lld is the number")
    }

    /// Monad's phase line: graduated, expired, or how far it is toward graduation.
    private func phase(_ coins: StellarHoldings.MomentHolding) -> Text {
        switch coins.state {
        case "graduated": return Text("Graduated")
        case "expired": return Text("Expired")
        default: return Text("\(Self.percent(coins))% to graduation")
        }
    }

    /// The Moment's coins the row counts, as Monad's do: those in the account and those still owed, in base units.
    static func coins(_ coins: StellarHoldings.MomentHolding) -> BigUInt {
        (BigUInt(coins.balance) ?? 0) + (BigUInt(coins.owed) ?? 0)
    }

    /// Not graduated and not expired: its coins have no market yet (Monad's `isNotTradingYet`).
    static func isNotTradingYet(_ coins: StellarHoldings.MomentHolding) -> Bool {
        coins.state != "graduated" && coins.state != "expired"
    }

    /// The whole percent toward graduation, floored, so that 99.6% doesn't read 100% before it completes; 100 once it did.
    static func percent(_ coins: StellarHoldings.MomentHolding) -> Int {
        guard coins.state == "collecting" else { return 100 }
        guard coins.progress.isFinite else { return 0 }
        return min(99, max(0, Int((coins.progress * 100).rounded(.down))))
    }
}
#endif
