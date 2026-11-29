// Onboarding's state (docs/DESIGN-stellar-native.md §2.5, the approved "Trailhead" spec): which screen is on, what
// drives the account's real setup, how each row of the setup checklist reads the session, why a setup stopped and what
// its button does about it, and the progress track. No timer stands in for a request: every row completes from what
// the session read or sent. Internal builds only (STELLAR_LITE).
#if STELLAR_LITE
import DyorKit
import DyorLite
import Foundation
import Observation
import StellarKit

/// The account's Stellar session as onboarding drives it: `LiteSession`, or a test's stand-in.
@MainActor
protocol StellarSetupDriving: AnyObject {
    var state: LiteSession.State { get }
    /// The setup as the phone priced it: DyorHQ's to pay, read from the plan's own transactions once built.
    var setupFee: PlanFees? { get }
    /// The account as the server last read it: nil until read.
    var accountExists: Bool? { get }
    /// Whether USDC is enabled on the account, as last read.
    var usdcEnabled: Bool { get }
    /// The account's XLM, in stroops, as last read; nil until read.
    var xlmBalance: Int64? { get }
    /// Whether the account may still claim testnet's test XLM (Friendbot's grant, once per address).
    var canClaimTestXLM: Bool { get }
    /// That grant, in XLM, as the server's config says it ("10000"), or else the account's own read of it; nil off
    /// testnet or until read.
    var testXLMAmount: String? { get }
    /// The account's Stellar address (G…), once known.
    var address: String? { get }
    func run() async
    func setUp(invite code: String?) async
    func retry() async
    func claimTestXLM() async throws
    /// Reads the account again (the server's view of the ledger).
    func readAccount() async
    /// How the run's first read found the account, before anything was written (`LiteSession.ledgerStart`).
    var ledgerStart: LiteSession.LedgerStart { get }
}

extension LiteSession: StellarSetupDriving {
    var accountExists: Bool? { store?.account?.exists }
    var usdcEnabled: Bool { store?.account.map(Self.usdcIsEnabled) ?? false }
    var xlmBalance: Int64? { store?.account?.balances.first { $0.asset == "XLM" }.flatMap { Int64($0.balance) } }
    var canClaimTestXLM: Bool { store?.canClaimFriendbot ?? false }
    var testXLMAmount: String? { store?.config?.faucet?.amount ?? store?.account?.firstFunding?.faucet?.amount }

    func claimTestXLM() async throws {
        guard let store else { throw LiteSession.Failure.keyNotOnDevice }
        try await store.faucet()
    }

    func readAccount() async { await store?.refreshAccount() }

    private nonisolated static func usdcIsEnabled(_ account: AccountView) -> Bool {
        account.exists && (account.balances.first { $0.asset == "USDC" }?.enabled ?? false)
    }
}

/// Where onboarding is, and the account it is for once it is past signing in: the step on screen, how the account
/// signed in (for the Signed in card), the test XLM step's outcome (for the track), the account it finished for (so the
/// departing screen stays Ready while it fades), and Import's typed phrase and key, which nothing keeps.
@MainActor
@Observable
final class StellarOnboardingModel {
    enum Phase: Equatable {
        /// The first screen: the doors (Apple, Google, email, a passkey) and More options.
        case landing
        /// The account's setup, row by row.
        case settingUp
        /// Testnet's first task: claim the test XLM.
        case firstTask
        /// The account is ready: Enter DyorHQ.
        case ready
    }

    /// What Import was given: a recovery phrase or a secret key.
    enum ImportKind: Equatable, Sendable {
        case phrase, secretKey
    }

