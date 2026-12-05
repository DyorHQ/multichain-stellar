// The app's root (docs/DESIGN-stellar-native.md §2.6): onboarding, or the account's Stellar tabs. Nothing of Monad is
// shown, and nothing here starts a request to a Monad endpoint. Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import SwiftUI
import UIKit

/// The app: onboarding (its launch wordmark while the session is read, then Landing, then the account's steps until the
/// user enters the app), the Stellar tabs with the covers above them, the screen for an account this iPhone can't use
/// yet, or the screens a deletion ends on. The account's Stellar session is made once per account (`StellarSessions`)
/// and handed to onboarding and the tabs alike. Which screen shows is derived once per render (`resolve()`) and every
/// change of it settles with `Motion.settle`.
struct StellarAppRoot: View {
    @Environment(Session.self) private var session
    @Environment(AppEnvironment.self) private var env
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sessions = StellarSessions()
    @State private var onboarding = StellarOnboardingModel()
    /// The kind of screen on, one render behind `resolve()`: the render that brings a screen in still sees the one it
    /// replaces, so the new screen can enter from the side that reads right.
    @State private var shownKind: RootScreen.Kind = .onboarding

    var body: some View {
        // Read here so a switch of network draws the root again: the account's session for the new network is made then.
        let network = LiteNetworkChoice.shared.selected
        let resolved = resolve()
        ZStack {
            OnboardingColor.canvas.ignoresSafeArea()
            switch resolved.screen {
            case .onboarding(let launching):
                // One branch for launch, Landing and the steps alike, so onboarding keeps its identity (and its stage,
                // its hand-off and the traveller's flight) through loading, signed out and signed in.
                StellarOnboardingView(model: onboarding, lite: resolved.lite, launching: launching)
                    .transition(onboardingTransition)
                    .zIndex(Self.screenLayer)
                    .onAppear { router.keepStellar(nil) }
            case .shell:
                if let lite = resolved.lite {
                    StellarShellView(lite: lite)
                        // Every screen made again for the network the app is on: none keeps the other network's figures.
                        .id(network)
                        .transition(shellTransition)
                        .zIndex(Self.screenLayer)
                        // Once per launch: an account set up on this iPhone that the ledger no longer has (a testnet
                        // reset) goes back to onboarding for its setup. Only a definite "not on the ledger" does this,
                        // and never for a watched address, which has no setup.
                        .task {
                            guard Self.checksLedgerAtLaunch(session.account) else { return }
                            if await lite.forgetSetUpIfGone() { onboarding.setUpGone() }
                        }
                }
            case .blocked(let blocked):
                StellarBlockedView(blocked: blocked)
                    .transition(.onboardingEnter(fromLeading: false, reduceMotion: reduceMotion))
                    .zIndex(Self.screenLayer)
            case .accountDeleted:
                // A passkey account just deleted: what's left to do about the passkey, then onboarding (RootView's rule).
                // The deletion screens keep the system's grouped background: they draw their List inside a
                // NavigationStack of their own, through which the canvas never shows (hiding the List's background
                // would only leave its rows on a plain white or black page). What else the deletion left (a public
                // Stellar profile that couldn't be deleted) shows on it, and closes with it.
                if let done = session.passkeyDeletion {
                    AccountDeletedView(done: done, notice: session.deletionNotice) {
                        session.passkeyDeletion = nil
                        session.deletionNotice = nil
                    }
                    .transition(.opacity)
                    .zIndex(Self.screenLayer)
                }
            case .deletionNotice:
                if let notice = session.deletionNotice {
                    DeletionNoticeView(message: notice) { session.deletionNotice = nil }
                        .transition(.opacity)
                        .zIndex(Self.screenLayer)
                }
            case .nothing:
                EmptyView()
            }
        }
        .animation(Motion.settle(reduceMotion: reduceMotion), value: resolved.screen)
        .overlay(alignment: .bottom) { linkNotice }
        .animation(.default, value: router.linkNotice)
        // A tapped banner's screen opens once the app may navigate: the account it names signed in, its Stellar screens
        // on (not onboarding), and no review, approved action or prompt on screen (RootView's `NotificationRouteGate`).
        // Signed out, or for another account, it is dropped.
        .onChange(of: bannerGateInput, initial: true) { _, _ in applyBannerGate() }
        .preferredColorScheme(settings.appearance.colorScheme)
        .environment(\.locale, env.language.locale)
        .onChange(of: env.language.locale, initial: true) { _, locale in LiteL10n.locale = locale }
        // The privacy cover for the app-switcher snapshot (RootView's rule): covered whenever the scene isn't active,
        // except behind the owner's own prompts (a passkey sheet, App Lock's Face ID).
        .onChange(of: privacyCovered, initial: true) { _, covered in PrivacyShield.update(covered: covered) }
        .task { session.start(); settings.appearance.apply() }
        .onChange(of: resolved.screen.kind, initial: true) { _, kind in
            shownKind = kind
            guard kind != .onboarding else { return }
            // Onboarding has left the screen, for the account's app (where the Signed in card has nothing left to say)
            // or for any other screen, the Blocked screen after a sign-in included: whatever Import was given goes once
            // onboarding has gone. Unstructured and never cancelled, so the wipe always happens.
            if kind == .shell { onboarding.enteredShell() }
            Task {
                _ = await OnboardingTiming.pause(OnboardingTiming.screenSettled)
                onboarding.wipeImportBuffers(becauseBackground: false)
            }
        }
        .onChange(of: session.address) { _, address in
            // Another account, or nobody: the session kept for the last one goes, what it had open goes with it (Profile,
            // from which it signed out, never opens over the next account), and onboarding starts over.
            router.resetStellar()
            if let current = sessions.current, current.owner != address { sessions.drop() }
            if address == nil {
                sessions.drop()
                onboarding.reset()
                router.keepStellar(nil)
            }
        }
        .onChange(of: network) { _, _ in
            // Another network: what was open on the last one closes, as for another account.
            router.resetStellar()
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                // A passkey session ends when the user leaves (RootView's rule); so does a key the setup didn't take.
                session.mera.endWhenIdle()
                StellarPasskeyHandoff.shared.drop()
                sessions.current?.session.appDidEnterBackground()
                // What Import was given never outlives the app leaving the foreground.
                onboarding.wipeImportBuffers(becauseBackground: true)
            case .active:
                session.mera.enteredForeground()
                settings.appearance.apply()
                sessions.current?.session.appDidBecomeActive()
            default: break
            }
        }
    }

    /// What the root shows. Equatable, so a change of it is what animates: Privy refreshing the signed-in account in
    /// place changes nothing here and moves nothing.
    private enum RootScreen: Equatable {
        /// Onboarding: launching while the session is read, then Landing or the account's steps.
        case onboarding(launching: Bool)
        /// The account's Stellar tabs.
        case shell(Address)
        /// An account this iPhone can't use yet.
        case blocked(StellarSessions.Blocked)
        /// A passkey account just deleted (`Session.passkeyDeletion`).
        case accountDeleted
        /// A deletion that left something to do (`Session.deletionNotice`).
        case deletionNotice
        /// Signed in, with no session and no reason it is blocked: the canvas.
        case nothing

        enum Kind: Equatable {
            case onboarding, shell, blocked, deletion, nothing
        }

        var kind: Kind {
            switch self {
            case .onboarding: .onboarding
            case .shell: .shell
            case .blocked: .blocked
            case .accountDeleted, .deletionNotice: .deletion
            case .nothing: .nothing
            }
        }
    }

    /// The screen to show, and the account's Stellar session for onboarding and the tabs. Read once per render. While
    /// the session is read: onboarding's launch. Signed out: a deletion's screen first (RootView's rule), else
    /// onboarding. Signed in: onboarding until the account is set up on this iPhone and the user has entered the app,
    /// then its tabs; the Blocked screen when this build can't use the account.
    private func resolve() -> (screen: RootScreen, lite: LiteSession?) {
        switch session.state {
        case .loading:
            return (.onboarding(launching: true), nil)
        case .signedOut:
            if session.passkeyDeletion != nil { return (.accountDeleted, nil) }
            if session.deletionNotice != nil { return (.deletionNotice, nil) }
            return (.onboarding(launching: false), nil)
        case .signedIn(let account):
            if let lite = sessions.session(for: account, app: session, settings: settings) {
                let shell = Self.showsShell(for: account, session: lite, onboarding: onboarding, shellShown: shownKind == .shell)
                return (shell ? .shell(account.address) : .onboarding(launching: false), lite)
            }
            if let blocked = StellarSessions.blocked(account) { return (.blocked(blocked), nil) }
            return (.nothing, nil)
        }
    }

    /// Whether the signed-in `account`, whose Stellar session is `lite`, gets its tabs rather than onboarding: once it
    /// is set up on this iPhone and the user has entered the app. While the app's sign-out has taken the session
    /// (`StellarLiveSession.holds`), the screen on stays (`shellShown`): that sign-out erases the account's setup before
    /// the account is signed out, and onboarding coming back in between would start a setup on the signed-out session.
    static func showsShell(for account: Session.Account, session lite: AnyObject, onboarding: StellarOnboardingModel,
                           shellShown: Bool) -> Bool {
        guard StellarLiveSession.holds(lite) else { return shellShown }
        return !onboarding.shows(for: account)
    }

    /// Whether the tabs check at launch that `account` is still on the ledger: every account that can be set up; never a
    /// watched address (nothing to set up, and one not funded yet isn't on the ledger at all).
    static func checksLedgerAtLaunch(_ account: Session.Account?) -> Bool {
        guard let account else { return false }
        return StellarSessions.signInKind(account.method) != .watch
    }

    /// Onboarding comes on from leading after the Blocked screen's Sign out, as going back; otherwise it fades in.
    private var onboardingTransition: AnyTransition {
        shownKind == .blocked ? .onboardingEnter(fromLeading: true, reduceMotion: reduceMotion) : .opacity
    }

    /// The tabs fade in, settling in from just under full size when the user entered from Ready (not with Reduce
    /// Motion); from the launch screen they only fade. They always leave with a fade.
    private var shellTransition: AnyTransition {
        let insertion: AnyTransition = onboarding.entered && !reduceMotion
            ? .opacity.combined(with: .scale(scale: Self.enteredScale)) : .opacity
        return .asymmetric(insertion: insertion, removal: .opacity)
    }

    /// The tabs' scale as they begin to come on from Ready.
    private static let enteredScale: CGFloat = 0.98

    /// Every screen is drawn above the canvas. A view leaving a ZStack without a set order drops to the back, behind
    /// the canvas, and its exit (Ready's fade, the Blocked screen sliding away) would never be seen.
    private static let screenLayer: Double = 1

    /// Everything the banner gate decides on, as one value to observe.
    private struct BannerGateInput: Hashable {
        var route: NotificationTap?
        var phase: MomentLinkGate.Phase
        var signedIn: Address?
        var deletionScreen: Bool
        var busy: Bool
    }

    private var bannerGateInput: BannerGateInput {
        let phase: MomentLinkGate.Phase
        switch session.state {
        case .loading: phase = .loading
        case .signedOut: phase = .signedOut
        case .signedIn: phase = .signedIn
        }
        // A review on screen (`holdsTappedBanners`), an approved action still running, a Face ID or passkey prompt, or
        // onboarding still on (the Stellar screens aren't there yet) holds it.
        let busy = session.mera.runningActions > 0 || router.linkHolds > 0 || BiometricGate.isPrompting || session.mera.isPrompting
            || (phase == .signedIn && !router.stellarAvailable)
        return BannerGateInput(route: router.pendingNotificationRoute, phase: phase, signedIn: session.address,
                               deletionScreen: session.passkeyDeletion != nil || session.deletionNotice != nil, busy: busy)
    }

    private func applyBannerGate() {
        let input = bannerGateInput
        guard let route = input.route else { return }
        switch NotificationRouteGate.decide(phase: input.phase, updateRequired: false, deletionScreen: input.deletionScreen,
                                            busy: input.busy, account: route.account, signedIn: input.signedIn) {
        case .deliver: router.deliverPendingNotificationRoute()
        case .drop: router.pendingNotificationRoute = nil
        case .hold: break
        }
    }

    private var privacyCovered: Bool {
        !(scenePhase == .active || (scenePhase == .inactive && (session.mera.isPrompting || BiometricGate.isPrompting)))
    }

    @ViewBuilder private var linkNotice: some View {
        if let notice = router.linkNotice {
            Paragraph(notice)
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(.regularMaterial, in: Capsule())
                .padding(.bottom, Space.group)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .task { try? await Task.sleep(for: .seconds(2.5)); router.linkNotice = nil }
        }
    }
}

