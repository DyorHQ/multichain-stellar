// Sign in with email (the approved "Trailhead" spec): how a failed sign-in is told (wrong credentials and a missing
// account alike, offline before an outage, the code escape), the email as the code phase shows it, the checks that
// enable Sign in and add the curly-quote hint, and the code and its countdown.
@testable import DyorHQ
import DyorKit
import XCTest

@MainActor
final class StellarOnboardingEmailTests: XCTestCase {
    // MARK: - Errors

    /// An error with a description of its own, standing for anything the screen has no sentence for.
    private struct Unexpected: LocalizedError {
        var errorDescription: String? { "Something else went wrong." }
    }

    func testWrongCredentialsAndNoAccountShareOneIssue() {
        XCTAssertEqual(StellarEmailIssue.classify(SessionError.emailNotVerified), .wrong)
    }

    func testRateLimitsAreTooManyTries() {
        XCTAssertEqual(StellarEmailIssue.classify(SupabaseError.rateLimited(retryAfter: nil)), .tooMany)
        XCTAssertEqual(StellarEmailIssue.classify(SupabaseError.rateLimited(retryAfter: 90)), .tooMany)
    }

    func testAnOfflineDeviceIsOfflineNotAnOutage() {
        // Both are outages to `SupabaseError.isOutage`; the device being offline is said first.
        XCTAssertEqual(StellarEmailIssue.classify(URLError(.notConnectedToInternet)), .offline)
        XCTAssertEqual(StellarEmailIssue.classify(URLError(.networkConnectionLost)), .offline)
    }

    func testAServerThatFailsOrIsntReachedIsAnOutage() {
        XCTAssertEqual(StellarEmailIssue.classify(SupabaseError.http(503, "")), .outage)
        XCTAssertEqual(StellarEmailIssue.classify(SupabaseError.http(500, "")), .outage)
        XCTAssertEqual(StellarEmailIssue.classify(URLError(.timedOut)), .outage)
        XCTAssertEqual(StellarEmailIssue.classify(URLError(.cannotFindHost)), .outage)
    }

    func testEveryPepperRefusalAsksForTheCode() {
        for error in [EmailPepperError.verificationRequired(retryAfter: nil), .verificationRequired(retryAfter: 60), .verificationExpired,
                      .verificationMismatch] {
            XCTAssertEqual(StellarEmailIssue.classify(error), .needsCode, "\(error)")
        }
    }

    func testAnythingElseIsShownInItsOwnWords() {
        XCTAssertEqual(StellarEmailIssue.classify(Unexpected()), .other("Something else went wrong."))
        // A refusal the server judged (not an outage) is not a wrong password either.
        let refused = SupabaseError.http(400, "")
        XCTAssertEqual(StellarEmailIssue.classify(refused), .other(refused.localizedDescription))
        XCTAssertEqual(StellarEmailIssue.classify(SessionError.passwordDerivationFailed),
                       .other(SessionError.passwordDerivationFailed.localizedDescription))
    }

    // MARK: - Text

    func testTheEmailIsMaskedToItsFirstLetterAndDomain() {
        XCTAssertEqual(StellarEmailText.masked("alice@example.com"), "a•••@example.com")
        XCTAssertEqual(StellarEmailText.masked("  bob@mail.example.org \n"), "b•••@mail.example.org")
        XCTAssertEqual(StellarEmailText.masked("@example.com"), "•••@example.com")
        XCTAssertEqual(StellarEmailText.masked("alice"), "•••")
        XCTAssertEqual(StellarEmailText.masked(""), "•••")
    }

    func testAPlausibleEmailIsTheAppsOwnRule() {
        for email in ["alice@example.com", "a@b.co", "first.last@sub.example.org"] {
            XCTAssertTrue(StellarEmailText.isPlausibleEmail(email), email)
        }
        for email in ["", "alice", "alice@example", "alice.example.com", "alice@example.", "@."] {
            XCTAssertFalse(StellarEmailText.isPlausibleEmail(email), email)
        }
    }

