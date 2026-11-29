// The Stellar section's tab bar (docs/DESIGN-stellar-parity.md §3.6). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import SwiftUI

/// The app's tab bar: Home · Swap · Earn · Launch (`StellarTab`, in its order). The router keeps the selection
/// (`Router.stellarTab`), so the side menu and a notification open a tab. Disperse opens over the tabs
/// (`StellarDisperseCover`), from Home. `StellarAppRoot` shows it once the account is set up, with the covers above it.
///
/// Home shows at once. The other tabs need the account's figures: until the session is ready they rest
/// (`StellarRestingTab`). Nothing on Stellar locks (decision 6): an account set up on this iPhone is ready at once, with
/// or without a session. Each time it appears it looks again, without a prompt, at a session that isn't ready or mid-run
/// (`resumeAtLaunch()`), and a ready one reads its figures again.
struct StellarRootView: View {
    let session: LiteSession
    @Environment(Router.self) private var router

    var body: some View {
        @Bindable var router = router
        TabView(selection: $router.stellarTab) {
            ForEach(StellarTab.allCases) { tab in
                Tab(tab.title, systemImage: tab.symbol, value: tab) { content(tab) }
            }
        }
        .sensoryFeedback(.selection, trigger: router.stellarTab)
        .task {
            await session.resumeAtLaunch()
            if session.home == .ready { await session.store?.refreshAll() }
        }
    }

    /// Each tab's screen: Home at once, the others once the account's figures are in.
    @ViewBuilder
    private func content(_ tab: StellarTab) -> some View {
        switch tab {
        case .home: StellarHomeView()
        case .swap: resting { StellarSwapView() }
        case .earn: resting { StellarEarnView() }
        case .launch: resting { StellarLaunchpadView() }
        }
    }

    /// A tab that needs the account's figures: itself once the session is ready, else what it rests on.
    @ViewBuilder
    private func resting<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if session.figuresReady {
            content()
        } else {
            StellarRestingTab(session: session)
        }
    }
}

extension LiteSession {
    /// The account's figures are in: the session is ready, with its store. Until then Swap, Earn, Launch and Disperse
    /// rest (`StellarRestingTab`).
    var figuresReady: Bool { home == .ready && store != nil }
}

/// Swap, Earn, Launch or Disperse while the session is paused or still opening: why it is paused, with Try again, or a
/// spinner. There is no locked state (decision 6).
struct StellarRestingTab: View {
    let session: LiteSession
    @Environment(\.stellarActions) private var actions

    var body: some View {
        switch session.home {
        case .paused(let failure):
            ContentUnavailableView {
                Label {
                    Text(verbatim: LiteErrorText.describe(failure))
                } icon: {
                    Image(systemName: "pause.circle")
                }
            } actions: {
                if failure.canRetry {
                    PrimaryButton(title: Text("Try again", tableName: "StellarShell", comment: "A button while DyorHQ on Stellar is paused or couldn't be reached: looks again")) {
                        Task { await actions.retry() }
                    }
                    .fixedSize()
                }
            }
        case .loading, .ready:
            ProgressView()
                .controlSize(.large)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
#endif
