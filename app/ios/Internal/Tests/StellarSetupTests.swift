// Onboarding's setup (docs/DESIGN-stellar-native.md §2.5): Setting up's checklist reads the session's own state and
// never a timer, the setup runs through from the sign-in's one tap (a seed account with no prompt and App Lock only when
// it applies, a passkey account from one ceremony), DyorHQ pays every fee, and the first task claims testnet's XLM once.
// Against a Lite server of the test's own, and a stand-in session for the checklist's every state.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import XCTest

@MainActor
final class StellarSetupTests: XCTestCase {
    typealias Model = StellarOnboardingModel

    override func setUp() {
        super.setUp()
        URLProtocol.registerClass(SetupStub.self)
    }

    override func tearDown() {
        URLProtocol.unregisterClass(SetupStub.self)
        super.tearDown()
    }

    // MARK: - The checklist, from the session's state

    /// A session in whatever state a test sets: what onboarding reads, and the calls it makes.
    final class FakeSetup: StellarSetupDriving {
        var state: LiteSession.State = .idle
        var setupFee: PlanFees?
        var accountExists: Bool?
        var usdcEnabled = false
        var xlmBalance: Int64?
        var canClaimTestXLM = false
        var testXLMAmount: String?
        var address: String?
        var calls: [String] = []
        /// The state each call leaves.
        var after: [String: LiteSession.State] = [:]

        func run() async { calls.append("run"); state = after["run"] ?? state }
        func setUp(invite code: String?) async { calls.append("setUp(\(code ?? "nil"))"); state = after["setUp"] ?? state }
        func retry() async { calls.append("retry"); state = after["retry"] ?? state }
        func claimTestXLM() async throws { calls.append("claim") }
        func readAccount() async { calls.append("read") }
    }

    func testEachRowCompletesFromTheSessionsOwnState() throws {
        let setup = FakeSetup()
        XCTAssertEqual(Model.rows(for: setup), Model.Rows(account: .pending, usdc: .pending, fees: .pending), "nothing has started")

        setup.state = .running
        XCTAssertEqual(Model.rows(for: setup), Model.Rows(account: .running, usdc: .running, fees: .running))
        setup.state = .waiting(.setUp)
        XCTAssertEqual(Model.rows(for: setup), Model.Rows(account: .running, usdc: .running, fees: .running), "the setup follows at once")

        // The account is on the ledger: its row is done, whatever else is still running.
        setup.state = .running
        setup.accountExists = true
        XCTAssertEqual(Model.rows(for: setup), Model.Rows(account: .done, usdc: .running, fees: .running))

        // An estimate isn't a decoded transaction: the row waits for the built one. A built one that charges the
        // account (0.001 XLM, decoded) never reads as DyorHQ's: the row stays as it was. (The session tests below see it
        // done from the server's own fee-0 transaction.)
        setup.setupFee = try fees([step(built: false, maxFee: "0")])
        XCTAssertEqual(Model.rows(for: setup).fees, .running)
        setup.setupFee = try fees([step(built: true, maxFee: "10000")])
        XCTAssertEqual(Model.rows(for: setup).fees, .running)
        setup.setupFee = nil

        setup.usdcEnabled = true
        setup.state = .ready
        let done = Model.rows(for: setup)
        XCTAssertEqual(done, Model.Rows(account: .done, usdc: .done, fees: .done), "an account set up already needed nothing paid")
        XCTAssertTrue(done.allDone)
        XCTAssertNil(Model.issue(of: setup, method: .imported))
    }

    func testAFailedSetupMarksTheRowsItStoppedAt() {
        let setup = FakeSetup()
        setup.state = .failed(.signIn, .cancelled)
        XCTAssertEqual(Model.rows(for: setup), Model.Rows(account: .failed, usdc: .pending, fees: .failed))
        XCTAssertEqual(Model.issue(of: setup, method: .imported), .generic)
        // A passkey account that closed the signature sheet: nothing failed and nothing runs, so the rows wait, and
        // Setting up says it as a note.
        XCTAssertEqual(Model.rows(for: setup, method: .meraPasskey), Model.Rows(account: .pending, usdc: .pending, fees: .pending))
        XCTAssertEqual(Model.issue(of: setup, method: .meraPasskey), .signatureCancelled)
        setup.state = .failed(.signIn, .offline)
        XCTAssertEqual(Model.rows(for: setup), Model.Rows(account: .failed, usdc: .pending, fees: .failed))
        XCTAssertEqual(Model.issue(of: setup, method: .meraPasskey), .offline)
        setup.accountExists = true
        setup.state = .failed(.setUp, .setUpFailed)
        XCTAssertEqual(Model.rows(for: setup), Model.Rows(account: .done, usdc: .failed, fees: .failed))
        XCTAssertFalse(Model.rows(for: setup).allDone)
        XCTAssertEqual(Model.issue(of: setup, method: .imported), .generic)
    }

