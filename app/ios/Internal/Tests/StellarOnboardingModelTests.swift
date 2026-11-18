// Onboarding's model (the approved "Trailhead" spec): which step shows for which account, what the progress track
// fills, how the account signed in for the Signed in card, the import buffers that nothing keeps, and why a setup
// stopped with the one button that answers it. Pure: a stand-in session for every state.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import XCTest

@MainActor
final class StellarOnboardingModelTests: XCTestCase {
    typealias Model = StellarOnboardingModel
    typealias FakeSetup = StellarSetupTests.FakeSetup

    private func owner(_ byte: UInt8) throws -> Address {
        try XCTUnwrap(Address(data: Data(repeating: byte, count: 20)))
    }

    // MARK: - The account onboarding is for

    func testBeganForTheSameOwnerChangesNothingAndANewOwnerStartsOver() throws {
        let a = try owner(1)
        let b = try owner(2)
        let model = Model()
        model.importKind = .phrase
        model.signedIn(.imported, owner: a)
        model.began(for: a)
        XCTAssertEqual(model.holding, a)
        XCTAssertEqual(model.phase, .settingUp)
        model.setUpFinished(canClaim: true)
        model.receivedTestXLM()
        model.began(for: a)
        XCTAssertEqual(model.phase, .firstTask, "the same account: nothing starts over")
        XCTAssertTrue(model.testXLMReceived)

        model.signedIn(.imported, owner: b)
        model.began(for: b)
        XCTAssertEqual(model.holding, b)
        XCTAssertEqual(model.phase, .settingUp, "another account starts at its setup")
        XCTAssertFalse(model.testXLMOffered)
        XCTAssertFalse(model.testXLMReceived)
        XCTAssertFalse(model.testXLMSkipped)
        XCTAssertNil(model.enteredOwner)
        XCTAssertEqual(model.connected, .imported, "how it signed in is the sign-in that just happened")
        XCTAssertEqual(model.importKind(for: b), .phrase)
    }

    func testFinishKeepsTheStepAndRecordsTheAccountEntered() throws {
        let a = try owner(1)
        let model = Model()
        model.signedIn(.apple, owner: a)
        model.began(for: a)
        model.setUpFinished(canClaim: false)
        XCTAssertEqual(model.phase, .ready)
        XCTAssertFalse(model.entered)
        model.finish()
        XCTAssertNil(model.holding)
        XCTAssertNil(model.connected)
        XCTAssertEqual(model.enteredOwner, a)
        XCTAssertTrue(model.entered)
        XCTAssertEqual(model.phase, .ready, "the departing screen doesn't flicker")
        model.finish()
        XCTAssertEqual(model.enteredOwner, a, "a second Enter keeps the account entered")
    }

    func testScreenForAnOwnerNeverShowsAnotherAccountsStep() throws {
        let a = try owner(1)
        let b = try owner(2)
        let model = Model()
        XCTAssertEqual(model.screen(for: nil), .settingUp)
        XCTAssertEqual(model.screen(for: a), .settingUp, "before the steps began")
        model.began(for: a)
        model.setUpFinished(canClaim: true)
        XCTAssertEqual(model.screen(for: a), .firstTask)
        XCTAssertEqual(model.screen(for: b), .settingUp)
        model.skipFirstTask()
        model.finish()
        XCTAssertEqual(model.screen(for: a), .ready, "Ready while it fades out")
        XCTAssertEqual(model.screen(for: b), .settingUp, "never a stale Ready for another account")
        XCTAssertEqual(model.screen(for: nil), .settingUp)
    }

