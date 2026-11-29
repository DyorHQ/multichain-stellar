// Continue with email: Landing's email door. The person types an email, DyorHQ asks Privy to email a 6-digit code, and
// the code signs up or signs in through the same Privy path Apple and Google take (`Session.signIn(email:code:)`: the
// session adopts the account's embedded wallet, then the steps run the wallet check and the setup). There is no
// password. An account made with an email and a password in an earlier version keeps its own screen (More options,
// Email and password), and this screen says so: the same address here opens a different, new account. The code phase
// is the one Sign in with email uses (`StellarCodeCells`, `StellarCodeInput`, `StellarEmailCopy`). Internal builds only
// (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import PrivySDK
import SwiftUI

/// Continue with email, pushed from Landing's email door.
struct StellarEmailCodeView: View {
    /// Onboarding's model. The container records the sign-in when the session changes, so the screen only holds it.
    let model: StellarOnboardingModel

    @Environment(Session.self) private var session
    @Environment(AppEnvironment.self) private var env
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    @State private var phase: Phase = .email
    /// The phase whose items have played their entrance (`shown(_:)`).
    @State private var entered: Phase = .email
    /// The phase has changed at least once. From then on the email phase plays its entrance too; the push doesn't.
    @State private var phaseMoved = false
    @State private var email = ""
    @State private var code = ""
    /// A code is being asked for.
    @State private var sending = false
    /// A code is being checked (and, once Privy takes it, the account adopted).
    @State private var confirming = false
    /// The sign-in went through: the screen waits for the steps to take over, and nothing on it can be used.
    @State private var signedIn = false
    @State private var issue: StellarEmailCodeIssue?
    /// When another code may be sent, and the whole seconds until then (on screen, rolled each second). Kept as a time,
    /// so a stay in Mail counts; the model keeps when each address was sent a code, so Back doesn't reset it.
    @State private var resendAt: Date?
    @State private var resendRemaining = 0
    /// The address the last code went to, trimmed: the code is checked against exactly this address.
    @State private var sentTo: String?
    /// "New code sent." shows under the cells.
    @State private var toast = false
    @FocusState private var emailFocused: Bool
    /// The code field is a UIKit text field, outside `FocusState`.
    @State private var codeFocused = false
    @AccessibilityFocusState private var a11yFocus: A11yTarget?
    @State private var focusRequest: FocusRequest?
    @State private var focusSerial = 0

    /// Opens the email-and-password sign-in with this address filled in (an older account holds it).
    let openEmailAndPassword: (String) -> Void
    /// The address an older email-and-password account was found for: the screen points there and sends no code.
    @State private var olderAccount: String?

    init(model: StellarOnboardingModel, openEmailAndPassword: @escaping (String) -> Void) {
        self.model = model
        self.openEmailAndPassword = openEmailAndPassword
    }

    /// The email, or the code it was sent.
    private enum Phase: Equatable {
        case email, code
    }

    /// Where VoiceOver can be sent.
    private enum A11yTarget: Hashable {
        case emailTitle, codeTitle, error, olderAccount
    }

    /// A focus move asked for: made once, after its wait.
    private struct FocusRequest: Equatable {
        enum Target: Equatable {
            /// The code field takes the keyboard once the code content has settled; VoiceOver starts at its title.
            case code
            /// VoiceOver starts at the email phase's title once it has settled.
            case emailTitle
            /// VoiceOver moves to the error once its announcement is under way.
            case error
            /// VoiceOver moves to "This email has an account with a password." once its announcement is under way.
            case olderAccount
        }

        let target: Target
        let serial: Int

        var wait: Duration {
            target == .error || target == .olderAccount ? OnboardingTiming.focusAfterAnnounce : OnboardingTiming.screenSettled
        }
    }

    /// The primary's title, for its crossfade.
    private enum DockTitle: Hashable {
        case send, sending, confirm
    }