    /// The setup runs through from the sign-in's tap, which was the consent to it: the session's run, then its setup at
    /// once; a failed one is tried again from its failed step; one under way or finished is left alone.
    func testDriveRunsTheSetupThroughAndTriesAFailedOneAgain() async {
        let fresh = FakeSetup()
        fresh.after = ["run": .waiting(.setUp), "setUp": .ready]
        await Model.drive(fresh)
        XCTAssertEqual(fresh.calls, ["run", "setUp(nil)"])

        let signedIn = FakeSetup()
        signedIn.after = ["run": .ready]
        await Model.drive(signedIn)
        XCTAssertEqual(signedIn.calls, ["run"], "set up already: nothing more")

        let failed = FakeSetup()
        failed.state = .failed(.setUp, .setUpFailed)
        failed.after = ["retry": .ready]
        await Model.drive(failed)
        XCTAssertEqual(failed.calls, ["retry"])

        let failsAgain = FakeSetup()
        failsAgain.after = ["run": .waiting(.setUp), "setUp": .failed(.setUp, .setUpFailed)]
        await Model.drive(failsAgain)
        XCTAssertEqual(failsAgain.calls, ["run", "setUp(nil)", "read"], "the account is read again where the setup stopped")

        for state in [LiteSession.State.running, .ready] {
            let busy = FakeSetup()
            busy.state = state
            await Model.drive(busy)
            XCTAssertEqual(busy.calls, [], "\(state)")
        }
    }

    // MARK: - The screens

    func testTheScreensGoSettingUpFirstTaskReadyThenTheApp() throws {
        let model = Model()
        let owner = try XCTUnwrap(Address(data: Data(repeating: 3, count: 20)))
        let other = try XCTUnwrap(Address(data: Data(repeating: 4, count: 20)))
        XCTAssertEqual(model.phase, .landing)
        XCTAssertEqual(model.screen(for: owner), .settingUp, "signed in: the setup, at once")
        model.began(for: owner)
        XCTAssertEqual(model.holding, owner)
        model.firstTaskDone()
        XCTAssertEqual(model.screen(for: owner), .settingUp, "no skipping ahead")
        model.setUpFinished(canClaim: true)
        XCTAssertEqual(model.screen(for: owner), .firstTask)
        XCTAssertEqual(model.screen(for: other), .settingUp, "another account never shows this one's step")
        model.setUpFinished(canClaim: false)
        XCTAssertEqual(model.screen(for: owner), .firstTask, "once")
        model.firstTaskDone()
        XCTAssertEqual(model.screen(for: owner), .ready)
        model.finish()
        XCTAssertNil(model.holding)
        XCTAssertEqual(model.screen(for: owner), .ready, "the departing screen stays Ready while it fades")
        XCTAssertEqual(model.screen(for: other), .settingUp, "another account signed in after Enter starts at its setup")

        // Mainnet, or a claim already made: Ready straight after the setup.
        model.began(for: owner)
        model.setUpFinished(canClaim: false)
        XCTAssertEqual(model.screen(for: owner), .ready)
        model.reset()
        XCTAssertEqual(model.phase, .landing)
        XCTAssertEqual(model.screen(for: owner), .settingUp, "signed in again after a sign-out: the setup first")
    }

    /// Onboarding shows while the account isn't set up on this iPhone, and after its setup until the user enters.
    func testOnboardingShowsUntilTheAccountIsSetUpAndEntered() throws {
        let stellar = StrKey.accountID([UInt8](repeating: 0x2a, count: 32))
        let id = StellarOnlyStore.internalID(for: stellar)
        let key = LiteSession.activatedKey(stellar)
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let account = Session.Account(address: id, method: .imported, label: nil, stellar: stellar)
        let model = Model()
        XCTAssertTrue(model.shows(for: account))
        model.began(for: id)
        UserDefaults.standard.set(true, forKey: key)
        XCTAssertTrue(model.shows(for: account), "set up, but not entered yet")
        model.finish()
        XCTAssertFalse(model.shows(for: account))
    }

    // MARK: - Runs against a Lite server

