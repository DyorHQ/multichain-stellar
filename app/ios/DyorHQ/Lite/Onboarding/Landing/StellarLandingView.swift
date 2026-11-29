// Landing (the approved "Trailhead" spec): the wordmark, the trail hero, the network line and its testnet note, DyorHQ's
// tagline and what it does, then the doors (Apple, Google, email, a passkey) and More options in the thumb zone, on the
// canvas.
// One sign-in at a time: the tapped door shows a spinner while the system's own sign-in UI is up, a closed sheet says
// nothing, a failure says why in a card above the doors once that UI has gone. Landing owns the navigation stack that
// Import, Watch and Email are pushed on, and More options' sheet. Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import PrivySDK
import SwiftUI

/// The first screen, while nobody is signed in. Below the accessibility text sizes the doors' group is pinned to the
/// bottom and never moves while the screen is up: an error or the waiting line above it pushes the top group up,
/// shrinking the hero first (gone below 96 pt), and only then does the page scroll. At accessibility sizes the column
/// scrolls as one, with the doors right after the tagline and no hero. `playsEntrance`: it assembles as it comes on
/// from launch; coming back to it (a pop, the sheet closing, a sign-out) plays nothing.
struct StellarLandingView: View {
    @Bindable var model: StellarOnboardingModel
    let playsEntrance: Bool

    @Environment(Session.self) private var session
    @Environment(AppEnvironment.self) private var env
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var path: [StellarOnboardingRoute] = []
    /// The sign-in under way, nil while none is. It stays set after a success while the steps take over, so nothing
    /// else can start during the hand-off.
    @State private var busy: StellarSignInAttempt?
    /// The last sign-in started: VoiceOver goes back to its door when its error is closed.
    @State private var lastAttempt: StellarSignInAttempt?
    /// The waiting line shows: 3 s into a sign-in with no answer, or at once for a passkey made before.
    @State private var slow = false
    @State private var slowTask: Task<Void, Never>?
    /// Why the last sign-in failed, shown above the doors until it is closed or another way in is tried.
    @State private var issue: StellarSignInIssue?
    /// A sign-in went through and the steps are taking over.
    @State private var handingOff = false
    @State private var sheetOpen = false
    @State private var popover = false
    /// The passkey sheet was closed: Landing offers a new account, or a passkey from another device (never a silent
    /// new account).
    @State private var passkeyChoice = false
    @State private var appeared: Bool
    @AccessibilityFocusState private var focus: Focus?
    /// The network line's info glyph and the error card's triangle and close glyph: the spec's sizes at the default
    /// text size, growing with the text beside them.
    @ScaledMetric(relativeTo: .footnote) private var infoGlyph: CGFloat = LandingMetrics.infoGlyph
    @ScaledMetric(relativeTo: .subheadline) private var errorGlyph: CGFloat = LandingMetrics.errorGlyph
    @ScaledMetric(relativeTo: .subheadline) private var closeGlyph: CGFloat = LandingMetrics.closeGlyph

    /// Where VoiceOver is sent: the wordmark when Landing comes on, a door or More options after a sign-in that didn't
    /// go through, More options when its sheet closes without a choice, the error card when one shows.
    private enum Focus: Hashable {
        case wordmark, door(StellarLandingDoor), moreOptions, error
    }

    init(model: StellarOnboardingModel, playsEntrance: Bool) {
        self.model = model
        self.playsEntrance = playsEntrance
        _appeared = State(initialValue: !playsEntrance)
    }

    var body: some View {
        NavigationStack(path: $path) {
            content
                .toolbar(.hidden, for: .navigationBar)
                // On the content, not a column: the accessibility sizes' column presents it too.
                .confirmationDialog(Text("Continue with a passkey", tableName: "StellarOnboarding", comment: "Onboarding's first screen: the main sign-in button, which signs in with a DyorHQ passkey already on this iPhone or, with none, makes a new passkey account (Face ID or Touch ID, no recovery phrase to write down); also the title of the choice shown after its passkey sheet was closed. The label wraps onto more lines, never cut. DyorHQ, Face ID and Touch ID are never translated"),
                                    isPresented: $passkeyChoice, titleVisibility: .visible) {
                    Button {
                        createPasskeyAccount()
                    } label: {
                        Text("Create a new account", tableName: "StellarOnboarding", comment: "Onboarding's first screen, the choice after the passkey sheet was closed: makes a new DyorHQ account with a new passkey. DyorHQ is never translated")
                    }
                    Button {
                        usePasskeyFromAnotherDevice()
                    } label: {
                        Text("Use a passkey from another device", tableName: "StellarOnboarding", comment: "Onboarding's first screen, the choice after the passkey sheet was closed: signs in with a DyorHQ passkey kept on another phone, tablet or computer (the system's sheet shows a QR code to scan with it)")
                    }
                    Button(role: .cancel) {
                        focus = .door(.passkey)
                    } label: {
                        Text("Cancel")
                    }
                }
                .navigationDestination(for: StellarOnboardingRoute.self) { route in
                    destination(route)
                        .toolbarRole(.editor)
                        .toolbarBackground(OnboardingColor.canvas, for: .navigationBar)
                }
        }
        .onAppear { appeared = true }
        // Landing gone (the steps took over): the waiting line can't come any more.
        .onDisappear { slowTask?.cancel() }
        .task { await settleVoiceOver() }
        .onChange(of: session.address) { _, address in recoverIfSignedOut(address) }
        .onChange(of: sheetOpen) { _, open in
            if !open { returnFocusAfterSheet() }
        }
        // The sheet is drawn over the stack, after this: VoiceOver skips Landing while it is open, never the sheet.
        .accessibilityHidden(sheetOpen)
        .stellarMoreOptionsSheet(isPresented: $sheetOpen,
                                 title: OnboardingCopy.text(doors.isEmpty ? OnboardingCopy.chooseHowToContinue : OnboardingCopy.moreOptions),
                                 options: options, onChoose: choose)
    }

    // MARK: - What this build offers

    /// Every way in this build offers, from its configuration: constant while the app runs, so the first frame has
    /// them all.
    private var waysIn: StellarWaysIn {
        .offered(privy: session.hasPrivy, socialLogins: session.hasSocialLogins, passkeys: session.hasMera)
    }

    /// The doors, top to bottom.
    private var doors: [StellarLandingDoor] { waysIn.doors }

    /// More options' ways in.
    private var options: [StellarMoreOption] { waysIn.moreOptions }

