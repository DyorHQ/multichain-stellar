import Foundation
@testable import LiteClient
import StellarCore
import XCTest

/// One approval per plan (DESIGN-stellar-native §2.4): one prompt covers each of the plan's steps once, the key goes at
/// the last signature, and nothing is signed beyond the plan or after it ended.
final class PlanApprovalTests: XCTestCase {
    private let user = try! StellarSigner(seed: [UInt8](repeating: 7, count: 32))
    private let friend = try! StellarSigner(seed: [UInt8](repeating: 8, count: 32)).address
    private let sponsor = try! StellarSigner(seed: [UInt8](repeating: 9, count: 32)).address
    private var pinned: PinnedContracts { PinnedContracts(network: .testnet, sponsor: sponsor, launchTokenWasmHash: "", roles: [:], setupAsset: "", feePolicy: .standard) }
    private var xlm: String { AssetContract.id(.native, network: .testnet) }

    private func send(_ stroops: Int64) -> (xdr: String, intent: Intent) {
        let xdr = TestTransaction.envelope(source: user.address, fee: 100, ops: [.payment(to: friend, stroops: stroops)])
        return (xdr, Intent(kind: "payment", summary: "", spend: [xlm: String(stroops)], ops: ["payment"], to: friend))
    }

    private let digest = [UInt8](repeating: 7, count: 32)

    private func twoSends() -> PlanView {
        let first = send(10_000_000)
        let second = send(20_000_000)
        return TestPlan.view([
            TestPlan.step("s1", "Send", xdr: first.xdr, intent: first.intent),
            TestPlan.step("s2", "Send again", xdr: second.xdr, intent: second.intent),
        ])
    }

    func testOnePromptCoversEachStepOnceAndTheKeyGoesAtTheLastSignature() async throws {
        let run = FakeKeyRun(key: user)
        let approval = PlanApproval(plan: twoSends(), run: run)
        XCTAssertEqual([approval.signatures, approval.remaining], [2, 2])
        let first = try await approval.signer(reason: "Send")
        _ = try await first.signHash(digest)
        XCTAssertFalse(run.ended, "the second step still needs the key")
        XCTAssertEqual(approval.remaining, 1)
        let second = try await approval.signer(reason: "Send again")
        XCTAssertFalse(run.ended, "handed out, not yet signed: the run still holds the key")
        _ = try await second.signHash(digest)
        XCTAssertEqual(run.prompts, 1, "one approval for the plan")
        XCTAssertTrue(run.ended, "the key goes with the last signature, before the plan settles")
        do {
            _ = try await second.signHash(digest)
            XCTFail("a step's signer signed twice")
        } catch let refusal as PlanApproval.Refusal {
            XCTAssertEqual(refusal, .beyondPlan(planId: "plan-1", steps: 2))
        }
        XCTAssertTrue(approval.hasEnded)
        XCTAssertEqual(approval.remaining, 0)
        do {
            _ = try await approval.signer(reason: "One more")
            XCTFail("a third signature under a two-step approval")
        } catch let refusal as PlanApproval.Refusal {
            XCTAssertEqual(refusal, .beyondPlan(planId: "plan-1", steps: 2))
        }
        XCTAssertEqual(run.prompts, 1)
    }

    /// A run whose signers refuse once it ended (a Privy account's: each signature checks the run first) still makes the
    /// plan's last signature: the approval ends the run after it, never before.
    func testARunThatChecksItsEndBeforeSigningStillMakesTheLastSignature() async throws {
        let plan = twoSends()
        let run = FakeKeyRun(key: user, checksEnd: true)
        let approval = PlanApproval(plan: plan, run: run)
        let backend = FakePlanBackend(plan: plan)
        let runner = PlanRunner(api: backend, user: user.address, pinned: pinned, inspector: NoLaunchTokens())
        let results = try await approval.scoped { approval in
            try await runner.run(plan, limits: [xlm: 30_000_000], bindings: PlanBindings(destination: .confirmed(to: friend, memo: nil), classes: [.classic], ops: [.payment, .createAccount]),
                                 fees: try PlanFees(plan: plan, pinned: pinned), signer: { try await approval.signer(reason: "Send") })
        }
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(run.signatures, 2, "both signatures made")
        XCTAssertEqual(run.events, ["sign", "sign", "end"], "the run ends right after the last signature")
    }

