// Sign in with email (the approved "Trailhead" spec): an account made with an email and a password in an earlier
// version, signed in on this iPhone. Sign-in only: the email and password re-create the account with no code, through
// the app's one log-in gate (`EmailPasswordView.verifyBinding`). When the email's anonymous budget at `email-pepper` is
// spent (`EmailPepperError`), a code phase emails a one-time code, proves the email with it, and signs in again. The
// check for an account made before September 24, 2026 and the password reset open the app's own email screen
// (`StellarEmailLegacyView`). Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import SwiftUI
import UIKit

/// Sign in with email, pushed from More options.
struct StellarEmailSignInView: View {
    /// Onboarding's model. The container records the sign-in when the session changes, so the screen only holds it.
    let model: StellarOnboardingModel

    @Environment(Session.self) private var session
    @Environment(AppEnvironment.self) private var env
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    @State private var phase: Phase = .form
    /// The phase whose items have played their entrance (`shown(_:)`).
    @State private var entered: Phase = .form
    /// The phase has changed at least once. From then on the form plays its entrance too; the push doesn't.
    @State private var phaseMoved = false
    @State private var email = ""
    @State private var password = ""
    @State private var showPassword = false
    /// A sign-in is running. A sign-in that went through keeps it, so nothing can be used during the hand-off.
    @State private var busy = false
    /// A code is being sent.
    @State private var sending = false
    /// A code is being checked (and, once it is good, the sign-in that follows).
    @State private var confirming = false
    /// The sign-in went through: the screen waits for the steps to take over.
    @State private var signedIn = false
    @State private var issue: StellarEmailIssue?
    /// The wrong-credentials error carries the curly-quote hint: the password tried has a plain quote or a dash
    /// (`StellarEmailText.needsQuoteHint`), which iOS may have typed differently when the password was made.
    @State private var quoteHint = false
    /// The `.other` error came from `EmailPepperError` after a code was verified: it offers a new code.
    @State private var offersNewCode = false
    @State private var confirmReset = false
    @State private var code = ""
    /// When another code may be sent, and the whole seconds until then (on screen, rolled each second). Kept as a time,
    /// so a stay in the background (reading the code in Mail) counts.
    @State private var resendAt: Date?
    @State private var resendRemaining = 0
    /// The email the last code went to, normalized.
    @State private var sentTo: String?
    /// A code was verified on this screen and its proof is remembered: a further `EmailPepperError` is shown, never
    /// answered with another code on its own.
    @State private var codeVerified = false
    /// "New code sent." shows under the cells.
    @State private var toast = false
    /// The older flow last opened, kept while it pops, so the pushed screen never goes blank on the way out.
    @State private var legacy: StellarEmailLegacyEntry?
    @State private var legacyShown = false
    @State private var legacyPushes = 0
    @FocusState private var emailFocused: Bool
    /// The password and code fields are UIKit text fields, outside `FocusState`.
    @State private var passwordFocused = false
    @State private var codeFocused = false
    @AccessibilityFocusState private var a11yFocus: A11yTarget?
    @State private var focusRequest: FocusRequest?
    @State private var focusSerial = 0

    /// `email`: the address to start with (Continue with email found it has an account here), else empty.
    init(model: StellarOnboardingModel, email: String = "") {
        self.model = model
        _email = State(initialValue: email)
    }

    /// The form (email and password), or the code the form asked for.
    private enum Phase: Equatable {
        case form, code
    }

    /// Where VoiceOver can be sent.
    private enum A11yTarget: Hashable {
        case formTitle, codeTitle, error
    }

    /// A focus move asked for: made once, after its wait, and never again (a return from an older flow moves nothing).
    private struct FocusRequest: Equatable {
        enum Target: Equatable {
            /// The code field takes the keyboard once the code content has settled; VoiceOver starts at its title.
            case code
            /// VoiceOver starts at the form's title once it has settled.
            case formTitle
            /// VoiceOver moves to the error once its announcement is under way.
            case error
        }

        let target: Target
        let serial: Int

        var wait: Duration {
            target == .error ? OnboardingTiming.focusAfterAnnounce : OnboardingTiming.screenSettled
        }
    }

    /// The primary's title, for its crossfade.
    private enum DockTitle: Hashable {
        case signIn, signingIn, confirm
    }

