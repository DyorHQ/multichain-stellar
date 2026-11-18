// Setting up (the approved "Trailhead" spec): the account's setup as three rows on the checklist's spine, each done only
// when its real request returned, never on a timer; what it costs (nothing), or, after 20 s of one run, that it is
// still working; why it stopped, if it did; and the dock's one button that answers it (Setting up…, Continue, Try
// again or Sign out), with Sign out offered below it on a failure or a stall and always asked about first. Internal
// builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import Observation
import SwiftUI
import UIKit

// MARK: - State

/// Setting up's own state, kept by the steps' host across the step's redraws: whether the setup finished here, whether
/// one run has gone on long enough to say so, which run the stall timer is for, and the last issue said aloud.
@MainActor
@Observable
final class StellarSetupStepState {
    /// The setup finished on this screen (the session ready, every row done). Set once, so its haptic, its announcement
    /// and its hold happen once.
    private(set) var finished = false
    /// A run has gone on for `OnboardingTiming.stall`: the stalled line replaces the subtitle and Sign out is offered.
    var stalled = false
    /// Counts the runs this screen has seen start. The stall is timed for one continuous run: a run that ends and
    /// starts again is timed afresh.
    private(set) var runEpoch = 0
    /// The Sign out confirmation is up. A setup that finishes meanwhile doesn't move on by itself (the step's dock, and
    /// the dialog with it, would go from under the user's finger): Continue waits instead.
    var askingToSignOut = false
    /// The user confirmed Sign out and it is under way (it can take a few seconds while the session is let go). The
    /// screen is leaving for the first screen: nothing finishes, moves on or starts again meanwhile.
    var signingOut = false
    /// The rows on screen as Sign out was confirmed. The session is let go (and reads as a fresh, idle setup) before
    /// the account is signed out, so the screen keeps these while the sign-out runs.
    private(set) var frozenRows: StellarOnboardingModel.Rows?
    /// The issue on screen as Sign out was confirmed: `.some(nil)` when there was none, nil before any.
    private(set) var frozenIssue: StellarOnboardingModel.SetupIssue??
    /// Whether the session was running at the last `note(_:)`.
    @ObservationIgnored private var running = false
    /// The issue `noteIssue(_:)` saw last.
    @ObservationIgnored private var lastIssue: StellarOnboardingModel.SetupIssue?

    init() {}

    /// The session's state changed. A run that starts gets the next epoch (and with it a stall timer of its own); a run
    /// that ends isn't stalled any more, unless it ended because the account is signing out: the screen keeps what it
    /// said until it goes.
    func note(_ state: LiteSession.State) {
        let now = state == .running
        if now && !running { runEpoch += 1 }
        if running && !now && stalled && !signingOut {
            withAnimation(OnboardingMotion.crossfade) { stalled = false }
        }
        running = now
    }

    /// Keeps what the screen shows as Sign out is confirmed (`rows`, `issue`), for the length of the sign-out.
    func freeze(rows: StellarOnboardingModel.Rows, issue: StellarOnboardingModel.SetupIssue?) {
        frozenRows = rows
        frozenIssue = .some(issue)
    }

    /// The rows to show: the session's own (`live`), or while it signs out, the ones kept as Sign out was confirmed.
    func shownRows(_ live: StellarOnboardingModel.Rows) -> StellarOnboardingModel.Rows {
        signingOut ? frozenRows ?? live : live
    }

    /// The issue to show: the session's own (`live`), or while it signs out, the one kept as Sign out was confirmed.
    func shownIssue(_ live: StellarOnboardingModel.SetupIssue?) -> StellarOnboardingModel.SetupIssue? {
        signingOut ? frozenIssue ?? live : live
    }

    /// The setup finished. True only the first time; a finished setup isn't stalled.
    func markFinished() -> Bool {
        guard !finished else { return false }
        finished = true
        stalled = false
        return true
    }

    /// Whether the finished setup moves on by itself once its hold is over: only when nobody needs Continue
    /// (`StellarSetupAdvance`), the Sign out confirmation isn't up and no sign-out is under way.
    func movesOnByItself(voiceOver: Bool, switchControl: Bool, touching: Bool) -> Bool {
        finished && !askingToSignOut && !signingOut
            && StellarSetupAdvance.automatic(voiceOver: voiceOver, switchControl: switchControl, touching: touching)
    }