    @ViewBuilder private func destination(_ route: StellarOnboardingRoute) -> some View {
        switch route {
        case .importWallet: StellarImportView(model: model)
        case .watch: StellarWatchView()
        case .email: StellarEmailSignInView(model: model)
        case .emailCode:
            StellarEmailCodeView(model: model) { address in
                // In place of Continue with email, so Back returns to Landing.
                path = [.emailPassword(prefilled: address)]
            }
        case .emailPassword(let address): StellarEmailSignInView(model: model, email: address)
        }
    }

    // MARK: - Layout

    @ViewBuilder private var content: some View {
        if dynamicTypeSize.isAccessibilitySize {
            accessibleColumn
        } else {
            pinnedColumn
        }
    }

    /// The doors pinned to the bottom, the hero taking what is left (`StellarLandingColumn`). A pushed form's keyboard
    /// never resizes it underneath. When it has to scroll, it keeps its bottom where it is, so the doors don't move.
    private var pinnedColumn: some View {
        GeometryReader { geometry in
            ScrollView {
                LandingColumnLayout(viewport: geometry.size.height) {
                    wordmark
                    StellarTrailHero(playsEntrance: playsEntrance, isEnabled: busy == nil, reportsFlight: path.isEmpty && !sheetOpen,
                                     tours: path.isEmpty && !sheetOpen && !popover && !passkeyChoice && busy == nil,
                                     squeezed: issue != nil || (slow && busy != nil))
                    networkLine
                    headline
                    descriptor
                    bottomGroup
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.bottom)
        }
        .ignoresSafeArea(.keyboard)
        .onboardingCanvas()
    }

    /// At accessibility text sizes: one scrolling column with no hero, the doors right after the tagline so the first
    /// one is on the first screenful, then the descriptor and the hero's four stops, each with its line, still. Nothing is pinned here, so a build with no door keeps no
    /// empty slot for More options.
    private var accessibleColumn: some View {
        ScrollView {
            VStack(spacing: Space.group) {
                wordmark
                networkLine
                headline
                prioritySlot(gap: 0)
                doorStack
                if !doors.isEmpty {
                    secondarySlot
                }
                descriptor
                StellarTrailStopList()
                    .onboardingEntrance(appeared, plays: playsEntrance, rise: LandingEntrance.lineRise, delay: LandingEntrance.descriptor)
            }
            .padding(.horizontal, Space.gutter)
            .padding(.top, OnboardingLayout.wordmarkTop)
            .padding(.bottom, Space.group)
        }
        .scrollBounceBehavior(.basedOnSize)
        .ignoresSafeArea(.keyboard)
        .onboardingCanvas()
    }

    // MARK: - The top group

    private var wordmark: some View {
        OnboardingWordmark()
            .accessibilityFocused($focus, equals: .wordmark)
    }

    /// "Stellar" and the Testnet badge, which opens what testnet means; the network's name alone off testnet. Where
    /// the line doesn't fit (the largest text sizes), the badge and its glyph go just below the name, which is never
    /// broken ("Stel / lar").
    @ViewBuilder private var networkLine: some View {
        if StellarChain.isTestnet {
            Button {
                openNetworkNote()
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                        networkName
                        networkBadge
                            .padding(.leading, Space.tight)
                    }
                    VStack(spacing: Space.hair) {
                        networkName
                        networkBadge
                    }
                }
                .frame(minHeight: OnboardingLayout.touchTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(NetworkLineStyle())
            .disabled(busy != nil)
            .accessibilityLabel(Text("Stellar test network", tableName: "StellarOnboarding", comment: "Onboarding's first screen, VoiceOver: the label of the line under the picture that names the network (Stellar and a Testnet badge) and opens what testnet means. Stellar is a network's name, never translated"))
            .accessibilityHint(Text("Shows what testnet means.", tableName: "StellarOnboarding", comment: "Onboarding's first screen, VoiceOver: the hint of the network line (Stellar test network), which opens a short note on what testnet means"))
            .popover(isPresented: $popover, arrowEdge: .top) {
                NetworkPopover()
            }
            .onboardingEntrance(appeared, plays: playsEntrance, rise: LandingEntrance.lineRise, delay: LandingEntrance.network)
        } else {
            networkName
                .frame(minHeight: OnboardingLayout.touchTarget)
                .onboardingEntrance(appeared, plays: playsEntrance, rise: LandingEntrance.lineRise, delay: LandingEntrance.network)
        }
    }

    /// "Stellar", never translated.
    private var networkName: some View {
        Text(verbatim: StellarChain.name)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(OnboardingColor.textPrimary)
            .fixedSize()
    }

    /// The Testnet badge, 4 pt, then the glyph that says the line opens a note.
    private var networkBadge: some View {
        HStack(spacing: Space.hair) {
            OnboardingTestnetBadge()
            Image(systemName: "info.circle")
                .font(.system(size: infoGlyph))
                .foregroundStyle(OnboardingColor.textSecondary)
        }
    }

    /// DyorHQ's tagline, in English in every language, word by word so "All-in-One" never breaks at its hyphens; the
    /// words rise one after another. VoiceOver reads it once, whole, in English, as a header.
    private var headline: some View {
        TaglineFlow(spacing: Space.tight, lineGap: taglineLineGap) {
            ForEach(Array(Self.taglineWords.enumerated()), id: \.offset) { index, word in
                Text(verbatim: word)
                    .foregroundStyle(word == Self.accentWord ? OnboardingColor.brandAct : OnboardingColor.textPrimary)
                    .onboardingEntrance(appeared, plays: playsEntrance, rise: LandingEntrance.wordRise,
                                        delay: LandingEntrance.headline + Double(index) * OnboardingTiming.stagger)
            }
        }
        .font(.largeTitle.bold())
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(Self.spokenTagline))
        .accessibilityAddTraits(.isHeader)
    }

    /// Above Korean or Chinese text the English tagline keeps its own line height: 2 pt more between its lines.
    private var taglineLineGap: CGFloat {
        switch env.language.resolved {
        case .ko, .zhHans: LandingMetrics.taglineLineGapCJK
        case .en, .es, .fr: 0
        }
    }