    var body: some View {
        OnboardingStepScaffold(track: nil, topPadding: OnboardingLayout.formTitleTop) {
            // Both phases share one place, so the one leaving and the one coming overlap as they cross.
            ZStack(alignment: .topLeading) {
                switch phase {
                case .form:
                    formContent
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
        .navigationDestination(isPresented: $legacyShown) {
            if let legacy {
                StellarEmailLegacyView(entry: legacy).id(legacyPushes)
            }
        }
        .onChange(of: code) { old, new in
            let digits = StellarEmailText.codeDigits(new)
            if digits != new { code = digits }
            // Only on the change that completes the code: a paste that is cleaned up changes it twice, and confirms once.
            if StellarEmailText.completesCode(from: old, to: new) {
                Task { await confirm() }
            }
        }
        // A verified code proves one email: another email is asked for a code of its own.
        .onChange(of: email) { _, _ in codeVerified = false }
        .task(id: resendAt) { await countDown() }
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
            case .formTitle:
                a11yFocus = .formTitle
            case .error:
                a11yFocus = .error
            }
        }
        // Email proofs live only as long as this screen's flow (an older flow pushed on top keeps its own).
        .onDisappear {
            let client = env.social.client
            Task { await client.forgetEmailProofs() }
            codeVerified = false
        }
    }

    // MARK: The form

    private var formContent: some View {
        let visible = shown(.form)
        let plays = phaseMoved
        return VStack(alignment: .leading, spacing: 0) {
            Paragraph(Self.title)
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(OnboardingColor.textPrimary)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($a11yFocus, equals: .formTitle)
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
            Text("Password")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(OnboardingColor.textSecondary)
                .accessibilityHidden(true)
                .padding(.top, Space.close)
                .stepItem(visible, plays: plays, fromLeading: true, 4)
            passwordField
                .padding(.top, Space.hair)
                .stepItem(visible, plays: plays, fromLeading: true, 5)
            Paragraph(Self.note)
                .font(.footnote)
                .foregroundStyle(OnboardingColor.textSecondary)
                .padding(.top, Space.tight)
                .stepItem(visible, plays: plays, fromLeading: true, 6)
            OnboardingLinkButton(Text("Forgot your password?", tableName: "StellarOnboarding", comment: "Onboarding, Sign in with email: the link under the password that asks first, then opens the password reset"),
                                 alignment: .leading) {
                confirmReset = true
            }
            .disabled(working)
            .confirmationDialog(Text("Reset your password?", tableName: "StellarOnboarding", comment: "Onboarding, Sign in with email: the title of the question asked before the password reset opens"),
                                isPresented: $confirmReset, titleVisibility: .visible) {
                Button(role: .destructive) {
                    open(.reset(email: email))
                } label: {
                    Text("Reset password")
                }
            } message: {
                Text("A new password makes a new, empty wallet. The old wallet needs the old password.", tableName: "StellarOnboarding", comment: "Onboarding, Sign in with email: the message of the question asked before the password reset. A reset links the email to a new, empty wallet; what the old wallet holds stays there, reachable only with the old password")
            }
            .padding(.top, Space.tight)
            .stepItem(visible, plays: plays, fromLeading: true, 7)
            errorSlot
            // At AX3 and larger the dock drops its 'Next:' line, and the screen shows it here.
            if !OnboardingDock<EmptyView, EmptyView>.showsNextLine(typeSize) {
                Paragraph(Self.next)
                    .font(.footnote)
                    .foregroundStyle(OnboardingColor.textSecondary)
                    .padding(.top, Space.group)
            }
        }
        .onAppear { entered = .form }
    }

    private var emailField: some View {
        TextField(text: $email, prompt: nil) {
            Text("Email")
        }
        .textContentType(.username)
        .keyboardType(.emailAddress)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .submitLabel(.next)
        .onSubmit { passwordFocused = true }
        .focused($emailFocused)
        .font(.body)
        .accessibilityLabel(Text("Email"))
        .frame(minHeight: StellarEmailLayout.fieldText)
        .onboardingField(focused: emailFocused)
        .disabled(working)
    }

    /// The password, in a UIKit field that types exactly the keys pressed, and the eye that shows it.
    private var passwordField: some View {
        HStack(spacing: 0) {
            StellarPasswordInput(accessibilityName: tr("Password"), text: $password, secure: !showPassword, focused: $passwordFocused)
                .frame(minHeight: StellarEmailLayout.fieldText)
            Button {
                showPassword.toggle()
            } label: {
                Image(systemName: showPassword ? "eye.slash" : "eye")
                    .foregroundStyle(OnboardingColor.textSecondary)
                    .frame(minWidth: OnboardingLayout.touchTarget, minHeight: OnboardingLayout.touchTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showPassword ? Text("Hide password") : Text("Show password"))
            // The 44 pt target reaches into the field's insets, so the field stays 52 pt tall.
            .padding(.vertical, -StellarEmailLayout.eyeOverhang.height)
            .padding(.trailing, -StellarEmailLayout.eyeOverhang.width)
        }
        .onboardingField(focused: passwordFocused)
        .disabled(working)
    }

    // MARK: The code

    private var codeContent: some View {
        let visible = shown(.code)
        return VStack(alignment: .leading, spacing: 0) {
            Paragraph(Self.codeTitle)
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(OnboardingColor.textPrimary)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($a11yFocus, equals: .codeTitle)
                .stepItem(visible, plays: true, fromLeading: false, 0)
            Paragraph(StellarEmailCopy.codeSentTo(email))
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
                    Text(verbatim: liteTr(Self.sent))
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
            .disabled(confirming || sending)
            .padding(.top, Space.base)
            .stepItem(visible, plays: true, fromLeading: false, 3)
        }
        .onAppear { entered = .code }
    }

    /// One text field, drawn as six cells over it (the field's own text and caret are clear). It takes AutoFill from
    /// Messages and Mail, and a paste from its menu. VoiceOver reads it as one element with the digits typed.
    private var codeField: some View {
        StellarCodeCells(digits: code, active: codeFocused, large: typeSize.isAccessibilitySize)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .background {
                StellarCodeInput(accessibilityName: tr("6-digit code"), text: $code, focused: $codeFocused)
            }
    }

    // MARK: Errors

    /// The error under the form or the code, with what it offers: the older account check after wrong credentials, a
    /// new code after a proof the server refused.
    @ViewBuilder
    private var errorSlot: some View {
        if let issue {
            VStack(alignment: .leading, spacing: 0) {
                message(for: issue).view
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityFocused($a11yFocus, equals: .error)
                if issue == .wrong {
                    OnboardingLinkButton(Text("Signed up before September 24, 2026?"), alignment: .leading) {
                        open(.olderAccount(email: email, password: password))
                    }
                    // The check runs on what the fields hold now, so both must still be there.
                    .disabled(working || !canSignIn)
                } else if offersNewCode {
                    // The same wait as the dock's: a code sent moments ago isn't sent again.
                    resendControl(leading: true)
                }
            }
            .padding(.top, Space.base)
            .transition(.onboardingRise(Space.tight, reduceMotion: reduceMotion))
        }
    }

    /// What an issue says: a key, or text made at run time, shown and spoken the same.
    private struct Message {
        let view: InlineError
        let spoken: String
    }

    private func message(for issue: StellarEmailIssue) -> Message {
        switch issue {
        case .wrong:
            guard quoteHint else { return Message(view: InlineError(message: Self.wrong), spoken: liteTr(Self.wrong)) }
            // The app's own curly-quote hint (Localizable), after this screen's sentence.
            let hinted = tr("\(liteTr(Self.wrong)) If you made this password with it shown (the eye button), iOS may have typed curly quotes or a long dash in it: hold the key down to type those.")
            return Message(view: InlineError(message: hinted), spoken: hinted)
        case .offline:
            return Message(view: InlineError(message: OnboardingCopy.offline), spoken: liteTr(OnboardingCopy.offline))
        case .tooMany:
            return Message(view: InlineError(message: OnboardingCopy.tooMany), spoken: liteTr(OnboardingCopy.tooMany))
        case .outage:
            // An outage never reads as a wrong password, so nobody resets one that was right: the app's own sentence.
            let outage = tr("We couldn’t reach DyorHQ to check your password. Nothing is wrong with your password or your wallet: try again in a few minutes, and don’t reset your password meanwhile — a reset creates a new, empty wallet.")
            return Message(view: InlineError(message: outage), spoken: outage)
        case .code:
            return Message(view: InlineError(message: Self.codeError), spoken: liteTr(Self.codeError))
        case .needsCode:
            // Never shown as such (a sign-in turns it into the code phase or `.other`); its own words if it ever is.
            let text = describe(EmailPepperError.verificationRequired(retryAfter: nil))
            return Message(view: InlineError(message: text), spoken: text)
        case .other(let text):
            return Message(view: InlineError(message: text), spoken: text)
        }
    }

    // MARK: The dock

    private var dock: some View {
        OnboardingDock(next: phase == .form ? Self.next : nil, keyboardUp: phase == .form && (emailFocused || passwordFocused)) {
            OnboardingPrimaryButton(primaryTitle, titleID: primaryID, isBusy: primaryBusy, isEnabled: primaryEnabled) {
                switch phase {
                case .form: Task { await signIn() }
                case .code: Task { await confirm() }
                }
            }
            .accessibilityHint(phase == .form && !formWorking && !canSignIn ? Self.disabledHint : Text(verbatim: ""))
        } secondary: {
            // The code phase keeps its slot while the number pad is up: a new code must stay in reach.
            if phase == .code {
                resendControl(leading: false)
            }
        }
    }

    /// "Send a new code", or the time left until another can be sent (rolled each second, a fade with Reduce Motion):
    /// centred in the code phase's dock, and leading under a proof the server refused.
    @ViewBuilder
    private func resendControl(leading: Bool) -> some View {
        if resendRemaining > 0 {
            StellarEmailCopy.sendNewCodeIn(resendRemaining)
                .font(.body.weight(.semibold))
                .foregroundStyle(OnboardingColor.textSecondary)
                .multilineTextAlignment(leading ? .leading : .center)
                .contentTransition(reduceMotion ? .opacity : .numericText(countsDown: true))
                .frame(maxWidth: .infinity, minHeight: OnboardingLayout.touchTarget, alignment: leading ? .leading : .center)
                .transition(.opacity)
        } else {
            OnboardingLinkButton(Self.sendNewCode, alignment: leading ? .leading : .center) {
                Task { await sendCode(firstTime: false) }
            }
            .disabled(working)
            .transition(.opacity)
        }
    }

    private var primaryTitle: Text {
        switch primaryID {
        case .signIn: Text("Sign in", tableName: "StellarOnboarding", comment: "Onboarding, Sign in with email: the bottom button, which signs in with the email and password (a verb)")
        case .signingIn: Text("Signing in…", tableName: "StellarOnboarding", comment: "Onboarding, Sign in with email: the bottom button while the sign-in runs")
        case .confirm: Text("Confirm")
        }
    }

    private var primaryID: DockTitle {
        switch phase {
        case .form: formWorking ? .signingIn : .signIn
        case .code: .confirm
        }
    }

    private var primaryBusy: Bool {
        phase == .form ? formWorking : confirming
    }

    private var primaryEnabled: Bool {
        switch phase {
        case .form: canSignIn
        case .code: code.count == StellarEmailText.codeLength && !confirming && !sending
        }
    }

    // MARK: State

    /// Anything under way, or the hand-off: Back, the fields and the links wait.
    private var working: Bool { busy || signedIn || sending || confirming }

    /// The form's button is busy: the sign-in, the hand-off, or the code it is sending.
    private var formWorking: Bool { busy || signedIn || sending }

    private var canSignIn: Bool { StellarEmailText.isPlausibleEmail(email) && !password.isEmpty }

    /// Whether `phase`'s items show: the phase leaving stays as it is while it goes, the one coming shows once it has
    /// appeared (`entered`), and plays its entrance then.
    private func shown(_ which: Phase) -> Bool {
        which != phase || entered == which
    }

    // MARK: Actions

    /// Signs in with the email and password, as the app's log-in does (`EmailPasswordView`), with the one shared gate.
    private func signIn() async {
        guard !busy, !signedIn, !sending else { return }
        busy = true
        clearIssue()
        emailFocused = false
        passwordFocused = false
        let client = env.social.client
        let mail = email, secret = password
        do {
            _ = try await session.logInWithPassword(email: mail, password: secret,
                                                    pepper: { e, t in try await client.emailPepper(e: e, t: t) },
                                                    verify: { normalized, account in try await EmailPasswordView.verifyBinding(normalized, account, backend: client) })
            signedIn = true
            await client.forgetEmailProofs()
            Haptics.success()
            return // `busy` stays: the steps take over from here.
        } catch {
            await client.signOut() // never leave a check-in session behind a failed log-in
            let found = StellarEmailIssue.classify(error)
            if found == .needsCode {
                busy = false
                if codeVerified {
                    show(.other(describe(error)), offersNewCode: true)
                } else if sentTo == EmailWallet.normalize(mail), resendRemaining > 0 {
                    // A code went to this email moments ago and is still good: back to it, without another.
                    enterCode()
                } else {
                    await sendCode(firstTime: true)
                }
                return
            }
            show(found, quoteHint: found == .wrong && StellarEmailText.needsQuoteHint(secret))
        }
        busy = false
    }

    /// Emails a one-time code, then shows the code phase. The first is sent by the sign-in on its own, once; a new one
    /// only when asked, after the countdown.
    private func sendCode(firstTime: Bool) async {
        guard !sending, !busy, !confirming, !signedIn else { return }
        sending = true
        defer { sending = false }
        let mail = email
        do {
            try await session.sendSignUpCode(to: mail)
            sentTo = EmailWallet.normalize(mail)
            code = ""
            clearIssue()
            resendRemaining = OnboardingTiming.resendSeconds
            resendAt = Date.now.addingTimeInterval(TimeInterval(OnboardingTiming.resendSeconds))
            enterCode()
            if !firstTime {
                withAnimation(OnboardingMotion.settle(reduceMotion)) { toast = true }
                OnboardingAnnounce.polite(liteTr(Self.sent))
            }
        } catch {
            show(StellarEmailIssue.classify(error))
        }
    }

    /// Checks the code; once it is good, its proof pays for this email's pepper and the sign-in runs again. One check at
    /// a time, so the session's guard against adopting the code's own wallet is never raced.
    private func confirm() async {
        guard code.count == StellarEmailText.codeLength, !confirming, !busy, !sending, !signedIn else { return }
        confirming = true
        defer { confirming = false }
        clearIssue()
        let mail = email, digits = code
        do {
            let token = try await session.verifyEmailCapturingToken(email: mail, code: digits)
            // Sent only to `email-pepper`, for this email, and forgotten when the flow ends.
            await env.social.client.rememberEmailProof(token, forEmail: mail)
            codeVerified = true
            code = ""
            codeFocused = false
            toast = false
            withAnimation(OnboardingMotion.settle(reduceMotion)) { phase = .form }
            requestFocus(.formTitle)
            await signIn()
        } catch {
            code = ""
            show(StellarEmailIssue.classify(error) == .offline ? .offline : .code)
        }
    }

    /// The code phase, from the form: the form leaves toward leading and the code comes in from trailing.
    private func enterCode() {
        guard phase != .code else { return }
        phaseMoved = true
        withAnimation(OnboardingMotion.settle(reduceMotion)) { phase = .code }
        requestFocus(.code)
    }

    /// Back to the form, the way the code came in.
    private func useDifferentEmail() {
        guard phase == .code, !confirming, !sending else { return }
        codeFocused = false
        code = ""
        toast = false
        clearIssue()
        withAnimation(OnboardingMotion.settle(reduceMotion)) { phase = .form }
        requestFocus(.formTitle)
    }

    /// Opens an older flow in the app's own email screen, with what was typed here.
    private func open(_ entry: StellarEmailLegacyEntry) {
        guard !legacyShown, !working else { return }
        emailFocused = false
        passwordFocused = false
        // A focus move still waiting would otherwise be made when this screen comes back.
        focusRequest = nil
        legacy = entry
        legacyPushes += 1
        legacyShown = true
    }

    /// Shows an error: it rises in, with the error haptic, is announced at once, and takes VoiceOver's focus after.
    private func show(_ found: StellarEmailIssue, quoteHint hint: Bool = false, offersNewCode offers: Bool = false) {
        quoteHint = hint
        offersNewCode = offers
        withAnimation(OnboardingMotion.settle(reduceMotion)) {
            toast = false
            issue = found
        }
        Haptics.error()
        OnboardingAnnounce.urgent(message(for: found).spoken)
        requestFocus(.error)
    }

    private func clearIssue() {
        if a11yFocus == .error { a11yFocus = nil }
        withAnimation(OnboardingMotion.settle(reduceMotion)) { issue = nil }
        quoteHint = false
        offersNewCode = false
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

    private static var title: LocalizedStringResource {
        LocalizedStringResource("Sign in with email", table: "StellarOnboarding", comment: "Onboarding, Sign in with email: the screen's title, for an account made with an email and a password in an earlier version. Signing in only, never signing up")
    }

    private static var subtitle: LocalizedStringResource {
        LocalizedStringResource("For accounts made with an email in an earlier version of DyorHQ.", table: "StellarOnboarding", comment: "Onboarding, Sign in with email: under the title, who the screen is for. DyorHQ is never translated")
    }

    private static var note: LocalizedStringResource {
        LocalizedStringResource("Your password unlocks this account. DyorHQ can't recover it.", table: "StellarOnboarding", comment: "Onboarding, Sign in with email: under the password. The password is the account's only key: DyorHQ can't reset it or send it by email. DyorHQ is never translated")
    }

    private static var next: LocalizedStringResource { StellarEmailCopy.next }

    private static var disabledHint: Text {
        Text("Enter your email and password first.", tableName: "StellarOnboarding", comment: "Onboarding, Sign in with email, VoiceOver: why Sign in can't be used yet")
    }

    private static var codeTitle: LocalizedStringResource { StellarEmailCopy.codeTitle }

    private static var sent: LocalizedStringResource { StellarEmailCopy.sent }

    private static var wrong: LocalizedStringResource {
        LocalizedStringResource("That email and password don't match an account. Check both and try again.", table: "StellarOnboarding", comment: "Onboarding, Sign in with email: the email and password don't open an account. Also said when the email has no account, so the screen never tells which emails have one")
    }

    private static var codeError: LocalizedStringResource { StellarEmailCopy.codeError }

    private static var sendNewCode: Text { StellarEmailCopy.sendNewCode }
}

/// Why a sign-in with email didn't go through, as the screen says it.
enum StellarEmailIssue: Equatable {
    /// The email and password open no account. Also said when the email has none, so the screen never tells which
    /// emails have one.
    case wrong
    case offline
    /// DyorHQ's server couldn't be reached or failed: never read as a wrong password.
    case outage
    case tooMany
    /// The email's anonymous budget is spent, or a proof went stale (`EmailPepperError`): a one-time code proves it.
    case needsCode
    /// The code was wrong or has expired (set by the code's check).
    case code
    /// Anything else, in its own words.
    case other(String)

    static func classify(_ error: Error) -> StellarEmailIssue {
        if case SessionError.emailNotVerified = error { return .wrong }
        if let supabase = error as? SupabaseError, case .rateLimited = supabase { return .tooMany }
        if FailureKind.of(error) == .offline { return .offline }
        if SupabaseError.isOutage(error) { return .outage }
        if error is EmailPepperError { return .needsCode }
        return .other(describe(error))
    }
}

/// The code phase's words, the same on both email screens (Sign in with email, and Continue with email): one key
/// each, with one comment.
enum StellarEmailCopy {
    static var codeTitle: LocalizedStringResource {
        LocalizedStringResource("Check your email", table: "StellarOnboarding", comment: "Onboarding, the email screens: the title while the screen waits for the 6-digit code it emailed")
    }

    /// Under the title: the code went to `email`, partly hidden (`StellarEmailText.masked`).
    static func codeSentTo(_ email: String) -> LocalizedStringResource {
        LocalizedStringResource("Enter the 6-digit code sent to \(StellarEmailText.masked(email)).", table: "StellarOnboarding", comment: "Onboarding, the email screens: under Check your email. %@ is the email the code went to, partly hidden: its first letter, •••, then @ and the domain")
    }

    static var sent: LocalizedStringResource {
        LocalizedStringResource("New code sent.", table: "StellarOnboarding", comment: "Onboarding, the email screens: shown under the code for a few seconds, and spoken, once a new code was emailed")
    }

    static var codeError: LocalizedStringResource {
        LocalizedStringResource("That code didn't work. Check it, or send a new one.", table: "StellarOnboarding", comment: "Onboarding, the email screens: the 6-digit code was wrong or has expired")
    }

    static var next: LocalizedStringResource {
        LocalizedStringResource("Next: DyorHQ gets your account ready.", table: "StellarOnboarding", comment: "Onboarding, the email screens: the line above the bottom button, saying what comes after it (the account's setup). DyorHQ is never translated")
    }

    static var useDifferentEmail: Text {
        Text("Use a different email", tableName: "StellarOnboarding", comment: "Onboarding, the email screens: the link under the 6-digit code that goes back to the email field (and the password, on Sign in with email)")
    }

    /// In place of Send a new code until another can be sent: the time left, `seconds`.
    static func sendNewCodeIn(_ seconds: Int) -> Text {
        Text("Send a new code in \(StellarEmailText.countdown(seconds))", tableName: "StellarOnboarding", comment: "Onboarding, the email screens: in place of Send a new code until another code can be sent. %@ is the time left, in minutes and seconds (0:24)")
    }

    /// The app's own key (Localizable), in the code phase's slot and under a refused proof.
    static var sendNewCode: Text { Text("Send a new code") }
}

/// The screen's text rules: the email as the code phase shows it, the checks that enable Sign in and the quote hint,
/// and the code and its countdown.
enum StellarEmailText {
    /// The code's digits.
    static let codeLength = 6

    /// What stands for the hidden part of an email.
    private static let hidden = "•••"

    /// The email partly hidden: its first character, •••, then @ and the domain ("a•••@example.com"); only ••• without
    /// an @.
    static func masked(_ email: String) -> String {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let at = trimmed.lastIndex(of: "@") else { return hidden }
        let first = trimmed[..<at].first.map(String.init) ?? ""
        return first + hidden + String(trimmed[at...])
    }

    /// Enough of an email to try: the app's own rule (`EmailPasswordView`).
    static func isPlausibleEmail(_ email: String) -> Bool {
        email.contains("@") && email.contains(".") && !email.hasSuffix(".")
    }

    /// The password has a plain quote or a dash, which iOS may have typed as a curly quote or a long dash where the
    /// password was made with it shown: the app's own rule (`EmailPasswordView.logInMessage`).
    static func needsQuoteHint(_ password: String) -> Bool {
        password.contains(where: { "'\"-".contains($0) })
    }

    /// The code in what was typed or pasted: its digits (any script's, as 0-9), at most `codeLength`.
    static func codeDigits(_ typed: String) -> String {
        let digits = typed.compactMap { character -> Character? in
            guard let value = character.wholeNumberValue, (0...9).contains(value) else { return nil }
            return Character(String(value))
        }
        return String(digits.prefix(codeLength))
    }

    /// Whether the code field's change from `old` to `new` completes the code: it has all its digits now and didn't
    /// before. A paste is cleaned up into a second change (`codeDigits`), which completes nothing, so a code confirms
    /// once however it arrives.
    static func completesCode(from old: String, to new: String) -> Bool {
        codeDigits(new).count == codeLength && codeDigits(old).count < codeLength
    }

    /// The whole seconds from `now` until `until`, rounded up, and never below 0.
    static func secondsLeft(until: Date, now: Date) -> Int {
        max(0, Int(until.timeIntervalSince(now).rounded(.up)))
    }

    /// `seconds` as minutes and seconds ("0:24"), in the app's language.
    static func countdown(_ seconds: Int) -> String {
        Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond).locale(L10n.locale))
    }
}

/// The email screens' sizes the spec gives and `OnboardingLayout` doesn't have (shared with `StellarEmailCodeView`).
enum StellarEmailLayout {
    /// A field's line: the field is a button's height (52 pt), less its insets above and below.
    static let fieldText = OnboardingLayout.buttonHeight - 2 * OnboardingLayout.fieldPadding.height
    /// The eye button's 44 pt target ends this far inside the field's trailing edge.
    static let eyeInset: CGFloat = 4
    /// How far the eye's target reaches into the field's insets: to `eyeInset` at the side, and above and below the line.
    static var eyeOverhang: CGSize {
        CGSize(width: OnboardingLayout.fieldPadding.width - eyeInset, height: (OnboardingLayout.touchTarget - fieldText) / 2)
    }
    /// A UIKit field's width when the layout asks for its ideal size, as the app's `PlainTextField` gives it.
    static let idealFieldWidth: CGFloat = 200
    /// A code cell, and a code cell at accessibility sizes (two rows of three).
    static let cell = CGSize(width: 44, height: 52)
    static let largeCell = CGSize(width: 52, height: 60)
    /// The active cell's caret.
    static let caret = CGSize(width: 2, height: 24)
    /// A cell's digit grows with the text size up to here, where it still fits the larger cell.
    static let cellTypeLimit: DynamicTypeSize = .accessibility2
}

extension View {
    /// An item of a phase's content entering from the side the phase comes from, `index` places into its stagger.
    func stepItem(_ shown: Bool, plays: Bool, fromLeading: Bool, _ index: Int) -> some View {
        onboardingEntrance(shown, plays: plays, dx: fromLeading ? -OnboardingLayout.stepShift : OnboardingLayout.stepShift,
                           delay: Double(index) * OnboardingTiming.stagger)
    }
}

/// The six code cells: 44 × 52 on one line, or 52 × 60 in two rows of three at accessibility sizes, each a digit typed
/// or empty. The active one (the next to fill, while the field has the keyboard) has the focused border and a caret.
struct StellarCodeCells: View {
    let digits: String
    let active: Bool
    let large: Bool