    func testTheQuoteHintIsForQuotesAndDashes() {
        XCTAssertTrue(StellarEmailText.needsQuoteHint("it's mine"))
        XCTAssertTrue(StellarEmailText.needsQuoteHint("say \"hi\""))
        XCTAssertTrue(StellarEmailText.needsQuoteHint("long-password"))
        XCTAssertFalse(StellarEmailText.needsQuoteHint("plainpassword123"))
        // Already curly, or a long dash: iOS typed them, nothing to warn about.
        XCTAssertFalse(StellarEmailText.needsQuoteHint("it’s “mine” — really"))
    }

    func testTheCodeKeepsSixDigits() {
        XCTAssertEqual(StellarEmailText.codeLength, 6)
        XCTAssertEqual(StellarEmailText.codeDigits("123456"), "123456")
        XCTAssertEqual(StellarEmailText.codeDigits(" 123-456 "), "123456")
        // AutoFill that inserts the code twice still gives one code.
        XCTAssertEqual(StellarEmailText.codeDigits("123456123456"), "123456")
        XCTAssertEqual(StellarEmailText.codeDigits("12a3"), "123")
        // Digits of another script, as 0-9; fractions and numerals that aren't single digits are left out.
        XCTAssertEqual(StellarEmailText.codeDigits("١٢٣４５６"), "123456")
        XCTAssertEqual(StellarEmailText.codeDigits("½Ⅻ7"), "7")
        XCTAssertEqual(StellarEmailText.codeDigits(""), "")
    }

