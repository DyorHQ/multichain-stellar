// The Signed in card (the approved "Trailhead" spec): how the account just signed in and who holds its key, over
// Setting up's dock for its first seconds. It comes up once the setup has settled, can be swiped back down (or
// dismissed with VoiceOver's action), and the steps' host times it. Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import SwiftUI

/// "Signed in with …" and who holds the key, for the way the account signed in: a seal, the title, and the custody
/// fact under it. Full gutter width, at least 64 pt tall, opaque Surface with a hairline edge, no visible close.
struct StellarSignedInCard: View {
    /// The ways in the card names. Each title is a whole sentence of its own (no "%@"), so every language words it its
    /// own way.
    enum Kind: Equatable {
        case apple, google, passkey, phrase, secretKey
        /// Continue with email: a code emailed to the address (Privy holds the key, as for Apple and Google).
        case emailCode
        /// Email and password: an account made in an earlier version.
        case emailPassword

        /// The card for a sign-in with `method`, an import's kind (`importKind`) telling a phrase from a secret key.
        /// Nil for a way in the card doesn't name: a watched address, an import of no known kind, Privy's passkey, or
        /// no sign-in at all.
        init?(method: Session.Method?, importKind: StellarOnboardingModel.ImportKind?) {
            switch method {
            case .apple: self = .apple
            case .google: self = .google
            case .meraPasskey: self = .passkey
            case .imported:
                switch importKind {
                case .phrase: self = .phrase
                case .secretKey: self = .secretKey
                case nil: return nil
                }
            case .email: self = .emailCode
            case .emailPassword: self = .emailPassword
            case .passkey, .watchOnly, nil: return nil
            }
        }

        /// The card's title: how the account signed in.
        var title: LocalizedStringResource {
            switch self {
            case .apple:
                LocalizedStringResource("Signed in with Apple", table: "StellarOnboarding", comment: "Onboarding, Setting up: the title of the small card that confirms the sign-in went through with Sign in with Apple, and VoiceOver's announcement of it. Apple is never translated")
            case .google:
                LocalizedStringResource("Signed in with Google", table: "StellarOnboarding", comment: "Onboarding, Setting up: the title of the small card that confirms the sign-in went through with Google, and VoiceOver's announcement of it. Google is never translated")
            case .passkey:
                LocalizedStringResource("Signed in with a passkey", table: "StellarOnboarding", comment: "Onboarding, Setting up: the title of the small card that confirms the sign-in went through with a passkey on this iPhone, and VoiceOver's announcement of it")
            case .phrase:
                LocalizedStringResource("Signed in with your recovery phrase", table: "StellarOnboarding", comment: "Onboarding, Setting up: the title of the small card that confirms a wallet was imported from its recovery phrase (its secret words), and VoiceOver's announcement of it")
            case .secretKey:
                LocalizedStringResource("Signed in with your secret key", table: "StellarOnboarding", comment: "Onboarding, Setting up: the title of the small card that confirms a wallet was imported from its Stellar secret key (S…), and VoiceOver's announcement of it")
            case .emailCode:
                LocalizedStringResource("Signed in with email", table: "StellarOnboarding", comment: "Onboarding, Setting up: the title of the small card that confirms the sign-in went through with a 6-digit code emailed to the person (Continue with email, no password), and VoiceOver's announcement of it")
            case .emailPassword:
                LocalizedStringResource("Signed in with email and password", table: "StellarOnboarding", comment: "Onboarding, Setting up: the title of the small card that confirms the sign-in went through with an email and a password (an account made in an earlier version of DyorHQ), and VoiceOver's announcement of it")
            }
        }

        /// The card's custody fact: who holds the account's key.
        var detail: LocalizedStringResource {
            switch self {
            case .apple, .google, .emailCode:
                LocalizedStringResource("A Stellar wallet only you control.", table: "StellarOnboarding", comment: "Onboarding, Setting up: under 'Signed in with Apple', 'Signed in with Google' or 'Signed in with email' on the small sign-in card, and in VoiceOver's announcement of it: the account's wallet is the user's alone. Stellar is a network's name, never translated")
            case .passkey:
                LocalizedStringResource("Your key comes from your passkey, on this iPhone. It isn't stored.", table: "StellarOnboarding", comment: "Onboarding, Setting up: under 'Signed in with a passkey' on the small sign-in card, and in VoiceOver's announcement of it: the account's key is made from the passkey each time it is needed, and never saved")
            case .phrase, .secretKey:
                LocalizedStringResource("Your key stays on this iPhone, in the Keychain.", table: "StellarOnboarding", comment: "Onboarding, Setting up: under 'Signed in with your recovery phrase' or 'Signed in with your secret key' on the small sign-in card, and in VoiceOver's announcement of it: the imported key is kept only in this iPhone's Keychain (Apple's secure storage)")
            case .emailPassword:
                LocalizedStringResource("DyorHQ never holds your keys.", table: "StellarOnboarding", comment: "Onboarding, Setting up: under 'Signed in with email and password' on the small sign-in card, and in VoiceOver's announcement of it: the email-and-password account's custody fact, DyorHQ never has the user's keys. DyorHQ is never translated")
            }
        }

        /// The title and the custody fact as VoiceOver announces them, in the app's language: two announcements, both
        /// at the queued priority (`OnboardingAnnounce.politeAnnouncement`), so the title waits for what VoiceOver is
        /// saying (the screen's reading, "Your account is ready.", an error) rather than cutting it off, and the fact
        /// follows the title. A title has no full stop, so as one announcement the two would be read as one sentence
        /// with no pause; queued, the fact never cuts the title off.
        @MainActor
        var announcements: [AttributedString] {
            [OnboardingAnnounce.politeAnnouncement(liteTr(title)), OnboardingAnnounce.politeAnnouncement(liteTr(detail))]
        }

        /// Says the card to VoiceOver (`announcements`), in order.
        @MainActor
        func announce() {
            for announcement in announcements {
                AccessibilityNotification.Announcement(announcement).post()
            }
        }
    }

    private let kind: Kind
    private let onDismiss: () -> Void

    /// `onDismiss`: the card was swiped down, or dismissed with VoiceOver's action. The host hides it.
    init(kind: Kind, onDismiss: @escaping () -> Void) {
        self.kind = kind
        self.onDismiss = onDismiss
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.close) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: Self.seal))
                .foregroundStyle(OnboardingColor.positive)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Self.titleToDetail) {
                OnboardingCopy.text(kind.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(OnboardingColor.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Paragraph(kind.detail)
                    .font(.footnote)
                    .foregroundStyle(OnboardingColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, Space.close)
        .padding(.horizontal, Space.base)
        .frame(maxWidth: .infinity, minHeight: OnboardingLayout.rowMinHeight, alignment: .leading)
        .onboardingCard()
        .contentShape(RoundedRectangle(cornerRadius: OnboardingLayout.cardRadius, style: .continuous))
        // One element read as the title, then the fact; its action (a named one, below) is the swipe's.
        .accessibilityElement(children: .combine)
        .swipeDownToDismiss(named: OnboardingCopy.text(OnboardingCopy.dismiss), action: onDismiss)
    }

    /// The seal, 24 pt: a sign shipped with words, never colour alone.
    private static let seal: CGFloat = 24
    /// Between the title and the custody fact.
    private static let titleToDetail: CGFloat = 2
}
#endif