    var body: some View {
        let size = large ? StellarEmailLayout.largeCell : StellarEmailLayout.cell
        let length = StellarEmailText.codeLength
        let rows = large ? [0..<length / 2, length / 2..<length] : [0..<length]
        VStack(spacing: Space.tight) {
            ForEach(rows, id: \.lowerBound) { row in
                HStack(spacing: Space.tight) {
                    ForEach(row, id: \.self) { index in
                        cell(index, size: size)
                    }
                }
            }
        }
        // A code reads left to right in every language.
        .environment(\.layoutDirection, .leftToRight)
    }

    private func cell(_ index: Int, size: CGSize) -> some View {
        let shape = RoundedRectangle(cornerRadius: OnboardingLayout.fieldRadius, style: .continuous)
        let typed = Array(digits)
        let isActive = active && index == typed.count
        return ZStack {
            if index < typed.count {
                Text(verbatim: String(typed[index]))
                    .font(.title2.monospacedDigit())
                    .foregroundStyle(OnboardingColor.textPrimary)
                    .dynamicTypeSize(...StellarEmailLayout.cellTypeLimit)
            } else if isActive {
                Rectangle()
                    .fill(OnboardingColor.textPrimary)
                    .frame(width: StellarEmailLayout.caret.width, height: StellarEmailLayout.caret.height)
            }
        }
        .frame(width: size.width, height: size.height)
        .background(OnboardingColor.surface, in: shape)
        .overlay(shape.strokeBorder(isActive ? OnboardingColor.textPrimary : OnboardingColor.controlBorder,
                                    lineWidth: isActive ? OnboardingLayout.fieldFocusBorder : OnboardingLayout.fieldBorder))
    }
}

/// The password field: a UIKit text field with every automatic rewrite off, as the app's own email screen has
/// it (`PlainTextField`), in onboarding's colours. SwiftUI's SecureField and TextField would let iOS turn a typed ' or
/// -- into a curly quote or a long dash once the password is shown, and the password is the account's key: its
/// characters must be exactly the keys pressed.
private struct StellarPasswordInput: UIViewRepresentable {
    /// VoiceOver's name for the field, in the app's language (a UIKit field takes a `String`).
    let accessibilityName: String
    @Binding var text: String
    let secure: Bool
    @Binding var focused: Bool