    private var descriptor: some View {
        Paragraph(LocalizedStringResource("Swap, earn, launch coins and pay many addresses at once.", table: "StellarOnboarding", comment: "Onboarding's first screen, under DyorHQ's tagline: what the app does, in the order of the picture above it (swap tokens, earn interest, launch coins, send to many addresses in one go). Up to 3 lines"))
            .font(.subheadline)
            .foregroundStyle(OnboardingColor.textSecondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .onboardingEntrance(appeared, plays: playsEntrance, rise: LandingEntrance.lineRise, delay: LandingEntrance.descriptor)
    }

    // MARK: - The bottom group

    /// The slot above the doors, the doors, then More options: its bottom is the safe area's.
    private var bottomGroup: some View {
        VStack(spacing: 0) {
            prioritySlot(gap: Space.close)
            doorStack
            Color.clear.frame(height: OnboardingLayout.dockGap)
            secondarySlot
        }
        .frame(maxWidth: .infinity)
    }

    /// Empty at rest. A failed sign-in's card, else the waiting line; `gap` below it when it shows. It grows upward
    /// only: the doors under it stay where they are.
    @ViewBuilder private func prioritySlot(gap: CGFloat) -> some View {
        if let issue {
            errorCard(issue)
                .padding(.bottom, gap)
                .transition(.onboardingRise(LandingEntrance.cardRise, reduceMotion: reduceMotion))
        } else if slow, let busy {
            Paragraph(Self.waiting(for: busy))
                .font(.footnote)
                .foregroundStyle(OnboardingColor.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.bottom, gap)
                .transition(.opacity)
        }
    }

    /// Why a sign-in failed: a triangle, the reason (never cut) and a close button, the three on the reason's first
    /// line. The close's 44 pt target reaches into the card's padding, so a one-line card is no taller than its text
    /// and padding, and its glyph sits as far in from the trailing edge as the triangle from the leading one. It stays
    /// until closed or until a door or More options is tapped.
    private func errorCard(_ issue: StellarSignInIssue) -> some View {
        let shape = RoundedRectangle(cornerRadius: OnboardingLayout.cardRadius, style: .continuous)
        return HStack(alignment: .firstTextBaseline, spacing: Space.tight) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: errorGlyph))
                .foregroundStyle(OnboardingColor.attention)
                .accessibilityHidden(true)
            issue.paragraph
                .font(.subheadline)
                .foregroundStyle(OnboardingColor.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityFocused($focus, equals: .error)
            Button {
                dismissIssue()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: min(closeGlyph, LandingMetrics.closeGlyphLargest), weight: .semibold))
                    .foregroundStyle(OnboardingColor.textSecondary)
                    .frame(width: OnboardingLayout.touchTarget, height: OnboardingLayout.touchTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -Space.close)
            .accessibilityLabel(OnboardingCopy.text(OnboardingCopy.dismiss))
        }
        .padding(.vertical, Space.close)
        .padding(.leading, Space.base)
        .padding(.trailing, Space.hair)
        .background(OnboardingColor.surface, in: shape)
        .overlay(shape.strokeBorder(OnboardingColor.attention, lineWidth: OnboardingLayout.hairlineWidth))
        .accessibilityElement(children: .contain)
    }

    /// The doors, 12 apart, Apple then Google then email then a passkey; with none, the one button that opens the ways
    /// in. The busy door keeps its label with a spinner for its glyph; the others dim and take no touches.
    @ViewBuilder private var doorStack: some View {
        let available = doors
        VStack(spacing: Space.close) {
            if available.isEmpty {
                OnboardingPrimaryButton(OnboardingCopy.text(OnboardingCopy.chooseHowToContinue)) { openOptions() }
                    .disabled(busy != nil)
                    .opacity(busy != nil ? OnboardingLayout.disabledOpacity : 1)
                    .accessibilityHint(Text("Shows the ways to sign in.", tableName: "StellarOnboarding", comment: "Onboarding's first screen, VoiceOver: the hint of Choose how to continue (the button shown when this build has no sign-in button), which lists the ways to sign in"))
                    .accessibilityFocused($focus, equals: .moreOptions)
                    .onboardingEntrance(appeared, plays: playsEntrance, rise: LandingEntrance.doorRise, delay: LandingEntrance.doors)
            } else {
                ForEach(Array(available.enumerated()), id: \.element) { index, door in
                    DoorButton(door: door, isBusy: busy != nil && busy?.door == door, isDimmed: busy != nil && busy?.door != door,
                               language: env.language.resolved) {
                        signIn(door)
                    }
                    .accessibilityFocused($focus, equals: .door(door))
                    .onboardingEntrance(appeared, plays: playsEntrance, rise: LandingEntrance.doorRise,
                                        delay: LandingEntrance.doors + Double(index) * OnboardingTiming.stagger)
                }
            }
        }
    }

    /// More options under the doors; with no door, an empty slot kept at its height.
    @ViewBuilder private var secondarySlot: some View {
        if doors.isEmpty {
            Color.clear
                .frame(height: OnboardingLayout.secondarySlot)
                .accessibilityHidden(true)
        } else {
            OnboardingLinkButton(OnboardingCopy.text(OnboardingCopy.moreOptions)) { openOptions() }
                .disabled(busy != nil)
                .accessibilityHint(Text("Other ways in, or watch an address.", tableName: "StellarOnboarding", comment: "Onboarding's first screen, VoiceOver: the hint of More options, which lists the other ways to sign in and watching an address without signing in"))
                .accessibilityFocused($focus, equals: .moreOptions)
                .onboardingEntrance(appeared, plays: playsEntrance, delay: LandingEntrance.moreOptions)
        }
    }

    // MARK: - Actions

    /// Opens More options. Any error card goes with it.
    private func openOptions() {
        guard busy == nil, !sheetOpen, !popover else { return }
        withAnimation(OnboardingMotion.settle(reduceMotion)) { issue = nil }
        sheetOpen = true
    }

    /// Opens what testnet means, never while a sign-in is under way or the sheet is open (two touches landing in the
    /// same moment).
    private func openNetworkNote() {
        guard busy == nil, !sheetOpen else { return }
        popover = true
    }

    /// More options' sheet has closed (its focused title went with it): once it has settled, VoiceOver goes back to the
    /// button that opened it, as after a system sheet, unless a choice in it has placed focus itself.
    private func returnFocusAfterSheet() {
        Task {
            guard await OnboardingTiming.pause(OnboardingTiming.screenSettled),
                  Self.returnsFocusToMoreOptions(sheetOpen: sheetOpen, pushed: !path.isEmpty, signingIn: busy != nil,
                                                 showsIssue: issue != nil) else { return }
            focus = .moreOptions
        }
    }

    /// Whether VoiceOver goes back to More options once its sheet has closed and settled: only after a close without a
    /// choice (Close, Escape, the scrim, a pull down). A choice runs as the sheet closes and places focus itself: a
    /// pushed form, a sign-in under way, then its error card; and a sheet opened again keeps VoiceOver on its title.
    static func returnsFocusToMoreOptions(sheetOpen: Bool, pushed: Bool, signingIn: Bool, showsIssue: Bool) -> Bool {
        !sheetOpen && !pushed && !signingIn && !showsIssue
    }

    /// A way in chosen in More options, once its sheet has closed: a form pushed, or the passkey made before.
    private func choose(_ option: StellarMoreOption) {
        switch option {
        case .importWallet: push(.importWallet)
        case .email: push(.email)
        case .watch: push(.watch)
        case .existingPasskey:
            let session = session
            signIn(.existingPasskey) { try await session.signInWithMera(create: false) }
        }
    }

    /// Pushes one form, never a second on top of it.
    private func push(_ route: StellarOnboardingRoute) {
        guard busy == nil, path.isEmpty else { return }
        // A door's error card goes with it, as it goes when More options opens.
        withAnimation(OnboardingMotion.settle(reduceMotion)) { issue = nil }
        path.append(route)
    }

    /// A door's tap. A touch landing in the same moment as More options' or the network line's does nothing: the sheet or
    /// the note is already on its way.
    private func signIn(_ door: StellarLandingDoor) {
        guard !sheetOpen, !popover else { return }
        let session = session
        switch door {
        case .apple: signIn(.apple) { try await session.signInWithApple() }
        case .google: signIn(.google) { try await session.signInWithGoogle() }
        case .email: push(.emailCode)
        case .passkey: continueWithPasskey()
        }
    }

    /// What "Continue with a passkey" does (`StellarPasskeyDoor`): a DyorHQ passkey already on this iPhone (or its
    /// iCloud Keychain) signs in to its account; with none, and nothing shown, a new passkey account is made; a passkey
    /// sheet the person closed offers the choice (`passkeyChoice`). "I already have a passkey" stays in More options. Its
    /// VoiceOver hint (`DoorButton`) says this.
    private func continueWithPasskey() {
        let session = session
        signIn(.newPasskey) {
            let outcome = try await StellarPasskeyDoor.run(
                signIn: { try await session.signInWithMera(create: false, onDeviceOnly: true) },
                create: { try await session.signInWithMera(create: true) })
            if outcome == .choose { throw StellarPasskeyDoor.Choice() }
        }
    }

    /// The choice after a closed passkey sheet: a new passkey account.
    private func createPasskeyAccount() {
        let session = session
        signIn(.newPasskey) { try await session.signInWithMera(create: true) }
    }

    /// The choice after a closed passkey sheet: the system's passkey sheet with no device limit, which offers a passkey
    /// on another device (its QR code) as "I already have a passkey" does.
    private func usePasskeyFromAnotherDevice() {
        let session = session
        signIn(.passkeyFromAnotherDevice) { try await session.signInWithMera(create: false) }
    }

    /// One sign-in at a time. The waiting line comes 3 s in (at once for a passkey made before) and is announced once;
    /// a success before then never shows it. A success keeps the doors busy while the steps take over (the container
    /// moves on when the session signs in). A closed system sheet restores the doors silently and sends VoiceOver back
    /// to the door; a failure shows only once the system's UI has gone (and 250 ms more), with one error haptic, an
    /// urgent announcement, then VoiceOver on the card. The session's own last error is never read: it can be stale.
    private func signIn(_ attempt: StellarSignInAttempt, _ work: @escaping @MainActor () async throws -> Void) {
        guard busy == nil else { return }
        let rm = reduceMotion
        let session = session
        lastAttempt = attempt
        withAnimation(OnboardingMotion.settle(rm)) {
            busy = attempt
            issue = nil
            slow = attempt == .existingPasskey || attempt == .passkeyFromAnotherDevice
        }
        slowTask?.cancel()
        let waiting = Task {
            guard await OnboardingTiming.pause(OnboardingTiming.slowSignIn), busy == attempt else { return }
            withAnimation(OnboardingMotion.settle(rm)) { slow = true }
            OnboardingAnnounce.polite(liteTr(Self.waiting(for: attempt)))
        }
        slowTask = waiting
        Task {
            do {
                try await work()
                waiting.cancel()
                // The system's sign-in has answered: no "Waiting for…" line while the account is read, only the spinner.
                withAnimation(OnboardingMotion.settle(rm)) { slow = false }
                handingOff = true
                Haptics.success()
                // Signed out again before this returned: the doors come back now, as they would after it.
                if session.address == nil { recoverIfSignedOut(nil) }
            } catch {
                waiting.cancel()
                await handleFailure(of: attempt, error, reduceMotion: rm, session: session)
            }
        }
    }

    /// After a sign-in that didn't go through: the choice after a closed passkey sheet, silent for any other cancel, the
    /// card for a failure.
    private func handleFailure(of attempt: StellarSignInAttempt, _ error: Error, reduceMotion rm: Bool, session: Session) async {
        if error is StellarPasskeyDoor.Choice {
            withAnimation(OnboardingMotion.settle(rm)) {
                busy = nil
                slow = false
            }
            // Once the system's sheet is gone, unless another sign-in has started.
            guard await OnboardingTiming.afterSystemUI(isPrompting: { session.mera.isPrompting }),
                  busy == nil, !sheetOpen, !popover, path.isEmpty else { return }
            passkeyChoice = true
            return
        }
        guard let found = StellarSignInIssue.classify(error, attempt: attempt) else {
            withAnimation(OnboardingMotion.settle(rm)) {
                busy = nil
                slow = false
            }
            // VoiceOver goes back to the door once the system's sheet is gone, unless another sign-in has started.
            guard await OnboardingTiming.afterSystemUI(isPrompting: { session.mera.isPrompting }), busy == nil else { return }
            focus = returnFocus(for: attempt)
            return
        }
        guard await OnboardingTiming.afterSystemUI(isPrompting: { session.mera.isPrompting }) else { return }
        withAnimation(OnboardingMotion.settle(rm)) {
            busy = nil
            slow = false
            issue = found
        }
        Haptics.error()
        OnboardingAnnounce.urgent(found.spoken)
        guard await OnboardingTiming.pause(OnboardingTiming.focusAfterAnnounce), issue == found else { return }
        focus = .error
    }

    /// Closes the error card (it falls 8 pt and fades); VoiceOver goes back to the way in that failed.
    private func dismissIssue() {
        guard issue != nil else { return }
        withAnimation(OnboardingMotion.settle(reduceMotion)) { issue = nil }
        focus = returnFocus(for: lastAttempt)
    }

    /// The door of `attempt`, or More options (the zero-door button) for a passkey made before.
    private func returnFocus(for attempt: StellarSignInAttempt?) -> Focus {
        if let door = attempt?.door, doors.contains(door) { return .door(door) }
        return .moreOptions
    }

    /// A sign-in went through but the session ended before the steps took over: the doors come back instead of
    /// staying busy.
    private func recoverIfSignedOut(_ address: Address?) {
        guard address == nil, handingOff else { return }
        handingOff = false
        withAnimation(OnboardingMotion.settle(reduceMotion)) {
            busy = nil
            slow = false
        }
    }

    /// Each time Landing comes on (from launch, after a sign-out), once it has settled: VoiceOver is told the screen
    /// changed and starts at the wordmark.
    private func settleVoiceOver() async {
        guard await OnboardingTiming.pause(OnboardingTiming.screenSettled), busy == nil, !sheetOpen, path.isEmpty else { return }
        OnboardingAnnounce.screenChanged()
        focus = .wordmark
    }

    // MARK: - Text

    /// DyorHQ's tagline, never translated, and its one accent word.
    private static let taglineWords = ["Your", "All-in-One", "Crypto", "App"] // not localized: DyorHQ's tagline, English everywhere
    private static let accentWord = "All-in-One" // not localized: the tagline's accent word

    /// The tagline as VoiceOver reads it: whole, marked as English whatever the app's language. SwiftUI's attribute
    /// scopes have no speech-language attribute, so the text carries Foundation's language identifier; VoiceOver's own
    /// language detection covers it otherwise.
    private static var spokenTagline: AttributedString {
        var spoken = AttributedString(taglineWords.joined(separator: " "))
        spoken.languageIdentifier = "en" // not localized: a language code
        return spoken
    }

    /// "Continue with Google": its one literal, resolved once so the font is chosen for the very text drawn.
    fileprivate static var continueWithGoogle: LocalizedStringResource {
        LocalizedStringResource("Continue with Google", table: "StellarOnboarding", comment: "Onboarding's first screen: the button that signs in with the user's Google account, in Google's own wording for the language. Google is never translated. The label wraps onto more lines, never cut")
    }

    /// The waiting line of each sign-in.
    private static func waiting(for attempt: StellarSignInAttempt) -> LocalizedStringResource {
        switch attempt {
        case .apple:
            LocalizedStringResource("Waiting for Apple. This can take a few seconds.", table: "StellarOnboarding", comment: "Onboarding's first screen, above the sign-in buttons, when Sign in with Apple hasn't answered after a few seconds: it is still working. Apple is never translated")
        case .google:
            LocalizedStringResource("Waiting for Google. This can take a few seconds.", table: "StellarOnboarding", comment: "Onboarding's first screen, above the sign-in buttons, when the Google sign-in hasn't answered after a few seconds: it is still working. Google is never translated")
        case .newPasskey, .existingPasskey, .passkeyFromAnotherDevice:
            LocalizedStringResource("Waiting for your passkey.", table: "StellarOnboarding", comment: "Onboarding's first screen, above the sign-in buttons: waiting for the user's passkey (Face ID, Touch ID or the passkey's own screen). Shown at once for I already have a passkey, and after a few seconds for Continue with a passkey. Face ID and Touch ID are never translated")
        }
    }
}

