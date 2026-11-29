// Continue with email (Landing's email door): how each failure is told (offline, too many tries, a refused address, a
// wrong or expired code, the service down, and a good code whose account couldn't be set up), which sign-in a user
// merged by email is labelled with, the session's email sign-in taking Apple's and Google's path, the door's own
// screen, and the screen's words in every language.
@testable import DyorHQ
import DyorKit
import PrivySDK
import XCTest

@MainActor
final class StellarOnboardingEmailCodeTests: XCTestCase {
    private typealias Issue = StellarEmailCodeIssue

    /// An error the screen has no sentence for.
    private struct Unexpected: LocalizedError {
        var errorDescription: String? { "Something else went wrong." }
    }

    // MARK: - Failures

    func testAnOfflineDeviceIsOfflineAtEitherStep() {
        for step in [Issue.Step.send, .confirm] {
            XCTAssertEqual(Issue.classify(URLError(.notConnectedToInternet), at: step, accountFailed: false), .offline)
            XCTAssertEqual(Issue.classify(URLError(.networkConnectionLost), at: step, accountFailed: true), .offline)
            // Wrapped, as an SDK passes a system error on.
            let wrapped = NSError(domain: "Wrapper", code: 1, userInfo: [NSUnderlyingErrorKey: URLError(.notConnectedToInternet)])
            XCTAssertEqual(Issue.classify(wrapped, at: step, accountFailed: false), .offline)
            // Wrapped in Privy's own error (an error during authentication), the same.
            let inPrivy = PrivyErrorCode.authenticationFailure(reason: .failureDuringAuthentication(error: URLError(.notConnectedToInternet)))
            XCTAssertEqual(Issue.classify(inPrivy, at: step, accountFailed: false), .offline)
        }
    }

    func testTooManyTriesAreSaidAsSuch() {
        for step in [Issue.Step.send, .confirm] {
            XCTAssertEqual(Issue.classify(ApiError.apiError(httpCode: 429, errorCode: "too_many_requests", description: "Too many"),
                                          at: step, accountFailed: false), .tooMany)
            XCTAssertEqual(Issue.classify(ApiError.networkError(responseCode: 429), at: step, accountFailed: false), .tooMany)
        }
    }

    /// The service failing never reads as a wrong code or a wrong address.
    func testTheServiceDownIsUnavailableNeverAWrongCode() {
        let down: [Error] = [
            ApiError.apiError(httpCode: 500, errorCode: "internal", description: "Internal"),
            ApiError.apiError(httpCode: 503, errorCode: "unavailable", description: "Unavailable"),
            ApiError.networkError(responseCode: 502),
            ApiError.malformedResponse,
            ApiError.couldNotConstructRequest,
        ]
        for error in down {
            XCTAssertEqual(Issue.classify(error, at: .send, accountFailed: false), .unavailable, "\(error)")
            XCTAssertEqual(Issue.classify(error, at: .confirm, accountFailed: false), .unavailable, "\(error)")
        }
        // A network failure other than being offline (a timeout, a server not found) and a cancelled request: the service
        // didn't answer.
        for error: Error in [URLError(.timedOut), URLError(.cannotFindHost), URLError(.badServerResponse), CancellationError()] {
            XCTAssertEqual(Issue.classify(error, at: .send, accountFailed: false), .unavailable, "\(error)")
            XCTAssertEqual(Issue.classify(error, at: .confirm, accountFailed: false), .unavailable, "\(error)")
            XCTAssertEqual(Issue.classify(error, at: .confirm, accountFailed: true), .failed, "\(error), after the code was taken")
        }
        // The service down, wrapped: never the wrapper's reading.
        let wrapped = NSError(domain: "Wrapper", code: 1, userInfo: [NSUnderlyingErrorKey: URLError(.timedOut)])
        XCTAssertEqual(Issue.classify(wrapped, at: .confirm, accountFailed: false), .unavailable)
        XCTAssertEqual(Issue.classify(PrivyErrorCode.initializationFailed, at: .send, accountFailed: false), .unavailable)
        // This build has no Privy (`Session.requirePrivy`): the door isn't there, but if it were, nothing would be wrong
        // with the person's input.
        XCTAssertEqual(Issue.classify(SessionError.privyNotConfigured, at: .send, accountFailed: false), .unavailable)
    }