    func makeCoordinator() -> StellarFieldCoordinator { StellarFieldCoordinator(text: $text, focused: $focused) }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.placeholder = nil
        field.accessibilityLabel = accessibilityName
        field.textContentType = .password
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.inlinePredictionType = .no
        field.font = .preferredFont(forTextStyle: .body)
        field.adjustsFontForContentSizeCategory = true
        field.textColor = UIColor(OnboardingColor.textPrimary)
        field.tintColor = UIColor(OnboardingColor.textPrimary)
        field.isSecureTextEntry = secure
        field.text = text
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(StellarFieldCoordinator.changed(_:)), for: .editingChanged)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.focused = $focused
        if field.text != text { field.text = text }
        if field.isSecureTextEntry != secure { field.isSecureTextEntry = secure }
        field.accessibilityLabel = accessibilityName
        field.isEnabled = context.environment.isEnabled
        context.coordinator.follow(focused, field)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextField, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? StellarEmailLayout.idealFieldWidth, height: uiView.intrinsicContentSize.height)
    }
}

/// The code's UIKit field, under the cells: clear text and caret, the one-time-code content type and the number pad,
/// as large as the cells so a tap anywhere on them gives it the keyboard and a long press its Paste menu.
struct StellarCodeInput: UIViewRepresentable {
    /// VoiceOver's name for the field, in the app's language.
    let accessibilityName: String
    @Binding var text: String
    @Binding var focused: Bool

