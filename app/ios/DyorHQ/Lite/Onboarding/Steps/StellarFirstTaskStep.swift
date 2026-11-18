// Your first task (the approved "Trailhead" spec): testnet's test XLM, claimed once and worth nothing, on a card whose
// balance rolls from the account's real balance to the one read back from the ledger once the claim has landed. Later
// puts it off, and Home keeps the offer. A claim waits only through cancellation-safe pauses, and nothing it started
// runs once the step has left. Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import Observation
import StellarKit
import SwiftUI

/// The first task's own sizes, in points, at the default text size (the spec's balance card). Spacing comes from
/// `Space`, and every size here grows with the text style named beside it.
private enum FirstTaskMetrics {
    /// The "XLM" disc, which grows with the caption inside it.
    static let disc: CGFloat = 36
    /// The balance, SF Rounded bold, which grows with Large Title.
    static let figure: CGFloat = 48
    /// A compact balance that still doesn't fit shrinks to no less than this share of its size.
    static let figureMinScale: CGFloat = 0.5
    /// The Received check, which grows with the footnote beside it.
    static let receivedGlyph: CGFloat = 16
    /// The Received row's least height: laid out from the start, so the card never changes height.
    static let receivedRow: CGFloat = 18
}

/// The first task's text that is shown in more than one way (on screen and to VoiceOver), each with its one literal.
private enum FirstTaskText {
    static var body: LocalizedStringResource {
        LocalizedStringResource("Get test XLM to try Swap, Earn, Launch and Disperse. You can get it once, now or later from Home.", table: "StellarOnboarding", comment: "Onboarding's first task, under its title: what the free test XLM is for, and that each address can get it once, now or later from Home. XLM is never translated; Swap, Earn, Launch and Disperse are the app's features, named as its tabs name them")
    }

    static var noValue: LocalizedStringResource {
        LocalizedStringResource("Test XLM has no value.", table: "StellarOnboarding", comment: "Onboarding's first task, on the balance card under the test XLM balance: test XLM is worth nothing. XLM is never translated")
    }

    static var still: LocalizedStringResource {
        LocalizedStringResource("Testnet can be slow. Still waiting for an answer.", table: "StellarOnboarding", comment: "Onboarding's first task, shown and read by VoiceOver when getting the test XLM has had no answer for several seconds. Testnet is Stellar's test network. Not a timer or an estimate")
    }

    static var received: LocalizedStringResource {
        LocalizedStringResource("Test XLM received.", table: "StellarOnboarding", comment: "VoiceOver announcement when the free test XLM has arrived in the account. XLM is never translated")
    }
}

/// Why a claim of test XLM didn't land, as the first task says it, and what its button offers then.
enum StellarClaimIssue: Equatable {
    /// This address claimed its test XLM before (`faucet_used`): Continue.
    case already
    /// Testnet's Friendbot didn't send it (`friendbot_failed`, or a refusal this build doesn't know): Try again.
    case failed
    /// Friendbot didn't answer in time (`friendbot_slow`), or the claim, its read-back included, didn't land by its
    /// deadline: Try again.
    case slow
    /// There is no faucet here (`no_friendbot`, `testnet_only`): Continue, and Home offers it later.
    case unavailable
    /// No connection: Try again.
    case offline
    /// Too many tries in a short time (`rate_limited`): Try again.
    case tooMany

    /// The issue `error` means. A refusal is told by the server's code, never by its English message.
    static func classify(_ error: Error) -> StellarClaimIssue {
        if let refusal = error as? LiteAPIError {
            switch refusal {
            case .server(_, let code, _, _):
                switch code {
                case "faucet_used": return .already
                case "friendbot_failed": return .failed
                case "friendbot_slow": return .slow
                case "no_friendbot", "testnet_only": return .unavailable
                case "rate_limited": return .tooMany
                default: return .failed
                }
            case .transport: return .offline
            case .notSignedIn, .decoding: return .failed
            }
        }
        if let failure = error as? LiteSession.Failure {
            switch failure {
            case .offline: return .offline
            // Renewing the session before the claim was refused for too many tries.
            case .rateLimited: return .tooMany
            default: return .failed
            }
        }
        return FailureKind.of(error) == .offline ? .offline : .failed
    }