    func testResetClearsEverything() throws {
        let a = try owner(1)
        let model = Model()
        model.importKind = .secretKey
        model.signedIn(.imported, owner: a)
        model.began(for: a)
        model.setUpFinished(canClaim: true)
        model.receivedTestXLM()
        model.firstTaskDone()
        model.finish()
        model.phraseBuffer = "words"
        model.secretKeyBuffer = "key"
        model.wipeImportBuffers(becauseBackground: true)
        model.phraseBuffer = "typed again"
        model.reset()
        XCTAssertEqual(model.phase, .landing)
        XCTAssertNil(model.holding)
        XCTAssertNil(model.connected)
        XCTAssertNil(model.enteredOwner)
        XCTAssertFalse(model.entered)
        XCTAssertFalse(model.testXLMOffered)
        XCTAssertFalse(model.testXLMReceived)
        XCTAssertFalse(model.testXLMSkipped)
        XCTAssertNil(model.importKind)
        XCTAssertNil(model.importKind(for: a))
        XCTAssertEqual(model.phraseBuffer, "")
        XCTAssertEqual(model.secretKeyBuffer, "")
        XCTAssertFalse(model.importCleared)
        XCTAssertEqual(model.screen(for: a), .settingUp, "nothing of the last account's steps")
    }

    // MARK: - The first task

    func testTheFirstTaskRecordsWhatHappened() throws {
        let a = try owner(1)
        let offered = Model()
        offered.receivedTestXLM()
        offered.skipFirstTask()
        XCTAssertFalse(offered.testXLMReceived, "nothing before the first task")
        XCTAssertFalse(offered.testXLMSkipped)
        offered.began(for: a)
        offered.setUpFinished(canClaim: true)
        XCTAssertTrue(offered.testXLMOffered)
        XCTAssertEqual(offered.phase, .firstTask)
        offered.receivedTestXLM()
        XCTAssertTrue(offered.testXLMReceived)
        offered.firstTaskDone()
        XCTAssertEqual(offered.phase, .ready)
        offered.receivedTestXLM()
        offered.skipFirstTask()
        XCTAssertFalse(offered.testXLMSkipped, "Later only from the first task")

        let later = Model()
        later.began(for: a)
        later.setUpFinished(canClaim: true)
        later.skipFirstTask()
        XCTAssertTrue(later.testXLMSkipped)
        XCTAssertEqual(later.phase, .ready)

        let notOffered = Model()
        notOffered.began(for: a)
        notOffered.setUpFinished(canClaim: false)
        XCTAssertFalse(notOffered.testXLMOffered)
        XCTAssertEqual(notOffered.phase, .ready)
        notOffered.setUpFinished(canClaim: true)
        XCTAssertFalse(notOffered.testXLMOffered, "once, from Setting up")
    }

    /// Continue after "Test XLM isn't available" goes on to Ready as Continue does, and records that none came apart
    /// from Later: the track rings the waypoint, but Ready's "You skipped test XLM" line, which follows Later only,
    /// stays off.
    func testTestXLMThatWasntAvailableIsRingedButNotSkipped() throws {
        let a = try owner(1)
        let model = Model()
        model.firstTaskUnavailable()
        XCTAssertFalse(model.testXLMUnavailable, "nothing before the first task")
        model.began(for: a)
        model.setUpFinished(canClaim: true)
        model.firstTaskUnavailable()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertTrue(model.testXLMUnavailable)
        XCTAssertFalse(model.testXLMSkipped, "not put off: Ready shows no skipped line")
        XCTAssertFalse(model.testXLMReceived)
        let ready = model.trackModel(for: .ready, testnet: true)
        XCTAssertEqual(ready, OnboardingTrack.Model(total: 3, current: 3, filled: [1], skipped: [2]), "ringed, as after Later")
        model.finish()
        XCTAssertEqual(model.trackModel(for: .ready, testnet: true), OnboardingTrack.Model(total: 3, current: 3, filled: [1, 3], skipped: [2]))
        XCTAssertEqual(model.trackModel(for: .ready, testnet: false), OnboardingTrack.Model(total: 2, current: 2, filled: [1, 2], skipped: []),
                       "off testnet there is no test XLM waypoint")

        // Another account starts over, and so does a sign-out.
        model.began(for: try owner(2))
        XCTAssertFalse(model.testXLMUnavailable)
        model.setUpFinished(canClaim: true)
        model.firstTaskUnavailable()
        XCTAssertTrue(model.testXLMUnavailable)
        model.reset()
        XCTAssertFalse(model.testXLMUnavailable)
    }

