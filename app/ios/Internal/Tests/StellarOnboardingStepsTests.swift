// Your first task and You're all set (the approved "Trailhead" spec): how a refused claim is told and what the button
// offers then, a claim that counts as received only once the balance read back rose, a claim that ends at its deadline
// with the faucet's call counted, a claim that stops when its step leaves, the steps' state starting over for another
// account, what each choice opens on the app's first frame, how each account gets back in, and when Ready shows its fee
// and skipped lines. Pure: a stand-in session for every answer, and the views' sources where a view makes the call.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import XCTest

@MainActor
final class StellarOnboardingStepsTests: XCTestCase {
    typealias Issue = StellarClaimIssue
    typealias Routing = StellarReadyRouting

    /// A session whose claim and account reads a test scripts.
    private final class FakeClaim: StellarSetupDriving {
        var state: LiteSession.State = .ready
        var setupFee: PlanFees?
        var accountExists: Bool? = true
        var usdcEnabled = true
        var xlmBalance: Int64? = 0
        var canClaimTestXLM = true
        var testXLMAmount: String?
        var address: String?
        /// What the claim throws; nil: it is accepted.
        var refusal: Error?
        /// The balance the claim leaves behind (the server reads the account again whatever its answer); nil: unchanged.
        var afterClaim: Int64?
        /// The balance each later read finds, in order; once used up, reads find what was there.
        var reads: [Int64] = []
        /// Runs at each read, before it (a step leaving while the claim waits).
        var onRead: (() -> Void)?
        /// Runs at the claim, before its answer.
        var onClaim: (() -> Void)?
        /// How long the claim's call stays under way, in real time, unless it is cancelled first; nil: it answers at once.
        var claimHang: Duration?
        /// How long the next read stays under way, in real time, unless it is cancelled first; nil: it answers at once.
        var readHang: Duration?
        /// Runs when a call under way (the claim's or a read) was cancelled.
        var onCancelled: (() -> Void)?
        private(set) var claims = 0
        private(set) var readCount = 0
        var ledgerStart: LiteSession.LedgerStart = .unknown

        func run() async {}
        func setUp(invite code: String?) async {}
        func retry() async {}

        func claimTestXLM() async throws {
            claims += 1
            onClaim?()
            if let claimHang {
                do { try await Task.sleep(for: claimHang) } catch { onCancelled?(); throw error }
            }
            if let afterClaim { xlmBalance = afterClaim }
            if let refusal { throw refusal }
        }

        func readAccount() async {
            onRead?()
            if let hang = readHang {
                readHang = nil
                do { try await Task.sleep(for: hang) } catch { onCancelled?(); return }
            }
            readCount += 1
            if !reads.isEmpty { xlmBalance = reads.removeFirst() }
        }
    }

    /// 2.5 XLM, in stroops: a balance read back above zero.
    private let landed: Int64 = 25_000_000

    private func owner(_ byte: UInt8) throws -> Address {
        try XCTUnwrap(Address(data: Data(repeating: byte, count: 20)))
    }

    /// A model on its first task for `owner`.
    private func firstTask(for owner: Address) -> StellarOnboardingModel {
        let model = StellarOnboardingModel()
        model.began(for: owner)
        model.setUpFinished(canClaim: true)
        return model
    }

    /// A model on Ready for `owner`, with no first task.
    private func ready(for owner: Address) -> StellarOnboardingModel {
        let model = StellarOnboardingModel()
        model.began(for: owner)
        model.setUpFinished(canClaim: false)
        return model
    }

    private func refusal(_ code: String, status: Int = 400) -> LiteAPIError {
        .server(status: status, code: code, message: "refused")
    }

    /// Waits for nothing: every read follows the last at once.
    private let noWait: (Duration) async -> Bool = { _ in true }

    /// A claim's deadline that never comes, so only its own reads end it.
    private let neverExpires: (ContinuousClock.Instant) async -> Bool = { _ in false }

    /// How long the faucet's call or a read stays under way when the test needs one still waiting at the deadline. The
    /// claim cancels it there; a claim that didn't would wait this long, then fail the test.
    private let stillUnderWay: Duration = .seconds(5)

    // MARK: - A claim's refusal

