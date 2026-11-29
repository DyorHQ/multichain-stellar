// Onboarding's container (the approved "Trailhead" spec): the launch wordmark, Landing and the signed-in account's
// steps in one view that keeps its identity from the first frame to Enter, on the canvas, tinted ink, under the
// traveller's flight overlay. Its stage machine says when each stage comes on: at once from launch and back to Landing,
// and only once the system's sign-in UI has gone when a sign-in hands Landing over to the steps. Internal builds only
// (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import SwiftUI

/// Which of onboarding's stages is on screen and which one it came from. A pure value, so it is unit-tested: the
/// container asks it how to reach each new target (`move`) and records every change through `go(_:)`, which sets the
/// stage and the one it left in the same mutation.
struct OnboardingStageMachine: Equatable {
    enum Stage: Equatable {
        /// The wordmark, while the session is read at launch.
        case launch
        /// Landing: nobody is signed in.
        case landing
        /// The signed-in account's steps: setup, the first task and Ready.
        case steps
    }

    /// How the container reaches a new target.
    enum Move: Equatable {
        /// Nothing changes.
        case stay
        /// The stage changes at once.
        case now(Stage)
        /// Landing hands over to the steps once the system's sign-in UI has gone and a moment more
        /// (`OnboardingTiming.afterSystemUI`).
        case handOff
    }

    /// The stage on screen (with a session; see `shown(hasSession:)`).
    private(set) var stage: Stage
    /// The stage before it; nil until the first change.
    private(set) var from: Stage?

    init(_ stage: Stage) {
        self.stage = stage
    }

    /// The stage the container's inputs ask for: launch while the session is read, then the steps for a signed-in
    /// account and Landing for nobody.
    static func target(launching: Bool, hasSession: Bool) -> Stage {
        launching ? .launch : (hasSession ? .steps : .landing)
    }

    /// How to go from `stage` to `target`. Never back to launch once it has been left: Privy's not-ready state sets the
    /// session loading again while nobody is signed in (Session.swift, `apply(_:)`), and Landing stays.
    static func move(from stage: Stage, to target: Stage) -> Move {
        guard target != stage, target != .launch else { return .stay }
        switch stage {
        case .launch: return .now(target)
        // The target is the steps: someone signed in.
        case .landing: return .handOff
        // The target is Landing: the account signed out.
        case .steps: return .now(.landing)
        }
    }

    /// Moves to `next`, recording the stage it leaves. Nothing changes when it is already there.
    mutating func go(_ next: Stage) {
        guard next != stage else { return }
        from = stage
        stage = next
    }

    /// The stage to draw. The steps without a session (the account just signed out) draw Landing at once, before the
    /// machine has recorded the change, so nothing of the account is drawn after it has gone.
    func shown(hasSession: Bool) -> Stage {
        stage == .steps && !hasSession ? .landing : stage
    }

    /// Whether Landing plays its entrance: only when it comes on from the launch screen, around the wordmark already in
    /// place. Back from the steps (a sign-out) it slides in whole and is usable at once.
    var playsLandingEntrance: Bool {
        stage == .landing && from == .launch
    }
}

/// Onboarding, from launch to Enter: the wordmark while the session is read at launch (`launching`), Landing while
/// nobody is signed in (`lite` nil), then the signed-in account's steps. It stays one view through all three, so a
/// sign-in's hand-off, the traveller's flight and a sign-out's slide back to Landing are each one movement.
struct StellarOnboardingView: View {
    @Bindable var model: StellarOnboardingModel
    let lite: LiteSession?
    var launching = false
    @Environment(Session.self) private var session
    @Environment(\.accessibilityReduceMotion) private var rm
    @State private var machine: OnboardingStageMachine
    @State private var flight = OnboardingFlight()
    /// The launch screen's spinner, shown only once loading has taken longer than `OnboardingTiming.launchSpinner`.
    @State private var spinner = false
    /// The launch wordmark, faded in on the first frame.
    @State private var wordmarkShown = false
    /// Whether the launch wordmark's fade-in has finished on screen (its animation's completion, not the clock: the
    /// first frames of a cold launch can lag the clock by a tenth of a second or more).
    @State private var wordmarkSettled = false

    private typealias Stage = OnboardingStageMachine.Stage

