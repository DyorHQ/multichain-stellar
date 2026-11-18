// "◉ Stellar [Testnet]": the network a review or a page is about (docs/DESIGN-stellar-parity.md §8.1). Internal builds
// only (STELLAR_LITE).
#if STELLAR_LITE
import SwiftUI

/// Stellar's mark and name, with the Testnet badge on a test network: the review sheet's first section header, so every
/// Stellar transaction says which network it is on. The badge hangs off `StellarChain.isTestnet`, so a mainnet
/// build shows the name alone.
struct StellarNetworkLine: View {
    /// The mark grows with the name's text.
    @ScaledMetric(relativeTo: .footnote) private var markSize: CGFloat = 14

    var body: some View {
        HStack(spacing: 6) {
            StellarMark(size: markSize)
            Text(verbatim: StellarChain.name)
            if StellarChain.isTestnet { TestnetBadge() }
        }
        .accessibilityElement(children: .combine)
    }
}
#endif