    /// A seed account (email and password, an imported phrase): the sign-in signs its challenge with no prompt, the
    /// setup follows at once, App Lock is read once at it and asks only while it applies, and every row completes from
    /// what the server answered. The setup's transaction is the account's own signature with no fee of its own.
    func testASeedAccountSetsUpThroughWithNoPromptAndAppLockOnlyWhenItApplies() async throws {
        for appLock in [false, true] {
            let server = SetupServer(inviteRequired: false, friendbot: "25000", sponsored: true)
            let asked = Asked()
            let seed = (0..<32).map { _ in UInt8.random(in: 0...255) }
            let address = try StellarSigner(seed: seed).address
            defer { server.stop(); Self.forget(address) }
            let keys = GatedSeedKeyProvider(
                address: address, methodLabel: "Email & Password", network: "testnet",
                appLockApplies: { asked.appLockReads += 1; return appLock },
                seed: { seed },
                ownerCheck: StellarOwnerCheck(canAuthenticate: { true }, authenticate: { _ in asked.prompts += 1; return true }))
            let session = LiteSession(env: server.env, stellarAddress: address, monad: nil, keys: keys)
            XCTAssertEqual(Model.rows(for: session), Model.Rows(account: .pending, usdc: .pending, fees: .pending))

            await Model.drive(session)
            XCTAssertEqual(session.state, .ready, "steps: \(session.steps)")
            XCTAssertEqual(Model.rows(for: session), Model.Rows(account: .done, usdc: .done, fees: .done))
            XCTAssertEqual(asked.appLockReads, 1, "App Lock is read once, at the setup")
            XCTAssertEqual(asked.prompts, appLock ? 1 : 0, "Face ID or the passcode once, only while App Lock applies")
            XCTAssertEqual(server.inviteCodes, [nil], "no code is asked for on testnet")
            XCTAssertEqual(server.submitted.count, 1)
            XCTAssertTrue(try server.submitted.allSatisfy { try TransactionEnvelope(base64: $0).isSigned(by: address, network: PinnedContracts.testnet.network) })
            XCTAssertEqual(session.setupFee?.step("trust")?.built, true)
            XCTAssertEqual(session.setupFee?.maxFee("trust"), 0, "DyorHQ's fee bump pays it")
            XCTAssertEqual(session.setupFee?.paidByDyorHQ, true)
            XCTAssertEqual(server.friendbotGrants, 0, "a sponsored account is made with no test XLM")
            XCTAssertEqual(session.plan(), .instant, "set up on this iPhone")
        }
    }

    /// Testnet's first task: the account DyorHQ made holds no XLM, its one claim is open, and claiming lands the
    /// config's amount once; a second claim is refused and the offer is gone.
    func testTheFirstTaskClaimsTheTestXLMOnce() async throws {
        let server = SetupServer(inviteRequired: false, friendbot: "10000", sponsored: true)
        let seed = (0..<32).map { _ in UInt8.random(in: 0...255) }
        let address = try StellarSigner(seed: seed).address
        defer { server.stop(); Self.forget(address) }
        let keys = GatedSeedKeyProvider(address: address, methodLabel: "Email & Password", network: "testnet", appLockApplies: { false },
                                        seed: { seed }, ownerCheck: StellarOwnerCheck(canAuthenticate: { true }, authenticate: { _ in true }))
        let session = LiteSession(env: server.env, stellarAddress: address, monad: nil, keys: keys)
        await Model.drive(session)
        XCTAssertEqual(session.state, .ready)
        XCTAssertTrue(session.canClaimTestXLM)
        XCTAssertEqual(session.testXLMAmount, "10000")
        XCTAssertEqual(session.xlmBalance, 0)

        try await session.claimTestXLM()
        XCTAssertEqual(server.friendbotGrants, 1)
        XCTAssertFalse(session.canClaimTestXLM, "read again after the claim")
        XCTAssertEqual(session.xlmBalance, 10_000 * 10_000_000)
        do {
            try await session.claimTestXLM()
            XCTFail("a second claim is refused")
        } catch {}
        XCTAssertEqual(server.friendbotGrants, 1)
    }

    /// An imported wallet already on the ledger: its setup only enables USDC, and its one claim stays the user's own.
    func testAnAccountOnTheLedgerSetsUpWithoutAGrant() async throws {
        let server = SetupServer(inviteRequired: false, friendbot: "10000", exists: true, claimed: false, sponsored: true)
        let seed = (0..<32).map { _ in UInt8.random(in: 0...255) }
        let address = try StellarSigner(seed: seed).address
        defer { server.stop(); Self.forget(address) }
        let keys = GatedSeedKeyProvider(address: address, methodLabel: "Email & Password", network: "testnet", appLockApplies: { false },
                                        seed: { seed }, ownerCheck: StellarOwnerCheck(canAuthenticate: { true }, authenticate: { _ in true }))
        let session = LiteSession(env: server.env, stellarAddress: address, monad: nil, keys: keys)
        await Model.drive(session)
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(server.friendbotGrants, 0)
        XCTAssertTrue(session.canClaimTestXLM, "the first task still offers it")
        XCTAssertTrue(Model.rows(for: session).allDone)
    }

