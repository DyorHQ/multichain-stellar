// Setting up's own logic (the approved "Trailhead" spec): the Signed in card names each way in and nothing else, a
// finished setup moves on by itself only when nobody needs Continue, the step's state counts runs, finishes once and
// says each new error once, the stall line waits out one whole run and never shows early, the dock's button and
// Sign out follow the issue, and Continue reads the account before it runs the setup again. Pure: no view is drawn,
// and waits and sessions are stand-ins. Where a view's body makes the call, its source is read and the call pinned.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import SwiftUI
import XCTest

@MainActor
final class StellarOnboardingSetupTests: XCTestCase {
    typealias Kind = StellarSignedInCard.Kind
    typealias Issue = StellarOnboardingModel.SetupIssue

    /// A session held in one state, read only.
    private final class FakeSession: StellarSetupDriving {
        let state: LiteSession.State
        let setupFee: PlanFees? = nil
        let accountExists: Bool? = nil
        let usdcEnabled = false
        let xlmBalance: Int64? = nil
        let canClaimTestXLM = false
        let testXLMAmount: String? = nil
        let address: String? = nil
        let ledgerStart: LiteSession.LedgerStart = .unknown

        init(_ state: LiteSession.State) {
            self.state = state
        }

        func run() async {}
        func setUp(invite code: String?) async {}
        func retry() async {}
        func claimTestXLM() async throws {}
        func readAccount() async {}
    }

    /// A session whose state and account a test sets, which logs what is asked of it.
    private final class StandInSession: StellarSetupDriving {
        var state: LiteSession.State
        let setupFee: PlanFees? = nil
        var accountExists: Bool?
        var usdcEnabled: Bool
        let xlmBalance: Int64? = nil
        var canClaimTestXLM = false
        var testXLMAmount: String?
        let address: String? = nil
        /// Whether the ledger has the account set up: what the next read brings in.
        var ledgerSetUp = false
        /// Where `run()` leaves the session; nil leaves it as it was.
        var runEnds: LiteSession.State?
        /// Where the session is by the time `readAccount()` returns; nil leaves it as it was.
        var readEnds: LiteSession.State?
        /// What was asked of the session, in order.
        private(set) var calls: [String] = []

        /// A session in `state` whose last read found the account set up, or not (`setUp`).
        var ledgerStart: LiteSession.LedgerStart = .unknown

        init(_ state: LiteSession.State, setUp: Bool = false) {
            self.state = state
            accountExists = setUp
            usdcEnabled = setUp
        }

        func run() async {
            calls.append("run")
            // As the session's own: nothing while a run is under way or waits on the user.
            switch state {
            case .running, .waiting: return
            default: if let runEnds { state = runEnds }
            }
        }

        func setUp(invite code: String?) async { calls.append("setUp") }
        func retry() async { calls.append("retry") }
        func claimTestXLM() async throws {}

        func readAccount() async {
            calls.append("readAccount")
            accountExists = ledgerSetUp
            usdcEnabled = ledgerSetUp
            if let readEnds { state = readEnds }
        }
    }

    // MARK: - The Signed in card

    func testTheCardNamesEachWayInAndNothingElse() {
        XCTAssertEqual(Kind(method: .apple, importKind: nil), .apple)
        XCTAssertEqual(Kind(method: .google, importKind: nil), .google)
        XCTAssertEqual(Kind(method: .meraPasskey, importKind: nil), .passkey)
        XCTAssertEqual(Kind(method: .imported, importKind: .phrase), .phrase)
        XCTAssertEqual(Kind(method: .imported, importKind: .secretKey), .secretKey)
        XCTAssertNil(Kind(method: .imported, importKind: nil), "an import of no known kind names nothing rather than guess")
        XCTAssertEqual(Kind(method: .emailPassword, importKind: nil), .emailPassword)
        XCTAssertEqual(Kind(method: .email, importKind: nil), .emailCode, "Continue with email has a card of its own")
        XCTAssertNil(Kind(method: .passkey, importKind: nil), "Privy's passkey isn't a way in on Stellar")
        XCTAssertNil(Kind(method: .watchOnly, importKind: nil), "a watched address never signs in")
        XCTAssertNil(Kind(method: nil, importKind: nil))
        XCTAssertNil(Kind(method: nil, importKind: .phrase), "a kind without an import's sign-in names nothing")
        // An import's kind says nothing about another way in.
        XCTAssertEqual(Kind(method: .apple, importKind: .phrase), .apple)
        XCTAssertEqual(Kind(method: .meraPasskey, importKind: .secretKey), .passkey)
    }

