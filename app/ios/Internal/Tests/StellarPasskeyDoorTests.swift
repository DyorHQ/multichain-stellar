// The passkey door (Landing's "Continue with a passkey"): a passkey already on this iPhone signs in and nothing is
// made; with none a new account is made; a closed passkey sheet asks rather than making one; any other failure goes on
// as it is. Also how the on-device request's answer is read (no passkey and a closed sheet share one system code), and
// the Mera session itself with a scripted authenticator: a passkey present signs in without registering, none registers
// nothing, and a returning person on a new iPhone (the passkey synced, nothing kept on the phone) gets the same account.
#if DEBUG
@testable import DyorHQ
import AuthenticationServices
import DyorKit
import XCTest

@MainActor
final class StellarPasskeyDoorTests: XCTestCase {
    private typealias Door = StellarPasskeyDoor
    private typealias Failure = PasskeyCeremony.Failure

    /// The passkey account this device keeps, put back after each test.
    private var kept: (credentialID: Data, address: Address)?

    override func setUp() async throws {
        try await super.setUp()
        if let id = MeraCredentialStore.credentialID, let address = MeraCredentialStore.address { kept = (id, address) }
        MeraCredentialStore.clear() // every test starts with nothing kept
    }

    override func tearDown() async throws {
        MeraCredentialStore.clear()
        if let kept { MeraCredentialStore.save(credentialID: kept.credentialID, address: kept.address) }
        try await super.tearDown()
    }

    // MARK: - The door's decision

    func testAPasskeyPresentSignsInAndMakesNothing() async throws {
        var created = 0
        let outcome = try await Door.run(signIn: {}, create: { created += 1 })
        XCTAssertEqual(outcome, .signedIn)
        XCTAssertEqual(created, 0)
    }

    func testNoPasskeyMakesAnAccount() async throws {
        var created = 0
        let outcome = try await Door.run(signIn: { throw Failure.noCredential }, create: { created += 1 })
        XCTAssertEqual(outcome, .created)
        XCTAssertEqual(created, 1)
    }

    func testAClosedSheetAsksAndMakesNothing() async throws {
        var created = 0
        let outcome = try await Door.run(signIn: { throw Failure.cancelled }, create: { created += 1 })
        XCTAssertEqual(outcome, .choose)
        XCTAssertEqual(created, 0, "never a silent new account")
    }

    func testAnyOtherFailureGoesOnAndMakesNothing() async {
        for failure in [Failure.failed, .associationUnavailable, .prfUnavailable, .wrongCredential] {
            var created = 0
            do {
                _ = try await Door.run(signIn: { throw failure }, create: { created += 1 })
                XCTFail("\(failure) should go on")
            } catch {
                XCTAssertEqual(error as? Failure, failure)
            }
            XCTAssertEqual(created, 0, "\(failure)")
        }
        // A failure while the new account is being made goes on too.
        do {
            _ = try await Door.run(signIn: { throw Failure.noCredential }, create: { throw Failure.failed })
            XCTFail("the create's failure should go on")
        } catch {
            XCTAssertEqual(error as? Failure, .failed)
        }
    }

    /// A returning person whose passkey isn't on this phone sees the new passkey's sheet; closing it asks too, so they
    /// can still reach "Use a passkey from another device".
    func testClosingTheNewPasskeysSheetAsks() async throws {
        let outcome = try await Door.run(signIn: { throw Failure.noCredential }, create: { throw Failure.cancelled })
        XCTAssertEqual(outcome, .choose)
    }

    // MARK: - Reading the on-device request's answer

    /// The system answers "no passkey here" with the same code as a closed sheet (canceled, 1001); a cancel at once with
    /// no sheet shown is no passkey; one after a sheet, or later than a system answer takes, is the person closing it.
    /// Anything else reads as every ceremony's error.
    func testNoPasskeyIsACancelAtOnceWithNothingShown() {
        let canceled = NSError(domain: ASAuthorizationError.errorDomain, code: ASAuthorizationError.canceled.rawValue)
        XCTAssertEqual(PasskeyCeremony.onDeviceFailure(for: canceled, showedUI: false, elapsed: 0.2), .noCredential)
        XCTAssertEqual(PasskeyCeremony.onDeviceFailure(for: canceled, showedUI: false, elapsed: PasskeyCeremony.noPasskeyWindow), .noCredential)
        XCTAssertEqual(PasskeyCeremony.onDeviceFailure(for: canceled, showedUI: true, elapsed: 0.2), .cancelled)
        XCTAssertEqual(PasskeyCeremony.onDeviceFailure(for: canceled, showedUI: false, elapsed: 3), .cancelled,
                       "a late cancel is the person's: they are asked, never given a new account")
        XCTAssertLessThanOrEqual(PasskeyCeremony.noPasskeyWindow, 2)
        let failed = NSError(domain: ASAuthorizationError.errorDomain, code: ASAuthorizationError.failed.rawValue)
        XCTAssertEqual(PasskeyCeremony.onDeviceFailure(for: failed, showedUI: false, elapsed: 0.2), .associationUnavailable)
        let notInteractive = NSError(domain: ASAuthorizationError.errorDomain, code: ASAuthorizationError.notInteractive.rawValue)
        XCTAssertEqual(PasskeyCeremony.onDeviceFailure(for: notInteractive, showedUI: false, elapsed: 0.2), .failed, "not the no-passkey signal")
        XCTAssertEqual(PasskeyCeremony.onDeviceFailure(for: URLError(.notConnectedToInternet), showedUI: false, elapsed: 0.2), .failed)
        // The other ceremonies' reading is unchanged.
        XCTAssertEqual(PasskeyCeremony.failure(for: canceled), .cancelled)
    }