    func testAnEnableUSDCStepBuiltAtACostToTheAccountIsNeverSigned() async throws {
        let server = SetupServer(inviteRequired: false, friendbot: "10000", trustFee: 20_000, sponsored: true)
        let seed = (0..<32).map { _ in UInt8.random(in: 0...255) }
        let address = try StellarSigner(seed: seed).address
        defer { server.stop(); Self.forget(address) }
        let keys = GatedSeedKeyProvider(address: address, methodLabel: "Email & Password", network: "testnet", appLockApplies: { false },
                                        seed: { seed }, ownerCheck: StellarOwnerCheck(canAuthenticate: { true }, authenticate: { _ in true }))
        let session = LiteSession(env: server.env, stellarAddress: address, monad: nil, keys: keys)

        // The server builds the step at 0.002 XLM of the account's own, though the setup was priced as DyorHQ's to pay:
        // it is refused unsigned, and the checklist says where it stopped.
        await Model.drive(session)
        XCTAssertEqual(session.state, .failed(.setUp, .setUpFailed))
        XCTAssertTrue(server.submitted.isEmpty, "nothing was signed or sent")
        XCTAssertEqual(Model.rows(for: session), Model.Rows(account: .done, usdc: .failed, fees: .failed))
        XCTAssertEqual(Model.issue(of: session, method: .imported), .generic)
    }

    /// A new passkey account: the ceremony that made it is the only one, its key handed to the setup.
    func testAPasskeyAccountSetsUpFromOneCeremony() async throws {
        let server = SetupServer(inviteRequired: false, friendbot: "25000", sponsored: true)
        let ceremonies = Count()
        let signer = try StellarSigner(seed: (0..<32).map { _ in UInt8.random(in: 0...255) })
        defer { server.stop(); Self.forget(signer.address) }
        let session = LiteSession(env: server.env, stellarAddress: nil, monad: nil, keys: nil, setupKey: { _ in
            ceremonies.add()
            let keys = PhraseKeyProvider(address: signer.address, methodLabel: "Passkey") { _ in throw LiteSession.Failure.cancelled }
            return LiteSession.UnlockResult(keys: keys, signer: signer)
        })
        await Model.drive(session)
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(ceremonies.value, 1, "one key for the sign-in and the setup together")
        XCTAssertEqual(server.inviteCodes, [nil])
        XCTAssertEqual(server.submitted.count, 1)
        XCTAssertTrue(try server.submitted.allSatisfy { try TransactionEnvelope(base64: $0).isSigned(by: signer.address, network: PinnedContracts.testnet.network) })
        XCTAssertTrue(Model.rows(for: session).allDone)
    }

    /// The ceremony's key waits for that account's setup only, once, for a limited time, and goes when the app leaves.
    func testThePasskeysKeyIsHandedToItsAccountsSetupOnce() throws {
        let entropy = (0..<32).map { _ in UInt8.random(in: 0...255) }
        let prf = Data(entropy)
        let phrase = try XCTUnwrap(Mnemonic.phrase(entropy: entropy), "BIP-39 of the PRF output, as MeraRecoveryPhrase reads it")
        let account = try XCTUnwrap(WalletImport.account(fromMnemonic: phrase)?.address)
        let expected = try StellarDerivation.sep5(mnemonic: phrase).address
        let other = try XCTUnwrap(Address(data: Data(repeating: 8, count: 20)))
        defer { UserDefaults.standard.removeObject(forKey: "lite.stellar.\(account)") }
        let handoff = StellarPasskeyHandoff()
        var now = Date()
        handoff.now = { now }

        handoff.opened(prf: prf, account: account)
        XCTAssertTrue(handoff.waits(for: account))
        XCTAssertFalse(handoff.waits(for: other))
        XCTAssertEqual(DyorHQLiteKeys.stellarAddress(for: account), expected, "the account's Stellar address is known at once")
        XCTAssertNil(handoff.take(for: other), "another account's setup gets nothing")
        XCTAssertNil(handoff.take(for: account), "and the key went with that ask")

        handoff.opened(prf: prf, account: account)
        XCTAssertEqual(handoff.take(for: account)?.address, expected)
        XCTAssertNil(handoff.take(for: account), "once")

        handoff.opened(prf: prf, account: account)
        now = now.addingTimeInterval(StellarPasskeyHandoff.lifetime + 1)
        XCTAssertFalse(handoff.waits(for: account))
        XCTAssertNil(handoff.take(for: account), "too late")

        handoff.opened(prf: prf, account: account)
        handoff.drop()
        XCTAssertNil(handoff.take(for: account), "the app left")

        handoff.opened(prf: prf, account: other)
        XCTAssertFalse(handoff.waits(for: other), "an output that derives another account hands nothing over")
    }

