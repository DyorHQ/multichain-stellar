// The onboarding container's stage machine (the approved "Trailhead" spec): the stage each input asks for, how each
// target is reached (at once, or by the hand-off after a sign-in), that onboarding never goes back to its launch stage
// once it has left, that a change records the stage it left, and that the steps without a session draw Landing. And the
// app root around it: the screen on stays while the app signs out, and Import's buffers go whenever onboarding leaves
// or the app goes to the background.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import XCTest

@MainActor
final class StellarOnboardingContainerTests: XCTestCase {
    typealias Machine = OnboardingStageMachine
    typealias Stage = OnboardingStageMachine.Stage

    private let stages: [Stage] = [.launch, .landing, .steps]

    // MARK: - Targets

    func testTheTargetFollowsLaunchingThenTheSession() {
        XCTAssertEqual(Machine.target(launching: true, hasSession: false), .launch)
        XCTAssertEqual(Machine.target(launching: true, hasSession: true), .launch, "while the session is read, launch whatever it holds")
        XCTAssertEqual(Machine.target(launching: false, hasSession: false), .landing)
        XCTAssertEqual(Machine.target(launching: false, hasSession: true), .steps)
    }

    // MARK: - Moves

    func testEveryMove() {
        XCTAssertEqual(Machine.move(from: .launch, to: .landing), .now(.landing), "signed out at launch: Landing at once")
        XCTAssertEqual(Machine.move(from: .launch, to: .steps), .now(.steps), "restored mid-setup: the steps at once, no hand-off wait")
        XCTAssertEqual(Machine.move(from: .landing, to: .steps), .handOff, "a sign-in waits for the system's UI to go")
        XCTAssertEqual(Machine.move(from: .steps, to: .landing), .now(.landing), "a sign-out goes back at once")
        for stage in stages {
            XCTAssertEqual(Machine.move(from: stage, to: stage), .stay, "\(stage)")
        }
    }

    func testNeverBackToLaunchOnceLeft() {
        XCTAssertEqual(Machine.move(from: .landing, to: .launch), .stay, "Privy's not-ready sets loading while signed out")
        XCTAssertEqual(Machine.move(from: .steps, to: .launch), .stay)
        XCTAssertEqual(Machine.move(from: .launch, to: .launch), .stay)
    }

    /// The container's own loop: follow each target as `follow(_:)` does (a hand-off counted as done), and see what
    /// shows. Landing, then a not-ready blip, then a sign-in that passed through loading: still the hand-off.
    func testASignInThatPassesThroughLoadingStillHandsOff() {
        var machine = Machine(Machine.target(launching: true, hasSession: false))
        XCTAssertEqual(machine.stage, .launch)
        XCTAssertNil(machine.from)

        follow(&machine, launching: false, hasSession: false)
        XCTAssertEqual(machine.stage, .landing)
        XCTAssertTrue(machine.playsLandingEntrance, "from launch, Landing builds around the wordmark")

        // Privy's not-ready: loading again, nobody signed in. Landing stays, and keeps what it recorded.
        let blip = Machine.target(launching: true, hasSession: false)
        XCTAssertEqual(Machine.move(from: machine.stage, to: blip), .stay)
        XCTAssertEqual(machine.shown(hasSession: false), .landing)
        XCTAssertTrue(machine.playsLandingEntrance, "the blip changes nothing, so Landing doesn't replay or lose its entrance")

        // Signed in from that loading state: the target is the steps, reached by the hand-off.
        XCTAssertEqual(Machine.move(from: machine.stage, to: Machine.target(launching: false, hasSession: true)), .handOff)
        machine.go(.steps)
        XCTAssertEqual(machine.stage, .steps)
        XCTAssertEqual(machine.from, .landing)
    }

    // MARK: - Changes record where they came from

    func testGoRecordsTheStageLeft() {
        var machine = Machine(.launch)
        machine.go(.landing)
        XCTAssertEqual(machine.stage, .landing)
        XCTAssertEqual(machine.from, .launch)
        XCTAssertTrue(machine.playsLandingEntrance)

        machine.go(.steps)
        XCTAssertEqual(machine.from, .landing)
        XCTAssertFalse(machine.playsLandingEntrance)

        machine.go(.landing)
        XCTAssertEqual(machine.from, .steps)
        XCTAssertFalse(machine.playsLandingEntrance, "back from a sign-out: no entrance replay, the doors usable at once")
    }

    func testGoingWhereItAlreadyIsChangesNothing() {
        var machine = Machine(.launch)
        machine.go(.landing)
        let before = machine
        machine.go(.landing)
        XCTAssertEqual(machine, before, "from stays launch, so the entrance isn't lost to a repeated commit")
        XCTAssertTrue(machine.playsLandingEntrance)
    }