// MARK: - Doors, ways in and sign-in errors

/// Every way in a build offers: Landing's doors and More options' rows, from what the build carries. `privy`: its Privy
/// app and client ids (Apple, Google and email sign-in, and the email-and-password accounts made before);
/// `socialLogins`: the social-logins setting (Apple and Google, with Privy); `passkeys`: passkey accounts. A TestFlight
/// build carries all three (the release gate refuses one that doesn't), so it offers every way in.
struct StellarWaysIn: Equatable {
    let doors: [StellarLandingDoor]
    let moreOptions: [StellarMoreOption]

    static func offered(privy: Bool, socialLogins: Bool, passkeys: Bool) -> StellarWaysIn {
        StellarWaysIn(doors: StellarLandingDoor.available(socialLogins: privy && socialLogins, email: privy, passkeys: passkeys),
                      moreOptions: StellarMoreOption.available(passkeys: passkeys, email: privy))
    }
}

/// A sign-in button on Landing, in its order top to bottom.
enum StellarLandingDoor: Hashable {
    case apple, google, email, passkey

    /// The doors this build offers, in order: Apple and Google where it has social logins, email where it has Privy,
    /// a passkey where it has passkey accounts.
    static func available(socialLogins: Bool, email: Bool, passkeys: Bool) -> [StellarLandingDoor] {
        (socialLogins ? [.apple, .google] : []) + (email ? [.email] : []) + (passkeys ? [.passkey] : [])
    }
}