    func testEachRefusalIsToldByItsCodeNeverItsMessage() {
        XCTAssertEqual(Issue.classify(refusal("faucet_used", status: 429)), .already)
        XCTAssertEqual(Issue.classify(refusal("friendbot_failed", status: 502)), .failed)
        XCTAssertEqual(Issue.classify(refusal("friendbot_slow", status: 504)), .slow)
        XCTAssertEqual(Issue.classify(refusal("no_friendbot")), .unavailable)
        XCTAssertEqual(Issue.classify(refusal("testnet_only")), .unavailable)
        XCTAssertEqual(Issue.classify(refusal("rate_limited", status: 429)), .tooMany)
        XCTAssertEqual(Issue.classify(refusal("a_code_this_build_does_not_know", status: 500)), .failed)
        XCTAssertEqual(Issue.classify(LiteAPIError.transport("The Internet connection appears to be offline.")), .offline)
        XCTAssertEqual(Issue.classify(LiteSession.Failure.offline), .offline)
        XCTAssertEqual(Issue.classify(URLError(.notConnectedToInternet)), .offline)
        XCTAssertEqual(Issue.classify(LiteSession.Failure.rateLimited), .tooMany, "the session's renewal was refused for too many tries")
        XCTAssertEqual(Issue.classify(LiteAPIError.notSignedIn), .failed)
        XCTAssertEqual(Issue.classify(LiteSession.Failure.keyNotOnDevice), .failed)
        XCTAssertEqual(Issue.classify(NSError(domain: "Unknown", code: 1)), .failed)
    }

    func testAlreadyAndUnavailableGoOnWithoutLaterAndTheOthersOfferTryAgain() {
        let all: [Issue] = [.already, .failed, .slow, .unavailable, .offline, .tooMany]
        XCTAssertEqual(all.filter(\.continues), [.already, .unavailable])
        XCTAssertEqual(all.filter(\.hidesLater), [.already, .unavailable],
                       "Later would say Home still offers test XLM to an address that claimed it, or repeat Continue")
        XCTAssertEqual(Set(all.map(\.message.key)).count, all.count, "each issue says its own sentence")
        XCTAssertEqual(Set(all.map(\.message.table)), ["StellarOnboarding"])
        XCTAssertEqual(Issue.offline.message.key, OnboardingCopy.offline.key, "the shared offline sentence")
        XCTAssertEqual(Issue.tooMany.message.key, OnboardingCopy.tooMany.key, "the shared too-many sentence")
    }

    func testAStoppedClaimIsNotAnIssue() {
        XCTAssertTrue(Issue.isCancellation(CancellationError()))
        XCTAssertTrue(Issue.isCancellation(LiteSession.Failure.cancelled), "a closed passkey or App Lock prompt")
        XCTAssertTrue(Issue.isCancellation(URLError(.cancelled)))
        XCTAssertFalse(Issue.isCancellation(refusal("faucet_used", status: 429)))
        XCTAssertFalse(Issue.isCancellation(LiteSession.Failure.offline))
        XCTAssertFalse(Issue.isCancellation(URLError(.notConnectedToInternet)))
    }

    // MARK: - The claim through to the ledger

    func testAClaimIsReceivedOnlyOnceTheBalanceReadBackRose() async {
        let session = FakeClaim()
        session.reads = [0, 0, landed]
        let outcome = await StellarClaimRun.run(session, before: 0, pause: noWait)
        XCTAssertEqual(outcome, .received(landed), "the faucet answered before its merge landed: the reads wait for it")
        XCTAssertEqual(session.readCount, 3)
        XCTAssertEqual(session.claims, 1)
    }

    func testABalanceTheClaimAlreadyReadBackNeedsNoMoreReads() async {
        let session = FakeClaim()
        session.afterClaim = landed
        let outcome = await StellarClaimRun.run(session, before: 0, pause: noWait)
        XCTAssertEqual(outcome, .received(landed))
        XCTAssertEqual(session.readCount, 0)
    }

    func testABalanceThatNeverRoseIsSlowAfterTheLastRead() async {
        let session = FakeClaim()
        session.xlmBalance = landed
        // Time stands still and the deadline never comes: only the number of reads ends the claim, however slow the
        // machine running the test is.
        let start = ContinuousClock.now
        let outcome = await StellarClaimRun.run(session, before: landed, pause: noWait, expire: neverExpires, clock: { start })
        XCTAssertEqual(outcome, .issue(.slow), "an unchanged balance is never Received")
        XCTAssertEqual(session.readCount, OnboardingTiming.claimPolls)
    }

