import Foundation
@testable import LiteClient
import StellarCore
import XCTest

/// A dispersal in the plan runner (docs/DESIGN-stellar-native.md §3.4, §3.5): its steps are signed only for the list of
/// recipients and amounts the user confirmed (`PlanBindings.Destination.confirmedList`), each step paying the next of
/// them through the pinned Disperse contract, and a step that lists recipients is never signed in any other plan. The
/// transactions are the shared vectors' (stellar-sdk built them), run as plan steps on the vectors' clock and pins.
final class DisperseRunnerTests: XCTestCase {
    private func vector(_ name: String) throws -> SharedVectors.Vector { try SharedVectors.named(name) }

    /// Runs `steps` as a plan whose first step is built for the review and whose later ones the server builds during the
    /// run, on the first vector's clock and pins.
    @discardableResult
    private func run(_ steps: [SharedVectors.Vector], bindings: PlanBindings, limits: [String: Int64]? = nil, signed: SignCount = SignCount(),
                     lostAnswers: Set<String> = [], events: Events = Events()) async throws -> [TxStatus] {
        let first = try XCTUnwrap(steps.first)
        let built = steps.enumerated().map { i, v in TestPlan.step("s\(i + 1)", v.name, xdr: v.envelope, intent: v.intent, maxFee: "100") }
        let plan = TestPlan.view(built.enumerated().map { i, step in i == 0 ? step : TestPlan.step(step.id, step.label, stepKind: "disperse", maxFee: "100") })
        let later = Dictionary(uniqueKeysWithValues: built.dropFirst().map { ($0.id, $0) })
        var runner = PlanRunner(api: FakePlanBackend(plan: plan, builds: later, lostAnswers: lostAnswers), user: first.user, pinned: first.pinned,
                                inspector: NoLaunchTokens())
        let now = first.now
        runner.now = { Date(timeIntervalSince1970: now) }
        let key = try SharedVectors.user()
        var total: [String: Int64] = [:]
        for v in steps { for (asset, amount) in v.intent.spend { total[asset, default: 0] += TxVerifier.units(amount) ?? 0 } }
        return try await runner.run(plan, limits: limits ?? total, bindings: bindings.everyClass(), fees: try PlanFees(plan: plan, pinned: first.pinned), signer: {
            signed.add()
            return key
        }, onEvent: { events.add($0) })
    }