    /// The screen on after signing in. Before that, onboarding is on its landing screen whatever this says.
    private(set) var phase: Phase = .landing
    /// The account whose onboarding stays on screen once its setup has finished (first task, ready), until Enter.
    private(set) var holding: Address?
    /// How the account just signed in, for the "Signed in with …" card when Setting up comes on. A watched address
    /// never signs in.
    private(set) var connected: Session.Method?
    /// The account the user entered the app with (Enter DyorHQ): its departing screen stays Ready while it fades.
    private(set) var enteredOwner: Address?
    /// Whether the user has entered the app from Ready.
    var entered: Bool { enteredOwner != nil }
    /// Whether the setup offered the first task (testnet, a claim still open, an amount known).
    private(set) var testXLMOffered = false
    /// Whether the first task was put off (Later).
    private(set) var testXLMSkipped = false
    /// Whether the first task ended because test XLM wasn't available (Continue after the claim was refused): the
    /// track rings its waypoint as after Later, but nothing was put off, so Ready doesn't say it was skipped.
    private(set) var testXLMUnavailable = false
    /// Whether the test XLM arrived.
    private(set) var testXLMReceived = false
    /// What Import was last given; read for an account through `importKind(for:)`.
    var importKind: ImportKind?
    /// Import's recovery phrase as typed. Memory only, wiped on background, after a hand-off and on reset.
    var phraseBuffer = ""
    /// Import's secret key as typed. Memory only, wiped like the phrase.
    var secretKeyBuffer = ""
    /// Whether the app's going to the background wiped what was typed (Import says so until the user types again).
    private(set) var importCleared = false
    /// The account the import signed in, so `importKind` is read for that account only.
    private var importOwner: Address?

    /// Whether onboarding shows for `account`: while it isn't set up on this iPhone, and after its setup until the user
    /// enters the app.
    func shows(for account: Session.Account) -> Bool {
        _ = letGo // observed: `returned(owner:)` changes it, so the root resolves again
        return holding == account.address || !StellarSessions.isSetUp(account)
    }

    /// Bumped when onboarding lets a returning account go. The setup's flag lives in UserDefaults, which SwiftUI doesn't
    /// observe, and `holding` is often nil already, so `shows(for:)` reads this to make the root draw again.
    private(set) var letGo = 0

    /// The step to show for `owner`, the account signed in: its own step while onboarding holds it or it just entered
    /// (Ready, while the screen fades), else Setting up. Never a step recorded for another account.
    func screen(for owner: Address?) -> Phase {
        guard let owner, holding == owner || enteredOwner == owner else { return .settingUp }
        return phase == .landing ? .settingUp : phase
    }

    /// Setting up has come on for `owner`: onboarding stays on screen for it until the user enters the app. For the
    /// account already held, nothing changes; for another, the steps start over. How it signed in (`connected`, the
    /// import's kind) is the sign-in that just happened, and stays.
    func began(for owner: Address) {
        guard holding != owner else { return }
        holding = owner
        phase = .settingUp
        enteredOwner = nil
        testXLMOffered = false
        testXLMSkipped = false
        testXLMUnavailable = false
        testXLMReceived = false
    }

    /// The setup finished: the first task when it is offered (`canClaim`), else Ready. Once, from Setting up. A
    /// `returning` account (on the ledger before this setup: it only needed USDC, or its read came late) goes
    /// straight to its app instead, with no first task and no Ready.
    func setUpFinished(canClaim: Bool, returning: Bool = false) {
        guard phase == .settingUp else { return }
        if returning {
            finish()
            return
        }
        testXLMOffered = canClaim
        phase = canClaim ? .firstTask : .ready
    }

    /// A returning account (set up on the ledger already, found so before any of its setup showed): straight to its
    /// app, with no Setting up, first task or Ready, and without the settle of a user entering from Ready. The root reads
    /// the setup's flag from UserDefaults, which SwiftUI doesn't observe, so this changes observed state for it to draw
    /// again.
    func returned(owner: Address) {
        holding = nil
        connected = nil
        letGo &+= 1
    }

    /// The account's setup was found gone from the ledger (a testnet reset) and its session forgot it
    /// (`LiteSession.forgetSetUpIfGone`): the root draws again, and onboarding runs the setup.
    func setUpGone() {
        letGo &+= 1
    }

    /// The first task is done: Ready.
    func firstTaskDone() {
        if phase == .firstTask { phase = .ready }
    }

    /// Test XLM wasn't available, and the user went on: Ready, as `firstTaskDone`, with its waypoint ringed as not
    /// received. Not a skip: Ready's skipped line follows Later only.
    func firstTaskUnavailable() {
        guard phase == .firstTask else { return }
        testXLMUnavailable = true
        phase = .ready
    }