    func makeCoordinator() -> StellarFieldCoordinator { StellarFieldCoordinator(text: $text, focused: $focused) }

    func makeUIView(context: Context) -> StellarCodeTextField {
        let field = StellarCodeTextField()
        field.textContentType = .oneTimeCode
        field.keyboardType = .numberPad
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.borderStyle = .none
        field.backgroundColor = .clear
        field.textColor = .clear
        field.tintColor = .clear
        field.accessibilityLabel = accessibilityName
        field.text = text
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(StellarFieldCoordinator.changed(_:)), for: .editingChanged)
        return field
    }

    func updateUIView(_ field: StellarCodeTextField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.focused = $focused
        if field.text != text { field.text = text }
        field.accessibilityLabel = accessibilityName
        field.isEnabled = context.environment.isEnabled
        context.coordinator.follow(focused, field)
    }

    /// Exactly the cells' size, which the cells propose as its background.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: StellarCodeTextField, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

/// The code's text field. Its text is drawn by the cells; VoiceOver hears the digits one by one ("4 8"), never a
/// number ("forty-eight").
final class StellarCodeTextField: UITextField {
    override var accessibilityValue: String? {
        get { (text ?? "").map(String.init).joined(separator: " ") }
        set {}
    }
}

/// The UIKit fields' link to SwiftUI: the text as typed, and the keyboard focus both ways.
@MainActor
final class StellarFieldCoordinator: NSObject, UITextFieldDelegate {
    var text: Binding<String>
    var focused: Binding<Bool>

    init(text: Binding<String>, focused: Binding<Bool>) {
        self.text = text
        self.focused = focused
    }

    @objc func changed(_ field: UITextField) { text.wrappedValue = field.text ?? "" }

    func textFieldDidBeginEditing(_ field: UITextField) { if !focused.wrappedValue { focused.wrappedValue = true } }
    func textFieldDidEndEditing(_ field: UITextField) { if focused.wrappedValue { focused.wrappedValue = false } }

    func textFieldShouldReturn(_ field: UITextField) -> Bool {
        field.resignFirstResponder()
        return true
    }

    /// Gives `field` the keyboard, or takes it away, as `wanted` says: outside SwiftUI's update pass, and only once the
    /// field is in a window.
    func follow(_ wanted: Bool, _ field: UITextField) {
        guard wanted != field.isFirstResponder else { return }
        DispatchQueue.main.async {
            guard field.window != nil, wanted != field.isFirstResponder else { return }
            if wanted { field.becomeFirstResponder() } else { field.resignFirstResponder() }
        }
    }
}
#endif
