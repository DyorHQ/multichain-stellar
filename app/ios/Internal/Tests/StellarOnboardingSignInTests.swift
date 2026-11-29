// Landing's doors, More options' ways in and the sign-in errors (the approved "Trailhead" spec): which doors and ways in
// a build offers, in their order; which failures say nothing (a closed system sheet) and what the others say; and where
// Landing's pinned column puts each part, so the doors stay at the bottom whatever shows above them.
@testable import DyorHQ
import AuthenticationServices
import XCTest

@MainActor
final class StellarOnboardingSignInTests: XCTestCase {
    private typealias Issue = StellarSignInIssue
    private let attempts: [StellarSignInAttempt] = [.apple, .google, .newPasskey, .existingPasskey, .passkeyFromAnotherDevice]

    // MARK: - Which failures say something

    /// Backing out of Apple's sheet, Google's web sheet or the passkey sheet, or the task being cancelled, says nothing,
    /// whichever way in it was: also when the system's error comes wrapped under another.
    func testACancelledSignInIsSilent() {
        let cancels: [Error] = [
            CancellationError(),
            NSError(domain: ASAuthorizationError.errorDomain, code: ASAuthorizationError.canceled.rawValue),
            ASAuthorizationError(.canceled),
            PasskeyCeremony.Failure.cancelled,
            NSError(domain: ASWebAuthenticationSessionError.errorDomain, code: ASWebAuthenticationSessionError.canceledLogin.rawValue),
            ASWebAuthenticationSessionError(.canceledLogin),
            NSError(domain: "Wrapper", code: 1,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: ASAuthorizationError.errorDomain, code: ASAuthorizationError.canceled.rawValue)]),
        ]
        for error in cancels {
            for attempt in attempts {
                XCTAssertNil(Issue.classify(error, attempt: attempt), "\(error) from \(attempt)")
            }
        }
    }

    /// A passkey provider without PRF can't make an account: said as such, not as a generic passkey failure.
    func testAProviderWithoutThePasskeyFeatureIsNamed() {
        XCTAssertEqual(Issue.classify(PasskeyCeremony.Failure.prfUnavailable, attempt: .newPasskey), .provider)
        XCTAssertEqual(Issue.classify(PasskeyCeremony.Failure.prfUnavailable, attempt: .existingPasskey), .provider)
    }

    /// Apple's sign-in that couldn't start (no Apple Account on the iPhone) shows the session's own text, already in
    /// the app's language.
    func testAppleUnavailableKeepsTheSessionsText() {
        let error = SessionError.appleSignInUnavailable
        XCTAssertEqual(Issue.classify(error, attempt: .apple), .appleUnavailable(error.localizedDescription))
        XCTAssertFalse(error.localizedDescription.isEmpty)
    }

    /// No connection, told by the error's domain and code: directly, or under one or more wrapping errors.
    func testOfflineIsFoundDirectlyAndUnderWrappingErrors() {
        let direct = URLError(.notConnectedToInternet)
        let lost = URLError(.networkConnectionLost)
        let wrapped = NSError(domain: "Wrapper", code: 7, userInfo: [NSUnderlyingErrorKey: direct])
        let deeper = NSError(domain: "Outer", code: 3, userInfo: [NSUnderlyingErrorKey: wrapped])
        for attempt in attempts {
            XCTAssertEqual(Issue.classify(direct, attempt: attempt), .offline, "\(attempt)")
            XCTAssertEqual(Issue.classify(lost, attempt: attempt), .offline, "\(attempt)")
            XCTAssertEqual(Issue.classify(wrapped, attempt: attempt), .offline, "\(attempt)")
            XCTAssertEqual(Issue.classify(deeper, attempt: attempt), .offline, "\(attempt)")
        }
    }

    /// Anything else is the failure of the way in that was tried. A server that doesn't answer is not the device being
    /// offline.
    func testAnyOtherFailureIsTheWayInThatWasTried() {
        let others: [Error] = [
            NSError(domain: "Test", code: 42),
            URLError(.timedOut),
            PasskeyCeremony.Failure.failed,
            PasskeyCeremony.Failure.wrongCredential,
        ]
        for error in others {
            XCTAssertEqual(Issue.classify(error, attempt: .apple), .apple, "\(error)")
            XCTAssertEqual(Issue.classify(error, attempt: .google), .google, "\(error)")
            XCTAssertEqual(Issue.classify(error, attempt: .newPasskey), .passkey, "\(error)")
            XCTAssertEqual(Issue.classify(error, attempt: .existingPasskey), .passkey, "\(error)")
        }
    }

    /// Each sign-in belongs to its door; the passkey made before (from More options) has none.
    func testEachAttemptsDoor() {
        XCTAssertEqual(StellarSignInAttempt.apple.door, .apple)
        XCTAssertEqual(StellarSignInAttempt.google.door, .google)
        XCTAssertEqual(StellarSignInAttempt.newPasskey.door, .passkey)
        XCTAssertNil(StellarSignInAttempt.existingPasskey.door)
    }

    // MARK: - What a build offers

    /// The doors, top to bottom: Apple and Google with social logins, email with Privy, a passkey with passkey
    /// accounts.
    func testTheDoorsForEveryConfiguration() {
        for socialLogins in [true, false] {
            for email in [true, false] {
                for passkeys in [true, false] {
                    var expected: [StellarLandingDoor] = []
                    if socialLogins { expected += [.apple, .google] }
                    if email { expected.append(.email) }
                    if passkeys { expected.append(.passkey) }
                    XCTAssertEqual(StellarLandingDoor.available(socialLogins: socialLogins, email: email, passkeys: passkeys), expected,
                                   "social logins \(socialLogins), email \(email), passkeys \(passkeys)")
                }
            }
        }
        XCTAssertEqual(StellarLandingDoor.available(socialLogins: true, email: true, passkeys: true), [.apple, .google, .email, .passkey])
    }

    /// Every way in, for each build configuration (Privy's ids, the social-logins setting, passkey accounts). With all
    /// three, as every TestFlight build has, every door and every row is there in order; with one off, only its own go:
    /// without Privy, Apple, Google, the email door and the email-and-password row; without social logins, Apple and
    /// Google; without passkeys, the passkey door and "I already have a passkey".
    func testEveryWayInForEveryBuildConfiguration() throws {
        let all = StellarWaysIn.offered(privy: true, socialLogins: true, passkeys: true)
        XCTAssertEqual(all.doors, [.apple, .google, .email, .passkey])
        XCTAssertEqual(all.moreOptions, [.importWallet, .existingPasskey, .email, .watch])
        let table: [(privy: Bool, social: Bool, passkeys: Bool, doors: [StellarLandingDoor], rows: [StellarMoreOption])] = [
            (true, true, true, [.apple, .google, .email, .passkey], [.importWallet, .existingPasskey, .email, .watch]),
            (true, true, false, [.apple, .google, .email], [.importWallet, .email, .watch]),
            (true, false, true, [.email, .passkey], [.importWallet, .existingPasskey, .email, .watch]),
            (true, false, false, [.email], [.importWallet, .email, .watch]),
            (false, true, true, [.passkey], [.importWallet, .existingPasskey, .watch]),
            (false, true, false, [], [.importWallet, .watch]),
            (false, false, true, [.passkey], [.importWallet, .existingPasskey, .watch]),
            (false, false, false, [], [.importWallet, .watch]),
        ]
        for row in table {
            let offered = StellarWaysIn.offered(privy: row.privy, socialLogins: row.social, passkeys: row.passkeys)
            let name = "Privy \(row.privy), social logins \(row.social), passkeys \(row.passkeys)"
            XCTAssertEqual(offered.doors, row.doors, name)
            XCTAssertEqual(offered.moreOptions, row.rows, name)
        }
        // Landing takes its doors and rows from this, with the session's own reading of the build.
        let landing = try String(contentsOf: Self.ios.appending(path: "DyorHQ/Lite/Onboarding/Landing/StellarLandingView.swift"), encoding: .utf8)
        XCTAssertTrue(landing.contains(".offered(privy: session.hasPrivy, socialLogins: session.hasSocialLogins, passkeys: session.hasMera)"))
        XCTAssertTrue(landing.contains("private var doors: [StellarLandingDoor] { waysIn.doors }"))
        XCTAssertTrue(landing.contains("private var options: [StellarMoreOption] { waysIn.moreOptions }"))
    }

    /// The app-hosted test files' `ios` folder.
    private static var ios: URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { url.deleteLastPathComponent() } // StellarOnboardingSignInTests.swift → Tests → Internal → ios
        return url
    }

    /// More options, in order: the phrase or key always first and watching always last; the passkey made before only
    /// with passkey accounts, email only with Privy.
    func testTheWaysInForEveryConfiguration() {
        XCTAssertEqual(StellarMoreOption.available(passkeys: true, email: true), [.importWallet, .existingPasskey, .email, .watch])
        XCTAssertEqual(StellarMoreOption.available(passkeys: true, email: false), [.importWallet, .existingPasskey, .watch])
        XCTAssertEqual(StellarMoreOption.available(passkeys: false, email: true), [.importWallet, .email, .watch])
        XCTAssertEqual(StellarMoreOption.available(passkeys: false, email: false), [.importWallet, .watch])
    }

    // MARK: - Where VoiceOver goes when More options closes

    /// Closed without a choice (Close, Escape, the scrim, a pull down): VoiceOver goes back to More options. After a
    /// choice it doesn't, since the pushed form, the sign-in under way or its error card places focus itself; nor
    /// while the sheet is open again.
    func testClosingMoreOptionsWithoutAChoiceReturnsFocusToIt() {
        func returns(sheetOpen: Bool = false, pushed: Bool = false, signingIn: Bool = false, showsIssue: Bool = false) -> Bool {
            StellarLandingView.returnsFocusToMoreOptions(sheetOpen: sheetOpen, pushed: pushed, signingIn: signingIn, showsIssue: showsIssue)
        }
        XCTAssertTrue(returns(), "closed without a choice")
        XCTAssertFalse(returns(sheetOpen: true), "opened again")
        XCTAssertFalse(returns(pushed: true), "a form was pushed")
        XCTAssertFalse(returns(signingIn: true), "the passkey made before is signing in")
        XCTAssertFalse(returns(showsIssue: true), "its sign-in failed and the error card has focus")
    }

    /// Landing itself asks that question: it watches More options' sheet, and each time the sheet closes it waits for
    /// the screen to settle, then sends VoiceOver to More options when the answer, from Landing's state at that moment,
    /// is yes.
    func testLandingSendsFocusBackWhenMoreOptionsCloses() throws {
        let landing = try landingSource()
        let body = try slice(landing, from: "var body: some View {", to: "// MARK: - What this build offers")
        XCTAssertTrue(squeezed(code(body)).contains(".stellarMoreOptionsSheet(isPresented: $sheetOpen,"),
                      "the state watched is the sheet's own")
        let trigger = squeezed(code(try slice(body, from: ".onChange(of: sheetOpen)", to: ".accessibilityHidden(sheetOpen)")))
        XCTAssertEqual(trigger, ".onChange(of: sheetOpen) { _, open in if !open { returnFocusAfterSheet() } }",
                       "a close, and only a close, asks")

        let afterSheet = squeezed(code(try slice(landing, from: "private func returnFocusAfterSheet() {",
                                                 to: "static func returnsFocusToMoreOptions(")))
        XCTAssertTrue(afterSheet.contains("guard await OnboardingTiming.pause(OnboardingTiming.screenSettled), "
                                          + "Self.returnsFocusToMoreOptions(sheetOpen: sheetOpen, pushed: !path.isEmpty, "
                                          + "signingIn: busy != nil, showsIssue: issue != nil) else { return } "
                                          + "focus = .moreOptions"),
                      "once settled, focus goes to More options when the answer is yes")
    }

    // MARK: - Where the column puts each part

    /// A 393 × 852 iPhone at the default text size: the safe area runs from 59 to 818, a 759 pt viewport. The network
    /// line's target is 44 pt, the two-line tagline 82, the two-line descriptor 40.
    private let safeTop: CGFloat = 59
    private let viewport: CGFloat = 759

    private func column(bottom: CGFloat) -> StellarLandingColumn {
        StellarLandingColumn(viewport: viewport, network: 44, headline: 82, descriptor: 40, bottom: bottom)
    }

    /// Three doors (180 pt with their gaps), 4 pt, More options (44): the spec's measurements, to the point.
    func testThreeDoorsMatchTheSpec() {
        let three = column(bottom: 228)
        XCTAssertEqual(three.wordmarkY + safeTop, 75)
        XCTAssertEqual(three.heroY + safeTop, 139)
        XCTAssertEqual(three.heroHeight, 241)
        XCTAssertEqual(three.networkY + safeTop, 392, "the visible line at 404-424")
        XCTAssertEqual(three.headlineY + safeTop, 436)
        XCTAssertEqual(three.descriptorY + safeTop, 526)
        XCTAssertEqual(three.bottomY + safeTop, 590, "Apple at 590, the last door ending at 770, More options at 774-818")
        XCTAssertEqual(three.height, viewport, "nothing scrolls")
    }

    /// Fewer doors: the group shrinks from the top, its bottom stays at 818, the hero grows (305 pt with two doors).
    func testFewerDoorsGrowTheHero() {
        let two = column(bottom: 164)
        XCTAssertEqual(two.heroHeight, 305)
        XCTAssertEqual(two.bottomY + safeTop, 654)
        XCTAssertEqual(two.bottomY + 164, viewport)
        let one = column(bottom: 100)
        XCTAssertEqual(one.bottomY + safeTop, 718, "one door, or Choose how to continue, at 718-770")
        XCTAssertEqual(one.height, viewport)
    }

    /// An error card above the doors takes its height from the hero, never from the doors: they stay where they are.
    func testAnErrorShrinksTheHeroAndTheDoorsStay() {
        let card: CGFloat = 80 + 12
        let idle = column(bottom: 228)
        let failed = column(bottom: 228 + card)
        XCTAssertEqual(failed.heroHeight, idle.heroHeight - card)
        XCTAssertEqual(failed.bottomY + card, idle.bottomY, "the doors don't move")
        XCTAssertEqual(failed.height, viewport)
    }

    /// Under 96 pt the hero goes, with its 24 pt gap: the wordmark is 12 pt above the network line's target. The doors
    /// still end at the viewport's bottom.
    func testAHeroUnder96PointsGoes() {
        let tight = column(bottom: 228 + 150)
        XCTAssertEqual(tight.heroHeight, 0)
        XCTAssertEqual(tight.networkY, 16 + 40 + 12)
        XCTAssertEqual(tight.bottomY + 228 + 150, viewport)
        XCTAssertEqual(tight.height, viewport)
        let edge = column(bottom: 228 + 241 - 96)
        XCTAssertEqual(edge.heroHeight, 96, "96 pt still shows")
    }

    /// Taller than the screen (a long translation, a small iPhone): the column grows and scrolls, the parts in order
    /// with the spec's gaps, the doors last.
    func testATallColumnScrollsWithTheDoorsLast() {
        let tall = StellarLandingColumn(viewport: 600, network: 44, headline: 164, descriptor: 120, bottom: 300)
        XCTAssertEqual(tall.heroHeight, 0)
        XCTAssertEqual(tall.headlineY, tall.networkY + 44)
        XCTAssertEqual(tall.descriptorY, tall.headlineY + 164 + 8)
        XCTAssertEqual(tall.bottomY, tall.descriptorY + 120 + 24)
        XCTAssertEqual(tall.height, tall.bottomY + 300)
        XCTAssertGreaterThan(tall.height, 600)
    }

    // MARK: - Helpers

    /// Landing's source, read from this checkout.
    private func landingSource() throws -> String {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarOnboardingSignInTests.swift → Tests → Internal → ios
        return try String(contentsOf: ios.appendingPathComponent("DyorHQ/Lite/Onboarding/Landing/StellarLandingView.swift"),
                          encoding: .utf8)
    }

    /// The text from the first `start` up to the next `end` after it, `start` included.
    private func slice(_ text: String, from start: String, to end: String) throws -> String {
        let from = try XCTUnwrap(text.range(of: start), "no \(start)")
        let to = try XCTUnwrap(text.range(of: end, range: from.upperBound..<text.endIndex), "no \(end) after \(start)")
        return String(text[from.lowerBound..<to.lowerBound])
    }

    /// `source` without its line comments, so a call that was commented out doesn't count as made.
    private func code(_ source: String) -> String {
        source.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? String(line) }
            .joined(separator: "\n")
    }

    /// `text` with every run of blanks and line breaks made one space, and none at either end.
    private func squeezed(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}