    // MARK: - How the account signed in

    func testSignedInRecordsTheMethodAndTheImportsKindForItsAccountOnly() throws {
        let a = try owner(1)
        let b = try owner(2)
        let model = Model()
        model.signedIn(.watchOnly, owner: a)
        XCTAssertNil(model.connected, "a watched address never signs in")

        model.importKind = .secretKey
        model.signedIn(.imported, owner: a)
        XCTAssertEqual(model.connected, .imported)
        XCTAssertEqual(model.importKind(for: a), .secretKey)
        XCTAssertNil(model.importKind(for: b), "another account")
        XCTAssertNil(model.importKind(for: nil))

        model.signedIn(.google, owner: b)
        XCTAssertEqual(model.connected, .google)
        XCTAssertNil(model.importKind)
        XCTAssertNil(model.importKind(for: a), "a sign-in that wasn't an import clears it")

        model.importKind = .phrase
        model.signedIn(.watchOnly, owner: a)
        XCTAssertEqual(model.connected, .google, "unchanged by a watched address")
        XCTAssertNil(model.importKind)
    }

    func testEnteringTheShellClearsTheCardsMethod() throws {
        let model = Model()
        model.signedIn(.meraPasskey, owner: try owner(1))
        XCTAssertEqual(model.connected, .meraPasskey)
        model.enteredShell()
        XCTAssertNil(model.connected)
    }

    // MARK: - The import buffers

    func testTheBuffersAreWipedAndTheClearedNoteShowsOnlyWhenSomethingWent() {
        let model = Model()
        model.wipeImportBuffers(becauseBackground: true)
        XCTAssertFalse(model.importCleared, "nothing was there to wipe")

        model.phraseBuffer = "typed words"
        model.wipeImportBuffers(becauseBackground: true)
        XCTAssertTrue(model.importCleared)
        XCTAssertEqual(model.phraseBuffer, "")
        model.wipeImportBuffers(becauseBackground: true)
        XCTAssertTrue(model.importCleared, "the note stays until the user types again")
        model.editedImport()
        XCTAssertFalse(model.importCleared)

        model.secretKeyBuffer = "typed key"
        model.wipeImportBuffers(becauseBackground: true)
        XCTAssertTrue(model.importCleared)
        XCTAssertEqual(model.secretKeyBuffer, "")

        model.phraseBuffer = "typed words"
        model.secretKeyBuffer = "typed key"
        model.wipeImportBuffers(becauseBackground: false)
        XCTAssertFalse(model.importCleared, "a hand-off's wipe says nothing")
        XCTAssertEqual(model.phraseBuffer, "")
        XCTAssertEqual(model.secretKeyBuffer, "")
    }

    // MARK: - The progress track

    func testTheTrackForEachStep() throws {
        let a = try owner(1)
        typealias Track = OnboardingTrack.Model
        for testnet in [true, false] {
            let total = testnet ? 3 : 2
            let model = Model()
            XCTAssertEqual(model.trackModel(for: .landing, testnet: testnet), Track(total: total, current: 1, filled: [], skipped: []))
            XCTAssertEqual(model.trackModel(for: .settingUp, testnet: testnet), Track(total: total, current: 1, filled: [], skipped: []))
            model.began(for: a)
            model.setUpFinished(canClaim: false)
            let notOffered = model.trackModel(for: .ready, testnet: testnet)
            XCTAssertEqual(notOffered, Track(total: total, current: total, filled: [1], skipped: testnet ? [2] : []),
                           "not offered: the test XLM waypoint is skipped on testnet")
            model.finish()
            XCTAssertEqual(model.trackModel(for: .ready, testnet: testnet).filled, [1, total], "entered: Ready fills")
        }

        let received = Model()
        received.began(for: a)
        received.setUpFinished(canClaim: true)
        XCTAssertEqual(received.trackModel(for: .firstTask, testnet: true), Track(total: 3, current: 2, filled: [1], skipped: []))
        received.receivedTestXLM()
        XCTAssertEqual(received.trackModel(for: .firstTask, testnet: true), Track(total: 3, current: 2, filled: [1, 2], skipped: []))
        received.firstTaskDone()
        XCTAssertEqual(received.trackModel(for: .ready, testnet: true), Track(total: 3, current: 3, filled: [1, 2], skipped: []))
        received.finish()
        XCTAssertEqual(received.trackModel(for: .ready, testnet: true), Track(total: 3, current: 3, filled: [1, 2, 3], skipped: []))

        let later = Model()
        later.began(for: a)
        later.setUpFinished(canClaim: true)
        later.skipFirstTask()
        XCTAssertEqual(later.trackModel(for: .ready, testnet: true), Track(total: 3, current: 3, filled: [1], skipped: [2]))
    }