    /// An account made from a Stellar key or a watched address files under an id made from its address alone.
    func testAStellarOnlyAccountFilesUnderAnIdOfItsAddress() throws {
        let a = StrKey.accountID([UInt8](repeating: 1, count: 32))
        let b = StrKey.accountID([UInt8](repeating: 2, count: 32))
        XCTAssertEqual(StellarOnlyStore.internalID(for: a), StellarOnlyStore.internalID(for: a))
        XCTAssertNotEqual(StellarOnlyStore.internalID(for: a), StellarOnlyStore.internalID(for: b))
        let suite = "StellarSetupTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let watched = StellarOnlyStore.watch(a, defaults: defaults)
        XCTAssertEqual(watched.method, .watchOnly)
        XCTAssertEqual(watched.stellar, a)
        XCTAssertTrue(StellarOnlyStore.isStellarOnly(watched))
        XCTAssertTrue(StellarSessions.isSetUp(watched, defaults: defaults), "nothing to set up for a watched address")
        XCTAssertEqual(StellarOnlyStore.load(defaults: defaults), watched)
        XCTAssertFalse(ProfileView.hasMonadWallet(watched))
        StellarOnlyStore.clear(defaults: defaults)
        XCTAssertNil(StellarOnlyStore.load(defaults: defaults))
        XCTAssertFalse(StellarOnlyStore.isStellarOnly(Session.Account(address: StellarOnlyStore.internalID(for: a), method: .imported, label: nil, stellar: b)))
    }

    func testAPasskeyRunEndedByTheBackgroundSaysNotFinishedAndTheNextDriveAsksAgain() async throws {
        let server = SetupServer(inviteRequired: false, friendbot: "10000", sponsored: true)
        let ceremonies = Count()
        let words = try XCTUnwrap(Mnemonic.phrase(entropy: (0..<16).map { _ in UInt8.random(in: 0...255) }))
        let signer = try StellarDerivation.sep5(mnemonic: words)
        defer { server.stop(); Self.forget(signer.address) }
        let keys = PhraseKeyProvider(address: signer.address, methodLabel: "Passkey") { _ in
            ceremonies.add()
            return words
        }
        let session = LiteSession(env: server.env, stellarAddress: nil, monad: nil, keys: nil, setupKey: { _ in
            ceremonies.add()
            return LiteSession.UnlockResult(keys: keys, signer: signer)
        })

        // The app goes to the background while DyorHQ creates the account: the run ends, and its signer with it.
        let activation = server.hold("/v1/account/activate")
        let drive = Task { await Model.drive(session) }
        try await activation.arrival()
        session.appDidEnterBackground()
        activation.release()
        await drive.value
        XCTAssertEqual(session.state, .failed(.setUp, .cancelled))
        XCTAssertEqual(ceremonies.value, 1)
        XCTAssertTrue(server.submitted.isEmpty, "nothing is signed once the run has ended")
        XCTAssertEqual(Model.issue(of: session, method: .meraPasskey), .signatureCancelled)
        XCTAssertFalse(Model.rows(for: session).allDone)

        // Try again asks for the passkey again: the run kept no signer.
        session.appDidBecomeActive()
        await Model.drive(session)
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(ceremonies.value, 2)
        XCTAssertEqual(server.submitted.count, 1)
        XCTAssertTrue(Model.rows(for: session).allDone)
    }

    // MARK: - Support

    /// What a seed account's provider asked: App Lock's setting read, and the owner's prompts.
    @MainActor
    final class Asked {
        var appLockReads = 0
        var prompts = 0
    }

    /// Passkey ceremonies, counted from the session's own task.
    final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var value: Int { lock.withLock { count } }
        func add() { lock.withLock { count += 1 } }
    }

    /// The API's plan fixture's built step: an Enable USDC transaction declaring 0.001 XLM, from GCLJ….
    static let trustXDR = "AAAAAgAAAACWkx+5IqHDdKtQ/Z773xUBaGRNzFg8rllQIi8Zjpt54AAAJxAAToEGAAAAAQAAAAEAAAAAas9OLAAAAABqz1CEAAAAAAAAAAEAAAAAAAAABgAAAAFVU0RDAAAAAEI+fQXy7K+/7BkrIVo/G+lq7bjY5wJUq+NBPgIH3layf/////////8AAAAAAAAAAA=="

    /// Enable USDC as a plan's step: built (`trustXDR`, 0.001 XLM), or not yet, priced by its ceiling `maxFee`.
    private func step(built: Bool, maxFee: String) -> [String: Any] {
        var step: [String: Any] = ["id": "trust", "label": "Enable USDC", "status": built ? "built" : "pending", "stepKind": "trust",
                                   "maxFee": maxFee, "feePayer": "user", "reserveDelta": 1]
        if built {
            step["xdr"] = Self.trustXDR
            step["intent"] = SetupServer.trustIntent
        }
        return step
    }

    private func fees(_ steps: [[String: Any]]) throws -> PlanFees {
        let json: [String: Any] = ["planId": "setup", "kind": "trust", "expiresAt": "2026-10-15T09:56:00.000Z", "steps": steps]
        let plan = try JSONDecoder().decode(PlanView.self, from: JSONSerialization.data(withJSONObject: json))
        return try PlanFees(plan: plan, pinned: .testnet)
    }

    /// What a run left on this iPhone for `address`: its saved session and its setup notes.
    private static func forget(_ address: String) {
        StellarKeychain.erase(account: address)
        UserDefaults.standard.removeObject(forKey: LiteSession.activatedKey(address))
        UserDefaults.standard.removeObject(forKey: LiteSession.signedOutKey(address))
    }
}