    func testAContainerMadeOnLandingPlaysNoEntrance() {
        // After the Blocked screen's Sign out, or a sign-out from the tabs, onboarding is made afresh on Landing.
        let machine = Machine(Machine.target(launching: false, hasSession: false))
        XCTAssertEqual(machine.stage, .landing)
        XCTAssertNil(machine.from)
        XCTAssertFalse(machine.playsLandingEntrance)
    }

    func testLaunchToStepsDirectlyRecordsLaunch() {
        var machine = Machine(.launch)
        follow(&machine, launching: false, hasSession: true)
        XCTAssertEqual(machine.stage, .steps)
        XCTAssertEqual(machine.from, .launch)
        XCTAssertFalse(machine.playsLandingEntrance)
    }

    // MARK: - What shows

    func testTheStepsWithoutASessionShowLanding() {
        XCTAssertEqual(Machine(.steps).shown(hasSession: false), .landing, "signed out: Landing at once, before the machine commits")
        XCTAssertEqual(Machine(.steps).shown(hasSession: true), .steps)
        XCTAssertEqual(Machine(.landing).shown(hasSession: false), .landing)
        XCTAssertEqual(Machine(.landing).shown(hasSession: true), .landing, "signed in, still handing off: Landing until the commit")
        XCTAssertEqual(Machine(.launch).shown(hasSession: false), .launch)
        XCTAssertEqual(Machine(.launch).shown(hasSession: true), .launch, "restored: launch until the commit")
    }

    func testASignOutFromTheStepsCommitsLandingWithoutChangingWhatShows() {
        var machine = Machine(.landing)
        machine.go(.steps)
        XCTAssertEqual(machine.shown(hasSession: false), .landing)
        follow(&machine, launching: false, hasSession: false)
        XCTAssertEqual(machine.stage, .landing)
        XCTAssertEqual(machine.shown(hasSession: false), .landing, "the commit doesn't change what is drawn: Landing doesn't enter twice")
    }

    // MARK: - The sign-in method's trigger

    func testIsSignedIn() throws {
        let account = Session.Account(address: try XCTUnwrap(Address(data: Data(repeating: 5, count: 20))), method: .apple, label: nil)
        XCTAssertFalse(StellarOnboardingView.isSignedIn(.loading))
        XCTAssertFalse(StellarOnboardingView.isSignedIn(.signedOut))
        XCTAssertTrue(StellarOnboardingView.isSignedIn(.signedIn(account)))
    }

    // MARK: - The root during the app's sign-out

    /// The app's sign-out lets the Stellar session go, then erases the account's setup, while the account is still
    /// signed in. A render in that window keeps the screen on: the tabs stay the tabs, and onboarding (its own Sign out)
    /// stays onboarding, so no setup starts on the signed-out session.
    func testTheRootKeepsItsScreenWhileTheAppSignsOut() async {
        let stellar = StrKey.accountID([UInt8](repeating: 0x3c, count: 32))
        let id = StellarOnlyStore.internalID(for: stellar)
        let key = LiteSession.activatedKey(stellar)
        UserDefaults.standard.set(true, forKey: key)
        defer {
            UserDefaults.standard.removeObject(forKey: key)
            StellarLiveSession.hold(nil, owner: nil)
        }
        let account = Session.Account(address: id, method: .imported, label: nil, stellar: stellar)
        let onboarding = StellarOnboardingModel()
        let lite = HeldSession()
        StellarLiveSession.hold(lite, owner: id) {}

        // Signed in, set up and entered: the tabs, whatever was on.
        XCTAssertTrue(StellarAppRoot.showsShell(for: account, session: lite, onboarding: onboarding, shellShown: false))
        XCTAssertTrue(StellarAppRoot.showsShell(for: account, session: lite, onboarding: onboarding, shellShown: true))

        // While the session is kept, an account not set up on this iPhone gets onboarding, whatever was on.
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertFalse(StellarAppRoot.showsShell(for: account, session: lite, onboarding: onboarding, shellShown: true))
        UserDefaults.standard.set(true, forKey: key)

        // The sign-out, in Session.signOut's order: the Stellar session let go, then the account's setup erased.
        await StellarLiveSession.signOut(owner: id)
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertFalse(StellarSessions.isSetUp(account))
        XCTAssertTrue(onboarding.shows(for: account))
        XCTAssertTrue(StellarAppRoot.showsShell(for: account, session: lite, onboarding: onboarding, shellShown: true),
                      "a sign-out from the tabs: the tabs stay until the account is signed out")
        XCTAssertFalse(StellarAppRoot.showsShell(for: account, session: lite, onboarding: onboarding, shellShown: false),
                       "onboarding's own Sign out: onboarding stays")
    }