    func testReadsSlowerThanTheirIntervalEndTheClaimAsSlowByTheDeadline() async {
        let session = FakeClaim()
        let start = ContinuousClock.now
        var elapsed: Duration = .zero
        // Each read of the account takes longer than the wait between reads (stand-in time, no real waiting).
        let read = OnboardingTiming.claimPollInterval * 5
        session.onRead = { elapsed += read }
        let outcome = await StellarClaimRun.run(session, before: 0,
                                                pause: { elapsed += $0; return true },
                                                expire: neverExpires,
                                                clock: { start + elapsed })
        let deadline = StellarClaimRun.window
        XCTAssertEqual(outcome, .issue(.slow), "a balance that didn't rise by the deadline is slow: Try again")
        XCTAssertLessThan(session.readCount, OnboardingTiming.claimPolls, "ended by the deadline, not after every read")
        XCTAssertGreaterThanOrEqual(elapsed, deadline)
        XCTAssertLessThan(elapsed - read, deadline, "no wait began after the deadline")
    }

    func testAFaucetThatHasNotAnsweredByTheDeadlineEndsTheClaimAsSlow() async {
        let session = FakeClaim()
        let start = ContinuousClock.now
        var now = start
        // The faucet's call outlasts the whole window (stand-in time) and is still under way when the deadline comes.
        let (calling, called) = AsyncStream.makeStream(of: Void.self)
        session.onClaim = {
            now += StellarClaimRun.window + .seconds(10)
            called.yield()
        }
        session.claimHang = stillUnderWay
        let cancelled = expectation(description: "the faucet's call is cancelled at the deadline")
        session.onCancelled = { cancelled.fulfill() }
        var deadline: ContinuousClock.Instant?
        let outcome = await StellarClaimRun.run(session, before: 0, pause: noWait,
                                                expire: { at in
                                                    deadline = at
                                                    for await _ in calling { return true }
                                                    return false
                                                },
                                                clock: { now })
        XCTAssertEqual(outcome, .issue(.slow), "the faucet's call counts against the deadline")
        XCTAssertEqual(deadline, start + StellarClaimRun.window, "the deadline runs from the tap, not from the faucet's answer")
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertEqual(session.claims, 1)
        XCTAssertEqual(session.readCount, 0, "nothing is read after the deadline")
    }

    func testAReadStillUnderWayAtTheDeadlineEndsTheClaimAsSlow() async {
        let session = FakeClaim()
        let start = ContinuousClock.now
        // The faucet answers at once; the first read of the account is still under way when the deadline comes.
        let (reading, read) = AsyncStream.makeStream(of: Void.self)
        session.onRead = { read.yield() }
        session.readHang = stillUnderWay
        let cancelled = expectation(description: "the read under way is cancelled at the deadline")
        session.onCancelled = { cancelled.fulfill() }
        let outcome = await StellarClaimRun.run(session, before: 0, pause: noWait,
                                                expire: { _ in
                                                    for await _ in reading { return true }
                                                    return false
                                                },
                                                clock: { start })
        XCTAssertEqual(outcome, .issue(.slow), "a read under way doesn't hold the claim past its deadline")
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertEqual(session.claims, 1)
        XCTAssertEqual(session.readCount, 0, "the read under way never finished, and no other began")
    }

    func testARefusedClaimIsNeitherReadNorReceived() async {
        let session = FakeClaim()
        session.refusal = refusal("faucet_used", status: 429)
        session.afterClaim = landed
        let outcome = await StellarClaimRun.run(session, before: 0, pause: noWait)
        XCTAssertEqual(outcome, .issue(.already), "a refusal is never Received, whatever the balance")
        XCTAssertEqual(session.readCount, 0)
    }

    func testAClosedPromptOrACancelledWaitStopsTheClaimQuietly() async {
        let closed = FakeClaim()
        closed.refusal = LiteSession.Failure.cancelled
        let stopped = await StellarClaimRun.run(closed, before: 0, pause: noWait)
        XCTAssertEqual(stopped, .stopped)

        let cancelled = FakeClaim()
        let outcome = await StellarClaimRun.run(cancelled, before: 0, pause: { _ in false })
        XCTAssertEqual(outcome, .stopped, "a cancelled wait reads nothing more")
        XCTAssertEqual(cancelled.readCount, 0)
    }