    // MARK: - Why the setup stopped

    func testEveryFailureMapsToItsIssue() throws {
        let setup = FakeSetup()
        XCTAssertNil(Model.issue(of: setup, method: .imported), "idle")
        for state in [LiteSession.State.running, .waiting(.setUp), .waiting(.signIn), .ready] {
            setup.state = state
            XCTAssertNil(Model.issue(of: setup, method: .imported), "\(state)")
        }

        let expected: [(LiteSession.Failure, Model.SetupIssue)] = [
            (.cancelled, .generic), (.offline, .offline), (.paused, .paused), (.otherAccountsKey, .passkeyMismatch),
            (.keyNotOnDevice, .notOnDevice), (.rateLimited, .tooMany), (.updateRequired, .updateRequired),
            (.accessRevoked, .accessRevoked), (.inviteRejected, .inviteNeeded), (.setUpFailed, .generic),
        ]
        for (failure, issue) in expected {
            setup.state = .failed(.signIn, failure)
            XCTAssertEqual(Model.issue(of: setup, method: .imported), issue, "failed at sign-in: \(failure)")
            setup.state = .unavailable(failure)
            XCTAssertEqual(Model.issue(of: setup, method: .imported), issue, "unavailable: \(failure)")
            setup.state = .failed(nil, failure)
            XCTAssertEqual(Model.issue(of: setup, method: .imported), issue, "the check: \(failure)")
        }

        setup.state = .waiting(.invite)
        XCTAssertEqual(Model.issue(of: setup, method: .apple), .inviteNeeded)
        setup.state = .failed(.invite, .offline)
        XCTAssertEqual(Model.issue(of: setup, method: .apple), .inviteNeeded)
    }

    /// A server's own words at the setup step may follow something sent: they are shown as they are, unless the plan
    /// shown was DyorHQ's to pay (a step of the user's is refused before signing), when nothing was spent.
    func testAServerFailureAtTheSetupStepKeepsItsOwnWordsUnlessDyorHQPaid() throws {
        let setup = FakeSetup()
        setup.state = .failed(.setUp, .server("Sponsor limit reached"))
        XCTAssertEqual(Model.issue(of: setup, method: .imported), .serverText("Sponsor limit reached"), "no plan shown")
        setup.setupFee = try fees(payer: "user")
        XCTAssertEqual(Model.issue(of: setup, method: .imported), .serverText("Sponsor limit reached"), "a plan of the user's")
        setup.setupFee = try fees(payer: "sponsor")
        XCTAssertEqual(try XCTUnwrap(setup.setupFee).paidByDyorHQ, true)
        XCTAssertEqual(Model.issue(of: setup, method: .imported), .generic, "DyorHQ's plan: nothing was spent")
    }

