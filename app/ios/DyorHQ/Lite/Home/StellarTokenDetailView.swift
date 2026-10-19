// A Stellar token's page (docs/DESIGN-stellar-parity.md §8.3, §13.3). Internal builds only (STELLAR_LITE).
// SEAM(WP-30): today's closest screens host the page until its port lands.
#if STELLAR_LITE
import DyorKit
import DyorLite
import StellarKit
import SwiftUI

/// The page of `asset` (a registry id, or a coin's contract), pushed. A DyorHQ Moment's coin has its own page
/// (`StellarMomentCoinView`), told apart by its market's answer; until the port lands, any other coin opens its own
/// launch page (the one the Launch tab, Portfolio and Activity open), and any other asset Swap buying it, the closest of
/// today's screens.
struct StellarTokenDetailView: View {
    let asset: String
    @Environment(\.stellarSession) private var session
    @Environment(\.stellarActions) private var actions
    /// A contract's market, once read: a Moment's coin opens its own page. Nil until read, and after a read that failed.
    @State private var market: StellarMarketDetail?
    @State private var checked = false

    init(asset: String) {
        self.asset = asset
    }

    var body: some View {
        if let session {
            if StrKey.isValid(.contract, asset) {
                if let market, market.isMomentCoin {
                    StellarMomentCoinView(coin: asset, detail: market)
                } else if checked {
                    StellarLaunchDetailView(token: asset)
                } else {
                    ProgressView().task(id: asset) {
                        market = try? await session.publicReads.market(asset)
                        checked = true
                    }
                }
            } else {
                LiteLegacyScreens.swap(session: session, buy: asset, chrome: chrome)
            }
        } else {
            ProgressView()
        }
    }

    /// The paused card's Switch to Monad.
    private var chrome: LiteChrome {
        LiteChrome(header: { _ in AnyView(EmptyView()) }, networkChip: { AnyView(EmptyView()) },
                   switchToMonad: { actions.switchToMonad() })
    }
}
#endif