    func testEachCardSaysItsOwnWholeSentenceAndWhoHoldsTheKey() {
        let titles: [Kind: String] = [
            .apple: "Signed in with Apple", .google: "Signed in with Google", .passkey: "Signed in with a passkey",
            .phrase: "Signed in with your recovery phrase", .secretKey: "Signed in with your secret key",
            .emailCode: "Signed in with email", .emailPassword: "Signed in with email and password",
        ]
        let details: [Kind: String] = [
            .apple: "A Stellar wallet only you control.", .google: "A Stellar wallet only you control.",
            .passkey: "Your key comes from your passkey, on this iPhone. It isn't stored.",
            .phrase: "Your key stays on this iPhone, in the Keychain.", .secretKey: "Your key stays on this iPhone, in the Keychain.",
            .emailCode: "A Stellar wallet only you control.", .emailPassword: "DyorHQ never holds your keys.",
        ]
        for (kind, title) in titles {
            XCTAssertEqual(kind.title.key, title)
            XCTAssertEqual(kind.title.table, "StellarOnboarding")
            XCTAssertFalse(kind.title.key.contains("%"), "\(kind): a whole sentence, never a name put into one")
            XCTAssertEqual(kind.detail.key, details[kind])
            XCTAssertEqual(kind.detail.table, "StellarOnboarding")
        }
        XCTAssertEqual(Set(titles.values).count, 7, "each way in has its own title")
    }

    func testTheCardIsSaidAsItsTitleThenItsFactBothQueued() {
        let saved = L10n.locale
        defer { L10n.locale = saved }
        let kinds: [Kind] = [.apple, .google, .passkey, .phrase, .secretKey, .emailCode, .emailPassword]
        for language in ["en", "fr", "ko"] {
            L10n.locale = Locale(identifier: language)
            for kind in kinds {
                let parts = kind.announcements
                XCTAssertEqual(parts.map { String($0.characters) }, [liteTr(kind.title), liteTr(kind.detail)],
                               "\(kind), \(language): the title, then the fact, each in the app's language")
                // Only the low priority is queued: the default one interrupts what VoiceOver is saying.
                XCTAssertEqual(parts.first?.accessibilitySpeechAnnouncementPriority, .low,
                               "\(kind): the title waits for the screen's reading, never cutting it off")
                XCTAssertEqual(parts.last?.accessibilitySpeechAnnouncementPriority, .low,
                               "\(kind): the fact is queued behind the title, never cutting it off")
            }
        }
        // A title has no full stop: said as two announcements, VoiceOver pauses between them.
        L10n.locale = Locale(identifier: "en")
        XCTAssertEqual(Kind.phrase.announcements.map { String($0.characters) },
                       ["Signed in with your recovery phrase", "Your key stays on this iPhone, in the Keychain."])
    }

    /// The card is said as it comes up, before its time starts, and saying it posts each announcement in order.
    func testTheCardIsSaidAsItComesUp() throws {
        let steps = try Self.source("DyorHQ/Lite/Onboarding/Steps/StellarOnboardingSteps.swift")
        let runCard = Self.squeezed(try Self.slice(steps, from: "private func runCard() async {", to: "/// The card has stayed its time"))
        let shown = try XCTUnwrap(runCard.range(of: "withAnimation(OnboardingMotion.settle(reduceMotion)) { cardShown = true }"))
        let said = try XCTUnwrap(runCard.range(of: "kind.announce()"))
        let held = try XCTUnwrap(runCard.range(of: "await OnboardingTiming.pause(OnboardingTiming.cardHold)"))
        XCTAssertLessThan(shown.upperBound, said.lowerBound, "said once it is up")
        XCTAssertLessThan(said.upperBound, held.lowerBound, "and before its time starts")

        let card = try Self.source("DyorHQ/Lite/Onboarding/Steps/StellarSignedInCard.swift")
        let announce = Self.squeezed(try Self.slice(card, from: "func announce() {", to: "private let kind"))
        XCTAssertTrue(announce.contains("for announcement in announcements { AccessibilityNotification.Announcement(announcement).post() }"),
                      announce)
    }

    // MARK: - Moving on by itself

    func testAFinishedSetupMovesOnByItselfOnlyWhenNobodyNeedsContinue() {
        for voiceOver in [false, true] {
            for switchControl in [false, true] {
                for touching in [false, true] {
                    XCTAssertEqual(StellarSetupAdvance.automatic(voiceOver: voiceOver, switchControl: switchControl, touching: touching),
                                   !voiceOver && !switchControl && !touching,
                                   "VoiceOver \(voiceOver), Switch Control \(switchControl), touching \(touching)")
                }
            }
        }
    }

    func testTheSignOutConfirmationHoldsTheAdvance() {
        let state = StellarSetupStepState()
        XCTAssertFalse(state.movesOnByItself(voiceOver: false, switchControl: false, touching: false), "nothing finished yet")
        XCTAssertTrue(state.markFinished())
        XCTAssertTrue(state.movesOnByItself(voiceOver: false, switchControl: false, touching: false))
        state.askingToSignOut = true
        XCTAssertFalse(state.movesOnByItself(voiceOver: false, switchControl: false, touching: false),
                       "the dialog would go from under the user's finger: Continue waits")
        state.askingToSignOut = false
        XCTAssertFalse(state.movesOnByItself(voiceOver: true, switchControl: false, touching: false))
        XCTAssertFalse(state.movesOnByItself(voiceOver: false, switchControl: true, touching: false))
        XCTAssertFalse(state.movesOnByItself(voiceOver: false, switchControl: false, touching: true))
    }