    /// A refusal at the sign-in step in the package's own translated words (Privy's wallets unavailable, the wallet
    /// check, Privy turning the sign-in down) is shown as it is, for every way in and whatever plan was priced. Any other
    /// words there, such as the server's, which are in English only, give the generic error in the user's language, as
    /// the server's words from the check or a paused service do.
    func testARefusalAtTheSignInStepShowsOnlyThePackagesOwnWords() throws {
        let setup = FakeSetup()
        let refusal = LiteSession.privyWalletsUnavailable
        guard case .server(let words) = refusal else { return XCTFail("a refusal in the package's own words") }
        setup.state = .failed(.signIn, refusal)
        for method: Session.Method? in [.apple, .google, .imported, .meraPasskey, nil] {
            XCTAssertEqual(Model.issue(of: setup, method: method), .serverText(words), "\(String(describing: method))")
        }
        setup.setupFee = try fees(payer: "sponsor")
        XCTAssertEqual(Model.issue(of: setup, method: .apple), .serverText(words), "a plan priced as DyorHQ's changes nothing")
        setup.setupFee = nil

        // The package's words for each refusal it describes at the sign-in, as the session reports them.
        let described: [Error] = [
            PrivyWalletCheck.Failure.noOwner, PrivyWalletCheck.Failure.notOnlyTheUsers,
            PrivyWalletCheck.Failure.listNotFresh, PrivyWalletCheck.Failure.noIdentityToken,
            PrivyAPIError.refused(status: 401, code: nil), PrivyAPIError.unavailable(status: 502),
            PrivyAPIError.refused(status: 403, code: "forbidden"), PrivyAPIError.refused(status: 404, code: nil),
            PrivyAPIError.refused(status: 429, code: "too_many_requests"), PrivyAPIError.decoding("the wallet list"),
            StellarSigningError.badSignature,
            LiteAPIError.notSignedIn, LiteAPIError.decoding("the sign-in signature"), LiteAPIError.decoding("AccountView"),
        ]
        for error in described {
            let text = LiteErrorText.describe(error)
            setup.state = .failed(.signIn, .server(text))
            XCTAssertEqual(Model.issue(of: setup, method: .google), .serverText(text), "\(error)")
        }
        guard case .server(let passkey) = LiteSession.Failure.needsPasskey else { return XCTFail("the package's words") }
        setup.state = .failed(.signIn, .needsPasskey)
        XCTAssertEqual(Model.issue(of: setup, method: .meraPasskey), .serverText(passkey))

        // The server's own words at the sign-in, and the API client's fallback for a refusal with no body.
        for message in ["Not allowed.", "DyorHQ on Stellar answered 401.", ""] {
            setup.state = .failed(.signIn, .server(message))
            for method: Session.Method? in [.apple, .google, .imported, .meraPasskey, nil] {
                XCTAssertEqual(Model.issue(of: setup, method: method), .generic, "\(message), \(String(describing: method))")
            }
        }

        setup.state = .failed(nil, .server("The server's words"))
        XCTAssertEqual(Model.issue(of: setup, method: .apple), .generic, "the check")
        setup.state = .unavailable(.server("The server's words"))
        XCTAssertEqual(Model.issue(of: setup, method: .apple), .generic, "unavailable")
        setup.state = .unavailable(refusal)
        XCTAssertEqual(Model.issue(of: setup, method: .apple), .generic, "the package's words, but not at the sign-in")

        // At the setup step the setup's own rule holds, whoever's words they are.
        setup.state = .failed(.setUp, refusal)
        XCTAssertEqual(Model.issue(of: setup, method: .apple), .serverText(words), "the setup step, no plan shown")
        setup.setupFee = try fees(payer: "sponsor")
        XCTAssertEqual(Model.issue(of: setup, method: .apple), .generic, "the setup step, DyorHQ's plan")
    }