    // MARK: - The Mera session, with a scripted authenticator

    func testThePasskeyOnThisPhoneSignsInWithoutRegistering() async throws {
        let fake = ScriptedAuthenticator()
        let first = MeraSession(backend: PasskeyBackend(authenticator: fake, signal: fake))
        let made = try await first.create()
        XCTAssertEqual(fake.registrations, 1)
        let again = MeraSession(backend: PasskeyBackend(authenticator: fake, signal: fake))
        let signedIn = try await again.signIn(onDeviceOnly: true)
        XCTAssertEqual(signedIn, made, "the same account")
        XCTAssertEqual(fake.registrations, 1, "nothing made")
        XCTAssertEqual(fake.onDeviceAssertions, 1)
        _ = StellarPasskeyHandoff.shared.take(for: made)
    }

    func testNoPasskeyOnThisPhoneRegistersNothing() async {
        let fake = ScriptedAuthenticator()
        let session = MeraSession(backend: PasskeyBackend(authenticator: fake, signal: fake))
        do {
            _ = try await session.signIn(onDeviceOnly: true)
            XCTFail("no passkey should throw")
        } catch {
            XCTAssertEqual(error as? Failure, .noCredential)
        }
        XCTAssertEqual(fake.registrations, 0)
        XCTAssertNil(MeraCredentialStore.address, "nothing kept")
    }

    /// A returning person on a new iPhone: nothing kept on the phone, the passkey synced (iCloud Keychain). The door's
    /// on-device sign-in finds it and opens the same account, and makes nothing.
    func testAReturningPersonOnANewPhoneGetsTheSameAccount() async throws {
        let fake = ScriptedAuthenticator()
        let oldPhone = MeraSession(backend: PasskeyBackend(authenticator: fake, signal: fake))
        let account = try await oldPhone.create()
        _ = StellarPasskeyHandoff.shared.take(for: account)
        MeraCredentialStore.clear() // the new iPhone keeps nothing
        XCTAssertNil(MeraCredentialStore.address)
        let newPhone = MeraSession(backend: PasskeyBackend(authenticator: fake, signal: fake))
        var created = 0
        let outcome = try await Door.run(signIn: { _ = try await newPhone.signIn(onDeviceOnly: true) },
                                         create: { created += 1; _ = try await newPhone.create() })
        XCTAssertEqual(outcome, .signedIn)
        XCTAssertEqual(created, 0)
        XCTAssertEqual(fake.onDeviceAssertions, 1, "asked the device, with no system sheet")
        XCTAssertEqual(MeraCredentialStore.address, account, "the same account, kept again on this phone")
        XCTAssertEqual(fake.registrations, 1, "only the old phone's")
        _ = StellarPasskeyHandoff.shared.take(for: account)
    }

    // MARK: - Wiring