    func testASignOutUnderWayHoldsTheAdvance() {
        let state = StellarSetupStepState()
        XCTAssertTrue(state.markFinished())
        // The confirmation closes as Sign out is tapped; the sign-out itself can take a few seconds.
        state.askingToSignOut = false
        state.signingOut = true
        XCTAssertFalse(state.movesOnByItself(voiceOver: false, switchControl: false, touching: false),
                       "the screen is leaving for the first screen: it doesn't move on to the next step first")
        state.signingOut = false
        XCTAssertTrue(state.movesOnByItself(voiceOver: false, switchControl: false, touching: false))
    }

    // MARK: - The step's state

    func testEachRunGetsItsOwnEpochOnceItStarts() {
        let state = StellarSetupStepState()
        XCTAssertEqual(state.runEpoch, 0)
        state.note(.idle)
        XCTAssertEqual(state.runEpoch, 0, "nothing ran")
        state.note(.running)
        XCTAssertEqual(state.runEpoch, 1)
        state.note(.running)
        XCTAssertEqual(state.runEpoch, 1, "the same run")
        state.note(.waiting(.setUp))
        XCTAssertEqual(state.runEpoch, 1)
        state.note(.running)
        XCTAssertEqual(state.runEpoch, 2, "the setup's own run after the wait is timed afresh")
        state.note(.failed(.setUp, .offline))
        state.note(.running)
        XCTAssertEqual(state.runEpoch, 3, "Try again is a new run")
    }

    func testARunThatEndsIsNoLongerStalled() {
        let state = StellarSetupStepState()
        state.note(.running)
        state.stalled = true
        state.note(.running)
        XCTAssertTrue(state.stalled, "still the same run")
        state.note(.failed(.setUp, .offline))
        XCTAssertFalse(state.stalled, "the run ended: the issue speaks instead")

        state.note(.running)
        state.stalled = true
        state.note(.ready)
        XCTAssertFalse(state.stalled)
    }

    func testTheSetupFinishesOnce() {
        let state = StellarSetupStepState()
        state.note(.running)
        state.stalled = true
        XCTAssertFalse(state.finished)
        XCTAssertTrue(state.markFinished())
        XCTAssertTrue(state.finished)
        XCTAssertFalse(state.stalled, "a finished setup isn't stalled")
        XCTAssertFalse(state.markFinished(), "its haptic, announcement and hold happen once")
        XCTAssertFalse(state.markFinished())
        XCTAssertTrue(state.finished)
    }

    func testOnlyANewErrorIsFeltAndSaid() {
        let state = StellarSetupStepState()
        XCTAssertFalse(state.noteIssue(nil))
        XCTAssertFalse(state.noteIssue(.signatureCancelled), "the note is no error")
        XCTAssertTrue(state.noteIssue(.offline))
        XCTAssertFalse(state.noteIssue(.offline), "the error already on screen")
        XCTAssertTrue(state.noteIssue(.generic), "another error")
        XCTAssertFalse(state.noteIssue(nil), "Try again cleared it")
        XCTAssertTrue(state.noteIssue(.generic), "the same error after a new run is new again")
        XCTAssertTrue(state.noteIssue(.serverText("tx_failed")))
        XCTAssertTrue(state.noteIssue(.serverText("tx_bad_seq")), "the server's other words")
        XCTAssertFalse(state.noteIssue(.signatureCancelled))
        XCTAssertTrue(state.noteIssue(.inviteNeeded))
    }

    func testOnlyAnInviteIsSaidAsTheScreenComesOn() {
        // An invite stays wanted whatever the screen's first run does, so its issue never changes and is said at once.
        XCTAssertTrue(StellarSetupContent.staysOnAppear(.waiting(.invite)))
        XCTAssertTrue(StellarSetupContent.staysOnAppear(.failed(.invite, .inviteRejected)), "a refused invite goes back to waiting for one")
        XCTAssertEqual(StellarOnboardingModel.issue(of: FakeSession(.failed(.invite, .inviteRejected)), method: .imported), .inviteNeeded)
        XCTAssertEqual(StellarOnboardingModel.issue(of: FakeSession(.waiting(.invite)), method: .imported), .inviteNeeded)
        // Anything else is tried again at once, and is said only if it stops again.
        let others: [LiteSession.State] = [.idle, .running, .ready, .waiting(.setUp), .failed(.signIn, .inviteRejected),
                                           .failed(.setUp, .offline), .failed(nil, .offline), .unavailable(.paused),
                                           .unavailable(.updateRequired), .failed(.signIn, .keyNotOnDevice)]
        for state in others {
            XCTAssertFalse(StellarSetupContent.staysOnAppear(state), "\(state)")
        }
    }

    // MARK: - The stall

    func testACancelledWaitNeverShowsTheStall() async {
        let state = StellarSetupStepState()
        state.note(.running)
        var waited: [Duration] = []
        await state.watchStall(epoch: state.runEpoch, isRunning: { true }, wait: { duration in
            waited.append(duration)
            return false
        })
        XCTAssertEqual(waited, [OnboardingTiming.stall], "the stall waits out 20 s")
        XCTAssertFalse(state.stalled, "a cancelled wait says nothing")
    }

