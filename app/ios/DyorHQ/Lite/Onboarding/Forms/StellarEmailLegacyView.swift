// The email account's older flows (the approved "Trailhead" spec), opened from Sign in with email: the check of an
// account made before September 24, 2026, with the email and password filled in, and the password reset, with the
// email filled in. Both run inside the app's own email screen (`EmailPasswordView`), with its own text. When the check
// finds the account's first wallet still holding funds, which this version can't move, the screen says so instead of
// offering a log-in to that wallet: it has no Stellar key, so it would only end on Blocked. Internal builds only
// (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import SwiftUI

/// Which older flow to open, and what it starts with.
enum StellarEmailLegacyEntry {
    case olderAccount(email: String, password: String)
    case reset(email: String)
}

/// The app's email screen, opened on `entry`'s flow; or why the account can't be opened here.
struct StellarEmailLegacyView: View {
    private let entry: StellarEmailLegacyEntry
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The older account check found the account's first wallet still funded.
    @State private var fundsLeftBehind = false

    init(entry: StellarEmailLegacyEntry) {
        self.entry = entry
    }

    var body: some View {
        Group {
            if fundsLeftBehind {
                StellarFundsLeftBehindView()
                    .transition(.opacity)
            } else {
                EmailPasswordView(path: .constant([]), entry: emailEntry)
                    .transition(.opacity)
            }
        }
        // Back shows its chevron only, as on the screens pushed from Landing.
        .toolbarRole(.editor)
    }

    /// `entry` as the app's email screen takes it.
    private var emailEntry: EmailPasswordView.Entry {
        switch entry {
        case .olderAccount(let email, let password):
            .olderAccount(email: email, password: password, onFundedLegacy: { [reduceMotion] in
                withAnimation(OnboardingMotion.settle(reduceMotion)) { fundsLeftBehind = true }
            })
        case .reset(let email):
            .reset(email: email)
        }
    }
}

/// The account's first wallet, from before September 24, 2026, still holds funds this version can't move. Said at
/// once to VoiceOver, which moves to it; Back returns to Sign in with email.
private struct StellarFundsLeftBehindView: View {
    @AccessibilityFocusState private var focused: Bool

    var body: some View {
        OnboardingStepScaffold(track: nil, topPadding: OnboardingLayout.formTitleTop) {
            InlineError(message: Self.message)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityFocused($focused)
        } dock: {
            EmptyView()
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(OnboardingColor.canvas, for: .navigationBar)
        .task {
            Haptics.error()
            OnboardingAnnounce.urgent(liteTr(Self.message))
            guard await OnboardingTiming.pause(OnboardingTiming.focusAfterAnnounce) else { return }
            focused = true
        }
    }

    private static var message: LocalizedStringResource {
        LocalizedStringResource("This account's first wallet, from before September 24, 2026, still holds funds. This version of DyorHQ can't move them, so it can't open this account.", table: "StellarOnboarding", comment: "Onboarding, email sign-in: the user's email account was made before the security upgrade of September 24, 2026, and its original wallet still holds funds, which this version can't move. Back returns to the email screen. DyorHQ is never translated")
    }
}
#endif