    func testThePlanRunnerSignsAPlanUnderOneApproval() async throws {
        let plan = twoSends()
        let run = FakeKeyRun(key: user)
        let approval = PlanApproval(plan: plan, run: run)
        let backend = FakePlanBackend(plan: plan)
        let runner = PlanRunner(api: backend, user: user.address, pinned: pinned, inspector: NoLaunchTokens())
        let results = try await approval.scoped { approval in
            try await runner.run(plan, limits: [xlm: 30_000_000], bindings: PlanBindings(destination: .confirmed(to: friend, memo: nil), classes: [.classic], ops: [.payment, .createAccount]),
                                 fees: try PlanFees(plan: plan, pinned: pinned), signer: { try await approval.signer(reason: "Send") })
        }
        XCTAssertEqual(results.map(\.status), ["success", "success"])
        let submitted = await backend.submitted
        XCTAssertEqual(submitted, ["s1", "s2"])
        XCTAssertEqual(run.prompts, 1)
        XCTAssertTrue(run.ended)
    }

    func testARefusedRunEndsItsApprovalWithNothingAsked() async throws {
        let plan = twoSends()
        let run = FakeKeyRun(key: user)
        let approval = PlanApproval(plan: plan, run: run)
        let runner = PlanRunner(api: FakePlanBackend(plan: plan), user: user.address, pinned: pinned, inspector: NoLaunchTokens())
        do {
            // A limit below what the first step spends: refused before anything is signed.
            _ = try await approval.scoped { approval in
                try await runner.run(plan, limits: [xlm: 1], bindings: .everyStep, fees: try PlanFees(plan: plan, pinned: pinned),
                                     signer: { try await approval.signer(reason: "Send") })
            }
            XCTFail("the run should have been refused")
        } catch PlanRunner.Failure.overLimit {}
        XCTAssertEqual(run.prompts, 0)
        XCTAssertTrue(run.ended, "the approval ends however the run ends")
        do {
            _ = try await approval.signer(reason: "Send")
            XCTFail("a signer after the run ended")
        } catch let refusal as PlanApproval.Refusal {
            XCTAssertEqual(refusal, .ended)
        }
    }

    func testADismissedPromptEndsTheApproval() async throws {
        let run = FakeKeyRun(key: user, failure: CancellationError())
        let approval = PlanApproval(plan: twoSends(), run: run)
        do {
            _ = try await approval.signer(reason: "Send")
            XCTFail("the prompt was dismissed")
        } catch is CancellationError {}
        XCTAssertTrue(run.ended)
        XCTAssertTrue(approval.hasEnded, "the next try is a new approval")
    }

    func testAnApprovalEndedDuringItsPromptSignsNothing() async throws {
        let run = FakeKeyRun(key: user, promptTime: 0.3)
        let approval = PlanApproval(plan: twoSends(), run: run)
        let asking = Task { try await approval.signer(reason: "Send") }
        try await Task.sleep(for: .milliseconds(50))
        approval.end()
        do {
            _ = try await asking.value
            XCTFail("a signer handed out after the action was cancelled")
        } catch let refusal as PlanApproval.Refusal {
            XCTAssertEqual(refusal, .ended)
        }
        XCTAssertTrue(run.ended)
    }

    /// A step's signer handed out, then its approval ended (the action cancelled, the app away) before it signs: it signs
    /// nothing.
    func testAStepsSignerWhoseApprovalEndedBeforeItSignedIsRefused() async throws {
        let run = FakeKeyRun(key: user)
        let approval = PlanApproval(plan: twoSends(), run: run)
        let first = try await approval.signer(reason: "Send")
        approval.end()
        do {
            _ = try await first.signHash(digest)
            XCTFail("signed after its approval ended")
        } catch let refusal as PlanApproval.Refusal {
            XCTAssertEqual(refusal, .ended)
        }
        XCTAssertEqual(run.signatures, 0)
    }

    /// A step's signer keeps nothing of the key once its signature is made, though the runner keeps the step's signer
    /// through the submit and the wait.
    func testAStepsSignerLetsTheKeyGoAtItsSignature() async throws {
        let run = FreshKeyRun(key: user)
        let approval = PlanApproval(plan: twoSends(), run: run)
        let first = try await approval.signer(reason: "Send")
        XCTAssertNotNil(run.lastHanded, "handed out, not signed yet: the step's signer holds the key's signer")
        _ = try await first.signHash(digest)
        XCTAssertNil(run.lastHanded, "signed: nothing of the key stays in the step's signer")
        withExtendedLifetime(first) {}
    }