    init(model: StellarOnboardingModel, lite: LiteSession?, launching: Bool = false) {
        self.model = model
        self.lite = lite
        self.launching = launching
        _machine = State(initialValue: OnboardingStageMachine(OnboardingStageMachine.target(launching: launching, hasSession: lite != nil)))
    }

    var body: some View {
        let shown = machine.shown(hasSession: lite != nil)
        ZStack {
            OnboardingColor.canvas.ignoresSafeArea()
            switch shown {
            case .launch:
                launch
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
                    .zIndex(Self.layer(.launch))
            case .landing:
                StellarLandingView(model: model, playsEntrance: machine.playsLandingEntrance)
                    .transition(landingTransition)
                    .zIndex(Self.layer(.landing))
            case .steps:
                if let lite {
                    StellarOnboardingSteps(model: model, lite: lite, screen: model.screen(for: session.address))
                        .transition(stepsTransition)
                        .zIndex(Self.layer(.steps))
                }
            }
        }
        .overlay { OnboardingFlightOverlay(flight: flight) }
        .environment(flight)
        .tint(OnboardingColor.textPrimary)
        .animation(OnboardingMotion.settle(rm), value: shown)
        // A new target cancels the last one's task: a hand-off still waiting for the system's UI never acts on a
        // target that has since changed.
        .task(id: target) { await follow(target) }
        // The sign-in method, for the Signed in card: on any change from not signed in to signed in once the launch
        // stage has gone (the doors, the existing passkey, Import, the email form, the older-account check). A
        // restore at launch isn't a sign-in, nor is Privy's refresh of a signed-in account.
        .onChange(of: session.state) { old, new in
            guard machine.stage != .launch, !Self.isSignedIn(old), case .signedIn(let account) = new else { return }
            model.signedIn(account.method, owner: account.address)
        }
    }

    /// Whether `state` is a signed-in account.
    static func isSignedIn(_ state: Session.State) -> Bool {
        if case .signedIn = state { return true }
        return false
    }

    /// The stage the inputs ask for.
    private var target: Stage {
        OnboardingStageMachine.target(launching: launching, hasSession: lite != nil)
    }

    // MARK: - The stages