    func testAnotherRunIsNotTheOneTimed() async {
        let state = StellarSetupStepState()
        state.note(.running)
        let epoch = state.runEpoch
        await state.watchStall(epoch: epoch, isRunning: { true }, wait: { _ in
            // The run ends and another starts while the first one's timer waits.
            state.note(.failed(.setUp, .offline))
            state.note(.running)
            return true
        })
        XCTAssertNotEqual(state.runEpoch, epoch)
        XCTAssertFalse(state.stalled, "the new run is timed by its own timer, from its own start")
    }

    func testOneRunStillGoingAfterTheWaitStalls() async {
        let state = StellarSetupStepState()
        state.note(.running)
        await state.watchStall(epoch: state.runEpoch, isRunning: { true }, wait: { _ in true })
        XCTAssertTrue(state.stalled)
    }

    func testARunThatEndedDuringTheWaitDoesNotStall() async {
        let state = StellarSetupStepState()
        state.note(.running)
        await state.watchStall(epoch: state.runEpoch, isRunning: { false }, wait: { _ in true })
        XCTAssertFalse(state.stalled)
    }

    func testAFinishedSetupNeverStalls() async {
        let state = StellarSetupStepState()
        state.note(.running)
        XCTAssertTrue(state.markFinished())
        await state.watchStall(epoch: state.runEpoch, isRunning: { true }, wait: { _ in true })
        XCTAssertFalse(state.stalled)
    }

    /// A ready session is still being read until every row is in; any other session isn't being read.
    func testTheAccountIsStillBeingReadOnlyWhileAReadySessionLacksARow() {
        typealias Steps = StellarOnboardingSteps
        XCTAssertTrue(StellarOnboardingModel.rows(for: StandInSession(.ready, setUp: true), method: .apple).allDone)
        XCTAssertFalse(Steps.readingAccount(StandInSession(.ready, setUp: true), method: .apple), "every row is in")
        XCTAssertTrue(Steps.readingAccount(StandInSession(.ready, setUp: false), method: .apple), "ready, with a row still missing")
        let others: [LiteSession.State] = [.idle, .running, .waiting(.setUp), .waiting(.invite), .failed(.setUp, .offline),
                                           .failed(.setUp, .cancelled), .unavailable(.paused)]
        for state in others {
            for setUp in [false, true] {
                XCTAssertFalse(Steps.readingAccount(StandInSession(state, setUp: setUp), method: .meraPasskey), "\(state), set up \(setUp)")
            }
        }
    }

    /// What the stall times, on Setting up only: a run under way, or a ready session whose read lacks a row. A stop, a
    /// wait on the user, a finished setup, a later step or nobody signed in is no stall.
    func testSettingUpIsStillWorkingWhileARunGoesOnOrTheAccountIsStillBeingRead() {
        typealias Steps = StellarOnboardingSteps
        for setUp in [false, true] {
            XCTAssertTrue(Steps.stillWorking(step: .settingUp, session: StandInSession(.running, setUp: setUp), method: .apple),
                          "a run under way, set up \(setUp)")
        }
        XCTAssertTrue(Steps.stillWorking(step: .settingUp, session: StandInSession(.ready, setUp: false), method: .apple),
                      "ready, with the account's read still missing a row")
        XCTAssertFalse(Steps.stillWorking(step: .settingUp, session: StandInSession(.ready, setUp: true), method: .apple), "finished")
        let stopped: [LiteSession.State] = [.idle, .waiting(.setUp), .waiting(.invite), .failed(.setUp, .offline),
                                            .failed(.setUp, .cancelled), .failed(nil, .offline), .unavailable(.paused)]
        for state in stopped {
            for setUp in [false, true] {
                XCTAssertFalse(Steps.stillWorking(step: .settingUp, session: StandInSession(state, setUp: setUp), method: .meraPasskey),
                               "\(state), set up \(setUp)")
            }
        }
        let elsewhere: [StellarOnboardingModel.Phase?] = [.firstTask, .ready, nil]
        for step in elsewhere {
            for state: LiteSession.State in [.running, .ready] {
                for setUp in [false, true] {
                    XCTAssertFalse(Steps.stillWorking(step: step, session: StandInSession(state, setUp: setUp), method: .apple),
                                   "\(String(describing: step)), \(state), set up \(setUp): says nothing about the setup")
                }
            }
        }
    }

    /// The host times its stall and moves on with these rules, for the step on screen now.
    func testTheStepsHostAsksTheseRules() throws {
        let steps = Self.squeezed(try Self.source("DyorHQ/Lite/Onboarding/Steps/StellarOnboardingSteps.swift"))
        XCTAssertTrue(steps.contains("isRunning: { Self.stillWorking(step: liveStep, session: lite, method: method) }"))
        XCTAssertTrue(steps.contains("StallKey(epoch: setup.runEpoch, readingAccount: Self.readingAccount(lite, method: method))"))
        XCTAssertTrue(steps.contains("model.setUpFinished(canClaim: Self.offersFirstTask(lite), returning: Self.wasOnTheLedger(lite))"))
    }

    // MARK: - The next step