    /// The run's events, in order.
    final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [PlanRunner.Event] = []
        var all: [PlanRunner.Event] { lock.withLock { list } }
        func add(_ event: PlanRunner.Event) { lock.withLock { list.append(event) } }
    }

    // MARK: - What a run reports

    /// Each signed step says how many of the list's recipients it was checked to pay, before it is sent: what the result
    /// splits the list by, whatever size the server cut the batches to.
    func testEachSignedStepSaysHowManyRecipientsItPays() async throws {
        let first = try vector("disperse ok")
        let second = try vector("disperse to the same address twice ok")
        let events = Events()
        try await run([first, second], bindings: PlanBindings(destination: .confirmedList(list(first, second))), events: events)
        let signed = events.all.compactMap { event -> (String, Int)? in
            if case let .signed(id, hash, payouts) = event {
                XCTAssertEqual(hash.count, 64, "the transaction's own hash")
                return (id, payouts)
            }
            return nil
        }
        XCTAssertEqual(signed.map(\.0), ["s1", "s2"])
        XCTAssertEqual(signed.map(\.1), [3, 2])
        // Signed comes after signing and before the submission's answer.
        let kinds = events.all.filter { if case .building = $0 { false } else { true } }.map { event -> String in
            switch event {
            case .building: "building"
            case .signing: "signing"
            case .signed: "signed"
            case .submitted: "submitted"
            case .confirmed: "confirmed"
            }
        }
        XCTAssertEqual(kinds, ["signing", "signed", "submitted", "confirmed", "signing", "signed", "submitted", "confirmed"])
    }

    /// Fails before the fix: a step signed but whose submission's answer was lost left no event at all, so its batch
    /// read as never sent and went back into the list.
    func testAStepWhoseSubmissionAnswerIsLostWasStillSigned() async throws {
        let first = try vector("disperse ok")
        let second = try vector("disperse to the same address twice ok")
        let events = Events()
        do {
            try await run([first, second], bindings: PlanBindings(destination: .confirmedList(list(first, second))), lostAnswers: ["s2"], events: events)
            XCTFail("a lost answer read as sent")
        } catch is FakePlanBackend.LostAnswer {}
        let last = try XCTUnwrap(events.all.last)
        guard case let .signed(id, _, payouts) = last else { return XCTFail("the last event is \(last)") }
        XCTAssertEqual([id, String(payouts)], ["s2", "2"], "signed, its outcome unknown")
    }

    func testAnEmptyPlanIsNeverReportedAsSent() async throws {
        let v = try vector("disperse ok")
        let plan = TestPlan.view([])
        var runner = PlanRunner(api: FakePlanBackend(plan: plan), user: v.user, pinned: v.pinned, inspector: NoLaunchTokens())
        let now = v.now
        runner.now = { Date(timeIntervalSince1970: now) }
        let key = try SharedVectors.user()
        do {
            try await runner.run(plan, limits: [:], bindings: PlanBindings(destination: .confirmedList(list(v)), classes: [.disperse]), fees: try PlanFees(plan: plan, pinned: v.pinned),
                                 signer: { key })
            XCTFail("a plan with no step settled")
        } catch let f as PlanRunner.Failure {
            guard case .refused = f else { return XCTFail("\(f)") }
        }
        // A list the steps paid only part of is never finished.
        var check = PlanBindings.Check(PlanBindings(destination: .confirmedList(list(v))), user: v.user, pinned: v.pinned)
        XCTAssertThrowsError(try check.finish())
        try check.step(v.intent, spends: true, last: true)
        XCTAssertNoThrow(try check.finish())
    }

    /// Fails before the fix: a restore step whose intent lists a trustline passed the list's check, so a fee-0
    /// `changeTrust` of the server's choosing was signed and held the user's own reserve.
    func testARestoreStepThatDoesAnythingElseIsRefused() throws {
        let v = try vector("disperse ok")
        let bindings = PlanBindings(destination: .confirmedList(list(v)))
        let spam = Intent(kind: "restore", summary: "", spend: [:], ops: ["changeTrust"], trust: ["SPAM:\(v.sponsor)"])
        let both = Intent(kind: "restore", summary: "", spend: [:], ops: ["restoreFootprint", "changeTrust"], trust: ["SPAM:\(v.sponsor)"])
        let receiving = Intent(kind: "restore", summary: "", spend: [:], receive: ["C": "1"], ops: ["restoreFootprint"])
        for intent in [spam, both, receiving] {
            var check = PlanBindings.Check(bindings, user: v.user, pinned: v.pinned)
            XCTAssertThrowsError(try check.step(intent, spends: false, last: false), "\(intent.ops ?? [])")
        }
        // The shared vector: the verifiers refuse a restore that enables a trustline, whatever its intent lists.
        let vector = try self.vector("restore that enables a trustline")
        XCTAssertFalse(vector.expect.ok)
    }

    private func list(_ vectors: SharedVectors.Vector...) -> [Intent.Payout] { vectors.flatMap { $0.intent.payouts ?? [] } }

    private func assertNeverSigned(_ steps: [SharedVectors.Vector], bindings: PlanBindings, after sent: Int = 0, _ what: String, file: StaticString = #filePath, line: UInt = #line) async {
        let signed = SignCount()
        do {
            try await run(steps, bindings: bindings, signed: signed)
            XCTFail("\(what): signed", file: file, line: line)
        } catch let f as PlanRunner.Failure {
            XCTAssertEqual(f, .destinationNotConfirmed(step: steps[sent].name), what, file: file, line: line)
        } catch {
            XCTFail("\(what): \(error)", file: file, line: line)
        }
        XCTAssertEqual(signed.value, sent, what, file: file, line: line)
    }

    func testADispersalGoesOutForTheListTheUserConfirmed() async throws {
        let v = try vector("disperse ok")
        XCTAssertEqual(v.intent.payouts?.count, 3)
        let signed = SignCount()
        let results = try await run([v], bindings: PlanBindings(destination: .confirmedList(list(v))), signed: signed)
        XCTAssertEqual([results.count, signed.value], [1, 1])
        // Fifty payouts, the size of a full batch.
        let crowd = try vector("disperse of 50 payouts ok")
        let paid = try await run([crowd], bindings: PlanBindings(destination: .confirmedList(list(crowd))))
        XCTAssertEqual(paid.count, 1)
    }

    func testADispersalIsNeverSignedInAPlanTheUserConfirmedNoListFor() async throws {
        // Any other plan (a swap, a deposit, a launch, a send) has no list: a server that answers one of its steps
        // with a dispersal to addresses of its choosing, within the plan's spending limit, is refused.
        let v = try vector("disperse ok")
        let friend = try XCTUnwrap(v.intent.payouts?.first?.to)
        for bindings in [PlanBindings.none, PlanBindings(destination: .confirmed(to: friend, memo: nil)), PlanBindings(destination: .unchecked)] {
            await assertNeverSigned([v], bindings: bindings, "\(bindings.destination)")
        }
    }

    func testADispersalToOtherRecipientsOrAmountsThanTheConfirmedOnesIsNeverSigned() async throws {
        let v = try vector("disperse ok")
        let confirmed = list(v)
        let other = Intent.Payout(to: v.sponsor, amount: confirmed[1].amount)
        let cases: [(String, [Intent.Payout])] = [
            ("another address", [confirmed[0], other, confirmed[2]]),
            ("another amount", [confirmed[0], Intent.Payout(to: confirmed[1].to, amount: "251"), confirmed[2]]),
            ("another order", [confirmed[1], confirmed[0], confirmed[2]]),
            ("a recipient the transaction doesn't pay", confirmed + [other]),
            ("a recipient fewer", Array(confirmed.dropLast())),
            ("no recipients", []),
            ("an amount that is no number", [confirmed[0], Intent.Payout(to: confirmed[1].to, amount: "250.0"), confirmed[2]]),
        ]
        for (what, list) in cases {
            await assertNeverSigned([v], bindings: PlanBindings(destination: .confirmedList(list)), what)
        }
        // The same amount written another way is the same amount.
        let padded = [confirmed[0], Intent.Payout(to: confirmed[1].to, amount: "0250"), confirmed[2]]
        let paid = try await run([v], bindings: PlanBindings(destination: .confirmedList(padded)))
        XCTAssertEqual(paid.count, 1)
    }

    func testBatchesPayTheListInOrderAndTheLastBatchPaysItsLast() async throws {
        let first = try vector("disperse ok")
        let second = try vector("disperse to the same address twice ok")
        let signed = SignCount()
        let results = try await run([first, second], bindings: PlanBindings(destination: .confirmedList(list(first, second))), signed: signed)
        XCTAssertEqual([results.count, signed.value], [2, 2])
        // A second batch that pays the first one's recipients again: the first went out, the second is never signed.
        await assertNeverSigned([first, first], bindings: PlanBindings(destination: .confirmedList(list(first, second))), after: 1, "a batch paid twice")
        // The list has a recipient no batch pays: the plan's last step is refused.
        let more = list(first, second) + [Intent.Payout(to: first.sponsor, amount: "1")]
        await assertNeverSigned([first, second], bindings: PlanBindings(destination: .confirmedList(more)), after: 1, "a recipient left unpaid")
        // The batches in another order than the list's.
        await assertNeverSigned([second, first], bindings: PlanBindings(destination: .confirmedList(list(first, second))), "batches out of order")
    }

    func testTheTotalStaysWithinWhatTheUserConfirmedAcrossBatches() async throws {
        let first = try vector("disperse ok")
        let second = try vector("disperse to the same address twice ok")
        let usdc = try XCTUnwrap(first.intent.spend.keys.first)
        let signed = SignCount()
        do {
            // 400 then 12: a limit of 411 lets the first batch go and stops the second.
            try await run([first, second], bindings: PlanBindings(destination: .confirmedList(list(first, second))), limits: [usdc: 411], signed: signed)
            XCTFail("a batch above the confirmed total was signed")
        } catch let f as PlanRunner.Failure {
            XCTAssertEqual(f, .overLimit(asset: usdc))
        }
        XCTAssertEqual(signed.value, 1)
    }

    func testTheListsChecksStepByStep() throws {
        let v = try vector("disperse ok")
        let pinned = v.pinned
        let contract = try XCTUnwrap(pinned.contracts("disperse").first)
        let payouts = list(v)
        let bindings = PlanBindings(destination: .confirmedList(payouts))
        func step(kind: String = "disperse", calls: [Intent.Call]? = nil, ops: [String]? = nil, to: String? = nil, memo: Intent.Memo? = nil,
                  payouts list: [Intent.Payout]? = payouts, spend: [String: String] = ["C": "1"]) -> Intent {
            Intent(kind: kind, summary: "", spend: spend, calls: calls ?? [Intent.Call(contract: contract, fn: "disperse")], ops: ops, to: to, memo: memo, payouts: list)
        }
        func refusal(_ intent: Intent, last: Bool = true, pinned p: PinnedContracts? = pinned) -> String? {
            var check = PlanBindings.Check(bindings, user: v.user, pinned: p)
            do {
                try check.step(intent, spends: true, last: last)
                return nil
            } catch PlanBindings.Refusal.destination(let reason) {
                return reason
            } catch {
                return "\(error)"
            }
        }
        XCTAssertNil(refusal(step()))
        XCTAssertEqual(refusal(step(to: v.sponsor)), "the transaction pays an address you didn't confirm")
        XCTAssertEqual(refusal(step(memo: Intent.Memo(type: "text", value: "x"))), "the transaction carries a memo you didn't confirm")
        // Only the pinned Disperse's own call, and no classic operation beside it.
        let notDisperse = "the transaction isn't a payment to the recipients you confirmed"
        XCTAssertEqual(refusal(step(calls: [Intent.Call(contract: v.sponsor, fn: "disperse")])), notDisperse)
        XCTAssertEqual(refusal(step(calls: [Intent.Call(contract: contract, fn: "transfer")])), notDisperse)
        XCTAssertEqual(refusal(step(calls: [Intent.Call(contract: contract, fn: "disperse"), Intent.Call(contract: v.sponsor, fn: "transfer")])), notDisperse)
        XCTAssertEqual(refusal(step(calls: [])), notDisperse)
        XCTAssertEqual(refusal(step(ops: ["payment"])), notDisperse)
        XCTAssertEqual(refusal(step(), pinned: nil), notDisperse, "without the build's pins nothing names the Disperse contract")
        let otherRole = PinnedContracts(network: .testnet, sponsor: v.sponsor, launchTokenWasmHash: "", roles: ["all": [contract]], setupAsset: "",
                                        feePolicy: .standard)
        XCTAssertEqual(refusal(step(), pinned: otherRole), notDisperse, "the contract pinned under another role")
        XCTAssertEqual(refusal(step(payouts: nil)), "the transaction pays other recipients or amounts than the ones you confirmed")
        XCTAssertEqual(refusal(step(payouts: Array(payouts.dropLast()))), "the transaction doesn't pay every recipient you confirmed")
        XCTAssertNil(refusal(step(payouts: Array(payouts.dropLast())), last: false), "a batch that isn't the last pays the first of them")
        // A restore before a batch brings archived data back and pays nobody; the plan can't end on it.
        let restore = Intent(kind: "restore", summary: "", spend: [:], ops: ["restoreFootprint"])
        var check = PlanBindings.Check(bindings, user: v.user, pinned: pinned)
        XCTAssertNoThrow(try check.step(restore, spends: false, last: false))
        XCTAssertEqual(check.paid, 0)
        XCTAssertNoThrow(try check.step(step(), spends: true, last: true))
        XCTAssertEqual(check.paid, 3)
        XCTAssertEqual(refusal(restore), "the transaction pays none of the recipients you confirmed")
        XCTAssertEqual(refusal(Intent(kind: "restore", summary: "", spend: ["C": "1"], ops: ["restoreFootprint"]), last: false), notDisperse)
        // Under every other destination, a step that lists recipients is refused, whatever else it says.
        for other in [PlanBindings.Destination.own, .confirmed(to: v.sponsor, memo: nil), .unchecked] {
            var plain = PlanBindings.Check(PlanBindings(destination: other), user: v.user, pinned: pinned)
            XCTAssertThrowsError(try plain.step(step(to: other == .own ? nil : v.sponsor), spends: true, last: true)) {
                XCTAssertEqual($0 as? PlanBindings.Refusal, .destination(reason: "the transaction pays recipients you didn't confirm"))
            }
        }
    }

    func testTheApiSendsTheListAndReadsThePlanAndTheCheck() throws {
        // What the two calls answer, as the fixtures have them.
        let plan: PlanView = try ApiFixtures.decode("plan-disperse")
        let step = try XCTUnwrap(plan.steps.first)
        XCTAssertEqual([plan.kind, step.stepKind, step.label], ["disperse", "disperse", "Send to 3 recipients"])
        XCTAssertEqual(step.intent?.payouts?.map(\.amount), ["125000000", "30000000", "5000000"])
        XCTAssertEqual(step.intent?.display?["count"], .number(3))
        let check: StellarDisperseCheck = try ApiFixtures.decode("disperse-check")
        XCTAssertEqual(check.asset, "USDC")
        XCTAssertEqual(check.recipients.map(\.kind), ["account", "account", "account", "contract", "contract", "account", "account"])
        XCTAssertEqual(check.recipients.map(\.trusts), [true, false, false, nil, nil, true, true])
        XCTAssertEqual(check.recipients.map(\.exists), [true, true, false, true, false, true, true])
        // A dispersal's Activity item carries its recipients.
        let page: StellarActivityPage = try ApiFixtures.decode("activity.disperse")
        XCTAssertEqual(page.items.map { $0.payouts?.count }, [1, 3])
        XCTAssertEqual(page.items.last?.payouts?.first, Intent.Payout(to: try XCTUnwrap(page.items.last?.payouts?.first?.to), amount: "1250000000"))
    }
}