/// A Lite server for one test, on a host of its own under `.stellar-setup.test`: the config (with `inviteRequired` and
/// Friendbot's amount), the fees, the sign-in (a code needed where `inviteRequired` says so: K7Q2XM9P), the account, an
/// activation that creates it and answers the plan that enables USDC (one trust step, built for the account at
/// `trustFee` stroops), and the submission of that step, which enables USDC. It keeps the invite code each sign-in sent
/// and every transaction sent, and can keep one request waiting (`hold`).
final class SetupServer: @unchecked Sendable {
    let host = "lite-\(UUID().uuidString.lowercased()).stellar-setup.test"
    private let inviteRequired: Bool
    private let friendbot: String
    private let trustFee: UInt32
    private let lock = NSLock()
    private var exists = false
    /// Whether the address has had Friendbot's one claim (`firstFunding.faucet.claimed`); nil: no firstFunding.
    private var claimed: Bool?
    private var grants = 0
    private let sponsored: Bool
    /// Whether the account holds XLM: Friendbot's (or an imported wallet's own); false for one DyorHQ made empty.
    private var funded = true
    private var usdc = false
    private var invited = false
    private var codes: [String?] = []
    private var sent: [String] = []
    private var address: String?
    private var holds: [String: Hold] = [:]
    private var issued = 0

    /// `trustFee`: Enable USDC's fee as the server builds it: 0, which DyorHQ's fee bump pays (docs/DESIGN-stellar-native.md
    /// §2.4), unless a test has the server charge the account. `exists`:
    /// the account is on the ledger already (an imported wallet's), without USDC; `claimed`: whether it has had
    /// Friendbot's one claim (nil: an older server's account, with no firstFunding).
    /// `sponsored`: the activation makes the account with DyorHQ's sponsored reserves and no XLM (the backend since fees
    /// are sponsored), leaving the address's one Friendbot claim open; otherwise Friendbot makes and funds it.
    init(inviteRequired: Bool, friendbot: String, trustFee: UInt32 = 0, exists: Bool = false, claimed: Bool? = nil, sponsored: Bool = false) {
        self.sponsored = sponsored
        if sponsored, !exists { self.funded = false }
        self.inviteRequired = inviteRequired
        self.friendbot = friendbot
        self.trustFee = trustFee
        self.exists = exists
        self.claimed = claimed
        SetupStub.serve(host: host) { [self] request in answer(request) }
    }

    var env: LiteEnvironment { LiteEnvironment(apiURL: URL(string: "https://\(host)/lite")!, pinned: .testnet, buildNumber: 1000) }

    /// The invite code of each sign-in, in order (nil: none sent).
    var inviteCodes: [String?] { lock.withLock { codes } }

    /// The signed transactions sent, in order (base64 envelopes).
    var submitted: [String] { lock.withLock { sent } }

    /// Friendbot's grants of test XLM to the account, as the server asks for them: when the activation creates the account,
    /// or a faucet claim while the address hasn't made one.
    var friendbotGrants: Int { lock.withLock { grants } }

    func stop() { SetupStub.serve(host: host, nil) }

    /// Keeps the next request to `path` waiting until the test releases it.
    func hold(_ path: String) -> Hold {
        let hold = Hold()
        lock.withLock { holds[path] = hold }
        return hold
    }

    /// The Enable USDC step's intent: one `changeTrust`, for Circle's testnet USDC.
    static var trustIntent: [String: Any] {
        ["kind": "trust", "summary": "Enable USDC", "spend": [String: String](), "ops": ["changeTrust"],
         "trust": ["USDC:\(usdcIssuer)"], "display": ["asset": "USDC"]]
    }

    private static let usdcIssuer = "GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5"