    /// Whether `error` stopped the claim rather than refused it: the step left (its task was cancelled), or the user
    /// closed a prompt the claim needed (a passkey's, App Lock's). Nothing is said about it, and the claim can be made
    /// again.
    static func isCancellation(_ error: Error) -> Bool {
        (error as? LiteSession.Failure) == .cancelled || FailureKind.of(error) == .cancelled
    }

    /// Whether the step goes on from here (Continue): the claim was made before, or can't be made here.
    var continues: Bool {
        self == .already || self == .unavailable
    }

    /// Whether Later goes: it would record the test XLM as skipped and say Home still offers it, which isn't true of an
    /// address that already claimed it (`already`), and Continue says the same as Later where there is no faucet
    /// (`unavailable`).
    var hidesLater: Bool {
        continues
    }

    /// What the step says about it.
    var message: LocalizedStringResource {
        switch self {
        case .already:
            LocalizedStringResource("You already got test XLM for this address.", table: "StellarOnboarding", comment: "Onboarding's first task, an error: this Stellar address claimed its free test XLM before (each address can only once). The button then reads Continue. XLM is never translated")
        case .failed:
            LocalizedStringResource("Testnet didn't send the test XLM. Try again.", table: "StellarOnboarding", comment: "Onboarding's first task, an error: Stellar's test network didn't send the free test XLM. Testnet is Stellar's test network. XLM is never translated")
        case .slow:
            LocalizedStringResource("Testnet is slow right now. Try again in a minute.", table: "StellarOnboarding", comment: "Onboarding's first task, an error: Stellar's test network didn't answer in time, or the test XLM hasn't shown in the balance yet. Testnet is Stellar's test network")
        case .unavailable:
            LocalizedStringResource("Test XLM isn't available right now. You can get it later from Home.", table: "StellarOnboarding", comment: "Onboarding's first task, an error: the free test XLM can't be claimed here now; Home offers it later. The button then reads Continue. XLM is never translated")
        case .offline: OnboardingCopy.offline
        case .tooMany: OnboardingCopy.tooMany
        }
    }
}

/// One claim of test XLM, through to the ledger. The faucet can answer before its merge into the account has landed
/// (the server reads the account again either way), so the claim counts as received only once the account's XLM, read
/// back, is above what it was: read again `claimPollInterval` apart, `claimPolls` times at most. The whole claim, the
/// faucet's call and every read after it, has `window` from its start at the tap: at that deadline it ends as `slow`,
/// and the call still under way is cancelled, however slow the faucet or a read is.
enum StellarClaimRun {
    enum Outcome: Equatable {
        /// The account's XLM, in stroops, read back above the balance before the claim.
        case received(Int64)
        /// Refused, failed, or not received by the deadline (`slow`).
        case issue(StellarClaimIssue)
        /// Cancelled, or a prompt the claim needed was closed: nothing to say.
        case stopped
    }

    /// How long a claim has from the tap, the faucet's call included.
    static var window: Duration { OnboardingTiming.claimPollInterval * OnboardingTiming.claimPolls }