    /// The test XLM arrived: the track fills its waypoint.
    func receivedTestXLM() {
        if phase == .firstTask { testXLMReceived = true }
    }

    /// The first task was put off (Later): Ready, with its waypoint ringed as skipped.
    func skipFirstTask() {
        guard phase == .firstTask else { return }
        testXLMSkipped = true
        phase = .ready
    }

    /// Enter DyorHQ: onboarding lets the account go and the app comes on. The step stays Ready, for this account only
    /// (`screen(for:)`), so the screen fading out doesn't flicker.
    func finish() {
        if let holding { enteredOwner = holding }
        holding = nil
        connected = nil
    }

    /// When Continue with email last sent a code, per address (trimmed, any case). Kept here, not on the screen, so the
    /// resend countdown outlives it: Back and the email door again go back to the code already sent. Not cleared by a
    /// sign-out, since it belongs to the address, not an account.
    private var emailCodesSent: [String: Date] = [:]

    /// A code just went to `address`.
    func noteEmailCodeSent(to address: String, at time: Date = .now) {
        emailCodesSent[Self.emailKey(address)] = time
    }

    /// The code sent to `address` is spent (Privy took it): another may be sent at once.
    func forgetEmailCode(to address: String) {
        emailCodesSent[Self.emailKey(address)] = nil
    }

    /// When another code may go to `address`, while it must still wait; nil once it may.
    func emailCodeResendAt(_ address: String, now: Date = .now) -> Date? {
        guard let sent = emailCodesSent[Self.emailKey(address)] else { return nil }
        let until = sent.addingTimeInterval(TimeInterval(OnboardingTiming.resendSeconds))
        return until > now ? until : nil
    }