    /// The package's words are matched in the language the user picked, and follow a change of it: its words in the new
    /// language are shown, and the same refusal still in English gives the generic error.
    func testTheSignInsOwnWordsFollowTheLanguage() throws {
        let saved = LiteL10n.locale
        defer { LiteL10n.locale = saved }
        let setup = FakeSetup()

        LiteL10n.locale = Locale(identifier: "en_US")
        guard case .server(let english) = LiteSession.privyWalletsUnavailable else { return XCTFail("the package's words") }
        setup.state = .failed(.signIn, .server(english))
        XCTAssertEqual(Model.issue(of: setup, method: .google), .serverText(english), "in English")

        LiteL10n.locale = Locale(identifier: "ko")
        guard case .server(let korean) = LiteSession.privyWalletsUnavailable else { return XCTFail("the package's words") }
        XCTAssertNotEqual(korean, english, "the package's catalog has these words in Korean")
        setup.state = .failed(.signIn, .server(korean))
        XCTAssertEqual(Model.issue(of: setup, method: .google), .serverText(korean), "in Korean")
        let signature = LiteErrorText.describe(StellarSigningError.badSignature)
        setup.state = .failed(.signIn, .server(signature))
        XCTAssertEqual(Model.issue(of: setup, method: .google), .serverText(signature), "a described failure, in Korean")
        setup.state = .failed(.signIn, .server(english))
        XCTAssertEqual(Model.issue(of: setup, method: .google), .generic, "English words while the app is in Korean")
    }

    /// A Privy account whose sign-in can't have a Stellar wallet yet is told so in the app's own words ("Not available for
    /// Google sign-in yet."), for its own method and in the language the user picked. The same words for another method,
    /// or for an account that never gets them, give the generic error.
    func testAPrivySignInWithoutAStellarWalletSaysSo() throws {
        let saved = LiteL10n.locale
        defer { LiteL10n.locale = saved }
        let setup = FakeSetup()
        for locale in ["en_US", "ko", "fr"] {
            LiteL10n.locale = Locale(identifier: locale)
            for method: Session.Method in [.apple, .google, .email, .passkey] {
                let failure = DyorHQLiteKeys.notForThisSignIn(method)
                guard case .server(let words) = failure else { return XCTFail("the app's own words, \(method)") }
                setup.state = .failed(.signIn, failure)
                XCTAssertEqual(Model.issue(of: setup, method: method), .serverText(words), "\(method), \(locale)")
                XCTAssertTrue(Model.signInRefusals(method: method).contains(words), "\(method), \(locale)")
            }
        }
        LiteL10n.locale = Locale(identifier: "en_US")
        guard case .server(let google) = DyorHQLiteKeys.notForThisSignIn(.google) else { return XCTFail("the app's own words") }
        XCTAssertTrue(google.contains("Google"), google)
        setup.state = .failed(.signIn, .server(google))
        for method: Session.Method? in [.apple, .email, .passkey, .meraPasskey, .imported, .emailPassword, .watchOnly, nil] {
            XCTAssertEqual(Model.issue(of: setup, method: method), .generic, "\(String(describing: method))")
        }
        // Not at the sign-in: the setup step's own rule.
        setup.state = .unavailable(.server(google))
        XCTAssertEqual(Model.issue(of: setup, method: .google), .generic, "unavailable")
    }

    /// A passkey account whose run ended (the sheet closed, or the app left while the setup was being sent) gets the
    /// note that nothing was sent only when nothing could have been: at the sign-in, or before a setup step was built.
    /// After a built step, the generic error, which claims nothing about what was sent. Other accounts always get it.
    func testAPasskeyCancelSaysNothingWasSentOnlyWhenNothingCouldHaveBeen() throws {
        let setup = FakeSetup()
        setup.state = .failed(.signIn, .cancelled)
        XCTAssertEqual(Model.issue(of: setup, method: .meraPasskey), .signatureCancelled, "at the sign-in")
        setup.setupFee = try builtFees()
        XCTAssertEqual(Model.issue(of: setup, method: .meraPasskey), .signatureCancelled, "at the sign-in, whatever was built before")

        setup.state = .failed(.setUp, .cancelled)
        setup.setupFee = nil
        XCTAssertEqual(Model.issue(of: setup, method: .meraPasskey), .signatureCancelled, "at the setup, no plan")
        setup.setupFee = try fees(payer: "sponsor")
        XCTAssertEqual(Model.issue(of: setup, method: .meraPasskey), .signatureCancelled, "at the setup, no step built")
        setup.setupFee = try builtFees()
        XCTAssertEqual(Model.issue(of: setup, method: .meraPasskey), .generic, "a built step may have been sent")

        let built = try builtFees()
        for state in [LiteSession.State.failed(.signIn, .cancelled), .failed(.setUp, .cancelled)] {
            setup.state = state
            for fee: PlanFees? in [nil, built] {
                setup.setupFee = fee
                for method: Session.Method? in [.imported, .apple, .google, nil] {
                    XCTAssertEqual(Model.issue(of: setup, method: method), .generic, "\(state), \(String(describing: method))")
                }
            }
        }
    }