    /// Asking for the code, a refusal is about the address; checking it, about the code, unless the code was taken and
    /// the account couldn't be set up.
    func testARefusalIsTheAddressTheCodeOrTheAccount() {
        let refused = ApiError.apiError(httpCode: 400, errorCode: "invalid_data", description: "Invalid")
        XCTAssertEqual(Issue.classify(refused, at: .send, accountFailed: false), .badEmail)
        XCTAssertEqual(Issue.classify(refused, at: .confirm, accountFailed: false), .wrongCode)
        XCTAssertEqual(Issue.classify(refused, at: .confirm, accountFailed: true), .failed,
                       "a right code is never called wrong when its account failed")
        XCTAssertEqual(Issue.classify(ApiError.apiError(httpCode: 422, errorCode: "invalid", description: "x"),
                                      at: .send, accountFailed: false), .badEmail)
        // Any other refusal asking for the code isn't the address (a client or origin turned away).
        for code in [401, 403, 404] {
            XCTAssertEqual(Issue.classify(ApiError.apiError(httpCode: code, errorCode: "x", description: "x"),
                                          at: .send, accountFailed: false), .unavailable, "\(code)")
            XCTAssertEqual(Issue.classify(ApiError.apiError(httpCode: code, errorCode: "x", description: "x"),
                                          at: .confirm, accountFailed: false), .wrongCode, "\(code)")
        }
        // Privy's own incorrect-credentials refusal, and a wallet that couldn't be made.
        let incorrect = PrivyErrorCode.authenticationFailure(reason: .incorrectCredentials(loginMethod: .email))
        XCTAssertEqual(Issue.classify(incorrect, at: .send, accountFailed: false), .badEmail)
        XCTAssertEqual(Issue.classify(incorrect, at: .confirm, accountFailed: false), .wrongCode)
        XCTAssertEqual(Issue.classify(PrivyErrorCode.embeddedWalletFailure(reason: .creationFailed), at: .confirm,
                                      accountFailed: false), .failed)
        // An error with no reading is the service, never the person's input.
        XCTAssertEqual(Issue.classify(Unexpected(), at: .send, accountFailed: false), .unavailable)
        XCTAssertEqual(Issue.classify(Unexpected(), at: .confirm, accountFailed: false), .unavailable)
        XCTAssertEqual(Issue.classify(Unexpected(), at: .confirm, accountFailed: true), .failed)
    }

    /// Each issue has its own sentence from this build's catalog, and none is Privy's own English.
    func testEachFailureHasItsOwnSentence() {
        let all: [Issue] = [.offline, .tooMany, .badEmail, .wrongCode, .unavailable, .failed]
        let keys = all.map { String(describing: $0.message.key) }
        XCTAssertEqual(Set(keys).count, all.count)
        XCTAssertEqual(Issue.wrongCode.message.key, StellarEmailCopy.codeError.key)
        XCTAssertEqual(Issue.offline.message.key, OnboardingCopy.offline.key)
        XCTAssertEqual(Issue.tooMany.message.key, OnboardingCopy.tooMany.key)
        for issue in all {
            XCTAssertEqual(issue.message.table, "StellarOnboarding", "\(issue)")
            XCTAssertFalse(issue.message.key.contains("%"), "\(issue): no placeholder")
        }
    }

    // MARK: - Which sign-in a merged user is labelled with

    /// A user Privy merged by email holds a Google account and this email: the way in just used is the one named.
    func testThePendingSignInWinsOverANewerOne() {
        let now = Date()
        let candidates: [(method: Session.Method, label: String?, verified: Date?)] = [
            (.google, "ada@example.com", now),
            (.email, "ada@example.com", now.addingTimeInterval(-3600)),
        ]
        XCTAssertEqual(Session.chooseIdentity(candidates, pending: .email).0, .email, "Continue with email just used")
        XCTAssertEqual(Session.chooseIdentity(candidates, pending: .google).0, .google)
        XCTAssertEqual(Session.chooseIdentity(candidates, pending: nil).0, .google, "nothing pending: the newest")
        XCTAssertEqual(Session.chooseIdentity(candidates, pending: .apple).0, .google, "a pending method not linked: the newest")
        XCTAssertEqual(Session.chooseIdentity([], pending: .email).0, .email)
        XCTAssertNil(Session.chooseIdentity([], pending: .email).1)
    }

    // MARK: - The session and the door