    var body: some View {
        OnboardingStepScaffold(track: nil, topPadding: OnboardingLayout.formTitleTop) {
            // Both phases share one place, so the one leaving and the one coming overlap as they cross.
            ZStack(alignment: .topLeading) {
                switch phase {
                case .email:
                    emailContent
                        .transition(.onboardingStep(forward: true, reduceMotion: reduceMotion))
                case .code:
                    codeContent
                        .transition(.onboardingStep(forward: false, reduceMotion: reduceMotion))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } dock: {
            dock
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(working)
        .onChange(of: code) { old, new in
            let digits = StellarEmailText.codeDigits(new)
            if digits != new { code = digits }
            // Only on the change that completes the code: a paste that is cleaned up changes it twice, and confirms once.
            if StellarEmailText.completesCode(from: old, to: new) {
                Task { await confirm() }
            }
        }
        .task(id: resendAt) { await countDown() }
        // Signed out again before the steps took over (an App Lock or a stored-session check): the screen comes back.
        .onChange(of: session.address) { _, address in
            if address == nil, signedIn { signedIn = false }
        }
        .task(id: toast) {
            guard toast, await OnboardingTiming.pause(OnboardingTiming.codeToast) else { return }
            withAnimation(OnboardingMotion.settle(reduceMotion)) { toast = false }
        }
        .task(id: focusRequest) {
            guard let request = focusRequest else { return }
            guard await OnboardingTiming.pause(request.wait), focusRequest == request else { return }
            focusRequest = nil
            switch request.target {
            case .code:
                codeFocused = true
                a11yFocus = .codeTitle
            case .emailTitle:
                a11yFocus = .emailTitle
            case .error:
                a11yFocus = .error
            case .olderAccount:
                a11yFocus = .olderAccount
            }
        }
    }

    // MARK: The email

    private var emailContent: some View {
        let visible = shown(.email)
        let plays = phaseMoved
        return VStack(alignment: .leading, spacing: 0) {
            Paragraph(OnboardingCopy.continueWithEmail)
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(OnboardingColor.textPrimary)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($a11yFocus, equals: .emailTitle)
                .stepItem(visible, plays: plays, fromLeading: true, 0)
            Paragraph(Self.subtitle)
                .font(.body)
                .foregroundStyle(OnboardingColor.textSecondary)
                .padding(.top, Space.tight)
                .stepItem(visible, plays: plays, fromLeading: true, 1)
            Text("Email")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(OnboardingColor.textSecondary)
                .accessibilityHidden(true)
                .padding(.top, Space.group)
                .stepItem(visible, plays: plays, fromLeading: true, 2)
            emailField
                .padding(.top, Space.hair)
                .stepItem(visible, plays: plays, fromLeading: true, 3)
            Paragraph(Self.olderAccountNote)
                .font(.footnote)
                .foregroundStyle(OnboardingColor.textSecondary)
                .padding(.top, Space.tight)
                .stepItem(visible, plays: plays, fromLeading: true, 4)
            errorSlot
            olderAccountSlot
            // At AX3 and larger the dock drops its 'Next:' line, and the screen shows it here.
            if !OnboardingDock<EmptyView, EmptyView>.showsNextLine(typeSize) {
                Paragraph(StellarEmailCopy.next)
                    .font(.footnote)
                    .foregroundStyle(OnboardingColor.textSecondary)
                    .padding(.top, Space.group)
            }
        }
        .onAppear { entered = .email }
        // Another address: what was found for the last one no longer applies.
        .onChange(of: email) { _, _ in
            if let found = olderAccount, found != trimmedEmail {
                withAnimation(OnboardingMotion.settle(reduceMotion)) { olderAccount = nil }
            }
        }
    }

    /// The address has an older email-and-password account: say so, and the way to it.
    @ViewBuilder private var olderAccountSlot: some View {
        if let found = olderAccount, found == trimmedEmail {
            VStack(alignment: .leading, spacing: Space.tight) {
                Paragraph(Self.olderAccountFound)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(OnboardingColor.textPrimary)
                    .accessibilityFocused($a11yFocus, equals: .olderAccount)
                OnboardingLinkButton(Text(Self.useEmailAndPassword), alignment: .leading) {
                    openEmailAndPassword(found)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, Space.base)
            .transition(.onboardingRise(Space.tight, reduceMotion: reduceMotion))
        }
    }

    private var emailField: some View {
        TextField(text: $email, prompt: nil) {
            Text("Email")
        }
        .textContentType(.emailAddress)
        .keyboardType(.emailAddress)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .submitLabel(.send)
        .onSubmit { Task { await sendCode(firstTime: true) } }
        .focused($emailFocused)
        .font(.body)
        .accessibilityLabel(Text("Email"))
        .frame(minHeight: StellarEmailLayout.fieldText)
        .onboardingField(focused: emailFocused)
        .disabled(working)
    }

    // MARK: The code

    private var codeContent: some View {
        let visible = shown(.code)
        return VStack(alignment: .leading, spacing: 0) {
            Paragraph(StellarEmailCopy.codeTitle)
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(OnboardingColor.textPrimary)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($a11yFocus, equals: .codeTitle)
                .stepItem(visible, plays: true, fromLeading: false, 0)
            Paragraph(StellarEmailCopy.codeSentTo(sentTo ?? email))
                .font(.body)
                .foregroundStyle(OnboardingColor.textSecondary)
                .padding(.top, Space.tight)
                .stepItem(visible, plays: true, fromLeading: false, 1)
            codeField
                .frame(maxWidth: .infinity)
                .padding(.top, Space.group)
                .stepItem(visible, plays: true, fromLeading: false, 2)
            if issue != nil {
                errorSlot
            } else if toast {
                Label {
                    Text(verbatim: liteTr(StellarEmailCopy.sent))
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(OnboardingColor.positive)
                }
                .font(.footnote)
                .foregroundStyle(OnboardingColor.textSecondary)
                .frame(maxWidth: .infinity)
                .padding(.top, Space.base)
                .transition(.onboardingRise(Space.tight, reduceMotion: reduceMotion))
            }
            OnboardingLinkButton(StellarEmailCopy.useDifferentEmail) {
                useDifferentEmail()
            }
            .disabled(working)
            .padding(.top, Space.base)
            .stepItem(visible, plays: true, fromLeading: false, 3)
        }
        .onAppear { entered = .code }
    }

    /// One text field, drawn as six cells over it (the field's own text and caret are clear). It takes AutoFill from
    /// Messages and Mail (`.oneTimeCode`), and a paste from its menu. VoiceOver reads it as one element, "6-digit code",
    /// with the digits typed.
    private var codeField: some View {
        StellarCodeCells(digits: code, active: codeFocused, large: typeSize.isAccessibilitySize)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .background {
                StellarCodeInput(accessibilityName: tr("6-digit code"), text: $code, focused: $codeFocused)
            }
    }

    // MARK: Errors

    @ViewBuilder
    private var errorSlot: some View {
        if let issue {
            InlineError(message: issue.message)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityFocused($a11yFocus, equals: .error)
                .padding(.top, Space.base)
                .transition(.onboardingRise(Space.tight, reduceMotion: reduceMotion))
        }
    }

    // MARK: The dock

    private var dock: some View {
        OnboardingDock(next: phase == .email ? StellarEmailCopy.next : nil, keyboardUp: phase == .email && emailFocused) {
            OnboardingPrimaryButton(primaryTitle, titleID: primaryID, isBusy: primaryBusy, isEnabled: primaryEnabled) {
                switch phase {
                case .email: Task { await sendCode(firstTime: true) }
                case .code: Task { await confirm() }
                }
            }
            .accessibilityHint(phase == .email && !working && !canSend ? Self.disabledHint : Text(verbatim: ""))
        } secondary: {
            // The code phase keeps its slot while the number pad is up: a new code must stay in reach.
            if phase == .code {
                resendControl
            }
        }
    }

    /// "Send a new code", or the time left until another can be sent (rolled each second, a fade with Reduce Motion).
    @ViewBuilder
    private var resendControl: some View {
        if resendRemaining > 0 {
            StellarEmailCopy.sendNewCodeIn(resendRemaining)
                .font(.body.weight(.semibold))
                .foregroundStyle(OnboardingColor.textSecondary)
                .multilineTextAlignment(.center)
                .contentTransition(reduceMotion ? .opacity : .numericText(countsDown: true))
                .frame(maxWidth: .infinity, minHeight: OnboardingLayout.touchTarget)
                .transition(.opacity)
        } else {
            OnboardingLinkButton(StellarEmailCopy.sendNewCode) {
                Task { await sendCode(firstTime: false) }
            }
            .disabled(working)
            .transition(.opacity)
        }
    }

    private var primaryTitle: Text {
        switch primaryID {
        case .send: Text("Send code", tableName: "StellarOnboarding", comment: "Onboarding, Continue with email: the bottom button, which emails a 6-digit code to the address typed (a verb)")
        case .sending: Text("Sending…", tableName: "StellarOnboarding", comment: "Onboarding, Continue with email: the bottom button while the 6-digit code is being emailed")
        case .confirm: Text("Confirm")
        }
    }

    private var primaryID: DockTitle {
        switch phase {
        case .email: sending ? .sending : .send
        case .code: .confirm
        }
    }

    private var primaryBusy: Bool {
        phase == .email ? sending : (confirming || signedIn)
    }

    private var primaryEnabled: Bool {
        switch phase {
        case .email: canSend && !working
        case .code: code.count == StellarEmailText.codeLength && !working
        }
    }

    // MARK: State

    /// Anything under way, or the hand-off: Back, the fields and the links wait.
    private var working: Bool { sending || confirming || signedIn }

    /// The address typed, trimmed.
    private var trimmedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canSend: Bool { StellarEmailText.isPlausibleEmail(trimmedEmail) }

    /// Whether `phase`'s items show: the phase leaving stays as it is while it goes, the one coming shows once it has
    /// appeared (`entered`), and plays its entrance then.
    private func shown(_ which: Phase) -> Bool {
        which != phase || entered == which
    }

    // MARK: Actions

    /// Emails a 6-digit code to the address, then shows the code phase. Sending again for the address a code went to
    /// moments ago, on this screen or before Back, goes back to that code without another; a new one is sent only when
    /// asked, after the countdown.
    private func sendCode(firstTime: Bool) async {
        guard canSend, !working else { return }
        let mail = trimmedEmail
        if firstTime, let until = model.emailCodeResendAt(mail) {
            clearIssue()
            sentTo = mail
            resendAt = until
            resendRemaining = StellarEmailText.secondsLeft(until: until, now: .now)
            enterCode()
            return
        }
        if firstTime, olderAccount == mail {
            showOlderAccount(mail)
            return
        }
        sending = true
        defer { sending = false }
        clearIssue()
        emailFocused = false
        if firstTime {
            // An older email-and-password account for this address: point there, send no code. Not known within 3 s
            // (refused, failed, offline, not deployed yet): the code goes out as it did before the check.
            let client = env.social.client
            if await Self.olderAccountCheck({ try await client.olderEmailAccount(email: mail) }) == true {
                showOlderAccount(mail)
                return
            }
        }
        do {
            try await session.sendEmailCode(to: mail)
            model.noteEmailCodeSent(to: mail)
            sentTo = mail
            code = ""
            resendRemaining = OnboardingTiming.resendSeconds
            resendAt = Date.now.addingTimeInterval(TimeInterval(OnboardingTiming.resendSeconds))
            enterCode()
            if !firstTime {
                withAnimation(OnboardingMotion.settle(reduceMotion)) { toast = true }
                OnboardingAnnounce.polite(liteTr(StellarEmailCopy.sent))
            }
        } catch {
            show(StellarEmailCodeIssue.classify(error, at: .send, accountFailed: false))
        }
    }

    /// Checks the code with Privy and signs in; once the account is adopted the steps take over and the screen keeps
    /// waiting. A code Privy refuses reads as wrong or expired; a good code whose account couldn't be set up says so
    /// (the session records that failure, `Session.lastError`), so nobody is told a right code was wrong.
    private func confirm() async {
        guard code.count == StellarEmailText.codeLength, let mail = sentTo, !working else { return }
        confirming = true
        defer { confirming = false }
        clearIssue()
        let digits = code
        do {
            try await session.signIn(email: mail, code: digits)
            // Privy took the code: it is spent, so coming back here (after a sign-out) sends a new one at once.
            model.forgetEmailCode(to: mail)
            guard session.address != nil else { return }
            signedIn = true
            codeFocused = false
            Haptics.success()
        } catch {
            code = ""
            let taken = session.lastError != nil
            let found = StellarEmailCodeIssue.classify(error, at: .confirm, accountFailed: taken)
            if taken || found == .failed {
                // Privy took this code (whatever then failed: offline, too many tries, the account), so it is spent:
                // a new one can be sent at once, and Send code never goes back to the spent one.
                resendAt = nil
                resendRemaining = 0
                model.forgetEmailCode(to: mail)
            }
            show(found)
        }
    }

    /// The code phase, from the email: the email leaves toward leading and the code comes in from trailing.
    private func enterCode() {
        guard phase != .code else { return }
        phaseMoved = true
        withAnimation(OnboardingMotion.settle(reduceMotion)) { phase = .code }
        requestFocus(.code)
    }

    /// Back to the email, the way the code came in.
    private func useDifferentEmail() {
        guard phase == .code, !working else { return }
        codeFocused = false
        code = ""
        toast = false
        clearIssue()
        withAnimation(OnboardingMotion.settle(reduceMotion)) { phase = .email }
        requestFocus(.emailTitle)
    }

    /// Shows an error: it rises in, with the error haptic, is announced at once, and takes VoiceOver's focus after.
    private func show(_ found: StellarEmailCodeIssue) {
        withAnimation(OnboardingMotion.settle(reduceMotion)) {
            toast = false
            issue = found
        }
        Haptics.error()
        OnboardingAnnounce.urgent(liteTr(found.message))
        requestFocus(.error)
    }

    private func showOlderAccount(_ mail: String) {
        withAnimation(OnboardingMotion.settle(reduceMotion)) { olderAccount = mail }
        OnboardingAnnounce.urgent(liteTr(Self.olderAccountFound))
        requestFocus(.olderAccount)
    }

    /// Whether the address has an older email-and-password account (`email-account-check`), or nil when that isn't known
    /// within `limit`: a refusal, a failure, no connection or the time running out. nil sends the code as before.
    static func olderAccountCheck(limit: Duration = .seconds(3), _ ask: @escaping @Sendable () async throws -> Bool) async -> Bool? {
        await withTaskGroup(of: Bool?.self) { group in
            group.addTask { try? await ask() }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func clearIssue() {
        if a11yFocus == .error { a11yFocus = nil }
        withAnimation(OnboardingMotion.settle(reduceMotion)) { issue = nil }
    }

    private func requestFocus(_ target: FocusRequest.Target) {
        focusSerial += 1
        focusRequest = FocusRequest(target: target, serial: focusSerial)
    }

    /// Rolls the seconds left before another code can be sent, from the time it may be sent, until none are left.
    private func countDown() async {
        while let until = resendAt {
            let left = StellarEmailText.secondsLeft(until: until, now: .now)
            if left != resendRemaining {
                withAnimation(OnboardingMotion.settle(reduceMotion)) { resendRemaining = left }
            }
            guard left > 0, await OnboardingTiming.pause(Self.countdownStep) else { return }
        }
    }

    // MARK: Text

    /// The resend countdown's step.
    private static let countdownStep: Duration = .seconds(1)

    private static var subtitle: LocalizedStringResource {
        LocalizedStringResource("A 6-digit code goes to your email. No password.", table: "StellarOnboarding", comment: "Onboarding, Continue with email: under the title. The address typed gets a 6-digit code (from DyorHQ's sign-in service) that signs up or signs in; there is no password to make or remember")
    }

    static var olderAccountFound: LocalizedStringResource {
        LocalizedStringResource("This email has an account with a password.", table: "StellarOnboarding", comment: "Onboarding, Continue with email: shown under the email field instead of sending a code, when the address belongs to an account made with an email and a password in an earlier version of DyorHQ. The button under it opens that sign-in. DyorHQ is never translated")
    }

    static var useEmailAndPassword: LocalizedStringResource {
        LocalizedStringResource("Use Email and password", table: "StellarOnboarding", comment: "Onboarding, Continue with email: the button under 'This email has an account with a password.' It opens the Email and password sign-in (the More options row of that name, its title as that row shows it) with the address filled in")
    }

    private static var olderAccountNote: LocalizedStringResource {
        LocalizedStringResource("Made an account with an email and a password before? It won't open here: use Email and password in More options.", table: "StellarOnboarding", comment: "Onboarding, Continue with email: under the email field, for someone whose account was made with an email and a password in an earlier version: that account opens from the first screen's More options, row Email and password (its title as that row shows it). That account doesn't open on this screen; going on here makes a different account. Quote the screen names as the language quotes interface names")
    }

    private static var disabledHint: Text {
        Text("Enter your email first.", tableName: "StellarOnboarding", comment: "Onboarding, Continue with email, VoiceOver: why Send code can't be used yet")
    }
}

/// Why Continue with email didn't go through, as the screen says it.
enum StellarEmailCodeIssue: Equatable {
    /// No connection.
    case offline
    /// Privy refused for too many tries in a short time.
    case tooMany
    /// The address was refused when the code was asked for.
    case badEmail
    /// Privy refused the code: wrong, or expired.
    case wrongCode
    /// Privy couldn't be reached, failed, or isn't set up in this build: email sign-in isn't available right now.
    case unavailable
    /// Privy took the code, but the account couldn't be set up (its wallet): nothing was sent.
    case failed

    /// Where it went wrong: asking for the code, or checking it.
    enum Step {
        case send, confirm
    }

    /// What `error`, thrown at `step`, means. `accountFailed`: the code was taken and the account's adoption failed
    /// (the session recorded it), told apart from a refused code. Privy's errors carry its own English words, never
    /// shown. The service not answering (any network failure but the device being offline, Privy's 5xx, a malformed
    /// answer) is never read as a wrong code or a wrong address; only Privy's refusal is.
    static func classify(_ error: Error, at step: Step, accountFailed: Bool, depth: Int = 0) -> StellarEmailCodeIssue {
        if FailureKind.of(error) == .offline { return .offline }
        let ns = error as NSError
        if depth < 4, let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            let inner = classify(underlying, at: step, accountFailed: accountFailed, depth: depth + 1)
            if inner == .offline || inner == .unavailable { return inner }
        }
        let notAnswered: StellarEmailCodeIssue = accountFailed ? .failed : .unavailable
        if ns.domain == NSURLErrorDomain || error is CancellationError { return notAnswered }
        if let api = error as? ApiError {
            switch api {
            case .apiError(let httpCode, _, _):
                if httpCode == 429 { return .tooMany }
                switch step {
                case .send:
                    // Only a refused address reads as one; any other refusal (a client or origin Privy turns away)
                    // isn't the person's input, and never tells which addresses have accounts.
                    return httpCode == 400 || httpCode == 422 ? .badEmail : .unavailable
                case .confirm:
                    return (400..<500).contains(httpCode) ? (accountFailed ? .failed : .wrongCode) : notAnswered
                }
            case .networkError(let responseCode, _):
                return responseCode == 429 ? .tooMany : notAnswered
            default:
                return notAnswered
            }
        }
        if let privy = error as? PrivyError {
            return classify(privy.errorCode, at: step, accountFailed: accountFailed, depth: depth)
        }
        return notAnswered
    }

    /// What Privy's own error code means (`PrivyError.errorCode`): its incorrect-credentials refusal is the wrong
    /// address or code; a wallet that couldn't be made is the account failing; an error during authentication is read
    /// for what it wraps (the device offline, the service not answering).
    static func classify(_ code: PrivyErrorCode, at step: Step, accountFailed: Bool, depth: Int = 0) -> StellarEmailCodeIssue {
        if case .initializationFailed = code { return .unavailable }
        if case .embeddedWalletFailure = code { return .failed }
        if case .authenticationFailure(let reason) = code {
            if case .failureDuringAuthentication(let inner) = reason, depth < 4 {
                return classify(inner, at: step, accountFailed: accountFailed, depth: depth + 1)
            }
            if case .incorrectCredentials = reason { return step == .send ? .badEmail : .wrongCode }
        }
        return accountFailed ? .failed : .unavailable
    }

    /// The sentence the screen shows and VoiceOver says, in the app's language.
    var message: LocalizedStringResource {
        switch self {
        case .offline:
            OnboardingCopy.offline
        case .tooMany:
            OnboardingCopy.tooMany
        case .badEmail:
            LocalizedStringResource("Check the email address and try again.", table: "StellarOnboarding", comment: "Onboarding, Continue with email: the address typed was refused when the 6-digit code was asked for (it isn't a working email address)")
        case .wrongCode:
            StellarEmailCopy.codeError
        case .unavailable:
            LocalizedStringResource("Email sign-in isn't available right now. Try again later, or choose another way.", table: "StellarOnboarding", comment: "Onboarding, Continue with email: the email sign-in service couldn't be reached or failed (not the person's fault). Another way means the first screen's other sign-in buttons")
        case .failed:
            LocalizedStringResource("Couldn't sign in with email. Try again, or choose another way.", table: "StellarOnboarding", comment: "Onboarding, Continue with email: the code was right but the account couldn't be set up. Another way means the first screen's other sign-in buttons")
        }
    }
}
#endif