    // MARK: - The first task's state

    func testTheButtonFollowsTheClaim() {
        let state = StellarFirstTaskState()
        XCTAssertEqual(state.action, .claim)
        XCTAssertFalse(state.laterHidden)
        state.claiming = true
        XCTAssertEqual(state.action, .claiming)
        state.claiming = false
        for issue: Issue in [.failed, .slow, .offline, .tooMany] {
            state.issue = issue
            XCTAssertEqual(state.action, .tryAgain, "\(issue)")
            XCTAssertFalse(state.laterHidden, "\(issue)")
        }
        for issue: Issue in [.already, .unavailable] {
            state.issue = issue
            XCTAssertEqual(state.action, .continueOn, "\(issue)")
            XCTAssertTrue(state.laterHidden, "\(issue)")
        }
        state.issue = nil
        state.received = true
        XCTAssertEqual(state.action, .continueOn)
        XCTAssertTrue(state.laterHidden, "hidden after a claim, its slot kept")
    }

    func testAReceivedClaimRollsTheBalanceFillsTheWaypointAndClaimsOnce() async throws {
        let model = firstTask(for: try owner(1))
        let session = FakeClaim()
        let state = StellarFirstTaskState()
        state.adopt(session, balance: session.xlmBalance)
        XCTAssertEqual(state.displayed, 0)
        session.reads = [landed]

        state.claim(session, model: model, reduceMotion: false, pause: noWait)
        XCTAssertTrue(state.claiming)
        XCTAssertEqual(state.action, .claiming)
        let work = state.work
        state.claim(session, model: model, reduceMotion: false, pause: noWait)
        XCTAssertTrue(state.work == work, "a second tap while claiming starts nothing")
        await work?.value

        XCTAssertEqual(session.claims, 1, "a double tap claims once")
        XCTAssertTrue(state.received)
        XCTAssertFalse(state.claiming)
        XCTAssertFalse(state.still)
        XCTAssertNil(state.issue)
        XCTAssertEqual(state.displayed, landed, "the figure ends on the balance read back")
        XCTAssertEqual(state.action, .continueOn)
        XCTAssertTrue(model.testXLMReceived)
        XCTAssertEqual(model.trackModel(for: .firstTask, testnet: true).filled, [1, 2], "waypoint 2 fills")

        state.claim(session, model: model, reduceMotion: false, pause: noWait)
        XCTAssertFalse(state.claiming, "received: nothing to claim again")
        XCTAssertEqual(session.claims, 1)
    }

    func testARefusalShowsItsIssueAndTryAgainCanEndInContinue() async throws {
        let model = firstTask(for: try owner(1))
        let session = FakeClaim()
        let state = StellarFirstTaskState()
        state.adopt(session, balance: 0)

        session.refusal = refusal("friendbot_failed", status: 502)
        state.claim(session, model: model, reduceMotion: true, pause: noWait)
        await state.work?.value
        XCTAssertEqual(state.issue, .failed)
        XCTAssertEqual(state.action, .tryAgain)
        XCTAssertFalse(state.laterHidden)
        XCTAssertFalse(state.claiming)
        XCTAssertFalse(state.received)
        XCTAssertFalse(model.testXLMReceived)

        // Try again, once the earlier claim landed after all: the server says it was used, and the card shows the
        // ledger's balance without Received.
        session.refusal = refusal("faucet_used", status: 429)
        session.afterClaim = landed
        state.claim(session, model: model, reduceMotion: true, pause: noWait)
        XCTAssertNil(state.issue, "trying again clears the last issue")
        XCTAssertEqual(state.action, .claiming)
        await state.work?.value
        XCTAssertEqual(state.issue, .already)
        XCTAssertEqual(state.action, .continueOn)
        XCTAssertTrue(state.laterHidden)
        XCTAssertFalse(state.received)
        XCTAssertEqual(state.displayed, landed)
        XCTAssertFalse(model.testXLMReceived)
        XCTAssertEqual(session.claims, 2)
    }

