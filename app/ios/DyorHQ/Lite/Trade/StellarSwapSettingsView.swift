// Swap's setting on Stellar: the expert override for a buy with a very high price impact (DESIGN-stellar-native §3.7).
// Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import SwiftUI

/// Trading Preferences on Stellar: one switch, off by default and kept on this iPhone, that lets a buy go through above
/// the price-impact block. Such a buy still asks to be held to confirm, and the build tells the server it was allowed.
struct StellarSwapSettingsView: View {
    @AppStorage(StellarSwapImpact.overrideKey) private var allowHighImpact = false

    var body: some View {
        List {
            Section {
                Toggle(isOn: $allowHighImpact) {
                    Text("Allow High Price Impact Buys", tableName: "StellarSwap", comment: "[tight] Trading Preferences on Stellar: a switch, off by default, that lets a swap buying with XLM or USDC go through when it would move the price more than the app normally allows")
                }
            } footer: {
                Paragraph(LocalizedStringResource("Lets a buy go through when it would move the price more than \(NumberStyle.basisPoints(StellarSwapImpact.blockBps)). It still asks you to hold to confirm. Selling is never blocked.", table: "StellarSwap", comment: "Trading Preferences on Stellar, under the high price impact switch. The value is a percentage (15%)"))
            }
        }
        .navigationTitle(tr("Trading Preferences"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