    /// The issue on screen changed to `issue`. True when an error appears that wasn't on screen just before (never for
    /// the signature note, never for nothing): it plays the error haptic and is said at once.
    func noteIssue(_ issue: StellarOnboardingModel.SetupIssue?) -> Bool {
        defer { lastIssue = issue }
        guard let issue, !issue.isNote else { return false }
        return issue != lastIssue
    }

    /// Times run `epoch`: once `OnboardingTiming.stall` has passed with that same run still going (`isRunning`), the
    /// screen says it is still working, once. A wait that was cancelled (`wait` gives false: the run ended or the screen
    /// went) says nothing, so the line never shows early, and a run that ended and started again isn't this one.
    func watchStall(epoch: Int, isRunning: @MainActor () -> Bool, wait: @MainActor (Duration) async -> Bool) async {
        guard await wait(OnboardingTiming.stall), epoch == runEpoch, isRunning(), !finished, !stalled else { return }
        withAnimation(OnboardingMotion.crossfade) { stalled = true }
        OnboardingAnnounce.polite(liteTr(SetupCopy.stalled))
    }
}

// MARK: - The button

/// Setting up's primary button, from the issue and whether the setup finished, and whether Sign out sits under it.
enum StellarSetupButton: Hashable {
    /// "Setting up…", never tappable, with a spinner while a run is under way.
    case settingUp
    /// Continue: the setup finished. It goes on at once, without waiting out the hold.
    case continueToNext
    /// Continue after a passkey's signature sheet was closed: asks for the signature again, unless the account reads as
    /// set up by then (`StellarSetupDock.resume`).
    case continueSetup
    /// Try again: resumes the setup from where it stopped.
    case tryAgain
    /// Sign out: nothing else can help (an invite, an update, access turned off, the key not on this iPhone).
    case signOut

    /// The primary for `issue`, once the setup has `finished` or not. While the account is `signingOut`, Sign out
    /// itself, busy, whatever the session reads meanwhile.
    static func primary(issue: StellarOnboardingModel.SetupIssue?, finished: Bool, signingOut: Bool = false) -> StellarSetupButton {
        if signingOut { return .signOut }
        guard let issue else { return finished ? .continueToNext : .settingUp }
        switch issue.primary {
        case .continueSetup: return .continueSetup
        case .tryAgain: return .tryAgain
        case .signOut: return .signOut
        }
    }

    /// Whether Sign out is offered as the link under the primary: with any issue whose primary isn't Sign out already,
    /// and once a run has stalled. Never while the account is `signingOut`: the primary is Sign out then.
    static func offersSignOutLink(issue: StellarOnboardingModel.SetupIssue?, stalled: Bool, signingOut: Bool = false) -> Bool {
        if signingOut { return false }
        guard let issue else { return stalled }
        return issue.primary != .signOut
    }
}

// MARK: - What Setting up says about an issue

/// What Setting up says about an issue: a neutral note, or an error in onboarding's own words or in words that come at
/// run time (the package's own text, the server's).
enum StellarSetupMessage {
    case note(LocalizedStringResource)
    case error(LocalizedStringResource)
    case verbatim(String)

    /// The message in the app's language, as VoiceOver says it.
    var spoken: String {
        switch self {
        case .note(let resource), .error(let resource): liteTr(resource)
        case .verbatim(let text): text
        }
    }
}

// MARK: - Content

/// Setting up's content: the title, what it costs (or that it is still working), the checklist on its spine, and why
/// the setup stopped. The rows come from `StellarOnboardingModel.rows(for:method:)` only.
struct StellarSetupContent: View {
    let lite: LiteSession
    @Bindable var model: StellarOnboardingModel
    let state: StellarSetupStepState
    @Environment(Session.self) private var session
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The content has appeared: its items enter, 40 ms apart.
    @State private var appeared = false

    init(lite: LiteSession, model: StellarOnboardingModel, state: StellarSetupStepState) {
        self.lite = lite
        self.model = model
        self.state = state
    }