    /// The first task is offered only when test XLM can still be claimed and its amount is known: its button names it.
    func testTheFirstTaskIsOfferedOnlyWhenTestXLMCanBeClaimedAndItsAmountIsKnown() {
        for canClaim in [false, true] {
            for amount: String? in [nil, "10000"] {
                let session = StandInSession(.ready, setUp: true)
                session.canClaimTestXLM = canClaim
                session.testXLMAmount = amount
                XCTAssertEqual(StellarOnboardingSteps.offersFirstTask(session), canClaim && amount != nil,
                               "can claim \(canClaim), amount \(amount ?? "unknown")")
            }
        }
    }

    /// Each step's dock is there at once, under the one that leaves, which fades out over it: steps only move forward,
    /// so each dock sits above the next one's.
    func testEachStepsDockArrivesUnderTheOneThatFadesOut() throws {
        let steps = try Self.source("DyorHQ/Lite/Onboarding/Steps/StellarOnboardingSteps.swift")
        let dock = Self.squeezed(try Self.slice(steps, from: "private var dock: some View {", to: "/// The Signed in card, 12 pt"))
        XCTAssertTrue(dock.contains("StellarSetupDock(lite: lite, model: model, state: setup) { advance() } .transition(Self.dockChange) .zIndex(3)"), dock)
        XCTAssertTrue(dock.contains("StellarFirstTaskDock(lite: lite, model: model, state: firstTask) .transition(Self.dockChange) .zIndex(2)"), dock)
        XCTAssertTrue(dock.contains("StellarReadyDock(lite: lite, model: model, state: ready) .transition(Self.dockChange) .zIndex(1)"), dock)
        XCTAssertEqual(dock.components(separatedBy: ".transition(").count, 4, "one transition per dock, and no other")
        XCTAssertTrue(dock.contains(".animation(OnboardingMotion.crossfade, value: step)"))
        let change = Self.squeezed(try Self.slice(steps, from: "private static var dockChange: AnyTransition {", to: "}"))
        XCTAssertTrue(change.contains(".asymmetric(insertion: .identity, removal: .opacity)"), change)
    }

    // MARK: - The dock

    func testTheButtonFollowsTheIssueAndTheFinish() {
        typealias Primary = StellarSetupButton
        XCTAssertEqual(Primary.primary(issue: nil, finished: false), .settingUp)
        XCTAssertEqual(Primary.primary(issue: nil, finished: true), .continueToNext)
        XCTAssertEqual(Primary.primary(issue: .signatureCancelled, finished: false), .continueSetup)
        for issue: Issue in [.offline, .paused, .passkeyMismatch, .tooMany, .generic, .serverText("tx_failed")] {
            XCTAssertEqual(Primary.primary(issue: issue, finished: false), .tryAgain, "\(issue)")
        }
        // No dead Try again: these offer Sign out as the primary.
        for issue: Issue in [.inviteNeeded, .notOnDevice, .updateRequired, .accessRevoked] {
            XCTAssertEqual(Primary.primary(issue: issue, finished: false), .signOut, "\(issue)")
            XCTAssertFalse(Primary.offersSignOutLink(issue: issue, stalled: false), "\(issue): Sign out once, as the primary")
            XCTAssertFalse(Primary.offersSignOutLink(issue: issue, stalled: true), "\(issue)")
        }
    }

    func testSignOutIsOfferedBelowOnAnIssueOrAStall() {
        typealias Primary = StellarSetupButton
        XCTAssertFalse(Primary.offersSignOutLink(issue: nil, stalled: false), "a setup under way offers nothing below")
        XCTAssertTrue(Primary.offersSignOutLink(issue: nil, stalled: true), "a stalled run offers Sign out")
        XCTAssertTrue(Primary.offersSignOutLink(issue: .signatureCancelled, stalled: false))
        XCTAssertTrue(Primary.offersSignOutLink(issue: .offline, stalled: false))
        XCTAssertTrue(Primary.offersSignOutLink(issue: .generic, stalled: false))
    }

    func testASignOutUnderWayKeepsWhatTheScreenShowed() {
        typealias Primary = StellarSetupButton
        let state = StellarSetupStepState()
        let failed = FakeSession(.failed(.setUp, .offline))
        state.note(.running)
        state.note(failed.state)
        let rows = StellarOnboardingModel.rows(for: failed, method: .apple)
        let issue = StellarOnboardingModel.issue(of: failed, method: .apple)
        XCTAssertEqual(rows.account, .failed)
        XCTAssertEqual(issue, .offline)
        XCTAssertEqual(Primary.primary(issue: issue, finished: false, signingOut: false), .tryAgain)

        // Sign out is confirmed; the session is let go first, and reads as a fresh, idle setup until it is signed out.
        state.freeze(rows: rows, issue: issue)
        state.signingOut = true
        let idle = FakeSession(.idle)
        state.note(idle.state)
        let liveRows = StellarOnboardingModel.rows(for: idle, method: .apple)
        let liveIssue = StellarOnboardingModel.issue(of: idle, method: .apple)
        XCTAssertEqual(liveRows.account, .pending)
        XCTAssertNil(liveIssue)
        XCTAssertEqual(state.shownRows(liveRows), rows, "the rows stay as they were")
        let shown = state.shownIssue(liveIssue)
        XCTAssertEqual(shown, .offline, "the error stays")
        XCTAssertEqual(Primary.primary(issue: shown, finished: state.finished, signingOut: state.signingOut), .signOut,
                       "the primary stays Sign out, busy for as long as the sign-out runs")
        XCTAssertFalse(Primary.offersSignOutLink(issue: shown, stalled: state.stalled, signingOut: state.signingOut),
                       "Sign out once, as the busy primary")

        // A sign-out that came back without signing out shows the session as it is.
        state.signingOut = false
        XCTAssertEqual(state.shownRows(liveRows), liveRows)
        XCTAssertNil(state.shownIssue(liveIssue))
    }