    private static func emailKey(_ address: String) -> String {
        address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Signed out: onboarding starts over, with nothing of the last account and nothing typed kept.
    func reset() {
        phase = .landing
        holding = nil
        connected = nil
        enteredOwner = nil
        testXLMOffered = false
        testXLMSkipped = false
        testXLMUnavailable = false
        testXLMReceived = false
        importKind = nil
        importOwner = nil
        wipeImportBuffers(becauseBackground: false)
        importCleared = false
    }

    /// An account signed in from onboarding, with `method`: the card's method (a watched address isn't one), and for an
    /// import, the account the import's kind belongs to. Nothing typed is wiped here: the container does that once the
    /// hand-off has finished.
    func signedIn(_ method: Session.Method, owner: Address) {
        if method != .watchOnly { connected = method }
        if method == .imported {
            importOwner = owner
        } else {
            importKind = nil
            importOwner = nil
        }
    }

    /// The account's app came on: the Signed in card has nothing left to say.
    func enteredShell() {
        connected = nil
    }

    /// What Import was given for `owner`'s sign-in; nil for any other account, or a sign-in that wasn't an import.
    func importKind(for owner: Address?) -> ImportKind? {
        owner != nil && owner == importOwner ? importKind : nil
    }

    /// Erases what Import was given. Going to the background says so on Import (`importCleared`) when something was
    /// there to erase, until the user types again; any other wipe (a hand-off, a reset) clears that note.
    func wipeImportBuffers(becauseBackground: Bool) {
        if becauseBackground {
            if !(phraseBuffer.isEmpty && secretKeyBuffer.isEmpty) { importCleared = true }
        } else {
            importCleared = false
        }
        phraseBuffer = ""
        secretKeyBuffer = ""
    }

    /// The user typed into Import again: the "cleared" note goes.
    func editedImport() {
        importCleared = false
    }

    /// The progress track for `screen`: three waypoints on testnet (Account, Test XLM, Ready), else two. Ready fills
    /// its waypoint once the user entered; the test XLM waypoint is filled when it was received or claimed, and ringed
    /// as skipped when it was put off, wasn't available or was never offered.
    func trackModel(for screen: Phase, testnet: Bool) -> OnboardingTrack.Model {
        let total = testnet ? 3 : 2
        switch screen {
        case .landing, .settingUp:
            return OnboardingTrack.Model(total: total, current: 1, filled: [], skipped: [])
        case .firstTask:
            return OnboardingTrack.Model(total: total, current: 2, filled: testXLMReceived ? [1, 2] : [1], skipped: [])
        case .ready:
            let notReceived = testXLMSkipped || testXLMUnavailable
            var filled: Set<Int> = [1]
            if testnet && testXLMOffered && !notReceived { filled.insert(2) }
            if enteredOwner != nil { filled.insert(total) }
            let skipped: Set<Int> = testnet && (!testXLMOffered || notReceived) ? [2] : []
            return OnboardingTrack.Model(total: total, current: total, filled: filled, skipped: skipped)
        }
    }

    // MARK: - Returning accounts

    /// Where a signed-in account goes, from how the run first found it on the ledger (`start`) and the run's `state`: a
    /// returning account goes straight to Home, wherever it signs in again.
    enum Route: Equatable {
        /// Not read yet: Landing's spinner, or the launch wordmark, waits.
        case wait
        /// A passkey account's first setup on this iPhone waits before it can sign in and read: its setup runs now (the
        /// sign-in tap was the consent), and inside it the read comes before any write.
        case passkeyRead
        /// Set up on the ledger already: straight to Home. No Setting up, no first task, no "What do you want to try
        /// first?".
        case home
        /// The setup screens. `returning`: on the ledger already without USDC, so only USDC's step runs, then Home.
        case steps(returning: Bool)
    }

    static func route(start: LiteSession.LedgerStart, state: LiteSession.State) -> Route {
        let stopped: Bool
        switch state {
        case .failed, .unavailable: stopped = true
        default: stopped = false
        }
        switch start {
        case .setUp: return state == .ready ? .home : (stopped ? .steps(returning: true) : .wait)
        case .existsWithoutUSDC: return .steps(returning: true)
        case .missing: return .steps(returning: false)
        case .unknown:
            switch state {
            // Set up on this iPhone already (nothing left to read).
            case .ready: return .home
            // Only a passkey account's first setup waits here unread; a seed or Privy account reads first.
            case .waiting(.setUp): return .passkeyRead
            // The invite, a failure or a paused service: the steps, whose screens say what to do (Try again, Sign out).
            case .waiting, .failed, .unavailable: return .steps(returning: false)
            case .idle, .running: return .wait
            }
        }
    }

    /// Reads the signed-in account before any of its setup shows, and says where it goes. It starts the session's run,
    /// which signs in and reads and then waits: it never writes for a seed or Privy account (their setup waits for
    /// `drive`, once Setting up is on screen). A passkey account's first setup can only read inside its setup, which
    /// runs at once and reads first. A run that failed before (a failed or paused one) goes to the steps, whose Try again
    /// reads again. Polls every `poll`; after `limit` with nothing read (a slow network), the steps,
    /// which go on with the same run and still send a returning account home once it is read. nil when the task was
    /// cancelled (the target changed).
    static func decide(_ session: StellarSetupDriving, poll: Duration = OnboardingTiming.systemUIPoll,
                       limit: Duration = OnboardingTiming.stall) async -> Route? {
        // Only a run that hasn't started is started here. A failed one goes to the steps at once (`route`), whose Try
        // again starts it over.
        if session.state == .idle { Task { await session.run() } }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: limit)
        var setUpStarted = false
        while true {
            switch route(start: session.ledgerStart, state: session.state) {
            case .wait:
                break
            case .passkeyRead:
                if !setUpStarted {
                    setUpStarted = true
                    Task { await session.setUp(invite: nil) }
                }
            case let decided:
                return decided
            }
            if clock.now >= deadline { return .steps(returning: false) }
            guard await OnboardingTiming.pause(poll) else { return nil }
        }
    }

    // MARK: - The setup

    /// Runs the account's setup through to the end: the session's own run (its check, its sign-in, its read of the
    /// account), then its setup at once where it waits for one. The tap that signed in was the user's consent to it,
    /// and it costs them nothing (DyorHQ pays the account, its reserves and the fee). Nothing for a run under way or one
    /// that finished; a failed one is tried again from its failed step.
    static func drive(_ session: StellarSetupDriving) async {
        switch session.state {
        case .running, .ready: return
        case .failed, .unavailable: await session.retry()
        case .idle, .waiting: await session.run()
        }
        if case .waiting(.setUp) = session.state { await session.setUp(invite: nil) }
        // A setup that stopped part-way: the account is read again, so the checklist says what is on the ledger now
        // (an account created before a later step failed shows as created).
        if case .failed = session.state { await session.readAccount() }
    }