extension StellarMoreOption {
    /// More options' ways in, in order: a recovery phrase or secret key, a passkey made before (where this build has
    /// passkey accounts), email (where it has Privy), and watching an address.
    static func available(passkeys: Bool, email: Bool) -> [StellarMoreOption] {
        [.importWallet] + (passkeys ? [.existingPasskey] : []) + (email ? [.email] : []) + [.watch]
    }
}

/// What Landing's passkey door does: a DyorHQ passkey already on this iPhone (or its iCloud Keychain) signs in to its
/// account and nothing is made; with none, and nothing shown, a new passkey account is made; a passkey sheet the
/// person closed (the picker, or the new passkey's own sheet) asks (`choose`), never making an account on its own. Any
/// other failure of either step goes on as it is.
@MainActor
enum StellarPasskeyDoor {
    enum Outcome: Equatable {
        case signedIn, created, choose
    }

    /// The passkey sheet was closed: Landing offers a new account or a passkey from another device.
    struct Choice: Error {}

    static func run(signIn: () async throws -> Void, create: () async throws -> Void) async throws -> Outcome {
        do {
            try await signIn()
            return .signedIn
        } catch PasskeyCeremony.Failure.noCredential {
            // A returning person whose passkey isn't on this phone sees the new passkey's sheet: closing it asks too.
            do {
                try await create()
            } catch PasskeyCeremony.Failure.cancelled {
                return .choose
            }
            return .created
        } catch PasskeyCeremony.Failure.cancelled {
            return .choose
        }
    }
}