    func testAStalledRunThatSignsOutStaysStalled() {
        typealias Primary = StellarSetupButton
        let state = StellarSetupStepState()
        let running = FakeSession(.running)
        state.note(running.state)
        state.stalled = true
        let rows = StellarOnboardingModel.rows(for: running, method: .meraPasskey)
        state.freeze(rows: rows, issue: StellarOnboardingModel.issue(of: running, method: .meraPasskey))
        state.signingOut = true
        // The session goes idle as it is let go.
        state.note(.idle)
        XCTAssertTrue(state.stalled, "the stalled line stays until the screen goes")
        XCTAssertEqual(state.shownRows(StellarOnboardingModel.rows(for: FakeSession(.idle), method: .meraPasskey)), rows)
        XCTAssertNil(state.shownIssue(.generic), "no issue was on screen, and none appears meanwhile")
        XCTAssertEqual(Primary.primary(issue: nil, finished: false, signingOut: true), .signOut, "never a disabled Setting up…")
        XCTAssertFalse(Primary.offersSignOutLink(issue: nil, stalled: true, signingOut: true))
    }

    /// Setting up draws, and its dock answers, what the step's state shows (`shownRows`, `shownIssue`), never the live
    /// session beside it; and Sign out freezes what was on screen before the screen reads as signing out, and before
    /// the session is let go.
    func testSettingUpShowsWhatItsStateKeepsAndFreezesItBeforeSigningOut() throws {
        let setup = try Self.source("DyorHQ/Lite/Onboarding/Steps/StellarSetupStep.swift")
        let content = Self.squeezed(try Self.slice(setup, from: "struct StellarSetupContent: View {", to: "static func staysOnAppear("))
        XCTAssertTrue(content.contains("let rows = state.shownRows(StellarOnboardingModel.rows(for: lite, method: method))"))
        XCTAssertTrue(content.contains("let issue = state.shownIssue(StellarOnboardingModel.issue(of: lite, method: method))"))
        XCTAssertEqual(content.components(separatedBy: "StellarOnboardingModel.rows(for:").count, 2, "no live rows drawn")
        XCTAssertEqual(content.components(separatedBy: "StellarOnboardingModel.issue(of:").count, 2, "no live issue drawn")
        XCTAssertTrue(content.contains("SetupChecklist(rows: rows,"))
        XCTAssertTrue(content.contains("issueSlot(issue)"))
        XCTAssertTrue(content.contains(".onChange(of: issue, initial: true)"))

        let dock = Self.squeezed(try Self.slice(setup, from: "struct StellarSetupDock: View {", to: "private func title("))
        XCTAssertTrue(dock.contains("let issue = state.shownIssue(StellarOnboardingModel.issue(of: lite, method: method))"))
        XCTAssertEqual(dock.components(separatedBy: "StellarOnboardingModel.issue(of:").count, 2, "no live issue answered")
        XCTAssertTrue(dock.contains("StellarSetupButton.primary(issue: issue, finished: state.finished, signingOut: state.signingOut)"))
        XCTAssertTrue(dock.contains("StellarSetupButton.offersSignOutLink(issue: issue, stalled: state.stalled, signingOut: state.signingOut)"))

        let signOut = Self.squeezed(try Self.slice(setup, from: "private func signOut() {", to: "\n#endif"))
        let freeze = try XCTUnwrap(signOut.range(of: "state.freeze(rows: StellarOnboardingModel.rows(for: lite, method: method), "
                                                   + "issue: StellarOnboardingModel.issue(of: lite, method: method))"))
        let leaving = try XCTUnwrap(signOut.range(of: "state.signingOut = true"))
        let letGo = try XCTUnwrap(signOut.range(of: "await session.signOut()"))
        XCTAssertLessThan(freeze.upperBound, leaving.lowerBound, "frozen before the screen reads as signing out")
        XCTAssertLessThan(leaving.upperBound, letGo.lowerBound, "and before the session is let go")
    }

    // MARK: - Continue and Try again

    /// A passkey account's run ends when the app leaves, even while its setup is being sent, and the ledger may have
    /// the setup by the time the user is back. Continue reads the account first, and a setup that landed finishes
    /// with the session's own run, which asks for no signature: no second passkey prompt, and no setup run again.
    func testContinueReadsTheAccountFirstAndALandedSetupFinishesWithoutASignature() async {
        let session = StandInSession(.failed(.setUp, .cancelled))
        session.ledgerSetUp = true
        session.runEnds = .ready
        XCTAssertFalse(StellarOnboardingModel.rows(for: session, method: .meraPasskey).allDone, "the last read was before the send")
        await StellarSetupDock.resume(session)
        XCTAssertEqual(session.calls, ["readAccount", "run"])
        XCTAssertEqual(session.state, .ready)
        XCTAssertTrue(StellarOnboardingModel.rows(for: session, method: .meraPasskey).allDone)
    }