    /// `live` is asked at each signer and again at the signature itself, on the signing thread: once it says no (the app
    /// has been away past its grace, by the clock), a signer already handed out signs nothing, no other is given or
    /// prompted for, and the approval ends with its run.
    func testAnApprovalThatIsNoLongerLiveSignsNothingFromThere() async throws {
        let run = FakeKeyRun(key: user)
        let live = LiveFlag()
        let approval = PlanApproval(plan: twoSends(), run: run, live: { live.value })
        let first = try await approval.signer(reason: "Send")
        _ = try await first.signHash(digest)
        let second = try await approval.signer(reason: "Send again")
        live.value = false
        do {
            _ = try await second.signHash(digest)
            XCTFail("signed after the approval stopped being live")
        } catch {
            XCTAssertEqual(error as? PlanApproval.Refusal, .ended)
        }
        XCTAssertTrue(approval.hasEnded)
        XCTAssertTrue(run.ended, "the run let the key go")
        // Not live before a signer is asked for: no prompt at all.
        let quiet = FakeKeyRun(key: user)
        let closed = PlanApproval(plan: twoSends(), run: quiet, live: { false })
        do {
            _ = try await closed.signer(reason: "Send")
            XCTFail("a signer given while not live")
        } catch {
            XCTAssertEqual(error as? PlanApproval.Refusal, .ended)
        }
        XCTAssertEqual(quiet.prompts, 0, "nothing prompted")
        XCTAssertTrue(quiet.ended)
    }

    func testEndingTwiceEndsTheRunOnce() {
        let run = FakeKeyRun(key: user)
        let approval = PlanApproval(plan: twoSends(), run: run)
        approval.end()
        approval.end()
        XCTAssertEqual(run.ends, 1)
    }

    func testAPlanWithNoStepIsApprovedForNothing() async throws {
        let run = FakeKeyRun(key: user)
        let approval = PlanApproval(plan: TestPlan.view([]), run: run)
        XCTAssertTrue(approval.hasEnded)
        XCTAssertTrue(run.ended)
        do {
            _ = try await approval.signer(reason: "Send")
            XCTFail("nothing to sign")
        } catch is PlanApproval.Refusal {}
        XCTAssertEqual(run.prompts, 0)
    }
}

/// A run that hands out a new signer each time and keeps none: `lastHanded` is the last one, weakly, so a test sees
/// whether anything still holds it.
final class FreshKeyRun: PlanSigning, @unchecked Sendable {
    private let lock = NSLock()
    private let key: StellarSigner
    private weak var handed: Handed?

    init(key: StellarSigner) { self.key = key }

    var lastHanded: AnyObject? { lock.withLock { handed } }

    func signer(reason: String) async throws -> any StellarHashSigner {
        let signer = Handed(key: key)
        lock.withLock { handed = signer }
        return signer
    }

    func end() {}

    final class Handed: StellarHashSigner, @unchecked Sendable {
        let key: StellarSigner
        init(key: StellarSigner) { self.key = key }
        var address: String { key.address }
        func signHash(_ hash: [UInt8]) async throws -> [UInt8] { try key.sign(hash) }
    }
}

/// A provider's run like a passkey account's: its first signer asks (a prompt), later ones reuse the key, `end()`
/// drops it.
final class FakeKeyRun: PlanSigning, @unchecked Sendable {
    private let lock = NSLock()
    private var key: StellarSigner?
    private let original: StellarSigner
    private let failure: Error?
    private let promptTime: TimeInterval
    private let checksEnd: Bool
    private var asked = 0
    private var endCount = 0
    private var log: [String] = []

    /// `checksEnd`: its signers refuse once the run ended, as a Privy account's do.
    init(key: StellarSigner, failure: Error? = nil, promptTime: TimeInterval = 0, checksEnd: Bool = false) {
        original = key
        self.failure = failure
        self.promptTime = promptTime
        self.checksEnd = checksEnd
    }

    var prompts: Int { lock.withLock { asked } }
    var ends: Int { lock.withLock { endCount } }
    var ended: Bool { lock.withLock { endCount > 0 } }
    var signatures: Int { lock.withLock { log.filter { $0 == "sign" }.count } }
    /// What happened, in order: "sign" for each signature, "end" for the run's end.
    var events: [String] { lock.withLock { log } }

    func signer(reason: String) async throws -> any StellarHashSigner {
        if let held = lock.withLock({ key }) { return Recorded(inner: held, run: self) }
        lock.withLock { asked += 1 }
        if promptTime > 0 { try await Task.sleep(for: .seconds(promptTime)) }
        if let failure { throw failure }
        let signer = lock.withLock {
            key = original
            return original
        }
        return Recorded(inner: signer, run: self)
    }

    func end() {
        lock.withLock {
            endCount += 1
            key = nil
            log.append("end")
        }
    }

    /// A signer that logs its signature, and with `checksEnd` refuses once the run ended.
    private struct Recorded: StellarHashSigner {
        let inner: StellarSigner
        let run: FakeKeyRun
        var address: String { inner.address }
        func signHash(_ hash: [UInt8]) async throws -> [UInt8] {
            if run.checksEnd, run.ended { throw CancellationError() }
            run.lock.withLock { run.log.append("sign") }
            return try inner.sign(hash)
        }
    }
}

/// A flag a test turns, read from any thread.
final class LiveFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var live = true
    var value: Bool {
        get { lock.withLock { live } }
        set { lock.withLock { live = newValue } }
    }
}