    /// Claims through `session`, whose XLM was `before` (stroops). The deadline is set as the claim starts, before the
    /// faucet is called, and the claim races it: the first to end is the outcome, and the other is cancelled, never
    /// waited for. `pause` waits between reads, `expire` waits until the deadline (true once it came, false when
    /// cancelled first) and `clock` tells the time: a test's stand-ins. Once the deadline has passed no new read begins.
    @MainActor
    static func run(_ session: StellarSetupDriving, before: Int64,
                    pause: @escaping (Duration) async -> Bool = OnboardingTiming.pause,
                    expire: @escaping (ContinuousClock.Instant) async -> Bool = StellarClaimRun.wait(until:),
                    clock: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }) async -> Outcome {
        let deadline = clock() + window
        let (answers, answer) = AsyncStream.makeStream(of: Outcome.self)
        let claim = Task { @MainActor in
            answer.yield(await claimAndReadBack(session, before: before, deadline: deadline, pause: pause, clock: clock))
        }
        let timer = Task { @MainActor in
            if await expire(deadline) { answer.yield(.issue(.slow)) }
        }
        // The first to answer; none when the step left first (this task was cancelled).
        var first = answers.makeAsyncIterator()
        let outcome = await first.next()
        claim.cancel()
        timer.cancel()
        answer.finish()
        guard let outcome, !Task.isCancelled else { return .stopped }
        return outcome
    }

    /// Waits until `deadline`. False when the task was cancelled before it came.
    static func wait(until deadline: ContinuousClock.Instant) async -> Bool {
        do {
            try await Task.sleep(until: deadline, clock: .continuous)
            return !Task.isCancelled
        } catch {
            return false
        }
    }

    /// The faucet's call, then reads of the account until its XLM is above `before`: `claimPolls` at most, and none
    /// begun once `deadline` has passed or the claim was cancelled.
    @MainActor
    private static func claimAndReadBack(_ session: StellarSetupDriving, before: Int64, deadline: ContinuousClock.Instant,
                                         pause: (Duration) async -> Bool,
                                         clock: () -> ContinuousClock.Instant) async -> Outcome {
        guard !Task.isCancelled else { return .stopped }
        do {
            try await session.claimTestXLM()
        } catch {
            if Task.isCancelled || StellarClaimIssue.isCancellation(error) { return .stopped }
            return .issue(StellarClaimIssue.classify(error))
        }
        var now = session.xlmBalance ?? 0
        var reads = 0
        while now <= before && reads < OnboardingTiming.claimPolls && clock() < deadline && !Task.isCancelled {
            guard await pause(OnboardingTiming.claimPollInterval) else { return .stopped }
            await session.readAccount()
            now = session.xlmBalance ?? 0
            reads += 1
        }
        guard !Task.isCancelled else { return .stopped }
        return now > before ? .received(now) : .issue(.slow)
    }
}

/// The first task's own state, kept by the steps' host: the claim under way and its outcome, the still-waiting line,
/// and the balance the card shows. Its claim is cancelled when the step leaves (`stop`), and it starts over for another
/// account's session (`adopt`).
@MainActor
@Observable
final class StellarFirstTaskState {
    /// What the step's primary button does.
    enum Action: Hashable {
        /// Get N test XLM.
        case claim
        /// Getting test XLM…, busy.
        case claiming
        /// The last claim failed in a way trying again can help.
        case tryAgain
        /// The test XLM arrived, was claimed before, or can't be claimed here.
        case continueOn
    }

    /// A claim is under way: from the tap until the balance read back settles it.
    var claiming = false
    /// Why the last claim didn't land; nil while none has failed.
    var issue: StellarClaimIssue?
    /// The test XLM arrived: the balance read back rose.
    var received = false
    /// The claim has had no answer for `OnboardingTiming.slowClaim`: the still-waiting line shows.
    var still = false
    /// The XLM the card shows, in stroops: the account's when the step came on (and as it is read while nothing is
    /// claimed), then the balance read back once the claim landed.
    var displayed: Int64?
    /// The claim under way.
    @ObservationIgnored private(set) var work: Task<Void, Never>?
    /// The session this state is for.
    @ObservationIgnored private var owner: ObjectIdentifier?

    init() {}

    /// The primary button's action.
    var action: Action {
        if received || issue?.continues == true { return .continueOn }
        if issue != nil { return .tryAgain }
        return claiming ? .claiming : .claim
    }

    /// Whether Later is hidden (its slot kept, so the primary never moves).
    var laterHidden: Bool {
        received || issue?.hidesLater == true
    }

    /// The step is on screen for `session`, whose XLM is `balance`. For another account's session (a host kept across
    /// accounts), a claim under way is cancelled and everything starts over.
    func adopt(_ session: AnyObject, balance: Int64?) {
        let id = ObjectIdentifier(session)
        if owner != id {
            work?.cancel()
            work = nil
            owner = id
            claiming = false
            issue = nil
            received = false
            still = false
            displayed = nil
        }
        if displayed == nil { displayed = balance ?? 0 }
    }

    /// The step left: the claim under way is cancelled, and nothing it would have done afterwards happens.
    func stop() {
        work?.cancel()
        work = nil
        claiming = false
        still = false
    }