    /// A setup that didn't land is asked for again, once the account has been read.
    func testASetupThatDidNotLandResumesAfterTheRead() async {
        for stop: LiteSession.State in [.failed(.setUp, .cancelled), .failed(.signIn, .cancelled)] {
            let session = StandInSession(stop)
            await StellarSetupDock.resume(session)
            XCTAssertEqual(Array(session.calls.prefix(2)), ["readAccount", "retry"], "\(stop): read, then resumed where it stopped")
            XCTAssertFalse(session.calls.contains("run"), "\(stop)")
        }
    }

    /// A setup that landed, on a session with no sign-in left to reuse: its run waits for the one signature the sign-in
    /// needs, which is asked for once. The setup itself is never run again.
    func testALandedSetupWithNoSignInToReuseSignsInOnce() async {
        let session = StandInSession(.failed(.setUp, .cancelled))
        session.ledgerSetUp = true
        session.runEnds = .waiting(.setUp)
        await StellarSetupDock.resume(session)
        XCTAssertEqual(session.calls.first, "readAccount")
        XCTAssertEqual(session.calls.filter { $0 == "setUp" }.count, 1)
        XCTAssertEqual(session.calls.last, "setUp")
        XCTAssertFalse(session.calls.contains("retry"))
    }

    /// The cancel stays on screen while the account is read, so Sign out can be confirmed during the read. A session
    /// signed out by the time the read returns runs nothing more: no run, no retry, no sign-in on a session let go.
    func testASignOutDuringTheReadRunsNothingMore() async {
        for setUp in [false, true] {
            let session = StandInSession(.failed(.setUp, .cancelled))
            session.ledgerSetUp = setUp
            session.readEnds = .idle
            await StellarSetupDock.resume(session)
            XCTAssertEqual(session.calls, ["readAccount"], "landed \(setUp)")
            XCTAssertEqual(session.state, .idle, "landed \(setUp)")
        }
    }

    /// A stop that wasn't a cancel sent nothing the user left behind: Try again resumes at once, as before.
    func testOtherStopsResumeWithoutAReadFirst() async {
        for stop: LiteSession.State in [.failed(.setUp, .offline), .failed(.signIn, .server("Refused.")), .unavailable(.paused)] {
            let session = StandInSession(stop)
            session.ledgerSetUp = true
            await StellarSetupDock.resume(session)
            XCTAssertEqual(session.calls.first, "retry", "\(stop)")
        }
    }

    /// Continue and Try again both go through `resume`.
    func testContinueAndTryAgainResume() throws {
        let setup = try Self.source("DyorHQ/Lite/Onboarding/Steps/StellarSetupStep.swift")
        let perform = Self.squeezed(try Self.slice(setup, from: "private func perform(_ button: StellarSetupButton) {", to: "private func askToSignOut()"))
        XCTAssertTrue(perform.contains("case .continueSetup, .tryAgain: driveAgain()"), perform)
        let again = Self.squeezed(try Self.slice(setup, from: "private func driveAgain() {", to: "static func resume("))
        XCTAssertTrue(again.contains("Task { await Self.resume(lite) retrying = false }"), again)
        XCTAssertFalse(again.contains("StellarOnboardingModel.drive(lite)"), "never straight to the setup")
    }

    // MARK: - What Setting up says

    func testEachIssueIsSaidInItsOwnWords() {
        func key(_ issue: Issue) -> String? {
            switch StellarSetupContent.message(for: issue) {
            case .note(let resource), .error(let resource):
                XCTAssertEqual(resource.table, "StellarOnboarding", "\(issue)")
                return resource.key
            case .verbatim: return nil
            }
        }
        func isNote(_ issue: Issue) -> Bool {
            if case .note = StellarSetupContent.message(for: issue) { return true }
            return false
        }
        XCTAssertEqual(key(.signatureCancelled), "Setup needs one signature from your passkey. Nothing was sent.")
        XCTAssertTrue(isNote(.signatureCancelled), "a note, not an error")
        XCTAssertEqual(key(.offline), "No connection. Check your network, then try again.")
        XCTAssertEqual(key(.paused), "DyorHQ is paused for maintenance. Nothing was spent. Try again later.")
        XCTAssertEqual(key(.passkeyMismatch), "That passkey is for a different account. Try again with the one you signed in with.")
        XCTAssertEqual(key(.notOnDevice), "This iPhone can't sign for this account yet. Sign out, then sign in again the same way.")
        XCTAssertEqual(key(.tooMany), "Too many tries. Wait a moment, then try again.")
        XCTAssertEqual(key(.inviteNeeded), "This account needs an invite code, and this version of DyorHQ can't take one. Nothing was spent.")
        XCTAssertEqual(key(.generic), "Couldn't finish setting up. Nothing was spent. Try again picks up where it stopped.")
        for issue: Issue in [.offline, .paused, .passkeyMismatch, .notOnDevice, .tooMany, .inviteNeeded, .generic] {
            XCTAssertFalse(isNote(issue), "\(issue) is an error")
        }

        // The package's own words for an update and for access turned off; the server's as they are.
        XCTAssertEqual(StellarSetupContent.message(for: .updateRequired).spoken, LiteErrorText.describe(LiteSession.Failure.updateRequired))
        XCTAssertEqual(StellarSetupContent.message(for: .accessRevoked).spoken, LiteErrorText.describe(LiteSession.Failure.accessRevoked))
        XCTAssertNil(key(.updateRequired))
        XCTAssertNil(key(.accessRevoked))
        XCTAssertEqual(StellarSetupContent.message(for: .serverText("The network refused the transaction.")).spoken,
                       "The network refused the transaction.")
    }

