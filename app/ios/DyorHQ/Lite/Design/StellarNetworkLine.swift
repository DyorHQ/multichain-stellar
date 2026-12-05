// "◉ Stellar [Testnet]": the network a review or a page is about (docs/DESIGN-stellar-parity.md §8.1). Internal builds
// only (STELLAR_LITE).
#if STELLAR_LITE
import SwiftUI

/// Stellar's mark and name, with the network's badge: the review sheet's first section header, so every Stellar
/// transaction says which network it is on. Testnet's badge in the attention colour; Mainnet's in the secondary one
/// (`StellarChain.isTestnet`).
struct StellarNetworkLine: View {
    /// The mark grows with the name's text.
    @ScaledMetric(relativeTo: .footnote) private var markSize: CGFloat = 14

    var body: some View {
        HStack(spacing: 6) {
            StellarMark(size: markSize)
            Text(verbatim: StellarChain.name)
            if StellarChain.isTestnet { TestnetBadge() } else { MainnetBadge() }
        }
        .accessibilityElement(children: .combine)
    }
}

/// "Mainnet", after Stellar's name where a review names the network: the look of `TestnetBadge`, in the secondary colour.
struct MainnetBadge: View {
    var body: some View {
        Text(verbatim: liteTr(StellarNetworkPill.mainnetResource))
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Color.secondary.opacity(0.14), in: Capsule())
    }
}
#endif