    /// The first frame: the wordmark in the very frame Landing keeps it (so the hand-off never moves it), on the canvas
    /// that equals the system launch screen, and a spinner only once loading is really slow. Nothing in it takes a
    /// touch. It leaves with a fade; Landing's wordmark is already in place under it.
    private var launch: some View {
        VStack(spacing: 0) {
            OnboardingWordmark()
                .padding(.top, OnboardingLayout.wordmarkTop)
                .opacity(wordmarkShown ? 1 : 0)
            if spinner {
                ProgressView()
                    .tint(OnboardingColor.textSecondary)
                    .padding(.top, Space.group)
                    .transition(.opacity)
                    .accessibilityLabel(Text("Loading DyorHQ", tableName: "StellarOnboarding", comment: "VoiceOver: the spinner on the first screen, shown only after more than a second of loading. DyorHQ is never translated"))
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
        .onAppear {
            withAnimation(Self.fade, completionCriteria: .logicallyComplete) {
                wordmarkShown = true
            } completion: {
                wordmarkSettled = true
            }
        }
        .task {
            guard await OnboardingTiming.pause(OnboardingTiming.launchSpinner) else { return }
            withAnimation(Self.fade) { spinner = true }
        }
    }

    /// Where `stage` is drawn in the stack: above the canvas, and launch over Landing over the steps. A view leaving a
    /// ZStack without a set order drops to the back, behind the canvas, and its exit is never seen. In this order the
    /// stage leaving is drawn over the one arriving, whose items enter under it: the launch wordmark fades out over
    /// Landing's identical one (and over the steps), and Landing slides out over the steps as they come on. Back from
    /// the steps on a sign-out, Landing fades in over them as they slide away.
    private static func layer(_ stage: Stage) -> Double {
        switch stage {
        case .launch: 3
        case .landing: 2
        case .steps: 1
        }
    }

    /// The launch screen's fades, the wordmark's and the spinner's, in seconds: the same with or without Reduce Motion.
    private static let fadeSeconds = 0.2
    private static let fade = Animation.easeOut(duration: fadeSeconds)

    /// How many times `launchWordmarkSettles()` looks before Landing comes on anyway: for `OnboardingTiming.launchSpinner`
    /// at most, so a fade that never reports its end can't hold the launch screen.
    private static let wordmarkChecks = Int(OnboardingTiming.launchSpinner / OnboardingTiming.systemUIPoll)

    /// Waits until the launch wordmark's fade-in has finished on screen, or `wordmarkChecks` looks have gone by. False
    /// when the task was cancelled (a new target).
    private func launchWordmarkSettles() async -> Bool {
        var checks = 0
        while !wordmarkSettled && checks < Self.wordmarkChecks {
            guard await OnboardingTiming.pause(OnboardingTiming.systemUIPoll) else { return false }
            checks += 1
        }
        return !Task.isCancelled
    }

    /// Landing comes on as it is from the launch screen (its entrance builds around the wordmark, which doesn't move),
    /// and slides in from leading after a sign-out, as going back. It leaves toward leading as the steps come on.
    private var landingTransition: AnyTransition {
        let fromLaunch = machine.stage == .landing && machine.from == .launch
        let insertion: AnyTransition = fromLaunch ? .identity : .onboardingEnter(fromLeading: true, reduceMotion: rm)
        return .asymmetric(insertion: insertion, removal: .onboardingStep(forward: true, reduceMotion: rm))
    }

    /// The steps come on as they are (each item plays its own entrance) and leave toward trailing on a sign-out, as
    /// going back.
    private var stepsTransition: AnyTransition {
        .asymmetric(insertion: .identity, removal: .onboardingStep(forward: false, reduceMotion: rm))
    }

    // MARK: - Following the inputs

    /// Reaches `target`: at once, or for a sign-in from Landing, once the system's sign-in UI has gone and
    /// `OnboardingTiming.handoff` more. Cancelled when the target changes, so a stale target is never acted on.
    private func follow(_ target: Stage) async {
        switch OnboardingStageMachine.move(from: machine.stage, to: target) {
        case .stay:
            return
        case .now(let stage):
            // Landing's wordmark is drawn whole from its first frame, where the launch wordmark stands: a session read
            // before the launch wordmark's fade-in has finished on screen waits for the rest of it, so the wordmark
            // never jumps to full (nor freezes half faded while Landing is built). Never for the steps, which the
            // wordmark leaves anyway.
            if machine.stage == .launch, stage == .landing, !wordmarkSettled {
                guard await launchWordmarkSettles() else { return }
            }
            // A session restored at launch (a reinstall, or this iPhone's flag gone): the wordmark and its spinner wait
            // for the account to be read, and a returning one goes straight to Home.
            if stage == .steps, await wentHome() { return }
            commit(stage)
        case .handOff:
            guard await OnboardingTiming.afterSystemUI(isPrompting: { session.mera.isPrompting }) else { return }
            // Landing's busy door and spinner wait for the account to be read; a returning one goes straight to Home.
            if await wentHome() { return }
            commit(.steps)
        }
    }

    /// Reads the signed-in account before any of its setup shows (`StellarOnboardingModel.decide`). True when it went
    /// straight to Home (set up on the ledger already), or the task was cancelled (the target changed); false to show
    /// the steps: an account to set up, or one whose read failed or took too long, which the steps go on with.
    private func wentHome() async -> Bool {
        guard let lite, let owner = session.address else { return false }
        guard let route = await StellarOnboardingModel.decide(lite) else { return true }
        guard route == .home else { return false }
        model.returned(owner: owner)
        return true
    }

    /// Puts `stage` on screen in one movement. For the steps: onboarding holds the account, and the hero's traveller
    /// flies onto the track (not with Reduce Motion, where the track's capsule simply shows). Back on Landing, nothing
    /// is flying.
    private func commit(_ stage: Stage) {
        withAnimation(OnboardingMotion.settle(rm)) {
            if stage == .steps, let owner = session.address {
                model.began(for: owner)
                if !rm { flight.begin() }
            }
            if stage == .landing { flight.reset() }
            machine.go(stage)
        }
        guard stage == .steps else { return }
        // A sign-in went through: whatever Import was given goes once Import has left the screen. Unstructured and
        // never cancelled, so the wipe always happens, even when this view goes first.
        Task {
            _ = await OnboardingTiming.pause(OnboardingTiming.screenSettled)
            model.wipeImportBuffers(becauseBackground: false)
        }
    }
}
#endif
