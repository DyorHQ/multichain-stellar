// The signed-in account's steps (the approved "Trailhead" spec): Setting up, Your first task and You're all set, in the
// step scaffold under the progress track, with the Signed in card over the dock for its first seconds. It drives the
// setup from the sign-in's tap (no second tap), times the stall and the card, and once every row is done it moves on by
// itself after a short hold, unless VoiceOver or Switch Control is on or a finger is down, when Continue waits instead.
// The content moves between steps; the track and the dock stay where they are. Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import SwiftUI
import UIKit

/// Whether a finished setup moves on by itself after its hold: never under VoiceOver or Switch Control, whose users move
/// on with Continue, nor while a finger is on the screen.
enum StellarSetupAdvance {
    static func automatic(voiceOver: Bool, switchControl: Bool, touching: Bool) -> Bool {
        !voiceOver && !switchControl && !touching
    }
}

/// The steps, for `screen` (`StellarOnboardingModel.screen(for:)`).
struct StellarOnboardingSteps: View {
    @Bindable var model: StellarOnboardingModel
    let lite: LiteSession
    let screen: StellarOnboardingModel.Phase
    @Environment(Session.self) private var session
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverOn
    @State private var setup = StellarSetupStepState()
    @State private var firstTask = StellarFirstTaskState()
    @State private var ready = StellarReadyState()
    /// A finger is on the screen: the hold doesn't move on, and the card doesn't go.
    @State private var touching = false
    /// The Signed in card is up.
    @State private var cardShown = false
    /// The card has stayed its time: it goes as soon as nothing keeps it (a finger, VoiceOver).
    @State private var cardServed = false
    /// The host has appeared: the dock fades in after the content.
    @State private var appeared = false

    init(model: StellarOnboardingModel, lite: LiteSession, screen: StellarOnboardingModel.Phase) {
        self.model = model
        self.lite = lite
        self.screen = screen
    }

    var body: some View {
        OnboardingStepScaffold(track: model.trackModel(for: step, testnet: StellarChain.isTestnet), trackEntrance: true) {
            content
        } accessory: {
            card
        } dock: {
            dock
        }
        .onboardingTouches($touching)
        .onAppear { appeared = true }
        // The setup runs from the sign-in's tap: the account it is for is held from now, and the run starts at once.
        .task {
            if let owner = session.address { model.began(for: owner) }
            // A passkey sheet that Landing's read opened and the user closed: Setting up shows its cancel note, and only
            // Continue setup asks again (`resume`). The account is read, so the rows say what is on the ledger.
            if case .failed(_, .cancelled) = lite.state {
                await lite.readAccount()
                checkFinished()
                return
            }
            await StellarOnboardingModel.drive(lite)
            checkFinished()
        }
        .onChange(of: lite.state, initial: true) { old, new in
            setup.note(new)
            checkFinished()
            // A run that was still reading when the steps came on (Landing's wait ran out) and now waits for its setup:
            // the setup goes on, as `drive` does for a run that waits. (On the first render the task above drives.)
            if old != new, case .waiting(.setUp) = new { Task { await StellarOnboardingModel.drive(lite) } }
        }
        // A row can complete after the session is ready (the account read again), so the finish is checked here too.
        .onChange(of: StellarOnboardingModel.rows(for: lite, method: method)) { old, new in
            rowsChanged(from: old, to: new)
        }
        .task(id: stallKey) {
            await setup.watchStall(epoch: setup.runEpoch, isRunning: { Self.stillWorking(step: liveStep, session: lite, method: method) },
                                   wait: OnboardingTiming.pause)
        }
        .task(id: setup.finished) {
            await holdThenAdvance()
        }
        // Once per sign-in: a step change hides the card, but doesn't stop a card still waiting to come up, so a setup
        // that finished before its delay still says how the account signed in, on the next step.
        .task(id: model.connected) {
            await runCard()
        }
        .onChange(of: model.connected) { _, new in
            if new == nil { cardShown = false }
        }
        .onChange(of: step) { _, _ in hideCard() }
        .onChange(of: touching) { _, _ in releaseCardIfFree() }
        .onChange(of: voiceOverOn) { _, _ in releaseCardIfFree() }
        // Each step's arrival (and the first): VoiceOver starts again from the top, Progress, once the move has settled.
        .task(id: step) {
            guard await OnboardingTiming.pause(OnboardingTiming.screenSettled) else { return }
            OnboardingAnnounce.screenChanged()
        }
    }

    // MARK: Parts

    /// The step on screen. Landing never shows here: before the setup, the steps are Setting up.
    private var step: StellarOnboardingModel.Phase {
        screen == .landing ? .settingUp : screen
    }

    /// How the account signs in, from the session (which outlives a relaunch).
    private var method: Session.Method? {
        session.account?.method
    }