    var body: some View {
        // How the account signs in comes from the session, which outlives a relaunch (`model.connected` doesn't).
        let method = session.account?.method
        let rows = state.shownRows(StellarOnboardingModel.rows(for: lite, method: method))
        let issue = state.shownIssue(StellarOnboardingModel.issue(of: lite, method: method))
        VStack(alignment: .leading, spacing: 0) {
            Text("Setting up your account", tableName: "StellarOnboarding", comment: "Onboarding, Setting up: the screen's title while the account is created on Stellar and made ready to use")
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(OnboardingColor.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .onboardingEntrance(appeared, dx: OnboardingLayout.stepShift, delay: Self.delay(0))
            subtitle
                .padding(.top, Space.tight)
                .onboardingEntrance(appeared, dx: OnboardingLayout.stepShift, delay: Self.delay(1))
            SetupChecklist(rows: rows, address: lite.address, signing: signing, signName: signName)
                .padding(.top, Space.group)
                .onboardingEntrance(appeared, dx: OnboardingLayout.stepShift, delay: Self.delay(2))
            issueSlot(issue)
                .padding(.top, Space.base)
                .onboardingEntrance(appeared, dx: OnboardingLayout.stepShift, delay: Self.delay(3))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { appeared = true }
        // An error that appears (an issue new to the screen) is felt and said at once; the signature note, which is no
        // error, is only said, politely. One already there as the screen comes on is recorded; it is said only when
        // nothing will run again by itself (an invite the session waits for): a failure is tried again at once
        // (`drive`), and says so only if it fails again.
        .onChange(of: issue, initial: true) { old, new in
            let appearing = old == new
            let newError = state.noteIssue(new)
            guard let new, !appearing || Self.staysOnAppear(lite.state) else { return }
            if newError {
                Haptics.error()
                OnboardingAnnounce.urgent(Self.message(for: new).spoken)
            } else if new.isNote && old != new {
                OnboardingAnnounce.polite(Self.message(for: new).spoken)
            }
        }
    }

    /// Whether the session's stop stays as it is once the screen has come on: the host's `drive` tries a failure again
    /// at once, and starts a session that hasn't run, but an invite stays wanted (one waited for stays waiting, and
    /// one refused goes back to waiting), so its issue never changes and would otherwise never be said.
    static func staysOnAppear(_ state: LiteSession.State) -> Bool {
        switch state {
        case .waiting(.invite), .failed(.invite, _): true
        default: false
        }
    }

    /// Item `index`'s entrance delay, in seconds.
    private static func delay(_ index: Int) -> Double {
        Double(index) * OnboardingTiming.stagger
    }

    /// What it costs, or, once a run has stalled, that it is still working: crossfaded.
    private var subtitle: some View {
        ZStack(alignment: .topLeading) {
            if state.stalled {
                Paragraph(SetupCopy.stalled)
                    .transition(.opacity)
            } else {
                Paragraph(LocalizedStringResource("Setting up costs you nothing. It usually takes a few seconds.", table: "StellarOnboarding", comment: "Onboarding, Setting up: under the title, that the user pays nothing for the account's setup (no XLM needed first) and how long it usually takes"))
                    .transition(.opacity)
            }
        }
        .font(.body)
        .foregroundStyle(OnboardingColor.textSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .animation(OnboardingMotion.crossfade, value: state.stalled)
    }

    /// Whether the setup is waiting for the account's signature: a run under way with the passkey's or Face ID's
    /// system sheet up.
    private var signing: Bool {
        lite.state == .running && (session.mera.isPrompting || BiometricGate.isPrompting)
    }

    /// Row 1's detail while the signature sheet is up: what the sheet asks for, by the prompt's own name (Face ID,
    /// Touch ID, Optic ID, the passcode), or the passkey when a passkey's sheet asks only for the passcode.
    private var signName: LocalizedStringResource {
        if session.mera.isPrompting && BiometricGate.promptKind == .passcode {
            return LocalizedStringResource("Confirm with your passkey to sign.", table: "StellarOnboarding", comment: "Onboarding, Setting up: under 'Creating your account' while the passkey's system sheet is up to sign the account's setup, on an iPhone with no Face ID, Touch ID or Optic ID")
        }
        return LocalizedStringResource("Confirm with \(BiometricGate.promptName) to sign.", table: "StellarOnboarding", comment: "Onboarding, Setting up: under 'Creating your account' while the system sheet is up to sign the account's setup. %@ is what the sheet asks for: Face ID, Touch ID or Optic ID (never translated), or the device passcode's name")
    }

    /// The issue slot, 16 pt under the card: the note or the error, rising 8 pt into place.
    @ViewBuilder
    private func issueSlot(_ issue: StellarOnboardingModel.SetupIssue?) -> some View {
        ZStack(alignment: .topLeading) {
            if let issue {
                Group {
                    switch Self.message(for: issue) {
                    case .note(let resource): OnboardingNote(resource)
                    case .error(let resource): InlineError(message: resource)
                    case .verbatim(let text): InlineError(message: text)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .transition(.onboardingRise(Space.tight, reduceMotion: reduceMotion))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(OnboardingMotion.settle(reduceMotion), value: issue)
    }

    /// What Setting up says about `issue`. Update and access come in the package's own translated words; the server's
    /// own words are shown as they are; everything else is onboarding's.
    static func message(for issue: StellarOnboardingModel.SetupIssue) -> StellarSetupMessage {
        switch issue {
        case .signatureCancelled:
            .note(LocalizedStringResource("Setup needs one signature from your passkey. Nothing was sent.", table: "StellarOnboarding", comment: "Onboarding, Setting up: a neutral note (not an error) after the user closed the passkey's system sheet that signs the account's setup. The button under it, Continue, asks for the signature again"))
        case .offline:
            .error(OnboardingCopy.offline)
        case .paused:
            .error(LocalizedStringResource("DyorHQ is paused for maintenance. Nothing was spent. Try again later.", table: "StellarOnboarding", comment: "Onboarding, Setting up: an error when DyorHQ's service is paused for maintenance; nothing was charged, and Try again works once it is back. DyorHQ is never translated"))
        case .passkeyMismatch:
            .error(LocalizedStringResource("That passkey is for a different account. Try again with the one you signed in with.", table: "StellarOnboarding", comment: "Onboarding, Setting up: an error when the user chose another account's passkey at the signing prompt"))
        case .notOnDevice:
            .error(LocalizedStringResource("This iPhone can't sign for this account yet. Sign out, then sign in again the same way.", table: "StellarOnboarding", comment: "Onboarding, Setting up: an error when the account's signing key isn't on this iPhone; the button under it is Sign out"))
        case .tooMany:
            .error(OnboardingCopy.tooMany)
        case .updateRequired:
            .verbatim(LiteErrorText.describe(LiteSession.Failure.updateRequired))
        case .accessRevoked:
            .verbatim(LiteErrorText.describe(LiteSession.Failure.accessRevoked))
        case .inviteNeeded:
            .error(LocalizedStringResource("This account needs an invite code, and this version of DyorHQ can't take one. Nothing was spent.", table: "StellarOnboarding", comment: "Onboarding, Setting up: an error when the server asks this account for an invite code, which this version of the app has no way to enter; the button under it is Sign out. DyorHQ is never translated"))
        case .generic:
            .error(LocalizedStringResource("Couldn't finish setting up. Nothing was spent. Try again picks up where it stopped.", table: "StellarOnboarding", comment: "Onboarding, Setting up: an error when the account's setup failed before anything was charged. 'Try again' is the name of the button under it, which resumes the setup from the step that failed"))
        case .serverText(let message):
            .verbatim(message)
        }
    }
}

/// Setting up's text that two places show, with one literal each.
private enum SetupCopy {
    /// The stalled line, shown in the subtitle's place and said to VoiceOver once.
    static var stalled: LocalizedStringResource {
        LocalizedStringResource("Still working. You can keep waiting, or sign out and finish later.", table: "StellarOnboarding", comment: "Onboarding, Setting up: replaces the line under the title, and is said by VoiceOver, once the account's setup has been running for 20 seconds; Sign out then appears under the main button")
    }
}

// MARK: - The checklist

/// The checklist card: three rows 16 pt apart, each a 24 pt status column, 12 pt, then its label and detail, with the
/// spine drawn behind the status column. Row changes animate together on `Motion.settle` (fades with Reduce Motion), so
/// the spine follows the rows as they grow.
private struct SetupChecklist: View {
    let rows: StellarOnboardingModel.Rows
    /// The account's Stellar address, for row 1's done detail.
    let address: String?
    /// The signature's system sheet is up.
    let signing: Bool
    /// Row 1's detail while `signing`.
    let signName: LocalizedStringResource
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: Space.base) {
            SetupRow(index: 0, state: rows.account, name: Text("Creating your account", tableName: "StellarOnboarding", comment: "Onboarding, Setting up, the checklist's first row: the account is being created on the Stellar network"), detail: accountDetail)
            SetupRow(index: 1, state: rows.usdc, name: Text("Adding USDC", tableName: "StellarOnboarding", comment: "Onboarding, Setting up, the checklist's second row: the account is being enabled to hold USDC. USDC is never translated"), detail: usdcDetail)
            SetupRow(index: 2, state: rows.fees, name: Text("Checking the network fee", tableName: "StellarOnboarding", comment: "Onboarding, Setting up, the checklist's third row: the phone checks that the setup's network fee is DyorHQ's to pay, not the user's"), detail: .text(LocalizedStringResource("DyorHQ pays it.", table: "StellarOnboarding", comment: "Onboarding, Setting up: under 'Checking the network fee', shown from the start: DyorHQ pays the network fee of the account's setup. DyorHQ is never translated")))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .backgroundPreferenceValue(SetupGlyphFrames.self) { frames in
            GeometryReader { proxy in
                SetupSpine(glyphs: frames.mapValues { proxy[$0] }, above: [rows.account, rows.usdc])
            }
        }
        .padding(Space.base)
        .onboardingCard()
        .animation(OnboardingMotion.settle(reduceMotion), value: Change(rows: rows, signing: signing))
    }

    /// What animates the card: the rows, and row 1's signing detail.
    private struct Change: Equatable {
        let rows: StellarOnboardingModel.Rows
        let signing: Bool
    }

    /// Row 1's detail: the passkey or Face ID prompt while the signature's sheet is up, the short address once done.
    private var accountDetail: SetupDetail? {
        if rows.account == .done, let address { return .address(address) }
        if rows.account == .running && signing { return .sign(signName) }
        return nil
    }

    /// Row 2's detail once USDC is enabled.
    private var usdcDetail: SetupDetail? {
        rows.usdc == .done ? .text(LocalizedStringResource("USDC is enabled.", table: "StellarOnboarding", comment: "Onboarding, Setting up: under 'Adding USDC' once it is done: the account can now hold USDC (nothing was deposited). USDC is never translated")) : nil
    }
}

/// A row's detail under its label: a line of text, or the account's address.
private enum SetupDetail {
    /// What the signature's sheet asks for.
    case sign(LocalizedStringResource)
    /// The account's address, shown short in monospaced digits and spelled out to VoiceOver.
    case address(String)
    /// A line of text.
    case text(LocalizedStringResource)

    /// One identity per kind of detail, so a new detail crossfades in rather than changing in place.
    var id: Int {
        switch self {
        case .sign: 0
        case .address: 1
        case .text: 2
        }
    }
}

/// Setting up's own sizes from the spec, beside `OnboardingLayout`'s shared ones.
private enum SetupLayout {
    /// The status column: each row's glyph is centred in a 24 pt square.
    static let statusColumn: CGFloat = 24
    /// The waiting ring's diameter.
    static let ring: CGFloat = 20
    /// The done and failed glyphs' size.
    static let glyph: CGFloat = 22
    /// The done check settles in from this scale (not under Reduce Motion).
    static let checkFromScale: CGFloat = 0.85
}

/// One row of the checklist. VoiceOver reads it as one element, once: its label, then its value, which is its state
/// ("Waiting", "In progress", "Done", "Didn't finish") and, after a pause, its detail (`value`).
private struct SetupRow: View {
    let index: Int
    let state: StellarOnboardingModel.RowState
    let name: Text
    let detail: SetupDetail?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.close) {
            glyph
                .frame(width: SetupLayout.statusColumn, height: SetupLayout.statusColumn)
                .anchorPreference(key: SetupGlyphFrames.self, value: .bounds) { [index: $0] }
                // Centred on the label's first line, at every text size.
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + firstLineMiddle }
            VStack(alignment: .leading, spacing: Space.hair) {
                name
                    .font(.body.weight(state == .done ? .medium : .regular))
                    .foregroundStyle(state == .pending ? OnboardingColor.textSecondary : OnboardingColor.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if state == .failed {
                    // Seen beside the failed glyph; VoiceOver hears it once, as the row's value.
                    Self.didntFinish
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(OnboardingColor.negative)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                }
                if let detail {
                    detailView(detail)
                        .id(detail.id)
                        .transition(.onboardingRise(Space.hair, reduceMotion: reduceMotion))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, minHeight: OnboardingLayout.touchTarget, alignment: .topLeading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(Self.value(stateName, detail: detail.map(spoken)))
        .accessibilityAddTraits(.updatesFrequently)
    }

    /// The row's VoiceOver value: its state, then its detail after a pause. The detail is part of the value, never a
    /// hint, so it is said with Speak Hints off too. The pause is a line break, which VoiceOver reads as a pause in
    /// every language and which no language writes its own way; a comma would put English punctuation between
    /// translated words (Chinese and Japanese write theirs differently), and would need a translated string.
    private static func value(_ state: Text, detail: Text?) -> Text {
        guard let detail else { return state }
        return state + Text(verbatim: "\n") + detail
    }

    /// The status glyph: a ring while it waits, a spinner while its request is open, a check once it returned, an
    /// alert when it failed. Drawn, never read: the row's value says the state.
    private var glyph: some View {
        ZStack {
            switch state {
            case .pending:
                Circle()
                    .strokeBorder(OnboardingColor.controlBorder, lineWidth: OnboardingLayout.trackLine)
                    .frame(width: SetupLayout.ring, height: SetupLayout.ring)
                    .transition(.opacity)
            case .running:
                ProgressView()
                    .tint(OnboardingColor.textSecondary)
                    .transition(.opacity)
            case .done:
                Image(systemName: "checkmark.circle.fill")
                    .resizable()
                    .scaledToFit()
                    .frame(width: SetupLayout.glyph, height: SetupLayout.glyph)
                    .foregroundStyle(OnboardingColor.textPrimary)
                    .transition(reduceMotion ? .opacity : .scale(scale: SetupLayout.checkFromScale).combined(with: .opacity))
            case .failed:
                Image(systemName: "exclamationmark.circle.fill")
                    .resizable()
                    .scaledToFit()
                    .frame(width: SetupLayout.glyph, height: SetupLayout.glyph)
                    .foregroundStyle(OnboardingColor.negative)
                    .transition(.opacity)
            }
        }
        .accessibilityHidden(true)
    }

    /// Half the body text's cap height at the current text size: from the label's first baseline up to the middle of
    /// its capitals, where the glyph's centre sits.
    private var firstLineMiddle: CGFloat {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(typeSize))
        return UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits).capHeight / 2
    }

    @ViewBuilder
    private func detailView(_ detail: SetupDetail) -> some View {
        switch detail {
        case .sign(let resource), .text(let resource):
            Paragraph(resource)
                .font(.footnote)
                .foregroundStyle(OnboardingColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        case .address(let address):
            Text(verbatim: address.stellarShort)
                .font(.footnote.monospaced())
                .foregroundStyle(OnboardingColor.textSecondary)
        }
    }

    /// The detail as VoiceOver says it, after the row's label and state.
    private func spoken(_ detail: SetupDetail) -> Text {
        switch detail {
        case .sign(let resource), .text(let resource):
            Text(verbatim: liteTr(resource))
        case .address(let address):
            Text("Address \(Text(verbatim: address.stellarShort).speechSpellsOutCharacters())", tableName: "StellarOnboarding", comment: "Onboarding, Setting up, VoiceOver only: under 'Creating your account' once it is done. %@ is the account's short Stellar address (its first and last four characters), spelled out")
        }
    }

    /// The row's state, as its VoiceOver value.
    private var stateName: Text {
        switch state {
        case .pending: Text("Waiting", tableName: "StellarOnboarding", comment: "Onboarding, Setting up, VoiceOver only: the state of a checklist row that hasn't started")
        case .running: Text("In progress", tableName: "StellarOnboarding", comment: "Onboarding, Setting up, VoiceOver only: the state of a checklist row whose request is under way")
        case .done: Text("Done", tableName: "StellarOnboarding", comment: "Onboarding, Setting up, VoiceOver only: the state of a checklist row that has finished")
        case .failed: Self.didntFinish
        }
    }

    /// A failed row's state: shown beside its glyph, and its VoiceOver value. One literal for both.
    private static let didntFinish = Text("Didn't finish", tableName: "StellarOnboarding", comment: "Onboarding, Setting up: shown beside a checklist row's alert glyph when that step failed, and VoiceOver's value for the row. Keep it short")
}

/// Each row's status glyph frame, by row index, for the spine.
private struct SetupGlyphFrames: PreferenceKey {
    static var defaultValue: [Int: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [Int: Anchor<CGRect>], nextValue: () -> [Int: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

/// The spine: a 1.5 pt line from each glyph down to the next, ControlBorder, with a TextPrimary copy that inks it top
/// to bottom once the row above is done (fades in with Reduce Motion). A segment under a failed row stays grey: failure
/// is never drawn on the line. Drawing only, hidden from VoiceOver: the rows say the same.
private struct SetupSpine: View {
    /// Each glyph's frame, by row index, in this view's space.
    let glyphs: [Int: CGRect]
    /// The state of the row above each segment.
    let above: [StellarOnboardingModel.RowState]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(above.indices, id: \.self) { index in
                if let top = glyphs[index], let bottom = glyphs[index + 1], bottom.minY > top.maxY {
                    let segment = SpineSegment(top: CGPoint(x: top.midX, y: top.maxY), bottom: CGPoint(x: bottom.midX, y: bottom.minY))
                    let inked = above[index] == .done
                    segment
                        .stroke(OnboardingColor.controlBorder, lineWidth: OnboardingLayout.trackLine)
                    segment
                        .trim(from: 0, to: inked || reduceMotion ? 1 : 0)
                        .stroke(OnboardingColor.textPrimary, lineWidth: OnboardingLayout.trackLine)
                        .opacity(inked || !reduceMotion ? 1 : 0)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A straight line between two points, which animates its ends as the rows move.
private struct SpineSegment: Shape {
    var top: CGPoint
    var bottom: CGPoint

    var animatableData: AnimatablePair<CGPoint.AnimatableData, CGPoint.AnimatableData> {
        get { AnimatablePair(top.animatableData, bottom.animatableData) }
        set {
            top.animatableData = newValue.first
            bottom.animatableData = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: top)
        path.addLine(to: bottom)
        return path
    }
}

// MARK: - Dock

/// Setting up's dock: "Setting up…" while it runs, Continue once it finished, else the issue's own button (Continue,
/// Try again or Sign out), its label crossfading as it changes; Sign out below it on a failure, the note or a stall.
/// Sign out always asks first.
struct StellarSetupDock: View {
    let lite: LiteSession
    @Bindable var model: StellarOnboardingModel
    /// Its `askingToSignOut` is the confirmation's and its `signingOut` the sign-out's, so the host holds the finish and
    /// the advance while either is under way.
    @Bindable var state: StellarSetupStepState
    let advance: () -> Void
    @Environment(Session.self) private var session
    /// Try again or Continue is driving the setup: a second tap does nothing.
    @State private var retrying = false

    init(lite: LiteSession, model: StellarOnboardingModel, state: StellarSetupStepState, advance: @escaping () -> Void) {
        self.lite = lite
        self.model = model
        self.state = state
        self.advance = advance
    }

    var body: some View {
        let method = session.account?.method
        let issue = state.shownIssue(StellarOnboardingModel.issue(of: lite, method: method))
        let button = StellarSetupButton.primary(issue: issue, finished: state.finished, signingOut: state.signingOut)
        let offersLink = StellarSetupButton.offersSignOutLink(issue: issue, stalled: state.stalled, signingOut: state.signingOut)
        OnboardingDock {
            // Nothing else starts while the account is signing out.
            OnboardingPrimaryButton(title(button), titleID: button, isBusy: isBusy(button), isEnabled: button != .settingUp && !state.signingOut,
                                    haptic: button == .continueSetup || button == .tryAgain ? .commit : .none) {
                perform(button)
            }
        } secondary: {
            if offersLink {
                OnboardingLinkButton(OnboardingCopy.text(OnboardingCopy.signOut)) { askToSignOut() }
                    .disabled(state.signingOut)
                    .transition(.opacity)
            }
        }
        .animation(OnboardingMotion.crossfade, value: offersLink)
        .confirmationDialog(Text("Sign out?", tableName: "StellarOnboarding", comment: "Onboarding, Setting up: the title of the confirmation that asks before signing out of an account whose setup hasn't finished"),
                            isPresented: $state.askingToSignOut, titleVisibility: .visible) {
            Button(role: .destructive) {
                signOut()
            } label: {
                OnboardingCopy.text(OnboardingCopy.signOut)
            }
        } message: {
            // An imported wallet's key is erased from this iPhone on sign-out: it comes back only from what was imported.
            method == .imported
                ? Text("To sign in again, you'll need this wallet's recovery phrase or secret key.", tableName: "StellarOnboarding", comment: "Onboarding, Setting up: the Sign out confirmation's message for a wallet that was imported; signing out erases its key from this iPhone")
                : Text("Setup stops here. Sign in again the same way to finish it.", tableName: "StellarOnboarding", comment: "Onboarding, Setting up: the Sign out confirmation's message: the account's setup stops, and signing in again the same way (Apple, Google, a passkey, email) finishes it")
        }
    }

    private func title(_ button: StellarSetupButton) -> Text {
        switch button {
        case .settingUp: Text("Setting up…", tableName: "StellarOnboarding", comment: "Onboarding, Setting up: the main button while the account is being set up; it can't be tapped yet")
        case .continueToNext, .continueSetup: OnboardingCopy.text(OnboardingCopy.continueLabel)
        case .tryAgain: OnboardingCopy.text(OnboardingCopy.tryAgain)
        case .signOut: OnboardingCopy.text(OnboardingCopy.signOut)
        }
    }

    private func isBusy(_ button: StellarSetupButton) -> Bool {
        switch button {
        case .settingUp: lite.state == .running
        case .continueToNext: false
        case .continueSetup, .tryAgain: retrying
        case .signOut: state.signingOut
        }
    }

    private func perform(_ button: StellarSetupButton) {
        switch button {
        case .settingUp: break
        case .continueToNext: advance()
        case .continueSetup, .tryAgain: driveAgain()
        case .signOut: askToSignOut()
        }
    }

    /// Continue (after the note) and Try again: the setup again from where it stopped (`resume`), once at a time.
    private func driveAgain() {
        guard !retrying, !state.signingOut else { return }
        retrying = true
        Task {
            await Self.resume(lite)
            retrying = false
        }
    }

    /// The setup again, for Continue and Try again. A run that was cancelled may have sent the setup first (a passkey
    /// account's run ends when the app leaves, even while the setup is being sent), so the account is read before
    /// anything runs. One the ledger has set up needs only the session's own run, which finds it so and finishes with
    /// no signature asked; only a run that has no sign-in left to reuse waits for one, which `drive` asks for once.
    /// The cancel stays on screen while the account is read, so Sign out can still be confirmed then: a session that
    /// has left the cancel by the time the read returns (signed out, or moved on some other way) runs nothing more.
    /// Anything else resumes where it stopped (`drive`).
    static func resume(_ session: StellarSetupDriving) async {
        if case .failed(_, .cancelled) = session.state {
            await session.readAccount()
            // Signed out, or moved on some other way, while the account was read: nothing more runs.
            guard case .failed(_, .cancelled) = session.state else { return }
            if session.accountExists == true && session.usdcEnabled {
                await session.run()
                guard case .waiting = session.state else { return }
            }
        }
        await StellarOnboardingModel.drive(session)
    }

    private func askToSignOut() {
        guard !state.signingOut else { return }
        state.askingToSignOut = true
    }

    /// The confirmed sign-out, once. The first screen replaces this one when it is done; until then, and while this
    /// screen slides away, it shows what it showed as Sign out was confirmed.
    private func signOut() {
        guard !state.signingOut else { return }
        let method = session.account?.method
        state.freeze(rows: StellarOnboardingModel.rows(for: lite, method: method),
                     issue: StellarOnboardingModel.issue(of: lite, method: method))
        state.signingOut = true
        Task {
            await session.signOut()
            // Signed out: the screen slides away to the first screen still showing what it showed. The next sign-in
            // builds a fresh screen, so nothing needs the sign-out state cleared.
            if case .signedOut = session.state { return }
            state.signingOut = false
        }
    }
}
#endif