    /// A row is one element whose value is its state, then its detail after a line break (a pause in any language):
    /// the fee row's detail and the new address are said with Speak Hints off too. Nothing on Setting up is a hint.
    func testASetupRowSaysItsDetailInItsValueAfterAPause() throws {
        let setup = try Self.source("DyorHQ/Lite/Onboarding/Steps/StellarSetupStep.swift")
        let row = Self.squeezed(try Self.slice(setup, from: "private struct SetupRow: View {", to: "/// Each row's status glyph frame"))
        XCTAssertTrue(row.contains(".accessibilityElement(children: .ignore) .accessibilityLabel(name) "
                                   + ".accessibilityValue(Self.value(stateName, detail: detail.map(spoken))) .accessibilityAddTraits(.updatesFrequently)"))
        let value = Self.squeezed(try Self.slice(setup, from: "private static func value(_ state: Text, detail: Text?) -> Text {",
                                                 to: "/// The status glyph"))
        XCTAssertTrue(value.contains("guard let detail else { return state } return state + Text(verbatim: \"\\n\") + detail"), value)
        XCTAssertFalse(setup.contains("accessibilityHint"), "a hint goes unsaid with Speak Hints off")
    }

    // MARK: - The fee row's wording

    /// The fee row's detail is the owner's approved wording: "DyorHQ pays it." in the row, and in the catalog and the
    /// app's bundle exactly these words in Spanish, French, Korean and Chinese. No allowance wording is left anywhere in
    /// the catalog.
    func testTheFeeRowSaysDyorHQPaysItInEveryLanguage() throws {
        let step = try Self.source("DyorHQ/Lite/Onboarding/Steps/StellarSetupStep.swift")
        let row = try Self.slice(step, from: "SetupRow(index: 2,", to: "\n")
        XCTAssertTrue(row.contains("Text(\"Checking the network fee\", tableName: \"StellarOnboarding\""), row)
        XCTAssertTrue(row.contains("detail: .text(LocalizedStringResource(\"DyorHQ pays it.\", table: \"StellarOnboarding\""), row)
        XCTAssertEqual(step.components(separatedBy: "SetupRow(index: 2,").count - 1, 1, "one fee row")

        let approved = ["es": "DyorHQ la paga.", "fr": "DyorHQ les paie.", "ko": "DyorHQ가 부담해요.", "zh-Hans": "由 DyorHQ 支付。"]
        let data = try XCTUnwrap(try Self.source("Internal/Resources/StellarOnboarding.xcstrings").data(using: .utf8))
        let catalog = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
        let entry = try XCTUnwrap(strings["DyorHQ pays it."] as? [String: Any], "the key is in the catalog")
        let localizations = try XCTUnwrap(entry["localizations"] as? [String: Any])
        XCTAssertEqual(Set(localizations.keys), Set(approved.keys), "English is the key itself; no other language")
        for (language, value) in approved {
            let unit = try XCTUnwrap((localizations[language] as? [String: Any])?["stringUnit"] as? [String: Any], language)
            XCTAssertEqual(unit["value"] as? String, value, language)
            XCTAssertEqual(unit["state"] as? String, "translated", language)
            let lproj = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"), "\(language).lproj in the app")
            let bundle = try XCTUnwrap(Bundle(path: lproj))
            XCTAssertEqual(bundle.localizedString(forKey: "DyorHQ pays it.", value: "missing", table: "StellarOnboarding"), value,
                           "\(language), as the app shows it")
        }
        for key in strings.keys {
            XCTAssertFalse(key.lowercased().contains("allowance"), key)
            for value in Self.values(of: strings[key]) {
                XCTAssertFalse(value.lowercased().contains("allowance"), "\(key): \(value)")
            }
        }
    }

    /// Every string value under a catalog entry.
    private static func values(of entry: Any?) -> [String] {
        switch entry {
        case let text as String: [text]
        case let object as [String: Any]: object.values.flatMap { values(of: $0) }
        case let list as [Any]: list.flatMap { values(of: $0) }
        default: []
        }
    }

    // MARK: - Support

    /// A source file of this checkout, by its path under ios.
    private static func source(_ path: String) throws -> String {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarOnboardingSetupTests.swift → Tests → Internal → ios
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