    /// The step's content. A new step's items enter by themselves, 24 pt from trailing, 40 ms apart; the step that
    /// goes leaves 24 pt toward leading with a fade. A crossfade with Reduce Motion.
    private var content: some View {
        ZStack(alignment: .topLeading) {
            switch step {
            case .landing, .settingUp:
                StellarSetupContent(lite: lite, model: model, state: setup)
                    .id(StellarOnboardingModel.Phase.settingUp)
                    .transition(.onboardingStep(forward: true, reduceMotion: reduceMotion))
            case .firstTask:
                StellarFirstTaskContent(lite: lite, model: model, state: firstTask)
                    .id(StellarOnboardingModel.Phase.firstTask)
                    .transition(.onboardingStep(forward: true, reduceMotion: reduceMotion))
            case .ready:
                StellarReadyContent(lite: lite, model: model, state: ready)
                    .id(StellarOnboardingModel.Phase.ready)
                    .transition(.onboardingStep(forward: true, reduceMotion: reduceMotion))
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .animation(OnboardingMotion.settle(reduceMotion), value: step)
    }

    /// The step's dock. It never slides: one step's dock crossfades into the next, primaries aligned, and on the host's
    /// first appearance it fades in last. The arriving dock is there at once, under the leaving one, which fades out
    /// over it (steps only move forward here, so each step's dock sits above the next one's): the primary's fill stays
    /// whole and only its label crossfades, where two docks fading at once would dim it midway.
    private var dock: some View {
        ZStack(alignment: .bottom) {
            switch step {
            case .landing, .settingUp:
                StellarSetupDock(lite: lite, model: model, state: setup) { advance() }
                    .transition(Self.dockChange)
                    .zIndex(3)
            case .firstTask:
                StellarFirstTaskDock(lite: lite, model: model, state: firstTask)
                    .transition(Self.dockChange)
                    .zIndex(2)
            case .ready:
                StellarReadyDock(lite: lite, model: model, state: ready)
                    .transition(Self.dockChange)
                    .zIndex(1)
            }
        }
        .animation(OnboardingMotion.crossfade, value: step)
        .onboardingEntrance(appeared, delay: OnboardingTiming.dockDelay)
    }

    /// The Signed in card, 12 pt above the primary, rising 24 pt into place (a fade with Reduce Motion). The scroll
    /// content's bottom inset follows it, so it never covers a row.
    @ViewBuilder
    private var card: some View {
        if cardShown, let kind = cardKind {
            StellarSignedInCard(kind: kind) { hideCard() }
                .padding(.bottom, OnboardingLayout.cardToPrimary)
                .transition(.onboardingRise(Self.cardRise, reduceMotion: reduceMotion))
        }
    }

    /// The card for how the account just signed in; nil when it names nothing (a watched address, a relaunch).
    private var cardKind: StellarSignedInCard.Kind? {
        StellarSignedInCard.Kind(method: model.connected, importKind: model.importKind(for: session.address))
    }

    // MARK: Finishing

    /// The step on screen now, from the model: a task's copy of this view keeps the step it started with. Nil once
    /// nobody is signed in.
    private var liveStep: StellarOnboardingModel.Phase? {
        guard let owner = session.address else { return nil }
        let live = model.screen(for: owner)
        return live == .landing ? .settingUp : live
    }

    /// Whether Setting up is still waiting on `session`'s setup, with `step` on screen now (`liveStep`): a run under
    /// way, or the session ready while the account's read hasn't brought every row in yet (else the disabled "Setting
    /// up…" would be all there is). Twenty seconds of it is a stall. Never on a later step, which says nothing about the
    /// setup, nor once nobody is signed in.
    static func stillWorking(step: StellarOnboardingModel.Phase?, session: StellarSetupDriving, method: Session.Method?) -> Bool {
        guard step == .settingUp else { return false }
        return switch session.state {
        case .running: true
        case .ready: readingAccount(session, method: method)
        default: false
        }
    }

    /// `session` is ready but the account's read hasn't brought every row in yet.
    static func readingAccount(_ session: StellarSetupDriving, method: Session.Method?) -> Bool {
        session.state == .ready && !StellarOnboardingModel.rows(for: session, method: method).allDone
    }

    /// What the stall timer times: one run (its epoch), or the wait after it for the account's read. Each starts the
    /// twenty seconds afresh, so the line never shows at the start of either, and a read that is still missing after a
    /// run whose own stall has passed (and was cleared as the run ended) still offers Sign out in time.
    private struct StallKey: Equatable {
        let epoch: Int
        let readingAccount: Bool
    }

    private var stallKey: StallKey {
        StallKey(epoch: setup.runEpoch, readingAccount: Self.readingAccount(lite, method: method))
    }

    /// Once the session is ready and every row is done, on Setting up: one success haptic and one announcement, the
    /// first time only. The hold and the advance follow (`holdThenAdvance`). True when it finished now. Not while the
    /// account is signing out: it is leaving, and the screen with it.
    @discardableResult
    private func checkFinished() -> Bool {
        guard liveStep == .settingUp, !setup.signingOut, lite.state == .ready,
              StellarOnboardingModel.rows(for: lite, method: method).allDone, setup.markFinished() else { return false }
        Haptics.success()
        OnboardingAnnounce.polite(liteTr(Self.accountReady))
        return true
    }

    /// A row completed: a selection tick, unless that completion finished the setup (its success haptic stands for
    /// it). Only rows on Setting up count.
    private func rowsChanged(from old: StellarOnboardingModel.Rows, to new: StellarOnboardingModel.Rows) {
        guard !checkFinished(), step == .settingUp else { return }
        let completed = [(old.account, new.account), (old.usdc, new.usdc), (old.fees, new.fees)]
            .contains { $0.0 != .done && $0.1 == .done }
        if completed { Haptics.selection() }
    }

    /// The finished setup's last check shows for the hold (shorter with Reduce Motion), then the screen moves on by
    /// itself unless VoiceOver, Switch Control, a finger, the Sign out confirmation or a sign-out under way keeps it;
    /// Continue is enabled meanwhile. A cancelled hold (the screen went) moves nothing.
    private func holdThenAdvance() async {
        guard setup.finished else { return }
        let hold = reduceMotion ? OnboardingTiming.advanceHoldReduced : OnboardingTiming.advanceHold
        guard await OnboardingTiming.pause(hold) else { return }
        guard liveStep == .settingUp,
              setup.movesOnByItself(voiceOver: UIAccessibility.isVoiceOverRunning,
                                    switchControl: UIAccessibility.isSwitchControlRunning,
                                    touching: touching) else { return }
        advance()
    }

    /// Setting up is done: the first task when it is offered (`offersFirstTask`), else Ready. The model takes it once,
    /// from Setting up only, so Continue after the hold changes nothing.
    private func advance() {
        // The account is held first (idempotent), so a setup that finished as the screen came on still moves on.
        if let owner = session.address { model.began(for: owner) }
        model.setUpFinished(canClaim: Self.offersFirstTask(lite), returning: Self.wasOnTheLedger(lite))
    }

    /// Whether the account was on the ledger before this setup (its first read found it set up, or without USDC):
    /// once set up it goes straight to its app, with no first task and no Ready.
    static func wasOnTheLedger(_ session: StellarSetupDriving) -> Bool {
        session.ledgerStart == .setUp || session.ledgerStart == .existsWithoutUSDC
    }

    /// Whether a finished setup offers the first task: `session` can still claim test XLM and its amount is known (the
    /// task's button names it).
    static func offersFirstTask(_ session: StellarSetupDriving) -> Bool {
        session.canClaimTestXLM && session.testXLMAmount != nil
    }

    // MARK: The Signed in card

    /// The card, once the setup has settled: up with a polite announcement, then gone after its time unless a finger
    /// or VoiceOver keeps it (it then goes on Dismiss, a swipe, or when the step changes). Nothing waits in a loop:
    /// a finger lifting or VoiceOver turning off lets it go (`releaseCardIfFree`).
    private func runCard() async {
        guard cardKind != nil, await OnboardingTiming.pause(OnboardingTiming.cardDelay), let kind = cardKind else { return }
        cardServed = false
        withAnimation(OnboardingMotion.settle(reduceMotion)) { cardShown = true }
        kind.announce()
        guard await OnboardingTiming.pause(OnboardingTiming.cardHold) else { return }
        cardServed = true
        releaseCardIfFree()
    }

    /// The card has stayed its time and nothing keeps it: it goes.
    private func releaseCardIfFree() {
        guard cardShown, cardServed, !touching, !UIAccessibility.isVoiceOverRunning else { return }
        hideCard()
    }

    private func hideCard() {
        guard cardShown else { return }
        withAnimation(OnboardingMotion.settle(reduceMotion)) { cardShown = false }
    }

    // MARK: Constants

    /// How far the card rises into place.
    private static let cardRise = OnboardingLayout.stepShift

    /// A dock's change of step: the new one is simply there, the old one fades out over it.
    private static var dockChange: AnyTransition {
        .asymmetric(insertion: .identity, removal: .opacity)
    }

    /// Said once the setup has finished.
    private static var accountReady: LocalizedStringResource {
        LocalizedStringResource("Your account is ready.", table: "StellarOnboarding", comment: "Onboarding, Setting up, VoiceOver only: announced once every step of the account's setup has finished")
    }
}
#endif