    func testTheCountdownCountsWholeSecondsUp() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(StellarEmailText.secondsLeft(until: now.addingTimeInterval(30), now: now), 30)
        XCTAssertEqual(StellarEmailText.secondsLeft(until: now.addingTimeInterval(29.2), now: now), 30)
        XCTAssertEqual(StellarEmailText.secondsLeft(until: now.addingTimeInterval(0.01), now: now), 1)
        XCTAssertEqual(StellarEmailText.secondsLeft(until: now, now: now), 0)
        // Time spent in the background counts.
        XCTAssertEqual(StellarEmailText.secondsLeft(until: now.addingTimeInterval(30), now: now.addingTimeInterval(45)), 0)
    }

    func testTheCountdownReadsAsMinutesAndSeconds() {
        XCTAssertEqual(StellarEmailText.countdown(30), "0:30")
        XCTAssertEqual(StellarEmailText.countdown(5), "0:05")
        XCTAssertEqual(StellarEmailText.countdown(0), "0:00")
    }

    func testANewCodeWaitsHalfAMinute() {
        XCTAssertEqual(OnboardingTiming.resendSeconds, 30)
    }

    func testACodeConfirmsOnceHoweverItArrives() {
        // Typed: only the sixth digit completes it.
        XCTAssertFalse(StellarEmailText.completesCode(from: "1234", to: "12345"))
        XCTAssertTrue(StellarEmailText.completesCode(from: "12345", to: "123456"))
        // Pasted or filled in by AutoFill in one change.
        XCTAssertTrue(StellarEmailText.completesCode(from: "", to: "123456"))
        // Pasted with spaces or a dash: the field is cleaned up in a second change, which completes nothing.
        XCTAssertTrue(StellarEmailText.completesCode(from: "", to: " 123-456 "))
        XCTAssertFalse(StellarEmailText.completesCode(from: " 123-456 ", to: "123456"))
        // A seventh digit is cut off, and the code isn't confirmed again.
        XCTAssertFalse(StellarEmailText.completesCode(from: "123456", to: "1234567"))
        XCTAssertFalse(StellarEmailText.completesCode(from: "1234567", to: "123456"))
        // Cleared after a refused code, then entered again: it confirms again.
        XCTAssertFalse(StellarEmailText.completesCode(from: "123456", to: ""))
        XCTAssertTrue(StellarEmailText.completesCode(from: "", to: "654321"))
        // Letters never complete a code.
        XCTAssertFalse(StellarEmailText.completesCode(from: "12345", to: "12345a"))
    }

    func testTheMaskKeepsTheDomainAfterTheLastAt() {
        XCTAssertEqual(StellarEmailText.masked("\"a@b\"@example.com"), "\"•••@example.com")
        XCTAssertEqual(StellarEmailText.masked("é@example.com"), "é•••@example.com")
    }

    // MARK: - Wiring

    /// The password is the account's key: its field is UIKit's, with every automatic rewrite off, so a ' or -- typed with
    /// the password shown stays exactly that. SwiftUI's SecureField and TextField would let iOS change them.
    func testThePasswordFieldTypesExactlyTheKeysPressed() throws {
        let screen = try Self.source(Self.emailScreen)
        let field = try Self.section(of: screen, from: "private struct StellarPasswordInput: UIViewRepresentable {", to: "\n}\n")
        for setting in ["field.textContentType = .password", "field.autocapitalizationType = .none", "field.autocorrectionType = .no",
                        "field.spellCheckingType = .no", "field.smartQuotesType = .no", "field.smartDashesType = .no",
                        "field.smartInsertDeleteType = .no", "field.inlinePredictionType = .no", "field.placeholder = nil"] {
            XCTAssertTrue(field.contains(setting), setting)
        }
        XCTAssertFalse(screen.contains("SecureField("), "the password is never in a SwiftUI field")
        XCTAssertTrue(screen.contains("StellarPasswordInput(accessibilityName: tr(\"Password\"), text: $password, secure: !showPassword"))
    }

    /// Log-in goes through the app's one gate: the same `verifyBinding` as the app's own email screen, which reads only
    /// the derived wallet's own binding, signed in as that wallet.
    func testLogInUsesTheOneSharedGate() throws {
        let screen = try Self.source(Self.emailScreen)
        XCTAssertTrue(screen.contains("verify: { normalized, account in try await EmailPasswordView.verifyBinding(normalized, account, backend: client) }"))
        XCTAssertFalse(screen.contains("email_accounts"), "no gate of its own")
        let app = try Self.source(Self.appEmailScreen)
        XCTAssertEqual(app.components(separatedBy: "backend.read(\"email_accounts\"").count - 1, 1, "one implementation")
        XCTAssertTrue(app.contains("static func verifyBinding(_ email: String, _ account: Secp256k1Account, backend: SupabaseClient) async throws -> Bool {"))
        XCTAssertTrue(app.contains("try await Self.verifyBinding(email, account, backend: env.social.client)"))
    }

    /// Email proofs never outlast the flow (forgotten on success and when the screen goes), and a failed log-in leaves no
    /// check-in session behind.
    func testProofsAreForgottenAndAFailedLogInSignsOut() throws {
        let screen = try Self.source(Self.emailScreen)
        let signIn = try Self.section(of: screen, from: "private func signIn() async {", to: "\n    }\n")
        let success = try XCTUnwrap(signIn.range(of: "signedIn = true"))
        let forget = try XCTUnwrap(signIn.range(of: "await client.forgetEmailProofs()"))
        let failure = try XCTUnwrap(signIn.range(of: "} catch {"))
        XCTAssertLessThan(success.upperBound, forget.lowerBound)
        XCTAssertLessThan(forget.upperBound, failure.lowerBound, "forgotten on success")
        let signOut = try XCTUnwrap(signIn.range(of: "await client.signOut()"))
        XCTAssertLessThan(failure.upperBound, signOut.lowerBound, "signed out after a failure")
        let gone = try Self.section(of: screen, from: ".onDisappear {", to: "\n        }\n")
        XCTAssertTrue(gone.contains("Task { await client.forgetEmailProofs() }"))
        // The one escape: a code, and only the first time on its own.
        XCTAssertTrue(signIn.contains("if found == .needsCode {"))
        XCTAssertTrue(signIn.contains("if codeVerified {\n                    show(.other(describe(error)), offersNewCode: true)"))
        XCTAssertTrue(signIn.contains("await sendCode(firstTime: true)"))
    }

    /// The older flows open the app's own email screen on that flow: no Sign Up switch, no Cancel back to it, no field
    /// focused on arrival; and a funded older account is let go rather than opened, which would end on Blocked.
    func testTheOlderFlowsOpenOnTheirOwnFlow() throws {
        let app = try Self.source(Self.appEmailScreen)
        XCTAssertTrue(app.contains("} else if isChoose {\n                    Section {\n                        Picker(\"Mode\", selection: $mode)"))
        XCTAssertTrue(app.contains("if reset, !busy, isChoose { Button(\"Cancel\") { cancelReset() } }"))
        XCTAssertTrue(app.contains(".onAppear { if isChoose { focus = .email } }"))
        let funded = try Self.section(of: app, from: "case .legacyHoldsFunds(let legacy):", to: "case .signedIn:")
        let olderAccount = try XCTUnwrap(funded.range(of: "if case .olderAccount(_, _, let ended) = entry {"))
        let forget = try XCTUnwrap(funded.range(of: "session.forgetPendingLegacy()"))
        let signOut = try XCTUnwrap(funded.range(of: "await env.social.client.signOut()"))
        let ended = try XCTUnwrap(funded.range(of: "ended()"))
        let held = try XCTUnwrap(funded.range(of: "fundedLegacy = legacy"))
        XCTAssertLessThan(olderAccount.upperBound, forget.lowerBound)
        XCTAssertLessThan(forget.upperBound, signOut.lowerBound)
        XCTAssertLessThan(signOut.upperBound, ended.lowerBound)
        XCTAssertLessThan(ended.upperBound, held.lowerBound, "only the app's own flow holds the funded wallet")
        // The Stellar build's branch alone, up to the app's own: nothing in it holds the funded wallet.
        let stellarBranch = try Self.section(of: funded, from: "if case .olderAccount(_, _, let ended) = entry {", to: "} else {")
        XCTAssertTrue(stellarBranch.contains("ended()"))
        XCTAssertFalse(stellarBranch.contains("fundedLegacy"), "the Stellar build's flow never holds the funded wallet")
        let appBranch = try Self.section(of: funded, from: "} else {", to: "case .signedIn:")
        XCTAssertTrue(appBranch.contains("fundedLegacy = legacy"), "the app's own flow holds it")

        let legacy = try Self.source(Self.legacyScreen)
        XCTAssertTrue(legacy.contains("EmailPasswordView(path: .constant([]), entry: emailEntry)"))
        XCTAssertTrue(legacy.contains(".olderAccount(email: email, password: password, onFundedLegacy: {"))
        XCTAssertTrue(legacy.contains(".reset(email: email)"))
    }

    /// The app's own email screen is public code, so its comments say what they mean in words and never carry an internal
    /// review finding's name: the public repository's scan matches those as one of these prefixes, a hyphen and a number.
    func testTheAppEmailScreenNamesNoInternalFindings() throws {
        let app = try Self.source(Self.appEmailScreen)
        let finding = #"(^|[^A-Za-z0-9_-])(AI|AW|GE|GL|GN|GP|GR|GT|IOSK|IOST|LP|LR|MO|OH|PR|RI|RO|RS|RT|RW|SB|SEC|UI|WEB)-[0-9]+([^0-9A-Za-z_]|$)"#
        let match = app.range(of: finding, options: .regularExpression)
        XCTAssertNil(match, match.map { String(app[app.lineRange(for: $0)]) } ?? "")
    }

    // MARK: - Sources

    private static let emailScreen = "DyorHQ/Lite/Onboarding/Forms/StellarEmailSignInView.swift"
    private static let legacyScreen = "DyorHQ/Lite/Onboarding/Forms/StellarEmailLegacyView.swift"
    private static let appEmailScreen = "DyorHQ/Onboarding/OnboardingView.swift"

    /// A source file of this checkout, by its path under ios.
    private static func source(_ path: String) throws -> String {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarOnboardingEmailTests.swift → Tests → Internal → ios
        return try String(contentsOf: ios.appending(path: path), encoding: .utf8)
    }

    /// The text from `start` up to the first `end` after it.
    private static func section(of text: String, from start: String, to end: String) throws -> String {
        let head = try XCTUnwrap(text.range(of: start), "no \(start)")
        let tail = try XCTUnwrap(text.range(of: end, range: head.upperBound..<text.endIndex), "nothing ends \(start)")
        return String(text[head.lowerBound..<tail.upperBound])
    }
}