    func testABalanceThatDidNotRiseInTimeIsSlowWithTryAgain() async throws {
        let model = firstTask(for: try owner(1))
        let session = FakeClaim()
        let state = StellarFirstTaskState()
        state.adopt(session, balance: 0)
        state.claim(session, model: model, reduceMotion: false, pause: noWait)
        await state.work?.value
        XCTAssertEqual(state.issue, .slow)
        XCTAssertEqual(state.action, .tryAgain)
        XCTAssertFalse(state.received)
        XCTAssertEqual(state.displayed, 0)
    }

    func testContinueWhereTestXLMIsNotAvailableRingsItsWaypointWithoutTheSkippedLine() async throws {
        let model = firstTask(for: try owner(1))
        let session = FakeClaim()
        session.refusal = refusal("no_friendbot")
        let state = StellarFirstTaskState()
        state.adopt(session, balance: 0)
        state.claim(session, model: model, reduceMotion: false, pause: noWait)
        await state.work?.value
        XCTAssertEqual(state.issue, .unavailable)
        XCTAssertEqual(state.action, .continueOn)
        state.goOn(model)
        XCTAssertEqual(model.phase, .ready)
        XCTAssertTrue(model.testXLMUnavailable)
        XCTAssertFalse(model.testXLMSkipped, "nothing was put off: Later wasn't tapped")
        let track = model.trackModel(for: .ready, testnet: true)
        XCTAssertEqual(track.skipped, [2], "none was received or claimed: the waypoint is ringed")
        XCTAssertEqual(track.filled, [1])
        let lines = Routing.infoLines(testnet: true, backIn: .apple, skipped: model.testXLMSkipped)
        XCTAssertEqual(lines, [.testnet, .backIn(.apple)], "Ready's skipped line follows Later only")

        // Claimed before: Continue records the first task as done.
        let claimed = firstTask(for: try owner(2))
        let again = FakeClaim()
        again.refusal = refusal("faucet_used", status: 429)
        let other = StellarFirstTaskState()
        other.adopt(again, balance: 0)
        other.claim(again, model: claimed, reduceMotion: false, pause: noWait)
        await other.work?.value
        XCTAssertEqual(other.issue, .already)
        other.goOn(claimed)
        XCTAssertEqual(claimed.phase, .ready)
        XCTAssertFalse(claimed.testXLMSkipped)
        XCTAssertEqual(claimed.trackModel(for: .ready, testnet: true).skipped, [])
        XCTAssertEqual(claimed.trackModel(for: .ready, testnet: true).filled, [1, 2])
    }

    func testAClosedPromptReturnsToTheClaimWithNothingSaid() async throws {
        let model = firstTask(for: try owner(1))
        let session = FakeClaim()
        session.refusal = LiteSession.Failure.cancelled
        let state = StellarFirstTaskState()
        state.adopt(session, balance: 0)
        state.claim(session, model: model, reduceMotion: false, pause: noWait)
        await state.work?.value
        XCTAssertNil(state.issue)
        XCTAssertFalse(state.claiming)
        XCTAssertEqual(state.action, .claim)
    }

    func testAStepThatLeavesStopsItsClaimAndNothingFollows() async throws {
        let model = firstTask(for: try owner(1))
        let session = FakeClaim()
        session.reads = [landed]
        let state = StellarFirstTaskState()
        state.adopt(session, balance: 0)
        // A real wait between reads: the step leaves during it.
        state.claim(session, model: model, reduceMotion: false, pause: { await OnboardingTiming.pause($0) })
        let work = state.work
        state.stop()
        XCTAssertFalse(state.claiming)
        await work?.value
        XCTAssertFalse(state.received, "nothing the claim started happens after the step left")
        XCTAssertNil(state.issue)
        XCTAssertFalse(state.still)
        XCTAssertFalse(state.claiming)
        XCTAssertEqual(session.readCount, 0)
        XCTAssertFalse(model.testXLMReceived)

        // The step comes back for the same account: the claim can be made again, and lands.
        state.adopt(session, balance: 0)
        XCTAssertEqual(state.action, .claim)
        state.claim(session, model: model, reduceMotion: false, pause: noWait)
        XCTAssertTrue(state.claiming)
        await state.work?.value
        XCTAssertTrue(state.received)
        XCTAssertEqual(state.displayed, landed)
        XCTAssertTrue(model.testXLMReceived)
    }

