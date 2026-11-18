// Stellar's mark, name and Testnet badge, and a picker sheet's header. Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import SwiftUI

/// Stellar's mark: `logo-XLM`, its official white mark on a black disc, in the look of every logo's disc, which the ring
/// edges in dark mode. Decorative: the network's name is always beside it, or in the label of what holds it.
struct StellarMark: View {
    var size: CGFloat = 36

    var body: some View {
        Group {
            if let image = UIImage(named: StellarChain.markImage) {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                // Not bundled: the network's initial, as a coin with no logo shows letters.
                Text(verbatim: String(StellarChain.name.prefix(1)))
                    .font(.system(size: size * 0.42, weight: .bold, design: .rounded))
                    .foregroundStyle(.secondary)
            }
        }
        // `LogoDisc`'s look (Components.swift): a neutral plate, clipped round, under the faint ring that suits the
        // appearance; Smart Invert leaves the mark as it is.
        .frame(width: size, height: size)
        .background(Color(.tertiarySystemFill))
        .clipShape(Circle())
        .accessibilityIgnoresInvertColors()
        .overlay(Circle().strokeBorder(Color.logoRing, lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}

/// "Testnet", after Stellar's name wherever the network is named: Profile's Network row, a review's network line. The
/// look of `UnverifiedBadge`: the attention colour on a 14% capsule of it.
struct TestnetBadge: View {
    var body: some View {
        Self.name
            .font(.caption2.weight(.semibold))
            // One line at its own width, never wrapped or hyphenated ("Test-/net"): where it doesn't fit, the chip moves
            // it below the name instead.
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(Color.attention)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Color.attention.opacity(0.14), in: Capsule())
            .accessibilityLabel(Text(verbatim: Self.spoken))
    }

    /// The badge's word, as a catalog key: the one literal, for the badge here and onboarding's own badge alike.
    static var resource: LocalizedStringResource {
        LocalizedStringResource("Testnet", table: "Lite", comment: "[tight] A badge after the name Stellar: Stellar's test network, where balances have no value. One short word if possible")
    }

    /// The badge's word in the app's language.
    static var name: Text { Text(verbatim: liteTr(resource)) }

    /// What VoiceOver says for the badge, and after a test network's name wherever the badge follows it.
    static var spoken: String {
        liteTr(LocalizedStringResource("Test network", table: "Lite", comment: "VoiceOver: the spoken form of the Testnet badge after the name Stellar"))
    }
}

/// Stellar's name with its Testnet badge beside it; where that doesn't fit (the accessibility sizes), the badge goes on
/// its own line just below, and the name is never broken ("Stel / lar").
struct StellarNameLine: View {
    var body: some View {
        if StellarChain.isTestnet {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { name; TestnetBadge() }
                VStack(alignment: .leading, spacing: 4) { name; TestnetBadge() }
            }
        } else {
            name
        }
    }

    private var name: some View {
        Text(verbatim: StellarChain.name).font(.body.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
    }
}

/// The header of a picker-style sheet: a bold title on the left, an optional back button before it, and a round close
/// button on the right, each a 32 pt circle in a 44 pt target. The metrics of Perps' `sheetHeader` (PerpTradeView.swift),
/// which stays as it is: this is the network sheet's own copy, so the App Store build is untouched (ruling 1).
struct SheetHeader: View {
    private let title: Text?
    private let onBack: (() -> Void)?
    private let onClose: (() -> Void)?

    /// `title` nil: no title (Confirm and Setup). `onBack` nil: no back button. `onClose` nil: no close button.
    init(title: Text? = nil, onBack: (() -> Void)? = nil, onClose: (() -> Void)?) {
        self.title = title
        self.onBack = onBack
        self.onClose = onClose
    }

    var body: some View {
        HStack {
            if let onBack {
                circleButton("chevron.left", label: Text("Back"), action: onBack)
            }
            if let title {
                title.font(.title2.weight(.bold))
            }
            Spacer()
            if let onClose {
                circleButton("xmark", label: Text("Close", comment: "Closes this screen or sheet (a verb)"), action: onClose)
            }
        }
        .padding(.top, 20).padding(.horizontal, 20).padding(.bottom, 8)
    }

    private func circleButton(_ symbol: String, label: Text, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                .frame(width: 32, height: 32).background(Color(.tertiarySystemFill), in: Circle())
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
#endif