/// A sign-in Landing starts: one of its doors, the passkey made before (from More options), or a passkey on another
/// device (the passkey door's choice).
enum StellarSignInAttempt: Hashable {
    case apple, google, newPasskey, existingPasskey, passkeyFromAnotherDevice

    /// The door it started from; nil for the passkey made before.
    var door: StellarLandingDoor? {
        switch self {
        case .apple: .apple
        case .google: .google
        case .newPasskey, .passkeyFromAnotherDevice: .passkey
        case .existingPasskey: nil
        }
    }
}

/// Why a sign-in didn't go through, as Landing's error card says it.
enum StellarSignInIssue: Equatable {
    case apple, google, passkey, offline
    /// The passkey provider can't make a DyorHQ account (it lacks the PRF extension).
    case provider
    /// Apple's sign-in couldn't start (no Apple Account on this iPhone): the session's own text, already translated.
    case appleUnavailable(String)

    /// What `error` from `attempt` means: nil when the person only backed out of the system's sheet (said nothing
    /// about); no connection when the error, or one under it, is the device being offline; else the failure of the
    /// way in that was tried.
    static func classify(_ error: Error, attempt: StellarSignInAttempt) -> StellarSignInIssue? {
        if isUserCancellation(error) { return nil }
        if (error as? PasskeyCeremony.Failure) == .prfUnavailable { return .provider }
        if case .appleSignInUnavailable? = error as? SessionError { return .appleUnavailable(error.localizedDescription) }
        if isOffline(error) { return .offline }
        switch attempt {
        case .apple: return .apple
        case .google: return .google
        case .newPasskey, .existingPasskey, .passkeyFromAnotherDevice: return .passkey
        }
    }

    /// How deep the errors under an error are looked through.
    private static let underlyingDepth = 8

    /// Whether `error`, or an error under it (NSUnderlyingErrorKey, or Privy's wrapped authentication failure), is
    /// the device being offline.
    private static func isOffline(_ error: Error, depth: Int = 0) -> Bool {
        if FailureKind.of(error) == .offline { return true }
        guard depth < underlyingDepth else { return false }
        if let privy = error as? PrivyError, case .authenticationFailure(.failureDuringAuthentication(let underlying)) = privy.errorCode {
            return isOffline(underlying, depth: depth + 1)
        }
        if let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? Error {
            return isOffline(underlying, depth: depth + 1)
        }
        return false
    }
}

extension StellarSignInIssue {
    /// The card's text, wrapped by word in Korean.
    fileprivate var paragraph: Paragraph {
        switch message {
        case .localized(let resource): Paragraph(resource)
        case .worded(let text): Paragraph(verbatim: text)
        }
    }

    /// The text VoiceOver is told, in the app's language.
    fileprivate var spoken: String {
        switch message {
        case .localized(let resource): liteTr(resource)
        case .worded(let text): text
        }
    }

    /// A key of this table (or a shared one), or text the session has already put in the app's language.
    private enum Message {
        case localized(LocalizedStringResource)
        case worded(String)
    }

    private var message: Message {
        switch self {
        case .apple:
            .localized(LocalizedStringResource("Couldn't sign in with Apple. Nothing was sent. Try again, or choose another way.", table: "StellarOnboarding", comment: "Onboarding's first screen, above the sign-in buttons: signing in with Apple failed (the user didn't cancel it). Nothing was sent anywhere; the user can try again or pick another way in. Apple is never translated"))
        case .google:
            .localized(LocalizedStringResource("Couldn't sign in with Google. Nothing was sent. Try again, or choose another way.", table: "StellarOnboarding", comment: "Onboarding's first screen, above the sign-in buttons: signing in with Google failed (the user didn't cancel it). Nothing was sent anywhere; the user can try again or pick another way in. Google is never translated"))
        case .passkey:
            .localized(LocalizedStringResource("Couldn't use your passkey. Nothing was sent. Try again, or choose another way.", table: "StellarOnboarding", comment: "Onboarding's first screen, above the sign-in buttons: making or using the user's passkey failed (the user didn't cancel it). Nothing was sent anywhere; the user can try again or pick another way in"))
        case .offline:
            .localized(OnboardingCopy.offline)
        case .provider:
            .localized(LocalizedStringResource("This passkey provider can't make a DyorHQ account. Use Passwords on iOS 18 or later.", table: "StellarOnboarding", comment: "Onboarding's first screen, above the sign-in buttons: the app the user keeps passkeys in can't make a DyorHQ account (it lacks a passkey feature DyorHQ needs). Passwords is Apple's Passwords app, named as iOS names it in the language. DyorHQ is never translated"))
        case .appleUnavailable(let text):
            .worded(text)
        }
    }
}

// MARK: - The pinned column

/// Where Landing's column puts its parts below the accessibility text sizes, top down from the safe area's top: the
/// wordmark, the hero, the network line (its 44 pt target, the visible line 20 pt in its middle), the headline, the
/// descriptor, and the bottom group (the slot above the doors, the doors and More options) with its bottom at the
/// viewport's. The hero takes what is left; under 96 pt it goes, with the 24 pt gap above it. Only then can the column
/// be taller than the viewport, and scroll. Positions are in whole points. Pure, so a test pins the spec's numbers.
struct StellarLandingColumn: Equatable {
    let wordmarkY: CGFloat
    let heroY: CGFloat
    /// 0 while the hero is hidden.
    let heroHeight: CGFloat
    let networkY: CGFloat
    let headlineY: CGFloat
    let descriptorY: CGFloat
    let bottomY: CGFloat
    /// The viewport's height, or more when the parts need more.
    let height: CGFloat

    /// The wordmark to the hero, and the hero to the network line's target (24 pt to the visible line).
    static let wordmarkToHero = Space.group
    static let heroToNetwork = Space.close
    static let headlineToDescriptor = Space.tight
    static let descriptorToDoors = Space.group