    /// Claims the test XLM through `session` for the account `model` holds, once at a time. Received only once the
    /// balance read back rose (`StellarClaimRun`): then the figure rolls to it, Received shows, the track fills its
    /// waypoint and VoiceOver hears it. Otherwise the issue shows, is announced, and the button offers what helps.
    /// `pause` waits between reads of the account (a test's stand-in).
    func claim(_ session: StellarSetupDriving, model: StellarOnboardingModel, reduceMotion: Bool,
               pause: @escaping (Duration) async -> Bool = OnboardingTiming.pause) {
        guard !claiming, !received, model.phase == .firstTask else { return }
        let before = session.xlmBalance ?? 0
        claiming = true
        withAnimation(OnboardingMotion.crossfade) {
            issue = nil
            still = false
        }
        work?.cancel()
        work = Task { await self.settle(session, model: model, before: before, reduceMotion: reduceMotion, pause: pause) }
    }

    /// Continue: on to Ready. Where test XLM isn't available, none was received or claimed, so its waypoint is ringed
    /// as after Later, but nothing was put off: Ready's skipped line, which follows Later only, stays off. Otherwise the
    /// test XLM arrived or was claimed before.
    func goOn(_ model: StellarOnboardingModel) {
        if issue == .unavailable { model.firstTaskUnavailable() } else { model.firstTaskDone() }
    }

    /// The claim's run and what follows it. A cancelled run does nothing more: whatever cancelled it (`stop`, `adopt`)
    /// has already reset the state.
    private func settle(_ session: StellarSetupDriving, model: StellarOnboardingModel, before: Int64, reduceMotion: Bool,
                        pause: @escaping (Duration) async -> Bool) async {
        // The still-waiting line, only after a real request has been open that long.
        let slow = Task { @MainActor [weak self] in
            guard await OnboardingTiming.pause(OnboardingTiming.slowClaim), let self, self.claiming, model.phase == .firstTask else { return }
            withAnimation(OnboardingMotion.crossfade) { self.still = true }
            OnboardingAnnounce.polite(liteTr(FirstTaskText.still))
        }
        let outcome = await withTaskCancellationHandler {
            await StellarClaimRun.run(session, before: before, pause: pause)
        } onCancel: {
            slow.cancel()
        }
        slow.cancel()
        guard !Task.isCancelled else { return }
        guard model.phase == .firstTask else {
            claiming = false
            still = false
            return
        }
        switch outcome {
        case .received(let balance):
            // The roll: the figure goes from the old real balance to the new one (a crossfade with Reduce Motion), and
            // Received fades in, in one movement.
            withAnimation(OnboardingMotion.settle(reduceMotion)) {
                displayed = balance
                received = true
                claiming = false
                still = false
            }
            model.receivedTestXLM()
            Haptics.success()
            OnboardingAnnounce.polite(liteTr(FirstTaskText.received))
        case .issue(let found):
            // The account was read again whatever the answer: the card shows what the ledger holds now, at once (the
            // figure rolls only for a claim that landed).
            if let balance = session.xlmBalance { displayed = balance }
            withAnimation(OnboardingMotion.crossfade) {
                issue = found
                claiming = false
                still = false
            }
            Haptics.error()
            OnboardingAnnounce.urgent(liteTr(found.message))
        case .stopped:
            withAnimation(OnboardingMotion.crossfade) {
                claiming = false
                still = false
            }
        }
    }
}