    func testAClaimThatLandsAfterTheStepMovedOnChangesNothing() async throws {
        let model = firstTask(for: try owner(1))
        let other = try owner(2)
        let session = FakeClaim()
        session.reads = [landed]
        // Another account takes over while the claim waits for its read-back.
        session.onRead = { model.began(for: other) }
        let state = StellarFirstTaskState()
        state.adopt(session, balance: 0)
        state.claim(session, model: model, reduceMotion: false, pause: noWait)
        await state.work?.value
        XCTAssertEqual(model.phase, .settingUp)
        XCTAssertFalse(model.testXLMReceived)
        XCTAssertFalse(state.received)
        XCTAssertFalse(state.claiming)
        XCTAssertNil(state.issue)
    }

    func testNoClaimStartsOffTheFirstTask() throws {
        let model = ready(for: try owner(1))
        let session = FakeClaim()
        let state = StellarFirstTaskState()
        state.adopt(session, balance: 0)
        state.claim(session, model: model, reduceMotion: false, pause: noWait)
        XCTAssertFalse(state.claiming)
        XCTAssertNil(state.work)
        XCTAssertEqual(session.claims, 0)
    }

    func testAnotherAccountsSessionStartsTheFirstTaskOver() async throws {
        let model = firstTask(for: try owner(1))
        let a = FakeClaim()
        let b = FakeClaim()
        let state = StellarFirstTaskState()
        state.adopt(a, balance: nil)
        XCTAssertEqual(state.displayed, 0, "a balance not read yet shows 0")
        state.received = true
        state.displayed = landed
        state.adopt(a, balance: 7)
        XCTAssertTrue(state.received, "the same session: nothing starts over")
        XCTAssertEqual(state.displayed, landed)

        state.adopt(b, balance: 7)
        XCTAssertFalse(state.received)
        XCTAssertNil(state.issue)
        XCTAssertEqual(state.displayed, 7)
        XCTAssertEqual(state.action, .claim)

        // A claim under way for one account is cancelled by the next one's, and does nothing afterwards.
        b.reads = [landed]
        state.claim(b, model: model, reduceMotion: false, pause: { await OnboardingTiming.pause($0) })
        let work = state.work
        state.adopt(a, balance: 3)
        await work?.value
        XCTAssertFalse(state.claiming)
        XCTAssertFalse(state.received)
        XCTAssertEqual(state.displayed, 3)
        XCTAssertFalse(model.testXLMReceived)
    }

    // MARK: - Ready

    func testReadyStartsOverForAnotherAccount() {
        let a = FakeClaim()
        let b = FakeClaim()
        let state = StellarReadyState()
        state.adopt(a)
        state.choice = .earn
        state.copied = true
        state.entering = true
        state.adopt(a)
        XCTAssertEqual(state.choice, .earn, "the same session: nothing starts over")
        XCTAssertTrue(state.entering)
        state.adopt(b)
        XCTAssertNil(state.choice)
        XCTAssertFalse(state.copied)
        XCTAssertFalse(state.entering, "another account's Enter is never blocked by the last one's")
    }

    func testEachChoiceOpensItsPlace() {
        XCTAssertEqual(Routing.destination(for: .swap, xlmBalance: 0), .swap(StellarSwapRequest()), "no XLM: Swap opens as it is")
        XCTAssertEqual(Routing.destination(for: .swap, xlmBalance: 1), .swap(StellarSwapRequest(sell: "XLM", buy: "USDC")))
        for xlm: Int64 in [0, landed] {
            XCTAssertEqual(Routing.destination(for: .earn, xlmBalance: xlm), .earn(market: nil))
            XCTAssertEqual(Routing.destination(for: .launch, xlmBalance: xlm), .launch(token: nil))
            XCTAssertEqual(Routing.destination(for: .disperse, xlmBalance: xlm), .disperse)
        }
        XCTAssertEqual(OnboardingFeature.allCases.map { Routing.destination(for: $0, xlmBalance: landed).tab },
                       [.swap, .earn, .launch, nil], "Swap, Earn and Launch are tabs; Disperse opens over them")
    }