    // MARK: - The checklist

    enum RowState: Equatable {
        case pending, running, done, failed
    }

    /// The checklist's rows (§2.5), each from the session's own state: never from a timer.
    struct Rows: Equatable {
        /// "Creating your account": done once the account is on the ledger.
        var account: RowState
        /// "Adding USDC": done once USDC is enabled on it.
        var usdc: RowState
        /// "Checking the network fee": done once the setup's transactions, as the phone decoded them, cost the user
        /// nothing.
        var fees: RowState

        var allDone: Bool { account == .done && usdc == .done && fees == .done }
    }

    /// The rows for `session`'s state, signed in with `method`. A passkey account's cancelled signature (the user
    /// closed the system's sheet) is neither a failure nor work under way: its unfinished rows wait. An account waiting
    /// for an invite can't go on: its rows read as stopped.
    static func rows(for session: StellarSetupDriving, method: Session.Method? = nil) -> Rows {
        let failed: Bool
        let working: Bool
        switch session.state {
        case .failed(_, .cancelled) where method == .meraPasskey: failed = false; working = false
        case .waiting(.invite): failed = true; working = false
        case .failed, .unavailable: failed = true; working = false
        case .running, .waiting: failed = false; working = true
        case .idle, .ready: failed = false; working = false
        }
        let ready = session.state == .ready
        let account: RowState = session.accountExists == true ? .done : failed ? .failed : working ? .running : .pending
        let usdc: RowState = session.usdcEnabled ? .done : failed ? (account == .done ? .failed : .pending)
            : (working ? .running : .pending)
        // DyorHQ pays the setup when its plan's transactions, as decoded, declare no fee of the user's; an account that
        // was set up already needed no setup, so nothing of it was the user's to pay either.
        let decoded = session.setupFee.map { $0.steps.contains(where: \.built) && $0.paidByDyorHQ } ?? false
        let fees: RowState = decoded || (ready && account == .done && usdc == .done) ? .done
            : failed ? .failed : working ? .running : .pending
        return Rows(account: account, usdc: usdc, fees: fees)
    }

    // MARK: - What stopped the setup

    /// Why the setup stopped, as Setting up says it, and what its one button does about it.
    enum SetupIssue: Equatable {
        /// A passkey account closed the signature sheet: a note, and Continue setup asks again.
        case signatureCancelled
        case offline
        /// DyorHQ on Stellar is paused for maintenance.
        case paused
        /// The passkey used belongs to another account.
        case passkeyMismatch
        /// This account's Stellar key isn't on this iPhone.
        case notOnDevice
        /// Too many tries in a short time.
        case tooMany
        /// This build is too old for the server.
        case updateRequired
        /// Access to Stellar was turned off for the account.
        case accessRevoked
        /// The server wants an invite, which this build has no way to give.
        case inviteNeeded
        /// Anything else: nothing was spent.
        case generic
        /// The session's own words: the app's or the package's for a refusal at the sign-in (`signInRefusals`), or a
        /// setup step's, which may have sent something (never claims nothing was spent).
        case serverText(String)

        enum Primary: Equatable {
            case continueSetup, tryAgain, signOut
        }

        /// Whether trying again can help. Paused can: once maintenance ends, the check passes again.
        var canRetry: Bool {
            switch self {
            case .notOnDevice, .updateRequired, .accessRevoked, .inviteNeeded: false
            default: true
            }
        }

        /// Whether it is a note rather than an error (nothing went wrong: the user closed a sheet).
        var isNote: Bool { self == .signatureCancelled }

        /// The bottom button: Continue setup for a note, Try again where that can help, else Sign out.
        var primary: Primary {
            isNote ? .continueSetup : canRetry ? .tryAgain : .signOut
        }
    }

