// Onboarding's shared text (the approved "Trailhead" spec): each key that more than one screen shows has its one
// literal here, in table StellarOnboarding, with one comment for every place it appears; the feature names reuse the
// tabs' own keys. Also the routes Landing's More options leads to. Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import SwiftUI

/// The keys more than one onboarding screen shows. A screen shows one as `OnboardingCopy.text(OnboardingCopy.x)`, or
/// passes the resource to `Paragraph`, `InlineError` or `liteTr`.
enum OnboardingCopy {
    static var moreOptions: LocalizedStringResource {
        LocalizedStringResource("More options", table: "StellarOnboarding", comment: "Onboarding: the link under the sign-in buttons that opens the other ways in, and the title of the sheet it opens")
    }

    static var chooseHowToContinue: LocalizedStringResource {
        LocalizedStringResource("Choose how to continue", table: "StellarOnboarding", comment: "Onboarding: the main button when this build offers no sign-in button, and the title of the sheet of ways in that it opens")
    }

    static var bringWallet: LocalizedStringResource {
        LocalizedStringResource("Bring a Stellar wallet you already have.", table: "StellarOnboarding", comment: "Onboarding: under Recovery phrase or secret key in More options, and under the title of Import a wallet. Stellar is a network's name, never translated")
    }

    static var followAccount: LocalizedStringResource {
        LocalizedStringResource("Follow a Stellar account without signing in.", table: "StellarOnboarding", comment: "Onboarding: under Watch an address in More options, and under the title of the Watch an address screen. Stellar is a network's name, never translated")
    }

    static var watchAnAddress: LocalizedStringResource {
        LocalizedStringResource("Watch an address", table: "StellarOnboarding", comment: "Onboarding: the More options row, and the title of the screen that follows a Stellar account's balances without signing in")
    }

    static var clear: LocalizedStringResource {
        LocalizedStringResource("Clear", table: "StellarOnboarding", comment: "Onboarding, Import a wallet and Watch an address, VoiceOver: the label of the button inside the field that erases what was typed, and the field's action (a verb)")
    }

    static var dismiss: LocalizedStringResource {
        LocalizedStringResource("Dismiss", table: "StellarOnboarding", comment: "Onboarding, VoiceOver and a close button: closes the sign-in error above the buttons, and hides the Signed in card (a verb)")
    }

    static var continueLabel: LocalizedStringResource {
        LocalizedStringResource("Continue", table: "StellarOnboarding", comment: "Onboarding's bottom button: goes on to the next step")
    }

    static var tryAgain: LocalizedStringResource {
        LocalizedStringResource("Try again", table: "StellarOnboarding", comment: "Onboarding's bottom button: tries the account's setup, or getting test XLM, again from where it stopped")
    }

    static var signOut: LocalizedStringResource {
        LocalizedStringResource("Sign out", table: "StellarOnboarding", comment: "A button: signs the account out of DyorHQ on this iPhone")
    }

    static var offline: LocalizedStringResource {
        LocalizedStringResource("No connection. Check your network, then try again.", table: "StellarOnboarding", comment: "Onboarding: this iPhone has no internet connection (while signing in, setting up or getting test XLM)")
    }

    static var tooMany: LocalizedStringResource {
        LocalizedStringResource("Too many tries. Wait a moment, then try again.", table: "StellarOnboarding", comment: "Onboarding: the server refused because of too many attempts in a short time (signing in with email or setting up)")
    }

    /// Close, the app's own key (Localizable).
    static var close: Text { Text("Close", comment: "Closes this screen or sheet (a verb)") }

    /// A shared key as text to show, in the app's language.
    static func text(_ resource: LocalizedStringResource) -> Text {
        Text(verbatim: liteTr(resource))
    }
}

/// What DyorHQ does, as onboarding names it: the hero's stops and Ready's choices. Their names are the tabs' own.
enum OnboardingFeature: CaseIterable, Hashable {
    case swap, earn, launch, disperse

    /// The feature's name, shown.
    var name: Text {
        switch self {
        case .swap: Text(verbatim: StellarTradeMode.swap.label)
        case .earn: Text(verbatim: MenuItem.earnTitle)
        case .launch: Text("Launch")
        case .disperse: Text(verbatim: StellarDisperseText.title)
        }
    }

    /// The feature's name where a `String` is needed (VoiceOver, an announcement).
    var spokenName: String {
        switch self {
        case .swap: StellarTradeMode.swap.label
        case .earn: MenuItem.earnTitle
        case .launch: tr("Launch")
        case .disperse: StellarDisperseText.title
        }
    }

    /// The feature's glyph.
    var symbol: String {
        switch self {
        case .swap: "arrow.left.arrow.right"
        case .earn: "leaf"
        case .launch: "flame"
        case .disperse: "arrow.triangle.branch"
        }
    }
}

/// The ways in that More options offers, in their order.
enum StellarMoreOption: Hashable, CaseIterable {
    case importWallet, existingPasskey, email, watch
}

/// Where Landing's More options leads, pushed on its navigation stack.
enum StellarOnboardingRoute: Hashable {
    case importWallet, watch, email
}
#endif