    func testTheDoorAsksTheDeviceFirstAndOffersTheChoice() throws {
        let landing = Self.squeezed(try Self.source("DyorHQ/Lite/Onboarding/Landing/StellarLandingView.swift"))
        XCTAssertTrue(landing.contains("let outcome = try await StellarPasskeyDoor.run( signIn: { try await session.signInWithMera(create: false, onDeviceOnly: true) }, create: { try await session.signInWithMera(create: true) })"))
        XCTAssertTrue(landing.contains("if outcome == .choose { throw StellarPasskeyDoor.Choice() }"))
        XCTAssertTrue(landing.contains("if error is StellarPasskeyDoor.Choice {"))
        XCTAssertTrue(landing.contains("busy == nil, !sheetOpen, !popover, path.isEmpty else { return } passkeyChoice = true"),
                      "the choice never opens over another sheet, a popover or a pushed screen")
        let body = try Self.slice(landing, from: "var body: some View {", to: "private var accessibleColumn")
        XCTAssertTrue(body.contains("content .toolbar(.hidden, for: .navigationBar) // On the content, not a column: the accessibility sizes' column presents it too. .confirmationDialog("),
                      "the choice is on the content, so both layouts present it")
        XCTAssertEqual(landing.components(separatedBy: ".confirmationDialog(").count, 2, "one choice dialog")
        let dialog = try Self.slice(landing, from: ".confirmationDialog(", to: ".navigationDestination(for: StellarOnboardingRoute.self)")
        XCTAssertTrue(dialog.contains("isPresented: $passkeyChoice"), dialog)
        XCTAssertTrue(dialog.contains("Button { createPasskeyAccount() }"), dialog)
        XCTAssertTrue(dialog.contains("Button { usePasskeyFromAnotherDevice() }"), dialog)
        XCTAssertTrue(dialog.contains("Button(role: .cancel) { focus = .door(.passkey) }"), dialog)
        XCTAssertTrue(landing.contains("createPasskeyAccount()") && landing.contains("usePasskeyFromAnotherDevice()"))
        XCTAssertTrue(landing.contains("signIn(.passkeyFromAnotherDevice) { try await session.signInWithMera(create: false) }"),
                      "another device: the system sheet with no device limit, as I already have a passkey")
        XCTAssertEqual(StellarSignInAttempt.passkeyFromAnotherDevice.door, .passkey, "focus and the error card go back to the passkey door")
        XCTAssertFalse(landing.contains("Makes a new passkey for DyorHQ."), "the hint says what the door does now")
        let ceremony = Self.squeezed(try Self.source("DyorHQ/Wallet/Mera/PasskeyCeremony.swift"))
        XCTAssertTrue(ceremony.contains("options: .preferImmediatelyAvailableCredentials"))
        XCTAssertTrue(ceremony.contains("UIApplication.willResignActiveNotification"))
        XCTAssertTrue(ceremony.contains("controller.performRequests(options: options)"))
        XCTAssertTrue(ceremony.contains("onDevice = (showedUI: UIApplication.shared.applicationState != .active, started: Date(), observer: observer)"))
        XCTAssertTrue(ceremony.contains("PasskeyCeremony.onDeviceFailure(for: error, showedUI: $0.showedUI, elapsed: Date().timeIntervalSince($0.started))"))
        let session = Self.squeezed(try Self.source("DyorHQ/Wallet/Session.swift"))
        XCTAssertTrue(session.contains("let address = create ? try await mera.create() : try await mera.signIn(onDeviceOnly: onDeviceOnly)"))
        let mera = Self.squeezed(try Self.source("DyorHQ/Wallet/Mera/MeraWallet.swift"))
        XCTAssertTrue(mera.contains("? try await ceremony.assertOnDevice(rpId: rpId, salts: salts) : try await ceremony.assert(rpId: rpId, salts: salts, pinnedTo: nil)"))
    }

    // MARK: - Support

    /// A passkey provider in memory: credentials survive across sessions (as a synced passkey does), PRF as the
    /// Simulator stub computes it, and every call counted.
    @MainActor
    private final class ScriptedAuthenticator: PasskeyAuthenticator, PasskeySignaling {
        private struct Credential {
            let id: Data
            let userID: Data
            let secret: Data
        }

        private var credentials: [Credential] = []
        private(set) var registrations = 0
        private(set) var onDeviceAssertions = 0

        func register(rpId: String, name: String, userID: Data, salts: (Data, Data)) async throws -> PasskeyResponse {
            guard rpId == Mera.relyingParty else { throw Failure.failed }
            registrations += 1
            let credential = Credential(id: PasskeyCeremony.random(16), userID: userID, secret: PasskeyCeremony.random(32))
            credentials.append(credential)
            return response(credential, salts: salts, prfSupported: true)
        }

        func assert(rpId: String, salts: (Data, Data), credentialID: Data?) async throws -> PasskeyResponse {
            guard rpId == Mera.relyingParty else { throw Failure.failed }
            guard let credential = credentialID.map({ id in credentials.first { $0.id == id } }) ?? credentials.last else {
                throw Failure.failed
            }
            return response(credential, salts: salts, prfSupported: nil)
        }

        func assertOnDevice(rpId: String, salts: (Data, Data)) async throws -> PasskeyResponse {
            guard rpId == Mera.relyingParty else { throw Failure.failed }
            onDeviceAssertions += 1
            guard let credential = credentials.last else { throw Failure.noCredential }
            return response(credential, salts: salts, prfSupported: nil)
        }

        @discardableResult
        func reportUnknown(relyingParty: String, credentialID: Data) async -> PasskeySignalOutcome {
            credentials.removeAll { $0.id == credentialID }
            return .reported
        }

        private func response(_ credential: Credential, salts: (Data, Data), prfSupported: Bool?) -> PasskeyResponse {
            PasskeyResponse(credentialID: credential.id, userID: credential.userID, prfSupported: prfSupported,
                            first: Mera.Stub.prf(secret: credential.secret, salt: salts.0),
                            second: Mera.Stub.prf(secret: credential.secret, salt: salts.1))
        }
    }

    /// A source file of this checkout, by its path under ios.
    private static func source(_ path: String) throws -> String {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarPasskeyDoorTests.swift → Tests → Internal → ios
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
#endif