/// The first task's content: the title, what test XLM is for, the balance card, and the status line below it (why a
/// claim didn't land, or that testnet is still answering).
struct StellarFirstTaskContent: View {
    let lite: LiteSession
    let model: StellarOnboardingModel
    let state: StellarFirstTaskState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .largeTitle) private var figureSize: CGFloat = FirstTaskMetrics.figure
    @ScaledMetric(relativeTo: .caption) private var discSize: CGFloat = FirstTaskMetrics.disc
    @ScaledMetric(relativeTo: .footnote) private var receivedGlyph: CGFloat = FirstTaskMetrics.receivedGlyph
    @State private var appeared = false

    init(lite: LiteSession, model: StellarOnboardingModel, state: StellarFirstTaskState) {
        self.lite = lite
        self.model = model
        self.state = state
    }

    var body: some View {
        let shift = OnboardingLayout.stepShift
        let value = state.displayed ?? lite.xlmBalance ?? 0
        VStack(alignment: .leading, spacing: 0) {
            Text("Your first task", tableName: "StellarOnboarding", comment: "Onboarding: the title of the step where the user claims free test XLM on Stellar's test network. XLM is never translated")
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(OnboardingColor.textPrimary)
                .accessibilityAddTraits(.isHeader)
                .onboardingEntrance(appeared, dx: shift)
            Paragraph(FirstTaskText.body)
                .font(.body)
                .foregroundStyle(OnboardingColor.textSecondary)
                .padding(.top, Space.tight)
                .onboardingEntrance(appeared, dx: shift, delay: OnboardingTiming.stagger)
            card(value)
                .padding(.top, Space.group)
                .onboardingEntrance(appeared, dx: shift, delay: 2 * OnboardingTiming.stagger)
            status
        }
        .onAppear {
            state.adopt(lite, balance: lite.xlmBalance)
            appeared = true
        }
        .onChange(of: ObjectIdentifier(lite)) { _, _ in state.adopt(lite, balance: lite.xlmBalance) }
        // The account read again while nothing is claimed: the card follows the ledger, without the roll (that is the
        // claim's alone, once its balance has been read back).
        .onChange(of: lite.xlmBalance) { _, balance in
            guard let balance, !state.claiming, !state.received else { return }
            state.displayed = balance
        }
    }

    /// The balance card: the XLM disc, its label and the Testnet badge; the balance; that it has no value; and the
    /// Received row, laid out from the start. VoiceOver reads it as one element with the final balance only.
    private func card(_ value: Int64) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            // One line, never broken inside the number: the full figure, else the compact one, else the compact one
            // scaled down.
            ViewThatFits(in: .horizontal) {
                figure(StellarFormat.units(value), value: value).fixedSize()
                figure(StellarFormat.units(value, compact: true), value: value).fixedSize()
                figure(StellarFormat.units(value, compact: true), value: value)
                    .lineLimit(1)
                    .minimumScaleFactor(FirstTaskMetrics.figureMinScale)
            }
            // The roll is the landed claim's alone: any other change of the figure (the account read while nothing is
            // claimed, a refused claim's read-back, another account's balance) shows at once, whatever animation is
            // running around it.
            .transaction(value: value) { transaction in
                if !state.received { transaction.animation = nil }
            }
            .padding(.top, Space.close)
            Paragraph(FirstTaskText.noValue)
                .font(.footnote)
                .foregroundStyle(OnboardingColor.textSecondary)
                .padding(.top, Space.hair)
            receivedRow
                .padding(.top, Space.close)
        }
        .padding(Space.base)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onboardingCard()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Test XLM balance, \(StellarFormat.units(value)) XLM. Testnet. Test XLM has no value.", tableName: "StellarOnboarding", comment: "VoiceOver, onboarding's first task: the balance card read as one. %@ is the account's test XLM balance, formatted for the language. Testnet is Stellar's test network. XLM is never translated"))
    }

    /// The card's header: one row, or stacked at the accessibility sizes (the badge under the label).
    @ViewBuilder
    private var header: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: Space.tight) {
                disc
                cardLabel
                OnboardingTestnetBadge()
            }
        } else {
            HStack(spacing: Space.tight) {
                disc
                cardLabel
                Spacer(minLength: 0)
                OnboardingTestnetBadge()
            }
        }
    }

    /// "XLM" in a ringed disc: an asset code, never a logo, never translated.
    private var disc: some View {
        Text(verbatim: "XLM")
            .font(.caption.weight(.semibold))
            .foregroundStyle(OnboardingColor.textPrimary)
            .lineLimit(1)
            .fixedSize()
            .frame(width: discSize, height: discSize)
            .background(OnboardingColor.canvas, in: Circle())
            .overlay(Circle().strokeBorder(OnboardingColor.controlBorder, lineWidth: OnboardingLayout.hairlineWidth))
    }

    private var cardLabel: some View {
        Text("Test XLM balance", tableName: "StellarOnboarding", comment: "Onboarding's first task: the label of the card showing the account's test XLM balance. XLM is never translated")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(OnboardingColor.textSecondary)
    }

    /// The balance as a figure: monospaced digits, so a roll never jitters the width; a crossfade with Reduce Motion.
    private func figure(_ digits: String, value: Int64) -> some View {
        Text(verbatim: digits)
            .font(.system(size: figureSize, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(OnboardingColor.textPrimary)
            .contentTransition(reduceMotion ? .opacity : .numericText(value: Double(value)))
    }

    /// "Received" with its check: always laid out, seen only once the test XLM arrived.
    private var receivedRow: some View {
        HStack {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: receivedGlyph))
                .foregroundStyle(OnboardingColor.positive)
            Text("Received", tableName: "StellarOnboarding", comment: "Onboarding's first task, beside a check on the balance card: the test XLM arrived in the account")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(OnboardingColor.textPrimary)
        }
        .frame(minHeight: FirstTaskMetrics.receivedRow)
        .opacity(state.received ? 1 : 0)
    }

    /// Why the claim didn't land, or the still-waiting line; nothing otherwise.
    @ViewBuilder
    private var status: some View {
        if let issue = state.issue {
            InlineError(message: issue.message)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, Space.base)
                .transition(.opacity)
        } else if state.still {
            Paragraph(FirstTaskText.still)
                .font(.footnote)
                .foregroundStyle(OnboardingColor.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, Space.base)
                .transition(.opacity)
        }
    }
}