    /// Why `session`'s setup stopped, for an account signed in with `method`; nil while nothing has stopped it.
    static func issue(of session: StellarSetupDriving, method: Session.Method?) -> SetupIssue? {
        let step: LiteSession.Step?
        let failure: LiteSession.Failure
        switch session.state {
        case .waiting(.invite), .failed(.invite, _): return .inviteNeeded
        case .failed(let failedStep, let failed): step = failedStep; failure = failed
        case .unavailable(let failed): step = nil; failure = failed
        case .idle, .running, .waiting, .ready: return nil
        }
        switch failure {
        case .cancelled:
            // A passkey account's run also ends when the app leaves, even while the setup is being sent: the note says
            // nothing was sent, so it shows only when nothing could have been, at the sign-in or before a setup step
            // was built. Otherwise the generic error, which says nothing of what was sent and stays true: DyorHQ pays
            // a sponsored step, and a step of the user's is refused before signing.
            guard method == .meraPasskey else { return .generic }
            let built = session.setupFee?.steps.contains(where: \.built) ?? false
            return step == .signIn || !built ? .signatureCancelled : .generic
        case .offline: return .offline
        case .paused: return .paused
        case .otherAccountsKey: return .passkeyMismatch
        case .keyNotOnDevice: return .notOnDevice
        case .rateLimited: return .tooMany
        case .updateRequired: return .updateRequired
        case .accessRevoked: return .accessRevoked
        case .inviteRejected: return .inviteNeeded
        case .setUpFailed: return .generic
        case .server(let message):
            // At the sign-in, nothing was sent. The package's own words for the refusal, and the app's for a sign-in
            // that can't have a Stellar wallet yet (`signInRefusals`), are in the user's language and say what stopped
            // it, so they are shown. Any other words there, such as the server's, which are in English only, give way to
            // the generic error, which is in the user's language.
            if step == .signIn { return signInRefusals(method: method).contains(message) ? .serverText(message) : .generic }
            // At the setup step something may have been sent, unless the plan shown was DyorHQ's to pay (a user-paid
            // step is refused before signing): only then is the generic "nothing was spent" true.
            return step == .setUp && session.setupFee?.paidByDyorHQ != true ? .serverText(message) : .generic
        }
    }

    /// The refusals reported at the sign-in in the app's and the package's own words, in the current language: for a
    /// Privy account, that its sign-in method can't have a Stellar wallet yet ("Not available for Google sign-in yet.",
    /// `DyorHQLiteKeys.notForThisSignIn`, for `method` only); Privy's wallets unavailable, a passkey needed, and the
    /// package's words (`LiteErrorText.describe`) for the wallet check, Privy's refusals and outages, a Privy signature
    /// that doesn't verify, a session that has ended, and an answer the sign-in couldn't read. Worked out each time it is
    /// asked, so it follows the language the user picked. The server's own messages are never among them, and neither
    /// are the Mera passkey ceremony's errors, which give the generic error.
    static func signInRefusals(method: Session.Method?) -> Set<String> {
        let described: [Error] = [
            PrivyWalletCheck.Failure.noOwner, PrivyWalletCheck.Failure.notOnlyTheUsers,
            PrivyWalletCheck.Failure.listNotFresh, PrivyWalletCheck.Failure.noIdentityToken,
            PrivyAPIError.refused(status: 401, code: nil), PrivyAPIError.unavailable(status: 503),
            PrivyAPIError.refused(status: 403, code: nil), PrivyAPIError.refused(status: 404, code: nil),
            PrivyAPIError.refused(status: 400, code: nil), PrivyAPIError.decoding("a wallet"),
            StellarSigningError.badSignature,
            LiteAPIError.notSignedIn, LiteAPIError.decoding("the sign-in challenge"), LiteAPIError.decoding("the account"),
        ]
        var words = Set(described.map { LiteErrorText.describe($0) })
        var failures = [LiteSession.privyWalletsUnavailable, LiteSession.Failure.needsPasskey]
        if let method, DyorHQLiteKeys.isPrivy(method) { failures.append(DyorHQLiteKeys.notForThisSignIn(method)) }
        for failure in failures {
            if case .server(let text) = failure { words.insert(text) }
        }
        return words
    }
}
#endif