    private func answer(_ request: SetupStub.Request) -> (status: Int, body: Data) {
        if let hold = lock.withLock({ holds.removeValue(forKey: request.path) }) { hold.wait() }
        switch (request.method, request.path) {
        case ("GET", "/v1/config"): return (200, config)
        case ("GET", "/v1/fees"): return (200, Self.fees)
        case ("POST", "/v1/auth/challenge"):
            let nonce = "setup-nonce-0123456789"
            let address = request.json["address"] ?? ""
            lock.withLock { self.address = address }
            let message = ["DyorHQ Lite sign-in", "Network: testnet", "Address: \(address)", "Nonce: \(nonce)",
                           "Issued: 2026-10-15T09:41:00.000Z"].joined(separator: "\n")
            return (200, Self.json(["nonce": nonce, "message": message, "expiresAt": Self.time(300)]))
        case ("POST", "/v1/auth/verify"):
            let code = request.json["inviteCode"]
            return lock.withLock {
                codes.append(code)
                if inviteRequired, !invited {
                    guard let code else { return (403, Self.error("not_invited", "Enter your invite code.")) }
                    guard code == "K7Q2XM9P" else { return (403, Self.error("bad_invite", "That code isn't valid.")) }
                    invited = true
                }
                issued += 1
                return (200, Self.json(["token": "jwt\(issued)", "expiresAt": Self.time(3600), "refreshToken": "lrt_\(issued)",
                                        "refreshExpiresAt": Self.time(30 * 86_400)], tester: true))
            }
        case ("GET", "/v1/account"):
            return (200, lock.withLock { Self.account(exists: exists, usdc: usdc, claimed: claimed, friendbot: friendbot, funded: funded) })
        case ("POST", "/v1/account/activate"):
            // Friendbot creates a missing account, and funds no other (account.ts activate); USDC waits for the user's own
            // trust transaction.
            let address = lock.withLock {
                if !exists, sponsored {
                    (exists, claimed, funded) = (true, claimed ?? false, false)
                } else if !exists {
                    (exists, claimed, grants) = (true, true, grants + 1)
                }
                return self.address
            }
            guard let address, let plan = try? Self.trustPlan(for: address, fee: trustFee) else {
                return (500, Self.error("internal", "No sign-in."))
            }
            return (200, plan)
        case ("POST", "/v1/account/faucet"):
            // Friendbot's one claim for an account that already existed (account.ts testnetFaucet).
            return lock.withLock {
                guard claimed != true else { return (429, Self.error("faucet_used", "You already claimed your test XLM.")) }
                (claimed, grants, funded) = (true, grants + 1, true)
                return (200, Self.json(["hash": Self.hash]))
            }
        case ("POST", "/v1/tx/submit"):
            lock.withLock {
                sent.append(request.json["signedXdr"] ?? "")
                usdc = true
            }
            return (200, Self.json(["hash": Self.hash, "status": "pending"]))
        case ("GET", "/v1/tx/\(Self.hash)"):
            return (200, Self.json(["hash": Self.hash, "status": "success"]))
        default:
            return (404, Self.error("not_found", "No such route."))
        }
    }

    private var config: Data {
        Data("""
        {"network":"testnet","passphrase":"Test SDF Network ; September 2015","rpcUrl":"http://127.0.0.1:9/rpc",
         "horizonUrl":"http://127.0.0.1:9/horizon","activation":"friendbot","sponsor":"\(PinnedContracts.testnet.sponsor)",
         "assets":[{"id":"XLM","code":"XLM","name":"Stellar Lumens","decimals":7,"contract":"CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC","classic":"native","note":null},
                   {"id":"USDC","code":"USDC","name":"USD Coin","decimals":7,"contract":"CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA","classic":"USDC:G","note":null}],
         "contracts":{"launchpad":null,"soroswapRouter":"C","blendPools":[]},"allowlist":{},
         "bridge":{"routes":[],"monad":null},"flags":{"enabled":true},"minBuild":1,"inviteRequired":\(inviteRequired),
         "faucet":{"amount":"\(friendbot)"}}
        """.utf8)
    }

    private static let fees = Data("""
    {"network":"testnet","baseReserve":"5000000","baseFee":"100","inclusionFee":{"classic":"100","soroban":"150"},
     "estimates":{"trust":"10000","payment":"10000"},"estimateBasis":{"trust":"default"},"updatedAt":null}
    """.utf8)

    /// The hash the server gives the one transaction it is sent.
    private static let hash = String(repeating: "5e", count: 32)