/// The first task's dock: Get N test XLM (busy while claiming), then Continue or Try again as the outcome calls for,
/// with Later below until the test XLM arrived or can't be put off truthfully.
struct StellarFirstTaskDock: View {
    let lite: LiteSession
    let model: StellarOnboardingModel
    let state: StellarFirstTaskState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(lite: LiteSession, model: StellarOnboardingModel, state: StellarFirstTaskState) {
        self.lite = lite
        self.model = model
        self.state = state
    }

    var body: some View {
        let action = state.action
        let laterHidden = state.laterHidden
        OnboardingDock {
            OnboardingPrimaryButton(primaryTitle(action), titleID: AnyHashable(action), isBusy: action == .claiming,
                                    haptic: action == .claiming ? .none : .commit) {
                act()
            }
        } secondary: {
            OnboardingLinkButton(Text("Later", tableName: "StellarOnboarding", comment: "Onboarding's first task: skips getting the test XLM for now (Home still offers it)")) {
                skip()
            }
            .accessibilityHint(Text("Skips test XLM. Home still offers it.", tableName: "StellarOnboarding", comment: "VoiceOver hint on Later, on onboarding's first task: it skips getting the free test XLM, which Home still offers. XLM is never translated"))
            .disabled(state.claiming || laterHidden)
            .opacity(laterHidden ? 0 : 1)
            .accessibilityHidden(laterHidden)
            .animation(OnboardingMotion.crossfade, value: laterHidden)
        }
        .onAppear { state.adopt(lite, balance: lite.xlmBalance) }
        .onChange(of: ObjectIdentifier(lite)) { _, _ in state.adopt(lite, balance: lite.xlmBalance) }
        // The step left: its claim stops here, and nothing it started runs afterwards.
        .onDisappear { state.stop() }
    }

    private func primaryTitle(_ action: StellarFirstTaskState.Action) -> Text {
        switch action {
        case .claim:
            // The amount is the server's config, never written here.
            Text("Get \(StellarFunding.grant(lite.testXLMAmount ?? "")) test XLM", tableName: "StellarOnboarding", comment: "Onboarding's first task, its button: claims the free test XLM Stellar's test network gives each address once. %@ is the amount from the server's config, formatted for the language. XLM is never translated [tight]")
        case .claiming:
            Text("Getting test XLM…", tableName: "StellarOnboarding", comment: "Onboarding's first task, its button while the free test XLM is being claimed, beside a spinner. XLM is never translated")
        case .tryAgain:
            OnboardingCopy.text(OnboardingCopy.tryAgain)
        case .continueOn:
            OnboardingCopy.text(OnboardingCopy.continueLabel)
        }
    }

    /// The primary's tap, as the state reads at that moment.
    private func act() {
        switch state.action {
        case .claim, .tryAgain: state.claim(lite, model: model, reduceMotion: reduceMotion)
        case .claiming: break
        case .continueOn: state.goOn(model)
        }
    }

    /// Later: never while a claim is under way, nor where it is hidden.
    private func skip() {
        guard !state.claiming, !state.laterHidden else { return }
        model.skipFirstTask()
    }
}
#endif
