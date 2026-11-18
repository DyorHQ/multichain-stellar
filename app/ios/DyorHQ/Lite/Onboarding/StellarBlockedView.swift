// "Sign in again" (the approved "Trailhead" spec): an account that is signed in but that this iPhone can't use yet,
// with one honest reason and one way out. Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import SwiftUI

/// An account this build can't use yet, and why, with the way out: signing out, then signing in or importing again,
/// which derives its Stellar key on this iPhone. The step template without a track: the key node, the title, the reason
/// and Sign out as the one primary. Signing out asks for no confirmation: it is the only thing left to do here.
/// VoiceOver reads the title, the reason, then Sign out.
struct StellarBlockedView: View {
    let blocked: StellarSessions.Blocked
    @Environment(Session.self) private var session
    @State private var signingOut = false
    @AccessibilityFocusState private var titleFocused: Bool

    init(blocked: StellarSessions.Blocked) {
        self.blocked = blocked
    }

    var body: some View {
        OnboardingStepScaffold(track: nil) {
            VStack(alignment: .leading, spacing: 0) {
                OnboardingNode(systemImage: "key", diameter: OnboardingLayout.blockedNode, glyph: Self.keyGlyph,
                               glyphColor: OnboardingColor.textSecondary)
                heading
                    .padding(.top, Space.group)
                Paragraph(reason)
                    .font(.body)
                    .foregroundStyle(OnboardingColor.textSecondary)
                    .padding(.top, Space.tight)
            }
        } dock: {
            OnboardingDock(slot: .collapsesAtAX3) {
                OnboardingPrimaryButton(OnboardingCopy.text(OnboardingCopy.signOut), isBusy: signingOut) { signOut() }
            }
        }
        .tint(OnboardingColor.textPrimary)
        // Once the screen has settled, VoiceOver starts over on it, at the title.
        .task {
            guard await OnboardingTiming.pause(OnboardingTiming.screenSettled) else { return }
            OnboardingAnnounce.screenChanged()
            titleFocused = true
        }
    }

    /// The key's glyph inside the 56 pt node.
    private static let keyGlyph: CGFloat = 24

    private var heading: some View {
        Text("Sign in again", tableName: "StellarOnboarding", comment: "Onboarding, an account this iPhone can't use yet: the screen's title")
            .font(.largeTitle.bold())
            .foregroundStyle(OnboardingColor.textPrimary)
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($titleFocused)
    }

    /// Why this account can't be used here, and what to do about it.
    private var reason: LocalizedStringResource {
        switch blocked {
        case .signInAgain:
            LocalizedStringResource("Sign out, then sign in again with your email and password to use this account.", table: "StellarOnboarding", comment: "An account made with email and password in an earlier version; signing out and in again creates its key on this iPhone. DyorHQ is never translated")
        case .importAgain:
            LocalizedStringResource("Sign out, then import your recovery phrase or secret key again to use this wallet.", table: "StellarOnboarding", comment: "A wallet imported in an earlier version; covers a recovery phrase and a secret key")
        case .notConfigured:
            LocalizedStringResource("This build of DyorHQ can't set up accounts.", table: "StellarOnboarding", comment: "A developer build without DyorHQ's account service. DyorHQ is never translated")
        }
    }

    /// Signs the account out, once: the root then shows Landing, entering from leading.
    private func signOut() {
        guard !signingOut else { return }
        signingOut = true
        Task {
            await session.signOut()
            signingOut = false
        }
    }
}
#endif