    func testEachSignInHasItsWayBackIn() throws {
        XCTAssertEqual(Routing.backIn(method: .apple, importKind: nil), .apple)
        XCTAssertEqual(Routing.backIn(method: .apple, importKind: .phrase), .apple, "an import's kind belongs to an import only")
        XCTAssertEqual(Routing.backIn(method: .google, importKind: nil), .google)
        XCTAssertEqual(Routing.backIn(method: .meraPasskey, importKind: nil), .passkey)
        XCTAssertEqual(Routing.backIn(method: .imported, importKind: .phrase), .phrase)
        XCTAssertEqual(Routing.backIn(method: .imported, importKind: .secretKey), .secretKey)
        XCTAssertNil(Routing.backIn(method: .imported, importKind: nil), "an import's kind not known (a relaunch): no guess")
        XCTAssertEqual(Routing.backIn(method: .emailPassword, importKind: nil), .emailPassword)
        XCTAssertEqual(Routing.backIn(method: .email, importKind: nil), .emailCode, "Continue with email: the same email")
        for method: Session.Method? in [.passkey, .watchOnly, nil] {
            XCTAssertNil(Routing.backIn(method: method, importKind: nil), "\(String(describing: method))")
        }
        let lines: [Routing.BackIn] = [.apple, .google, .passkey, .phrase, .secretKey, .emailCode, .emailPassword]
        XCTAssertEqual(Set(lines.map(\.line.key)).count, lines.count, "each method says its own line")

        // Through the model: the kind the import was given, for the account it signed in only.
        let a = try owner(1)
        let model = StellarOnboardingModel()
        model.importKind = .secretKey
        model.signedIn(.imported, owner: a)
        XCTAssertEqual(Routing.backIn(method: .imported, importKind: model.importKind(for: a)), .secretKey)
        XCTAssertNil(Routing.backIn(method: .imported, importKind: model.importKind(for: try owner(2))))
    }

    /// Users pay their own network fees, so Ready says nothing about them: no fee line, no rule that shows one.
    func testReadyNeverMentionsNetworkFees() throws {
        let file = code(try Self.source(Self.readyStep))
        XCTAssertFalse(file.lowercased().contains("network fee"), "Ready has no fee line")
        XCTAssertFalse(file.contains("case fees"), "Ready's lines have no fee case")
        XCTAssertFalse(file.contains("payer"), "nothing on Ready depends on who pays fees")
    }

    func testReadySaysWhatIsTrueInOrderAndNothingElse() {
        XCTAssertEqual(Routing.infoLines(testnet: true, backIn: .passkey, skipped: true),
                       [.testnet, .backIn(.passkey), .skipped])
        XCTAssertEqual(Routing.infoLines(testnet: true, backIn: .apple, skipped: false),
                       [.testnet, .backIn(.apple)], "the skipped line only after Later")
        XCTAssertEqual(Routing.infoLines(testnet: false, backIn: nil, skipped: false), [],
                       "off testnet, with an import whose kind isn't known: no line")
        XCTAssertEqual(Routing.infoLines(testnet: true, backIn: nil, skipped: true), [.testnet, .skipped])
    }

    /// The dock's Continue goes through `goOn`, which tells test XLM that wasn't available apart from Later, and the
    /// first task records a skip in one place only: Later.
    func testTheDocksContinueGoesThroughGoOnAndOnlyLaterSkips() throws {
        let file = code(try Self.source(Self.firstTaskStep))
        let act = squeezed(try Self.slice(file, from: "private func act()", to: "private func skip()"))
        XCTAssertTrue(act.contains("case .continueOn: state.goOn(model)"), act)
        for call in ["firstTaskDone", "firstTaskUnavailable", "skipFirstTask"] {
            XCTAssertFalse(act.contains(call), "the primary leaves the model to goOn, not \(call): \(act)")
        }
        let skip = squeezed(try Self.slice(file, from: "private func skip()", to: "#endif"))
        XCTAssertTrue(skip.contains("model.skipFirstTask()"), skip)
        XCTAssertEqual(file.components(separatedBy: "skipFirstTask(").count - 1, 1, "Later is the first task's only skip")
    }

    /// Ready's skipped line is the model's record of Later, never of test XLM that wasn't available.
    func testReadysSkippedLineFollowsLaterOnly() throws {
        let file = code(try Self.source(Self.readyStep))
        let lines = squeezed(try Self.slice(file, from: "private var infoLines: [InfoLine]", to: "private func info("))
        XCTAssertTrue(lines.contains("skipped: model.testXLMSkipped)"), lines)
        XCTAssertFalse(file.contains("testXLMUnavailable"), "test XLM that wasn't available is not a skip")
    }