    func testEachIssuesButton() {
        let signOut: [Model.SetupIssue] = [.inviteNeeded, .notOnDevice, .updateRequired, .accessRevoked]
        let tryAgain: [Model.SetupIssue] = [.offline, .paused, .passkeyMismatch, .tooMany, .generic, .serverText("words")]
        for issue in signOut {
            XCTAssertEqual(issue.primary, .signOut, "\(issue)")
            XCTAssertFalse(issue.canRetry, "\(issue)")
            XCTAssertFalse(issue.isNote, "\(issue)")
        }
        for issue in tryAgain {
            XCTAssertEqual(issue.primary, .tryAgain, "\(issue)")
            XCTAssertTrue(issue.canRetry, "\(issue)")
            XCTAssertFalse(issue.isNote, "\(issue)")
        }
        XCTAssertEqual(Model.SetupIssue.signatureCancelled.primary, .continueSetup)
        XCTAssertTrue(Model.SetupIssue.signatureCancelled.isNote)
    }

    func testAnAccountWaitingForAnInviteReadsAsStopped() {
        let setup = FakeSetup()
        setup.state = .waiting(.invite)
        XCTAssertEqual(Model.rows(for: setup), Model.Rows(account: .failed, usdc: .pending, fees: .failed))
        XCTAssertEqual(Model.rows(for: setup, method: .meraPasskey), Model.Rows(account: .failed, usdc: .pending, fees: .failed))
        setup.accountExists = true
        XCTAssertEqual(Model.rows(for: setup), Model.Rows(account: .done, usdc: .failed, fees: .failed))
    }

    // MARK: - Support

    /// A setup plan of one unbuilt Enable USDC step, priced at 0 for `payer` ("user" or "sponsor").
    private func fees(payer: String) throws -> PlanFees {
        let step: [String: Any] = ["id": "trust", "label": "Enable USDC", "status": "pending", "stepKind": "trust", "maxFee": "0",
                                   "feePayer": payer, "reserveDelta": 0]
        let json: [String: Any] = ["planId": "setup", "kind": "trust", "expiresAt": "2026-10-15T09:56:00.000Z", "steps": [step]]
        let plan = try JSONDecoder().decode(PlanView.self, from: JSONSerialization.data(withJSONObject: json))
        return try PlanFees(plan: plan, pinned: .testnet)
    }

    /// A setup plan whose Enable USDC step the server has built (`StellarSetupTests.trustXDR`, 0.001 XLM).
    private func builtFees() throws -> PlanFees {
        let step: [String: Any] = ["id": "trust", "label": "Enable USDC", "status": "built", "stepKind": "trust", "maxFee": "10000",
                                   "feePayer": "user", "reserveDelta": 1, "xdr": StellarSetupTests.trustXDR,
                                   "intent": SetupServer.trustIntent]
        let json: [String: Any] = ["planId": "setup", "kind": "trust", "expiresAt": "2026-10-15T09:56:00.000Z", "steps": [step]]
        let plan = try JSONDecoder().decode(PlanView.self, from: JSONSerialization.data(withJSONObject: json))
        let fees = try PlanFees(plan: plan, pinned: .testnet)
        XCTAssertTrue(fees.steps.contains(where: \.built))
        return fees
    }
}