/// Disperse over the tabs, opened from Home, the side menu, a stellar:disperse link or onboarding: itself once the
/// account's figures are in, else what Swap, Earn and Launch rest on (`StellarRestingTab`: why the session is paused,
/// with Try again, or a spinner while it opens), with its Close either way.
struct StellarDisperseCover: View {
    let session: LiteSession
    let model: StellarDisperseModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if session.figuresReady {
            StellarDisperseView(model: model, closes: true)
        } else {
            NavigationStack {
                StellarRestingTab(session: session)
                    .navigationTitle(StellarDisperseText.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button { Haptics.tap(); dismiss() } label: { Image(systemName: "xmark").fontWeight(.semibold) }
                                .accessibilityLabel(Text("Close"))
                        }
                    }
            }
        }
    }
}

/// The signed-in app: the Stellar tabs, the covers above them (the side menu, Profile, Portfolio, Disperse, Get Help, the
/// notification center) and what the shared Stellar pieces can ask of the screens around them (`StellarActions`).
struct StellarShellView: View {
    let lite: LiteSession
    /// Disperse's list, kept while the shell is up, per account.
    @State private var disperseLists = StellarDisperseLists()
    @Environment(Session.self) private var session
    @Environment(AppEnvironment.self) private var env
    @Environment(AppSettings.self) private var settings
    @Environment(Router.self) private var router