    /// The email sign-in takes Apple's and Google's path: the method pending as email while it runs, the account's
    /// adoption awaited (so a failure reaches the screen), the address trimmed for the code and its check alike.
    func testTheEmailSignInTakesTheSocialPath() throws {
        let session = Self.squeezed(try Self.source("DyorHQ/Wallet/Session.swift"))
        let signIn = try Self.slice(session, from: "func signIn(email: String, code: String) async throws {", to: "func signInWithApple()")
        XCTAssertTrue(signIn.contains("lastError = nil pendingMethod = .email defer { pendingMethod = nil }"), signIn)
        XCTAssertTrue(signIn.contains("loginWithCode(code, sentTo: email.trimmingCharacters(in: .whitespacesAndNewlines))"), signIn)
        XCTAssertTrue(signIn.contains("try await adoptOnce(user)"), signIn)
        XCTAssertTrue(session.contains("email.sendCode(to: email.trimmingCharacters(in: .whitespacesAndNewlines))"))
        XCTAssertTrue(session.contains("return Self.chooseIdentity(candidates, pending: pendingMethod)"))
    }

    /// Landing's email door opens Continue with email, never the email-and-password screen More options keeps.
    func testTheEmailDoorOpensItsOwnScreen() throws {
        let landing = Self.squeezed(try Self.source("DyorHQ/Lite/Onboarding/Landing/StellarLandingView.swift"))
        XCTAssertTrue(landing.contains("case .email: push(.emailCode)"))
        XCTAssertTrue(landing.contains("case .emailCode: StellarEmailCodeView(model: model) { address in // In place of Continue with email, so Back returns to Landing. path = [.emailPassword(prefilled: address)] }"))
        XCTAssertTrue(landing.contains("case .emailPassword(let address): StellarEmailSignInView(model: model, email: address)"),
                      "an older account's sign-in opens with the address filled in")
        XCTAssertTrue(landing.contains("case .email: StellarEmailSignInView(model: model)"), "More options' row keeps its screen")
        XCTAssertTrue(landing.contains("case .email: OnboardingCopy.text(OnboardingCopy.continueWithEmail)"))
        XCTAssertTrue(landing.contains("guard busy == nil, path.isEmpty else { return } // A door's error card goes with it, as it goes when More options opens. withAnimation(OnboardingMotion.settle(reduceMotion)) { issue = nil } path.append(route)"),
                      "a door's screen opens with no error card left on Landing")
    }

    /// The screen: the code field takes AutoFill from Mail and Messages and VoiceOver names it; a new code waits out the
    /// resend countdown; an error is announced at once and then focused; the code is checked against the address it went
    /// to; Korean breaks between words (`Paragraph`).
    func testTheScreenIsBuiltOnTheSharedCodePhase() throws {
        let view = Self.squeezed(try Self.source("DyorHQ/Lite/Onboarding/Forms/StellarEmailCodeView.swift"))
        XCTAssertTrue(view.contains("StellarCodeInput(accessibilityName: tr(\"6-digit code\"), text: $code, focused: $codeFocused)"))
        XCTAssertTrue(view.contains("resendRemaining = OnboardingTiming.resendSeconds"))
        XCTAssertTrue(view.contains("resendAt = Date.now.addingTimeInterval(TimeInterval(OnboardingTiming.resendSeconds))"))
        XCTAssertTrue(view.contains("if firstTime, let until = model.emailCodeResendAt(mail) { clearIssue() sentTo = mail resendAt = until"),
                      "the same address again within the countdown, on this screen or after Back: the code phase, no stale error")
        XCTAssertTrue(view.contains("try await session.sendEmailCode(to: mail) model.noteEmailCodeSent(to: mail)"))
        XCTAssertTrue(view.contains("try await session.signIn(email: mail, code: digits) // Privy took the code: it is spent, so coming back here (after a sign-out) sends a new one at once. model.forgetEmailCode(to: mail) guard session.address != nil else { return } signedIn = true"),
                      "signed in only while the session is")
        XCTAssertTrue(view.contains(".onChange(of: session.address) { _, address in if address == nil, signedIn { signedIn = false } }"))
        XCTAssertTrue(view.contains("OnboardingAnnounce.urgent(liteTr(found.message)) requestFocus(.error)"))
        XCTAssertTrue(view.contains("try await session.signIn(email: mail, code: digits)"))
        XCTAssertTrue(view.contains("guard code.count == StellarEmailText.codeLength, let mail = sentTo, !working else { return }"))
        XCTAssertTrue(view.contains("let found = StellarEmailCodeIssue.classify(error, at: .confirm, accountFailed: taken)"))
        XCTAssertTrue(view.contains("let taken = session.lastError != nil"))
        XCTAssertTrue(view.contains("if taken || found == .failed {"), "a code Privy took is spent, whatever failed after")
        XCTAssertTrue(view.contains("resendAt = nil resendRemaining = 0 model.forgetEmailCode(to: mail) } show(found)"),
                      "a new code at once after a spent one")
        for paragraph in ["Paragraph(OnboardingCopy.continueWithEmail)", "Paragraph(Self.subtitle)", "Paragraph(Self.olderAccountNote)",
                          "Paragraph(StellarEmailCopy.codeTitle)", "Paragraph(StellarEmailCopy.codeSentTo(sentTo ?? email))"] {
            XCTAssertTrue(view.contains(paragraph), paragraph)
        }
        let shared = Self.squeezed(try Self.source("DyorHQ/Lite/Onboarding/Forms/StellarEmailSignInView.swift"))
        XCTAssertTrue(shared.contains("field.textContentType = .oneTimeCode"), "the code field takes the code from Mail and Messages")
    }