    init(viewport: CGFloat, network: CGFloat, headline: CGFloat, descriptor: CGFloat, bottom: CGFloat) {
        let top = OnboardingLayout.wordmarkTop + OnboardingLayout.wordmark.height
        let below = network + headline + Self.headlineToDescriptor + descriptor + Self.descriptorToDoors + bottom
        let room = viewport - top - Self.wordmarkToHero - Self.heroToNetwork - below
        let showsHero = room >= OnboardingLayout.heroMinHeight
        let heroTop = (top + Self.wordmarkToHero).rounded()
        let heroSpan = showsHero ? room.rounded(.down) : 0
        let networkTop = showsHero ? heroTop + heroSpan + Self.heroToNetwork : (top + Self.heroToNetwork).rounded()
        let headlineTop = (networkTop + network).rounded()
        let descriptorTop = (headlineTop + headline + Self.headlineToDescriptor).rounded()
        let columnHeight = max(viewport, descriptorTop + descriptor + Self.descriptorToDoors + bottom)
        wordmarkY = OnboardingLayout.wordmarkTop.rounded()
        heroY = heroTop
        heroHeight = heroSpan
        networkY = networkTop
        headlineY = headlineTop
        descriptorY = descriptorTop
        bottomY = (columnHeight - bottom).rounded()
        height = columnHeight
    }
}

/// Lays out the pinned column's six parts, in this order: wordmark, hero, network line, headline, descriptor, bottom
/// group (`StellarLandingColumn`). Every part is centred within the 20 pt gutters; the hero is at most its artboard's
/// width.
private struct LandingColumnLayout: Layout {
    let viewport: CGFloat

    private enum Part: Int, CaseIterable {
        case wordmark, hero, network, headline, descriptor, bottom
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? OnboardingLayout.heroArtboard.width + 2 * Space.gutter
        guard subviews.count == Part.allCases.count else { return stackedSize(width: width, subviews: subviews) }
        return CGSize(width: width, height: column(width: width, subviews: subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == Part.allCases.count else { return placeStacked(in: bounds, subviews: subviews) }
        let inner = innerWidth(bounds.width)
        let column = column(width: bounds.width, subviews: subviews)
        let free = ProposedViewSize(width: inner, height: nil)
        func put(_ part: Part, y: CGFloat, size: CGSize) {
            subviews[part.rawValue].place(at: CGPoint(x: (bounds.midX - size.width / 2).rounded(), y: bounds.minY + y),
                                          anchor: .topLeading, proposal: ProposedViewSize(size))
        }
        put(.wordmark, y: column.wordmarkY, size: subviews[Part.wordmark.rawValue].sizeThatFits(free))
        put(.hero, y: column.heroY, size: CGSize(width: min(OnboardingLayout.heroArtboard.width, inner), height: column.heroHeight))
        let network = subviews[Part.network.rawValue].sizeThatFits(free)
        put(.network, y: column.networkY, size: CGSize(width: network.width, height: max(network.height, OnboardingLayout.touchTarget)))
        put(.headline, y: column.headlineY, size: subviews[Part.headline.rawValue].sizeThatFits(free))
        put(.descriptor, y: column.descriptorY, size: subviews[Part.descriptor.rawValue].sizeThatFits(free))
        put(.bottom, y: column.bottomY, size: subviews[Part.bottom.rawValue].sizeThatFits(free))
    }

    private func innerWidth(_ width: CGFloat) -> CGFloat {
        max(0, width - 2 * Space.gutter)
    }

    /// The column for these parts at this width, each part's height rounded up to a whole point.
    private func column(width: CGFloat, subviews: Subviews) -> StellarLandingColumn {
        let free = ProposedViewSize(width: innerWidth(width), height: nil)
        func height(_ part: Part) -> CGFloat { subviews[part.rawValue].sizeThatFits(free).height.rounded(.up) }
        return StellarLandingColumn(viewport: viewport, network: max(height(.network), OnboardingLayout.touchTarget),
                                    headline: height(.headline), descriptor: height(.descriptor), bottom: height(.bottom))
    }

    // Never expected (the column always has its six parts): stacked top down, so nothing is lost.
    private func stackedSize(width: CGFloat, subviews: Subviews) -> CGSize {
        let free = ProposedViewSize(width: innerWidth(width), height: nil)
        return CGSize(width: width, height: max(viewport, subviews.reduce(0) { $0 + $1.sizeThatFits(free).height }))
    }

    private func placeStacked(in bounds: CGRect, subviews: Subviews) {
        let free = ProposedViewSize(width: innerWidth(bounds.width), height: nil)
        var y = bounds.minY
        for subview in subviews {
            let size = subview.sizeThatFits(free)
            subview.place(at: CGPoint(x: (bounds.midX - size.width / 2).rounded(), y: y.rounded()), anchor: .topLeading, proposal: ProposedViewSize(size))
            y += size.height
        }
    }
}

/// The tagline's words in centred lines, each word whole on one line, wrapping where the next doesn't fit: `spacing`
/// between words, `lineGap` between lines.
private struct TaglineFlow: Layout {
    let spacing: CGFloat
    let lineGap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let lines = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let height = lines.reduce(0) { $0 + $1.height } + lineGap * CGFloat(max(0, lines.count - 1))
        let width = lines.map(\.width).max() ?? 0
        return CGSize(width: min(width, proposal.width ?? width), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for line in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.midX - line.width / 2
            for index in line.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x.rounded(), y: (y + (line.height - size.height) / 2).rounded()), proposal: .unspecified)
                x += size.width + spacing
            }
            y += line.height + lineGap
        }
    }

    private struct Line {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Line] {
        var lines: [Line] = [Line()]
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            var line = lines[lines.count - 1]
            if !line.indices.isEmpty, line.width + spacing + size.width > width {
                lines.append(Line())
                line = Line()
            }
            line.width += line.indices.isEmpty ? size.width : spacing + size.width
            line.height = max(line.height, size.height)
            line.indices.append(index)
            lines[lines.count - 1] = line
        }
        return lines
    }
}

// MARK: - Controls