    /// The root decides between the tabs and onboarding through `showsShell` alone.
    func testTheRootRoutesASignedInAccountThroughShowsShell() throws {
        let root = try rootSource()
        XCTAssertTrue(root.contains("Self.showsShell(for: account, session: lite, onboarding: onboarding, shellShown: shownKind == .shell)"))
        XCTAssertFalse(root.contains("onboarding.shows(for: account) ? "), "no second route around the sign-out's guard")
    }

    // MARK: - What Import was given

    /// Import's phrase and key go once onboarding leaves the screen for any screen, not only the tabs: a sign-in that
    /// ends on the Blocked screen (no API in this build, a key the Keychain didn't take) wipes them too. Only the tabs
    /// clear the Signed in card.
    func testTheRootWipesImportWheneverOnboardingLeaves() throws {
        let root = try rootSource()
        let start = try XCTUnwrap(root.range(of: ".onChange(of: resolved.screen.kind, initial: true)"))
        let end = try XCTUnwrap(root.range(of: ".onChange(of: session.address)", range: start.upperBound..<root.endIndex))
        let block = String(root[start.upperBound..<end.lowerBound])
        XCTAssertTrue(block.contains("guard kind != .onboarding else { return }"), "every screen but onboarding wipes")
        XCTAssertFalse(block.contains("guard kind == .shell"), "not the tabs alone")
        XCTAssertTrue(block.contains("if kind == .shell { onboarding.enteredShell() }"), "only the tabs clear the Signed in card")
        let guardLine = try XCTUnwrap(block.range(of: "guard kind != .onboarding"))
        let wipe = try XCTUnwrap(block.range(of: "onboarding.wipeImportBuffers(becauseBackground: false)"))
        XCTAssertLessThan(guardLine.upperBound, wipe.lowerBound)

        // The wipe the root runs leaves both buffers empty.
        let model = StellarOnboardingModel()
        model.phraseBuffer = "typed words"
        model.secretKeyBuffer = "typed key"
        model.wipeImportBuffers(becauseBackground: false)
        XCTAssertEqual(model.phraseBuffer, "")
        XCTAssertEqual(model.secretKeyBuffer, "")
    }

    /// Import's phrase and key never outlive the app leaving the foreground: the root wipes them as the scene goes to
    /// the background, whatever screen is on, and Import then says they were cleared. Coming back wipes nothing.
    func testTheRootWipesImportWhenTheAppGoesToTheBackground() throws {
        let root = try rootSource()
        let handler = try XCTUnwrap(root.range(of: ".onChange(of: scenePhase)"))
        let background = try XCTUnwrap(root.range(of: "case .background:", range: handler.upperBound..<root.endIndex))
        let active = try XCTUnwrap(root.range(of: "case .active:", range: background.upperBound..<root.endIndex))
        let leaving = code(String(root[background.upperBound..<active.lowerBound]))
        XCTAssertTrue(leaving.contains("onboarding.wipeImportBuffers(becauseBackground: true)"),
                      "going to the background wipes what Import was given")
        let defaultCase = try XCTUnwrap(root.range(of: "default:", range: active.upperBound..<root.endIndex))
        let returning = code(String(root[active.upperBound..<defaultCase.lowerBound]))
        XCTAssertFalse(returning.contains("wipeImportBuffers"), "coming back wipes nothing")

        // The wipe the root runs on the way out leaves both buffers empty and shows Import's cleared note.
        let model = StellarOnboardingModel()
        model.phraseBuffer = "typed words"
        model.secretKeyBuffer = "typed key"
        model.wipeImportBuffers(becauseBackground: true)
        XCTAssertEqual(model.phraseBuffer, "")
        XCTAssertEqual(model.secretKeyBuffer, "")
        XCTAssertTrue(model.importCleared)
    }

    // MARK: - Helpers

    /// `source` without its line comments, so a call that was commented out doesn't count as made.
    private func code(_ source: String) -> String {
        source.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? String(line) }
            .joined(separator: "\n")
    }

    /// A stand-in for the account's Stellar session, as `StellarLiveSession` keeps it.
    private final class HeldSession {}

    /// The app root's source, read from this checkout.
    private func rootSource() throws -> String {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarOnboardingContainerTests.swift → Tests → Internal → ios
        return try String(contentsOf: ios.appendingPathComponent("DyorHQ/Lite/Shell/StellarAppRoot.swift"), encoding: .utf8)
    }

    /// What the container's `follow(_:)` does for one target, with the hand-off's wait taken as done.
    private func follow(_ machine: inout Machine, launching: Bool, hasSession: Bool) {
        switch Machine.move(from: machine.stage, to: Machine.target(launching: launching, hasSession: hasSession)) {
        case .stay: break
        case .now(let stage): machine.go(stage)
        case .handOff: machine.go(.steps)
        }
    }
}