    var body: some View {
        @Bindable var router = router
        StellarRootView(session: lite)
            .fullScreenCover(isPresented: $router.menuOpen) { SideMenuView() }
            .fullScreenCover(item: $router.presented) { screen in
                switch screen {
                case .portfolio: StellarPortfolioView()
                case .news, .help: GetHelpView()
                case .profile: ProfileView(presented: true)
                case .notifications: NotificationCenterView()
                case .disperse: StellarDisperseCover(session: lite, model: disperseLists.model(for: lite.address ?? ""))
                }
            }
            .environment(\.stellarSession, lite)
            .environment(\.stellarActions, actions)
            .onAppear {
                router.keepStellar(lite)
                NotificationHub.shared.bind(owner: session.address)
            }
    }

    private var actions: StellarActions {
        StellarActions(addFunds: { addFunds() },
                       swap: { [router] sell, buy in router.openStellarSwap(sell: sell, buy: buy) },
                       signIn: { [lite] in try await lite.signIn() },
                       retry: { [lite] in await lite.refreshHome() })
    }

    /// Receive, over whatever asked for it: presented by the screen presented last (`StellarPresenter`), since SwiftUI
    /// drops a sheet asked of a view that is already presenting one. It gets the app's environment.
    private func addFunds() {
        let receive = StellarReceiveSheet()
            .environment(env)
            .environment(session)
            .environment(settings)
            .environment(env.language)
            .environment(env.perplTrading)
            .environment(env.social)
            .environment(router)
            .environment(\.locale, env.language.locale)
            .environment(\.stellarSession, lite)
            .environment(\.stellarActions, actions)
            .tint(.brand)
        StellarPresenter.present(UIHostingController(rootView: receive))
    }
}