    /// The resend countdown outlives the screen: the model keeps when each address was sent a code, so Back and the
    /// email door again don't send another before 30 s. Any case and outer spaces are the same address; a spent code
    /// frees it; a sign-out keeps it (it is the address's, not an account's).
    func testTheResendCountdownSurvivesReentry() {
        let model = StellarOnboardingModel()
        let sent = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertNil(model.emailCodeResendAt("ada@example.com", now: sent))
        model.noteEmailCodeSent(to: "ada@example.com", at: sent)
        let wait = TimeInterval(OnboardingTiming.resendSeconds)
        XCTAssertEqual(model.emailCodeResendAt("ada@example.com", now: sent.addingTimeInterval(10)), sent.addingTimeInterval(wait))
        XCTAssertEqual(model.emailCodeResendAt("  Ada@Example.com ", now: sent.addingTimeInterval(10)), sent.addingTimeInterval(wait),
                       "the same address, typed differently")
        XCTAssertNil(model.emailCodeResendAt("bob@example.com", now: sent.addingTimeInterval(10)), "another address waits for nothing")
        XCTAssertNil(model.emailCodeResendAt("ada@example.com", now: sent.addingTimeInterval(wait)), "30 s on, another may go")
        model.reset()
        XCTAssertNotNil(model.emailCodeResendAt("ada@example.com", now: sent.addingTimeInterval(10)), "a sign-out keeps it")
        model.forgetEmailCode(to: "ADA@example.com")
        XCTAssertNil(model.emailCodeResendAt("ada@example.com", now: sent.addingTimeInterval(10)), "a spent code frees it")
    }

    // MARK: - An older email-and-password account