    func testLaterLeadsToReadyWithTheSkippedLine() throws {
        let a = try owner(1)
        let model = firstTask(for: a)
        model.skipFirstTask()
        XCTAssertEqual(model.screen(for: a), .ready)
        XCTAssertTrue(model.testXLMSkipped)
        XCTAssertEqual(Routing.infoLines(testnet: true, backIn: nil, skipped: model.testXLMSkipped).last, .skipped)
        let track = model.trackModel(for: .ready, testnet: true)
        XCTAssertFalse(track.filled.contains(2), "a skipped waypoint never fills")
        XCTAssertTrue(track.skipped.contains(2))
    }

    func testEnteringSetsTheTabBeforeOnboardingLetsTheAccountGo() throws {
        let a = try owner(1)

        // Enter alone: Home.
        var router = Router()
        var model = ready(for: a)
        Routing.enter(nil, xlmBalance: landed, router: router, model: model)
        XCTAssertEqual(router.stellarTab, .home)
        XCTAssertNil(router.pendingStellar)
        XCTAssertNil(router.presented)
        XCTAssertTrue(model.entered)
        XCTAssertNil(model.holding)
        XCTAssertEqual(model.screen(for: a), .ready, "the departing screen stays Ready while it fades")
        XCTAssertTrue(model.trackModel(for: .ready, testnet: true).filled.contains(3), "waypoint 3 fills")

        // Earn: its tab, with nothing to open in it.
        router = Router()
        model = ready(for: a)
        Routing.enter(.earn, xlmBalance: 0, router: router, model: model)
        XCTAssertEqual(router.stellarTab, .earn)
        XCTAssertNil(router.pendingStellar)
        XCTAssertTrue(model.entered)

        // Swap: its tab, XLM to USDC once the account holds XLM.
        router = Router()
        model = ready(for: a)
        Routing.enter(.swap, xlmBalance: landed, router: router, model: model)
        XCTAssertEqual(router.stellarTab, .swap)
        XCTAssertEqual(router.pendingStellar, .swap(StellarSwapRequest(sell: "XLM", buy: "USDC")))
        XCTAssertTrue(model.entered)

        router = Router()
        model = ready(for: a)
        Routing.enter(.swap, xlmBalance: 0, router: router, model: model)
        XCTAssertEqual(router.stellarTab, .swap)
        XCTAssertEqual(router.pendingStellar, .swap(StellarSwapRequest()))

        // Launch: its tab. Disperse: Home, with Disperse's window over it.
        router = Router()
        model = ready(for: a)
        Routing.enter(.launch, xlmBalance: landed, router: router, model: model)
        XCTAssertEqual(router.stellarTab, .launch)
        XCTAssertNil(router.pendingStellar)

        router = Router()
        model = ready(for: a)
        Routing.enter(.disperse, xlmBalance: landed, router: router, model: model)
        XCTAssertEqual(router.stellarTab, .home)
        XCTAssertEqual(router.presented, .disperse)
        XCTAssertNil(router.pendingStellar)
        XCTAssertTrue(model.entered)
    }

    // MARK: - Sources

    private static let firstTaskStep = "DyorHQ/Lite/Onboarding/Steps/StellarFirstTaskStep.swift"
    private static let readyStep = "DyorHQ/Lite/Onboarding/Steps/StellarReadyStep.swift"

    /// A source file of this checkout, by its path under ios.
    private static func source(_ path: String) throws -> String {
        var ios = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { ios.deleteLastPathComponent() } // StellarOnboardingStepsTests.swift → Tests → Internal → ios
        return try String(contentsOf: ios.appending(path: path), encoding: .utf8)
    }

    /// `text` from the first `start` up to the next `end` after it, `start` included.
    private static func slice(_ text: String, from start: String, to end: String) throws -> String {
        let lower = try XCTUnwrap(text.range(of: start), "no \(start)")
        let upper = try XCTUnwrap(text.range(of: end, range: lower.upperBound..<text.endIndex), "no \(end) after \(start)")
        return String(text[lower.lowerBound..<upper.lowerBound])
    }

    /// `source` without its comments, so a call that is only mentioned or commented out doesn't count as made.
    private func code(_ source: String) -> String {
        source.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? String(line) }
            .joined(separator: "\n")
    }

    /// `text` with every run of blanks and line breaks as one space.
    private func squeezed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