/// The signed-in account's Stellar session, as `StellarSessions` keeps it, for the app's sign-out and erase of this
/// device (Session.swift): they sign it out before `LiteKeyBootstrap.forget` erases what Stellar kept.
@MainActor
enum StellarLiveSession {
    private static var held: (owner: Address, session: AnyObject, signOut: () async -> Void)?

    /// `StellarSessions` keeps `session` for `owner`; nil when it keeps none.
    static func hold(_ session: LiteSession?, owner: Address?) {
        guard let session, let owner else { held = nil; return }
        hold(session, owner: owner) { await session.signOut() }
    }

    /// Keeps `session` for `owner`, signed out with `signOut` (`LiteSession.signOut()` in the app, a test's own in tests).
    static func hold(_ session: AnyObject, owner: Address, signOut: @escaping () async -> Void) {
        held = (owner, session, signOut)
    }

    /// The Stellar session kept for `owner`, as the app made it, for account deletion
    /// (`AccountDeletion.deleteStellarProfile`); nil for another account's, a test's stand-in, or none.
    static func session(owner: Address) -> LiteSession? {
        guard let held, held.owner == owner else { return nil }
        return held.session as? LiteSession
    }

    /// Whether `session` is the one kept: false once the app's sign-out has taken it (`signOut(owner:)`).
    static func holds(_ session: AnyObject) -> Bool {
        held?.session === session
    }

    /// Signs `owner`'s Stellar session out: its refresh token family revoked, its saved session and figures erased
    /// (`LiteSession.signOut()`). Waits at most `limit` for the server; the rest goes on behind. Nothing for a session
    /// kept for another account, or none.
    static func signOut(owner: Address, limit: Duration = .seconds(3)) async {
        guard let held, held.owner == owner else { return }
        self.held = nil
        let (ended, end) = AsyncStream<Void>.makeStream()
        Task { await held.signOut(); end.finish() }
        let timer = Task { try? await Task.sleep(for: limit); end.finish() }
        for await _ in ended {}
        timer.cancel()
    }
}

/// Presents a Stellar screen over whatever is on screen: the sheet or cover presented last, else the app's root.
@MainActor
enum StellarPresenter {
    /// The screen presented last in the app's key window, which a new presentation goes over; nil without a window.
    static var top: UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard var top = scenes.lazy.compactMap(\.keyWindow).first?.rootViewController else { return nil }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    static func present(_ controller: UIViewController) {
        top?.present(controller, animated: true)
    }
}

extension EnvironmentValues {
    /// The signed-in account's Stellar session, for the Stellar screens and the covers that show Stellar's own (Profile's
    /// Stellar account and Wallet): `StellarShellView` sets it.
    @Entry var stellarSession: LiteSession? = nil
}
#endif