    /// The check's answer within its time: true or false as given; a failure, or no answer within the limit, is nil, and
    /// the code is sent as before the check existed.
    func testTheOlderAccountCheckFallsBackToSendingTheCode() async {
        let yes = await StellarEmailCodeView.olderAccountCheck { true }
        XCTAssertEqual(yes, true)
        let no = await StellarEmailCodeView.olderAccountCheck { false }
        XCTAssertEqual(no, false)
        struct Refused: Error {}
        let failed = await StellarEmailCodeView.olderAccountCheck { throw Refused() }
        XCTAssertNil(failed, "a refusal or failure sends the code")
        let started = ContinuousClock.now
        let slow = await StellarEmailCodeView.olderAccountCheck(limit: .milliseconds(200)) {
            try await Task.sleep(for: .seconds(5))
            return true
        }
        XCTAssertNil(slow, "too slow: the code is sent")
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2), "the wait ends at the limit, not the answer")
    }

    /// Before the first code, the screen asks; a yes sends no code and shows the notice and its button, which opens the
    /// email-and-password sign-in prefilled; another address takes the notice away. "Send a new code" and the way back
    /// to a code already sent never ask.
    func testAnOlderAccountIsPointedToItsSignIn() throws {
        let view = Self.squeezed(try Self.source("DyorHQ/Lite/Onboarding/Forms/StellarEmailCodeView.swift"))
        let send = try Self.slice(view, from: "private func sendCode(firstTime: Bool) async {", to: "/// Checks the code with Privy")
        let shortcut = try XCTUnwrap(send.range(of: "if firstTime, let until = model.emailCodeResendAt(mail) {"))
        let check = try XCTUnwrap(send.range(of: "if firstTime { // An older email-and-password account for this address: point there, send no code."))
        let sending = try XCTUnwrap(send.range(of: "try await session.sendEmailCode(to: mail)"))
        XCTAssertLessThan(shortcut.lowerBound, check.lowerBound, "a code already sent is gone back to without asking")
        XCTAssertLessThan(check.lowerBound, sending.lowerBound, "asked before any code goes out")
        XCTAssertTrue(send.contains("if await Self.olderAccountCheck({ try await client.olderEmailAccount(email: mail) }) == true { showOlderAccount(mail) return }"))
        XCTAssertTrue(send.contains("if firstTime, olderAccount == mail { showOlderAccount(mail) return }"), "asked once per address")
        XCTAssertTrue(view.contains("if let found = olderAccount, found == trimmedEmail {"))
        XCTAssertTrue(view.contains("OnboardingLinkButton(Text(Self.useEmailAndPassword), alignment: .leading) { openEmailAndPassword(found) }"))
        XCTAssertTrue(view.contains(".onChange(of: email) { _, _ in if let found = olderAccount, found != trimmedEmail {"))
        XCTAssertTrue(view.contains("OnboardingAnnounce.urgent(liteTr(Self.olderAccountFound)) requestFocus(.olderAccount)"))
        let signIn = Self.squeezed(try Self.source("DyorHQ/Lite/Onboarding/Forms/StellarEmailSignInView.swift"))
        XCTAssertTrue(signIn.contains("init(model: StellarOnboardingModel, email: String = \"\") { self.model = model _email = State(initialValue: email) }"))
        let client = Self.squeezed(try Self.source("DyorKit/Sources/DyorKit/Services/Supabase/SupabaseClient.swift"))
        XCTAssertTrue(client.contains("path: \"functions/v1/email-account-check\""))
        XCTAssertTrue(client.contains("[\"e\": String(EmailWallet.emailHash(email).hexString.dropFirst(2))]"), "only the hash goes out")
    }

    // MARK: - Words

    /// Every sentence the email door adds is in the catalog, with a comment, in every language the app ships, as the app's
    /// bundle has it.
    func testTheEmailDoorsWordsAreInEveryLanguage() throws {
        let keys = ["Continue with email", "A 6-digit code goes to your email. No password.",
                    "Made an account with an email and a password before? It won't open here: use Email and password in More options.",
                    "Send code", "Sending…", "Enter your email first.", "Check the email address and try again.",
                    "Email sign-in isn't available right now. Try again later, or choose another way.",
                    "Couldn't sign in with email. Try again, or choose another way.",
                    "Signed in with email and password", "On a new iPhone, continue with the same email.",
                    // An older email-and-password account.
                    "This email has an account with a password.", "Use Email and password",
                    // The passkey door's choice and hint.
                    "Continue with a passkey", "Create a new account", "Use a passkey from another device",
                    "Uses your DyorHQ passkey on this iPhone, or makes a new one."]
        let data = try XCTUnwrap(try Self.source("Internal/Resources/StellarOnboarding.xcstrings").data(using: .utf8))
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
        XCTAssertNil(strings["Makes a new passkey for DyorHQ."], "the old passkey hint is gone")
        for key in keys {
            let entry = try XCTUnwrap(strings[key] as? [String: Any], "\(key) is in the catalog")
            XCTAssertFalse((entry["comment"] as? String ?? "").isEmpty, "\(key) has a comment for translators")
            let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any], key)
            for language in ["es", "fr", "ko", "zh-Hans"] {
                let unit = try XCTUnwrap((localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any], "\(key), \(language)")
                let value = try XCTUnwrap(unit["value"] as? String, "\(key), \(language)")
                XCTAssertEqual(unit["state"] as? String, "translated", "\(key), \(language)")
                XCTAssertNotEqual(value, key, "\(key), \(language): translated, not copied")
                let lproj = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"), "\(language).lproj in the app")
                let bundle = try XCTUnwrap(Bundle(path: lproj))
                XCTAssertEqual(bundle.localizedString(forKey: key, value: "missing", table: "StellarOnboarding"), value,
                               "\(key), \(language), as the app shows it")
            }
        }
    }

    // MARK: - Support

    /// A source file of this checkout, by its path under ios.
    private static func source(_ path: String) throws -> String {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarOnboardingEmailCodeTests.swift → Tests → Internal → ios
        return try String(contentsOf: ios.appending(path: path), encoding: .utf8)
    }

    /// `text` from the first `start` up to the next `end` after it.
    private static func slice(_ text: String, from start: String, to end: String) throws -> String {
        let lower = try XCTUnwrap(text.range(of: start), start)
        let upper = try XCTUnwrap(text.range(of: end, range: lower.upperBound..<text.endIndex), end)
        return String(text[lower.lowerBound..<upper.lowerBound])
    }

    /// `text` with every run of spaces and line breaks as one space.
    private static func squeezed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