    /// An account not on the ledger yet, or one Friendbot created (10,000 XLM), with USDC enabled or not, and whether it
    /// has had Friendbot's one claim (`claimed`, in DyorHQ's record; nil: no firstFunding).
    private static func account(exists: Bool, usdc: Bool, claimed: Bool?, friendbot: String, funded: Bool = true) -> Data {
        let funding = claimed.map { #","firstFunding":{"needsXlm":false,"suggestXlm":"10000000","faucet":{"amount":"\#(friendbot)","claimed":\#($0)}}"# } ?? ""
        return Data("""
        {"address":"G","exists":\(exists),"network":"testnet","activation":"friendbot","sponsor":"G","reserves":null,"view":"owner",
         "balances":[{"asset":"XLM","code":"XLM","name":"Stellar Lumens","contract":"CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC","classic":"native","decimals":7,"balance":"\(exists && funded ? "\(friendbot)0000000" : "0")","enabled":\(exists)},
                     {"asset":"USDC","code":"USDC","name":"USD Coin","contract":"CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA","classic":"USDC:G","decimals":7,"balance":"0","enabled":\(usdc)}],
         "xlm":null\(funding)}
        """.utf8)
    }

    /// The setup plan's one step, built: the account's `changeTrust` for USDC at `fee`, valid for five minutes.
    private static func trustPlan(for address: String, fee: UInt32) throws -> Data {
        var step: [String: Any] = ["id": "trust", "label": "Enable USDC", "status": "built", "stepKind": "trust", "maxFee": String(fee),
                                   "feePayer": fee == 0 ? "sponsor" : "user", "reserveDelta": fee == 0 ? 0 : 1,
                                   "xdr": try trustXDR(source: address, fee: fee), "intent": trustIntent]
        if fee == 0 { step["sponsorReason"] = "network_fee" }
        return try JSONSerialization.data(withJSONObject: ["planId": "setup", "kind": "trust", "expiresAt": time(300), "steps": [step]])
    }

    /// A v1 envelope, unsigned: `source`'s `changeTrust` for USDC with the largest limit, at `fee`, until five minutes
    /// from now.
    private static func trustXDR(source: String, fee: UInt32) throws -> String {
        var w = XDRWriter()
        w.uint32(2) // ENVELOPE_TYPE_TX
        w.uint32(0) // KEY_TYPE_ED25519
        w.raw(try StrKey.decode(.accountID, source))
        w.uint32(fee)
        w.int64(1) // sequence number
        w.uint32(1) // PRECOND_TIME
        w.uint64(0)
        w.uint64(UInt64(Date().timeIntervalSince1970) + 300)
        w.uint32(0) // MEMO_NONE
        w.uint32(1) // one operation
        w.uint32(0) // with no source of its own
        w.uint32(6) // CHANGE_TRUST
        w.uint32(1) // ASSET_TYPE_CREDIT_ALPHANUM4
        w.raw(Array("USDC".utf8))
        w.uint32(0)
        w.raw(try StrKey.decode(.accountID, usdcIssuer))
        w.int64(.max)
        w.uint32(0) // no extension
        w.uint32(0) // no signatures
        return Data(w.bytes).base64EncodedString()
    }

    private static func json(_ fields: [String: String], tester: Bool = false) -> Data {
        var object: [String: Any] = fields
        if tester { object["tester"] = ["address": "G", "label": NSNull()] }
        return try! JSONSerialization.data(withJSONObject: object)
    }

    private static func error(_ code: String, _ message: String) -> Data {
        try! JSONSerialization.data(withJSONObject: ["error": ["code": code, "message": message]])
    }

    /// `seconds` from now, as the API writes times.
    private static func time(_ seconds: TimeInterval) -> String {
        ISO8601DateFormatter().string(from: Date().addingTimeInterval(seconds))
    }

    /// A request kept waiting on the stub's thread (10 seconds at most) until the test releases it: the test acts while
    /// the run waits on it.
    final class Hold: @unchecked Sendable {
        private let lock = NSLock()
        private var arrived = false
        private let released = DispatchSemaphore(value: 0)

        /// The stub's side: the request has arrived; it waits for `release()`.
        func wait() {
            lock.withLock { arrived = true }
            _ = released.wait(timeout: .now() + 10)
        }

        func release() { released.signal() }

        /// The test's side: returns once the request has arrived, or fails after 10 seconds.
        func arrival() async throws {
            let deadline = Date().addingTimeInterval(10)
            while !lock.withLock({ arrived }) {
                guard Date() < deadline else { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }
}

/// Answers the requests to `.stellar-setup.test` hosts (`URLSession.shared`, which `LiteAPI` uses, asks the registered
/// protocols), each with its host's handler; every other request goes out as usual.
final class SetupStub: URLProtocol {
    struct Request: Sendable {
        let method: String
        /// The path below the API's base: "/v1/account".
        let path: String
        let body: Data?

        var json: [String: String] { body.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:] }
    }

    typealias Handler = @Sendable (Request) -> (status: Int, body: Data)

    private static let lock = NSLock()
    private static var handlers: [String: Handler] = [:]

    static func serve(host: String, _ handler: Handler?) { lock.withLock { handlers[host] = handler } }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".stellar-setup.test") ?? false
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let seen = Request(method: request.httpMethod ?? "GET", path: url.path.replacingOccurrences(of: "/lite", with: ""), body: Self.body(of: request))
        let handler = Self.lock.withLock { Self.handlers[url.host ?? ""] }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let (status, body) = handler(seen)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["content-type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