/// One door: its glyph (a spinner in the door's label colour while it is busy) 8 pt before its label, centred as one
/// group; the label wraps and the door grows, never cut. While another sign-in is busy it dims and takes no touch; the
/// busy door keeps its label, says "Signing in" to VoiceOver and ignores touches (a second tap could only be refused).
private struct DoorButton: View {
    let door: StellarLandingDoor
    let isBusy: Bool
    let isDimmed: Bool
    let language: AppLanguage
    let action: () -> Void
    @ScaledMetric(relativeTo: .body) private var glyph: CGFloat = LandingMetrics.doorGlyph

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.tight) {
                glyphSlot
                    .frame(width: glyph, height: glyph)
                    .animation(OnboardingMotion.crossfade, value: isBusy)
                    .accessibilityHidden(true)
                doorLabel
            }
        }
        .buttonStyle(OnboardingButtonStyle(fill))
        .opacity(isDimmed ? OnboardingLayout.disabledOpacity : 1)
        .disabled(isDimmed)
        .allowsHitTesting(!isBusy)
        .accessibilityValue(isBusy ? Text("Signing in", tableName: "StellarOnboarding", comment: "Onboarding's first screen, VoiceOver: the value of the sign-in button that is working while Apple's, Google's or the passkey's own screen is up (the button keeps its label)") : Text(verbatim: ""))
        .accessibilityHint(door == .passkey ? Text("Uses your DyorHQ passkey on this iPhone, or makes a new one.", tableName: "StellarOnboarding", comment: "Onboarding's first screen, VoiceOver: the hint of Continue with a passkey, which signs in with a DyorHQ passkey already on this iPhone or, with none, makes a new passkey account. It names no passkey app, because the passkey may be kept in another one. DyorHQ is never translated") : Text(verbatim: ""))
    }

    @ViewBuilder private var glyphSlot: some View {
        if isBusy {
            ProgressView()
                .tint(labelColor)
                .transition(.opacity)
        } else {
            Group {
                switch door {
                case .apple: Image(systemName: "apple.logo").resizable()
                case .google: Image("GoogleG").resizable()
                case .email: Image(systemName: "envelope.fill").resizable()
                case .passkey: Image(systemName: "person.badge.key.fill").resizable()
                }
            }
            .scaledToFit()
            .transition(.opacity)
        }
    }

    @ViewBuilder private var doorLabel: some View {
        switch door {
        case .apple:
            Text("Continue with Apple", tableName: "StellarOnboarding", comment: "Onboarding's first screen: the button that signs in with the user's Apple Account (Sign in with Apple), in Apple's own wording for the language. Apple is never translated. The label wraps onto more lines, never cut")
        case .google:
            let label = liteTr(StellarLandingView.continueWithGoogle)
            Text(verbatim: label)
                .font(GoogleButtonFont.usesGoogleSans(label, language: language)
                      ? .custom(LandingMetrics.googleFont, size: LandingMetrics.googleFontSize, relativeTo: .body) : .body.weight(.medium))
        case .email:
            OnboardingCopy.text(OnboardingCopy.continueWithEmail)
        case .passkey:
            Text("Continue with a passkey", tableName: "StellarOnboarding", comment: "Onboarding's first screen: the main sign-in button, which signs in with a DyorHQ passkey already on this iPhone or, with none, makes a new passkey account (Face ID or Touch ID, no recovery phrase to write down); also the title of the choice shown after its passkey sheet was closed. The label wraps onto more lines, never cut. DyorHQ, Face ID and Touch ID are never translated")
        }
    }

    private var fill: OnboardingButtonStyle.Fill {
        switch door {
        case .apple: .apple
        case .google: .google
        case .email: .neutral
        case .passkey: .brand
        }
    }

    private var labelColor: Color {
        switch door {
        case .apple: OnboardingColor.appleLabel
        case .google: OnboardingColor.googleLabel
        case .email: OnboardingColor.textPrimary
        case .passkey: OnboardingColor.onBrandAct
        }
    }
}

/// The network line's press: dimmed while pressed, as a link is.
private struct NetworkLineStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? OnboardingLayout.pressedLinkOpacity : 1)
    }
}

/// What testnet means, in a popover under the network line: Surface, its title then two lines, at most 320 pt wide,
/// scrolling only when the text is taller than the screen allows. VoiceOver starts at its title; a tap outside or
/// Escape closes it. It keeps the system popover's own shape (its corner radius and arrow, which no presentation
/// modifier changes and a drawn edge can't follow), so it has no hairline edge: in dark mode the system's dimming of the
/// screen behind it sets it apart.
private struct NetworkPopover: View {
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.tight) {
                Text(verbatim: StellarChain.chainLabel)
                    .font(.headline)
                    .foregroundStyle(OnboardingColor.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($titleFocused)
                Paragraph(LocalizedStringResource("This version of DyorHQ runs on Stellar's test network.", table: "StellarOnboarding", comment: "Onboarding's first screen, the note the network line opens: this version of the app runs on Stellar's test network. DyorHQ and Stellar are never translated"))
                    .font(.subheadline)
                    .foregroundStyle(OnboardingColor.textSecondary)
                Paragraph(LocalizedStringResource("Test assets have no value, and Stellar resets testnet from time to time.", table: "StellarOnboarding", comment: "Onboarding's first screen, the note the network line opens, its second line: what the test network holds is worth nothing, and Stellar erases its test network now and then. Stellar is never translated"))
                    .font(.subheadline)
                    .foregroundStyle(OnboardingColor.textSecondary)
            }
            .frame(width: LandingMetrics.popoverWidth - 2 * Space.base, alignment: .leading)
            .padding(Space.base)
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationCompactAdaptation(.popover)
        .presentationBackground(OnboardingColor.surface)
        .onAppear { titleFocused = true }
    }
}

// MARK: - Landing's own sizes and timing

/// Landing's entrance (from launch only): when each part comes in, in seconds after Landing's first frame, and how far
/// it rises. More options only fades.
private enum LandingEntrance {
    static let network = 0.12
    static let headline = 0.18
    static let descriptor = 0.30
    static let doors = 0.42
    static let moreOptions = 0.54
    /// The network line and the descriptor; also the error card, which rises in and falls out.
    static let lineRise = Space.tight
    static let cardRise = Space.tight
    /// Each word of the tagline.
    static let wordRise = Space.close
    static let doorRise = Space.base
}

/// Sizes the spec gives Landing alone.
private enum LandingMetrics {
    /// The network line's info glyph, the error card's triangle and its close glyph, at the default text size; they
    /// scale with the text beside them.
    static let infoGlyph: CGFloat = 13
    static let errorGlyph: CGFloat = 17
    static let closeGlyph: CGFloat = 13
    /// The close glyph grows no larger than this, so it stays well inside its 44 pt target.
    static let closeGlyphLargest: CGFloat = 28
    /// A door's glyph slot at the default text size; it scales with the label.
    static let doorGlyph: CGFloat = 20
    /// The testnet popover's widest.
    static let popoverWidth: CGFloat = 320
    /// The tagline's extra line gap above Korean or Chinese text.
    static let taglineLineGapCJK: CGFloat = 2
    /// Google's branding: Google Sans Medium at 17 pt, relative to the body style (`GoogleButtonFont`).
    static let googleFont = "GoogleSans-Medium" // not localized: a font's PostScript name
    static let googleFontSize: CGFloat = 17
}
#endif
