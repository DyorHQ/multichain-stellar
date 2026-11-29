// The Stellar section's app-side foundations (docs/DESIGN-stellar-parity.md §3.8, §3.9, §3.10, §4.6, §8.7, §12.2): the
// review's fee words, enabled assets, XLM preflight and progress, checked addresses, the media pipeline's sources, the
// saved figures and the build's pins and media base.
@testable import DyorHQ
import DyorKit
import DyorLite
import StellarKit
import SwiftUI
import XCTest

@MainActor
final class StellarFoundationsTests: XCTestCase {
    // MARK: - The review's Max network fee (§4.6)

    /// The API's plan fixture's built step: an Enable USDC transaction declaring 0.001 XLM, from GCLJ….
    private static let trustXDR = "AAAAAgAAAACWkx+5IqHDdKtQ/Z773xUBaGRNzFg8rllQIi8Zjpt54AAAJxAAToEGAAAAAQAAAAEAAAAAas9OLAAAAABqz1CEAAAAAAAAAAEAAAAAAAAABgAAAAFVU0RDAAAAAEI+fQXy7K+/7BkrIVo/G+lq7bjY5wJUq+NBPgIH3layf/////////8AAAAAAAAAAA=="

    /// A step of a plan as the API sends it. A built one is `trustXDR`, its intent `intentKind` (`trust`, or the setup's
    /// `activate`, which enables USDC with the account); one not built yet declares `maxFee` as its ceiling.
    private func step(_ id: String, kind: String, built: Bool, intentKind: String = "trust", maxFee: String = "500000",
                      reserveDelta: Int = 0) -> [String: Any] {
        var step: [String: Any] = ["id": id, "label": "Step \(id)", "status": built ? "built" : "pending", "stepKind": kind,
                                   "maxFee": built ? "10000" : maxFee, "feePayer": "user", "reserveDelta": reserveDelta]
        if built {
            step["xdr"] = Self.trustXDR
            let usdc = "USDC:GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5"
            let intent: [String: Any] = intentKind == "activate"
                ? ["kind": intentKind, "summary": "Create your Stellar account (paid by DyorHQ)", "spend": [String: String](),
                   "ops": ["beginSponsoringFutureReserves", "createAccount", "changeTrust", "endSponsoringFutureReserves"], "trust": [usdc]]
                : ["kind": intentKind, "summary": "Enable USDC", "spend": [String: String](), "ops": ["changeTrust"], "trust": [usdc],
                   "display": ["asset": "USDC"]]
            step["intent"] = intent
        }
        return step
    }

    private func plan(_ steps: [[String: Any]]) throws -> PlanView {
        let json: [String: Any] = ["planId": "p1", "kind": "swap", "expiresAt": "2026-10-14T09:56:00.000Z", "steps": steps]
        return try JSONDecoder().decode(PlanView.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func fees(_ steps: [[String: Any]], pinned: PinnedContracts = .testnet) throws -> PlanFees {
        try PlanFees(plan: plan(steps), pinned: pinned)
    }

    /// The pins of a network whose sponsor is the fixture's source, so its setup (`activate`) is one DyorHQ pays.
    private func sponsorPins() throws -> PinnedContracts {
        let source = try TransactionEnvelope(base64: Self.trustXDR).transaction.source
        return PinnedContracts(network: .testnet, sponsor: source, launchTokenWasmHash: "", roles: [:], setupAsset: "",
                               feePolicy: PinnedContracts.testnet.feePolicy)
    }

    func testOneBuiltStepReadsUpToItsFee() throws {
        let summary = StellarFeeSummary(try fees([step("s1", kind: "trust", built: true)]))
        XCTAssertEqual(StellarFormat.feeSummary(summary), "Up to 0.001 XLM")
    }

    func testStepsNotBuiltYetAreCountedAfterTheFee() throws {
        let summary = StellarFeeSummary(try fees([step("s1", kind: "trust", built: true), step("s2", kind: "swap_soroswap", built: false),
                                                  step("s3", kind: "swap_soroswap", built: false)]))
        XCTAssertEqual(StellarFormat.feeSummary(summary), "Up to 0.001 XLM + 2 more steps")
    }

    func testAPlanWithNothingBuiltIsPricedAsEachStepIsSigned() throws {
        let summary = StellarFeeSummary(try fees([step("s1", kind: "swap_soroswap", built: false)]))
        XCTAssertEqual(StellarFormat.feeSummary(summary), "Priced as each step is signed")
    }

    /// Testnet has no fee ceilings: the review's "Network fee" row says about what the user's steps will cost together,
    /// a built step at its own fee and one not built yet at its estimate, and still "Paid by DyorHQ" for what the phone
    /// checked DyorHQ pays.
    func testWithoutCeilingsTheFeeRowSaysAboutWhatTheStepsCost() throws {
        let plan = try fees([step("s1", kind: "trust", built: true), step("s2", kind: "swap_soroswap", built: false)])
        let quoted = try estimates(["swap_soroswap": "700000"])
        let total = StellarFeeSummary.estimatedTotal(plan, estimates: quoted)
        XCTAssertEqual(total, 10_000 + 700_000)
        XCTAssertEqual(StellarFormat.feeEstimate(StellarFeeSummary(plan), stroops: total), "About 0.071 XLM")
        // Before /v1/fees is read, the shipped default (0.05 XLM for a Soroswap swap).
        XCTAssertEqual(StellarFeeSummary.estimatedTotal(plan, estimates: nil), 10_000 + 500_000)
        let setup = try fees([step("s1", kind: "activate", built: true, intentKind: "activate")], pinned: sponsorPins())
        XCTAssertEqual(StellarFormat.feeEstimate(StellarFeeSummary(setup), stroops: StellarFeeSummary.estimatedTotal(setup, estimates: nil)), StellarFormat.sponsoredFee)
    }

    /// The review chooses between its two fee wordings from the pins this build signs with, never from the session's
    /// store: a review drawn again with no store (a sign-out under an open sheet) keeps testnet's wording on a testnet
    /// build, where falling back to mainnet's would promise a fee check that doesn't happen there. The fee row and the
    /// main footer both read it.
    func testTheReviewsFeeWordingFollowsTheBuildsPinsEvenWithNoStore() throws {
        XCTAssertFalse(StellarReviewFees.ceilings(.testnet), "testnet's pins carry no user fee ceilings")
        let ceilinged = PinnedContracts(network: .mainnet, sponsor: "", launchTokenWasmHash: "", roles: [:], setupAsset: "",
                                        feePolicy: FeePolicy(maxFee: 6_000_000, maxInclusionFeePerOp: 10_000, planMaxFee: 12_000_000))
        XCTAssertTrue(StellarReviewFees.ceilings(ceilinged), "a network with user fee ceilings")
        XCTAssertEqual(StellarReviewFees.ceilings(), LiteGate.pinned.feePolicy.userCeilings, "this build's own pins")
        XCTAssertFalse(StellarReviewFees.ceilings(), "this build pins testnet: its review never says the fee is checked")

        var folder = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { folder.deleteLastPathComponent() } // StellarFoundationsTests.swift → Tests → Internal → ios
        let sheet = try String(contentsOf: folder.appendingPathComponent("DyorHQ/Lite/Wallet/StellarConfirmationSheet.swift"), encoding: .utf8)
        XCTAssertTrue(sheet.contains("private var ceilings: Bool { StellarReviewFees.ceilings() }"), "the sheet reads the build's pins")
        XCTAssertFalse(sheet.contains("feeCeilings"), "never the store's figure, which a review can outlive")
        XCTAssertFalse(sheet.contains("let ceilings ="), "no figure of the fee section's own")
        XCTAssertEqual(sheet.components(separatedBy: "if ceilings {").count - 1, 2, "the main footer and the fee row")
    }

    func testDyorHQPaysOnlyWhatThePhoneChecked() throws {
        // The account's setup, sent from the pinned sponsor: checked on the phone, so the sponsored value.
        let summary = StellarFeeSummary(try fees([step("s1", kind: "activate", built: true, intentKind: "activate")], pinned: sponsorPins()))
        XCTAssertEqual(summary.value, .paidByDyorHQ)
        XCTAssertEqual(StellarFormat.feeSummary(summary), StellarFormat.sponsoredFee)
        XCTAssertTrue(StellarFormat.sponsoredFee.hasSuffix("by DyorHQ"), StellarFormat.sponsoredFee)
        XCTAssertEqual(summary.sponsorReason, .setup)
        // The same transaction from anyone but the pinned sponsor is the user's to pay, whatever the server says.
        let mine = StellarFeeSummary(try fees([step("s1", kind: "activate", built: true, intentKind: "activate")]))
        XCTAssertEqual(StellarFormat.feeSummary(mine), "Up to 0.001 XLM")
        XCTAssertNil(mine.sponsorReason)
    }

    func testTheEnableSectionListsTrustStepsAndTheSetupsUSDC() throws {
        let steps = try plan([step("s1", kind: "activate", built: true, intentKind: "activate"), step("s2", kind: "trust", built: true),
                              step("s3", kind: "swap_soroswap", built: false), step("s4", kind: "activate", built: false)]).steps
        typealias Review = StellarConfirmationSheet<EmptyView>
        // The setup enables USDC with the account, as its transaction's changeTrust says; a setup not built yet says nothing
        // it enables, and a swap enables nothing. One row per trustline: the trust step changes the same one, so USDC is
        // said once, with one reserve line, the setup's.
        let rows = Review.enableRows(steps, names: [:]) { $0.id == "s1" }
        XCTAssertEqual(rows.map(\.code), ["USDC"])
        XCTAssertEqual(rows.map(\.sponsored), [true], "the setup's")
        XCTAssertEqual(Review.enableRows(Array(steps.dropFirst()), names: [:]) { _ in false }.map(\.code), ["USDC"], "the trust step's own")
        // Only the setup the phone checked is DyorHQ's: "DyorHQ pays this reserve." under it, the user's reserve otherwise.
        let sponsored = try fees([step("s1", kind: "activate", built: true, intentKind: "activate"), step("s2", kind: "trust", built: true)],
                                 pinned: sponsorPins())
        XCTAssertEqual(sponsored.step("s1")?.payer, .dyorHQ(.setup))
        XCTAssertEqual(sponsored.step("s2")?.payer, .user)
    }

    /// A plan step as the review reads it: the server's label (`stepKind`), and its intent and transaction when it has
    /// them.
    private func reviewStep(_ id: String, label: String?, intent: String? = nil, trust: [String]? = nil, ops: [String]? = nil,
                            xdr: String? = nil) throws -> PlanStep {
        var json: [String: Any] = ["id": id, "label": "Step \(id)", "status": xdr == nil ? "pending" : "built", "maxFee": "10000",
                                   "feePayer": "user", "reserveDelta": 0]
        if let label { json["stepKind"] = label }
        if let intent {
            var body: [String: Any] = ["kind": intent, "summary": "x", "spend": [String: String]()]
            if let trust { body["trust"] = trust }
            if let ops { body["ops"] = ops }
            json["intent"] = body
        }
        if let xdr { json["xdr"] = xdr }
        return try JSONDecoder().decode(PlanStep.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testTheReviewSaysWhatTheTransactionEnablesWhateverItsLabel() throws {
        typealias Review = StellarConfirmationSheet<EmptyView>
        let usdc = "USDC:GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5"
        func codes(_ steps: [PlanStep], names: [String: String] = [:]) -> [String] {
            Review.enableRows(steps, names: names) { _ in false }.map(\.code)
        }
        // A changeTrust in a step labelled as something else is still an Enable row.
        XCTAssertEqual(codes([try reviewStep("s1", label: "payment", intent: "payment", xdr: Self.trustXDR)]), ["USDC"])
        // A step labelled trust whose transaction changes no trustline enables nothing.
        guard case .changeTrust(_, let limit)? = try TransactionEnvelope(base64: Self.removeTrustXDR).transaction.operations.first?.body else {
            return XCTFail("the fixture is a changeTrust")
        }
        XCTAssertEqual(limit, 0)
        let noTrust = try reviewStep("s1", label: "trust", intent: "trust", trust: [usdc], xdr: Self.removeTrustXDR)
        XCTAssertEqual(codes([noTrust]), [], "a limit of 0 removes a trustline: nothing is enabled")
        // Not built yet: what its intent lists, by the name the screen gave it.
        XCTAssertEqual(codes([try reviewStep("s1", label: "swap_soroswap", intent: "swap", trust: [usdc])], names: ["USDC": "Blend USDC"]),
                       ["Blend USDC"])
        // An Enable step with no intent yet: one row by its label, until it is built.
        XCTAssertEqual(Review.enableRows([try reviewStep("s9", label: "trust")], names: [:]) { _ in false }.map(\.id), ["s9"])
        // Nothing else enables anything.
        XCTAssertEqual(codes([try reviewStep("s1", label: "swap_soroswap", intent: "swap"), try reviewStep("s2", label: nil)]), [])
    }

    /// A transaction that restores archived data (the verifier vectors' "restore outside its own intent").
    private static let restoreXDR = "AAAAAgAAAADjcmgwoLYMtfUshEz/zU7tZeulwVXomyZBFWJyTnHlRAAAw7QAAAAAAAAAKgAAAAEAAAAAAAAAAAAAAABrSdMsAAAAAAAAAAEAAAAAAAAAGgAAAAAAAAABAAAAAAAAAAAAAAABAAAABgAAAAHyPu5NZdnD/NQ5xCYIUt23WLZG9ttw8c+qvuIvGEGULgAAABQAAAABAAAAAAAAAAAAAAAAAAAAAAAAw1AAAAAA"

    func testTheReviewSaysWhatARestoreStepDoesWhateverItsLabel() throws {
        typealias Review = StellarConfirmationSheet<EmptyView>
        XCTAssertTrue(Review.restores(try reviewStep("s1", label: "payment", intent: "restore")), "its intent")
        XCTAssertTrue(Review.restores(try reviewStep("s1", label: "payment", intent: "payment", ops: ["restoreFootprint"])), "its intent's operations")
        XCTAssertTrue(Review.restores(try reviewStep("s1", label: "payment", intent: "payment", xdr: Self.restoreXDR)), "its transaction")
        XCTAssertTrue(Review.restores(try reviewStep("s1", label: "restore")), "a step with no intent yet, by its label")
        XCTAssertFalse(Review.restores(try reviewStep("s1", label: "restore", intent: "payment")), "once there is an intent, not the label alone")
        XCTAssertFalse(Review.restores(try reviewStep("s1", label: "trust", intent: "trust", xdr: Self.trustXDR)))
    }

    // MARK: - The review's run

    func testARunThatStopsAfterReachingTheNetworkSaysSoWhenItReturns() async throws {
        // The runner reports from its own task: a step signed and sent, then a prompt dismissed. When the run returns, its
        // progress is already where it got, so the sheet records what may have been paid (`onEnded`), and says only the
        // steps above were sent.
        let run = StellarReviewRun()
        let results = await run.start(titles: ["s1": "Send to 2 recipients (1 of 2)"], title: "Send", passkey: false, failure: { _ in "failed" }) { onEvent in
            await Task.detached {
                onEvent(.signing(stepId: "s1", label: "Send"))
                onEvent(.signed(stepId: "s1", hash: "ab", payouts: 50))
                onEvent(.submitted(stepId: "s1", hash: "ab"))
            }.value
            throw LiteSession.Failure.cancelled
        }
        XCTAssertNil(results)
        XCTAssertTrue(run.progress.reachedNetwork, "every event was applied before the run returned")
        XCTAssertEqual(run.phase, .failed(tr("Stopped at \(BiometricGate.promptName). Only the steps above were sent.")))
        XCTAssertEqual(run.progress.payouts("s1"), 50)

        // One that settles: its last event is in too.
        let settled = StellarReviewRun()
        let done = await settled.start(titles: [:], title: "Send", passkey: false, failure: { _ in "failed" }) { onEvent in
            await Task.detached { onEvent(.confirmed(stepId: "s1", hash: "ab")) }.value
            return []
        }
        XCTAssertEqual(done, [])
        XCTAssertEqual(settled.phase, .done)
        XCTAssertTrue(settled.progress.reachedNetwork)

        // By construction, not by scheduling: the runner's events go through one stream, drained before every end the run
        // reads. A task per event, as before, lands in no order Swift promises against the run's own return, which a test
        // can't force either way.
        var folder = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { folder.deleteLastPathComponent() } // StellarFoundationsTests.swift → Tests → Internal → ios
        let sheet = try String(contentsOf: folder.appendingPathComponent("DyorHQ/Lite/Wallet/StellarConfirmationSheet.swift"), encoding: .utf8)
        let start = try XCTUnwrap(sheet.range(of: "func start(titles: [String: String]")).lowerBound
        let source = String(sheet[start...].prefix(2_400))
        XCTAssertTrue(source.contains("let results = try await run { event in sink.yield(event) }"), "every event through the stream")
        XCTAssertEqual(source.components(separatedBy: "await applied()").count - 1, 3, "drained before .done, and before each failure")
        XCTAssertFalse(source.contains("Task { @MainActor in self.record"), "no task per event")
    }

    /// `trustXDR` with its changeTrust's limit set to 0: the same transaction removing the trustline.
    private static var removeTrustXDR: String {
        var bytes = [UInt8](Data(base64Encoded: trustXDR) ?? Data())
        let most: [UInt8] = [0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
        if let at = (0...(bytes.count - 8)).first(where: { Array(bytes[$0..<$0 + 8]) == most }) {
            bytes.replaceSubrange(at..<at + 8, with: [UInt8](repeating: 0, count: 8))
        }
        return Data(bytes).base64EncodedString()
    }

    // MARK: - Not enough XLM (§4.6)

    /// 1.5 XLM kept (one subentry at a 0.5 XLM base reserve), and `spendable` above it.
    private func position(spendable: Int64) -> XLMReserve {
        XLMReserve(balance: 15_000_000 + spendable, baseReserve: 5_000_000, subentries: 1)
    }

    private func estimates(_ byKind: [String: String]) throws -> StellarFees {
        let json: [String: Any] = ["network": "testnet", "baseReserve": "5000000", "baseFee": "100",
                                   "inclusionFee": ["classic": "100", "soroban": "150"], "estimates": byKind, "estimateBasis": [String: String]()]
        return try JSONDecoder().decode(StellarFees.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func shortage(_ plan: PlanFees, limits: [String: Int64] = [:], spendable: Int64, estimates: StellarFees? = nil,
                          policy: FeePolicy = .standard) -> StellarXLMShortage? {
        StellarXLMShortage.of(fees: LiteStore.feeKeepBack(plan, policy: policy, estimates: estimates), newReserves: plan.newReserves, limits: limits,
                              position: position(spendable: spendable), isXLM: { $0 == "XLM" })
    }

    func testThePreflightCountsFeesXLMSpentAndNewReserves() throws {
        // A built step's own fee (0.001 XLM) and its trustline's reserve, a step not built yet at twice its estimate
        // (testnet has no fee ceilings: the figure Max keeps back too, LiteStore.feeKeepBack), and the XLM the plan
        // spends; another asset's spend isn't XLM.
        let plan = try fees([step("s1", kind: "trust", built: true, reserveDelta: 1), step("s2", kind: "swap_soroswap", built: false)])
        let limits: [String: Int64] = ["XLM": 20_000_000, "USDC": 99_000_000]
        let quoted = try estimates(["swap_soroswap": "700000"])
        let payable: Int64 = 10_000 + 2 * 700_000 + 20_000_000
        let need = payable + 5_000_000
        XCTAssertNil(shortage(plan, limits: limits, spendable: need, estimates: quoted), "exactly enough")

        // The reserve alone breaks it: Stellar's minimum balance.
        let reserve = try XCTUnwrap(shortage(plan, limits: limits, spendable: need - 1, estimates: quoted))
        XCTAssertEqual(reserve, StellarXLMShortage(fee: false, need: need, spendable: need - 1, minBalance: 15_000_000))
        // The fee and the XLM spent can't be paid: the network fee.
        let fee = try XCTUnwrap(shortage(plan, limits: limits, spendable: payable - 1, estimates: quoted))
        XCTAssertTrue(fee.fee)
        XCTAssertEqual(fee.need, need)

        // Before `/v1/fees` is read, the shipped defaults price the step not built yet (0.05 XLM for a Soroswap swap).
        XCTAssertEqual(shortage(plan, limits: limits, spendable: 0)?.need, 10_000 + 2 * 500_000 + 20_000_000 + 5_000_000)
        // Where the network has fee ceilings (a mainnet policy), a step not built yet counts its class's ceiling.
        let mainnet = FeePolicy(maxFee: 6_000_000, maxInclusionFeePerOp: 10_000, caps: [.swap: FeeCap(maxFee: 1_240_000, maxResourceFee: 1_230_000)],
                                planMaxFee: 12_000_000)
        XCTAssertEqual(shortage(plan, limits: limits, spendable: 0, estimates: quoted, policy: mainnet)?.need, 10_000 + 1_240_000 + 20_000_000 + 5_000_000)
        // A kind with no estimate anywhere counts its ceiling, within its class's (an activation's kind is classic: 20,000).
        let unestimated = try fees([step("s1", kind: "activate", built: false, maxFee: "15000")])
        XCTAssertEqual(shortage(unestimated, spendable: 0)?.need, 15_000)
        // A kind the phone doesn't know is never priced at all: the plan is refused.
        XCTAssertThrowsError(try fees([step("s1", kind: "launch_mystery", built: false, maxFee: "200000")])) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "Step s1", reason: PlanBindings.unknownKind))
        }
    }

    func testThePreflightLeavesOutWhatDyorHQPays() throws {
        // The setup the phone checked is the sponsor's: nothing for the account to cover.
        let setup = [step("s1", kind: "activate", built: true, intentKind: "activate")]
        XCTAssertNil(shortage(try fees(setup, pinned: sponsorPins()), spendable: 0))
        // The same step from anyone else is the user's: its fee counts.
        XCTAssertEqual(shortage(try fees(setup), spendable: 0), StellarXLMShortage(fee: true, need: 10_000, spendable: 0, minBalance: 15_000_000))
    }

    // MARK: - Progress (§8.7)

    func testASeedAccountsRowDoesntChangeWhenItsStepIsSigned() {
        var progress = StellarPlanProgress()
        progress.apply(.building(stepId: "s1", label: "Step s1"), title: "Swap", passkey: false)
        progress.apply(.signing(stepId: "s1", label: "Step s1"), title: "Swap", passkey: false)
        // Its one App Lock prompt, if any, came at Confirm.
        XCTAssertEqual(progress.steps, [.preparing("Swap")])
        XCTAssertFalse(progress.reachedNetwork)
        progress.apply(.submitted(stepId: "s1", hash: "h1"), title: "Swap", passkey: false)
        XCTAssertEqual(progress.steps, [.sent("Swap", hash: "h1")])
        XCTAssertTrue(progress.reachedNetwork)
        progress.apply(.confirmed(stepId: "s1", hash: "h1"), title: "Swap", passkey: false)
        XCTAssertEqual(progress.steps, [.confirmed("Swap", hash: "h1")])

        // A step signed before any other event shows as being prepared.
        progress.apply(.signing(stepId: "s2", label: "Step s2"), title: "Enable USDC", passkey: false)
        XCTAssertEqual(progress.steps, [.confirmed("Swap", hash: "h1"), .preparing("Enable USDC")])
    }

    func testAPasskeyAccountsRowWaitsOnItsPasskey() {
        var progress = StellarPlanProgress()
        progress.apply(.building(stepId: "s1", label: "Step s1"), title: "Swap", passkey: true)
        progress.apply(.signing(stepId: "s1", label: "Step s1"), title: "Swap", passkey: true)
        XCTAssertEqual(progress.steps, [.confirming("Swap")])
        XCTAssertFalse(progress.reachedNetwork)
    }

    func testARowNeverGoesBackAndRowsKeepTheOrderTheirStepsStarted() {
        var progress = StellarPlanProgress()
        progress.apply(.building(stepId: "s1", label: "Step s1"), title: "Enable USDC", passkey: true)
        progress.apply(.submitted(stepId: "s1", hash: "h1"), title: "Enable USDC", passkey: true)
        // Events that arrive late leave the furthest row.
        progress.apply(.signing(stepId: "s1", label: "Step s1"), title: "Enable USDC", passkey: true)
        progress.apply(.building(stepId: "s1", label: "Step s1"), title: "Enable USDC", passkey: true)
        XCTAssertEqual(progress.steps, [.sent("Enable USDC", hash: "h1")])

        progress.apply(.building(stepId: "s2", label: "Step s2"), title: "Swap", passkey: true)
        progress.apply(.confirmed(stepId: "s1", hash: "h1"), title: "Enable USDC", passkey: true)
        progress.apply(.submitted(stepId: "s1", hash: "h1"), title: "Enable USDC", passkey: true)
        XCTAssertEqual(progress.steps, [.confirmed("Enable USDC", hash: "h1"), .preparing("Swap")])
    }

    func testAmountsAndFeesAreWrittenAsTheAppWritesThem() {
        XCTAssertEqual(StellarFormat.xlm(stroops: 154_000), "0.0154 XLM")
        XCTAssertEqual(StellarFormat.xlm(stroops: 30_000_000), "3 XLM")
        XCTAssertEqual(StellarFormat.units(12_505_000_000), "1,250.5")
        XCTAssertEqual(StellarFormat.amount(125_000_000, code: "USDC"), "12.5 USDC")
        // A field is written exactly, with no grouping, so it reads back as it was written.
        XCTAssertEqual(StellarFormat.plain(units: 12_505_000_000), "1250.5")
        XCTAssertEqual(StellarFormat.plain(units: 1), "0.0000001")
        XCTAssertEqual(StellarFormat.units("not a number"), "—")
        XCTAssertNotNil(StellarFormat.date("2026-10-14T09:41:00.000Z"))
        XCTAssertNotNil(StellarFormat.date("2026-10-14T09:41:00Z"))
    }

    // MARK: - Checked addresses, the only pasteboard source (§3.10 rule 1)

    private let account = "GCLJGH5ZEKQ4G5FLKD6Z5667CUAWQZCNZRMDZLSZKARC6GMOTN46BNYH"
    private let contract = "CDLZFC3SYJYDZT7K67VZ75HPJVIEUVNIXF47ZG2FB2RMQQVU2HHGCYSC"

    func testAnAddressIsTakenOnlyWithItsChecksum() throws {
        let checked = try XCTUnwrap(StellarAccountID(account))
        XCTAssertEqual(checked.kind, .account)
        XCTAssertEqual(checked.checksummed, account)
        XCTAssertEqual(checked.short, "GCLJ…BNYH")
        XCTAssertEqual(StellarAccountID("  \(account)\n")?.checksummed, account, "blanks around it are trimmed")
        XCTAssertEqual(StellarAccountID(account.lowercased())?.checksummed, account, "written back in its canonical form")
        XCTAssertEqual(StellarAccountID(contract)?.kind, .contract)

        // One character changed: the checksum fails.
        var typo = Array(account)
        typo[10] = typo[10] == "A" ? "B" : "A"
        XCTAssertNil(StellarAccountID(String(typo)))
        XCTAssertNil(StellarAccountID(String(account.dropLast())))
        XCTAssertNil(StellarAccountID(""))
        XCTAssertNil(StellarAccountID("0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"))
        // A secret key is never an address, so it can never be copied.
        let secret = try StellarSigner(seed: [UInt8](repeating: 5, count: 32)).secret
        XCTAssertNil(StellarAccountID(secret))
    }

    func testAnAddressOpensOnStellarExpertForThePinnedNetwork() throws {
        XCTAssertEqual(StellarAccountID(account)?.explorerURL(network: .testnet)?.absoluteString,
                       "https://stellar.expert/explorer/testnet/account/\(account)")
        XCTAssertEqual(StellarAccountID(contract)?.explorerURL(network: .testnet)?.absoluteString,
                       "https://stellar.expert/explorer/testnet/contract/\(contract)")
    }

    // MARK: - Images (§3.8)

    private let releaseBase = URL(string: "https://fmnjqrguvopusfufmirs.supabase.co/storage/v1/object/public/lite-media/")!
    private let releaseRender = URL(string: "https://fmnjqrguvopusfufmirs.supabase.co/storage/v1/render/image/public/lite-media/")!
    private let debugBase = URL(string: "http://127.0.0.1:8000/lite/v1/local-media/lite-media/")!

    private func upload(_ base: URL, ext: String = "jpg") -> String {
        "\(base.absoluteString)uploads/\(account)/0f8fad5b-d9cb-469f-a165-70867728950e.\(ext)"
    }

    func testReleaseLoadsTheRenderAtTheViewsBucketThenTheOriginal() {
        let uri = upload(releaseBase)
        let row = StellarImages.sources(uri, pointSize: 34, mediaBase: releaseBase, renderBase: releaseRender).map(\.url.absoluteString)
        XCTAssertEqual(row, [releaseRender.absoluteString + "uploads/\(account)/0f8fad5b-d9cb-469f-a165-70867728950e.jpg?width=96&resize=contain&quality=70", uri])
        // A page header (1200 px) is above the renderer's 768: the original alone. So is a gif, at any size.
        XCTAssertEqual(StellarImages.sources(uri, pointSize: 400, mediaBase: releaseBase, renderBase: releaseRender).map(\.url.absoluteString), [uri])
        let gif = upload(releaseBase, ext: "gif")
        XCTAssertEqual(StellarImages.sources(gif, pointSize: 34, mediaBase: releaseBase, renderBase: releaseRender).map(\.url.absoluteString), [gif])
    }

    func testDebugLoadsTheLocalOriginalsOnly() {
        let uri = upload(debugBase)
        XCTAssertEqual(StellarImages.sources(uri, pointSize: 34, mediaBase: debugBase, renderBase: nil).map(\.url.absoluteString), [uri])
        // Plain http only on the loopback: the same path on another host is refused.
        let elsewhere = uri.replacingOccurrences(of: "127.0.0.1", with: "example.com")
        XCTAssertEqual(StellarImages.sources(elsewhere, pointSize: 34, mediaBase: debugBase, renderBase: nil), [])
    }

    func testAnythingButDyorHQsOwnUploadsShowsLetters() {
        let uploads = upload(releaseBase)
        for uri in [nil, "", "https://evil.example/uploads/x.jpg", "ipfs://bafybeigdyrzt5sfp7udm7hu76uh7y26nf3efuylqabf3oclgtqy55fbzdi",
                    uploads + "?width=10", uploads.replacingOccurrences(of: "/uploads/", with: "/other/"),
                    uploads.replacingOccurrences(of: ".jpg", with: ".svg"), upload(releaseBase, ext: "mp4")] {
            XCTAssertEqual(StellarImages.sources(uri, pointSize: 34, mediaBase: releaseBase, renderBase: releaseRender), [], uri ?? "nil")
        }
        XCTAssertEqual(StellarImages.video(upload(releaseBase, ext: "mp4"), mediaBase: releaseBase)?.absoluteString, upload(releaseBase, ext: "mp4"))
        XCTAssertNil(StellarImages.video(uploads, mediaBase: releaseBase))
    }

    func testThisBuildPinsItsMediaBaseAndLocalNetworkingInDebugOnly() throws {
        // The internal Debug build (this test's host): the local stack's stand-in, originals only, and plain http to it.
        XCTAssertEqual(LiteGate.mediaBase, debugBase)
        XCTAssertNil(LiteGate.renderBase)
        let transport = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? [String: Any])
        XCTAssertEqual(transport["NSAllowsLocalNetworking"] as? Bool, true)
        XCTAssertEqual(LiteGate.environment.mediaBase, debugBase)
    }

    // MARK: - Pins (§6.16)

    func testReleaseIgnoresLitePinnedAndDebugSelectsQAPinsOnlyWhenTheyExist() {
        for setting in [nil, "", "testnet", "testnet-qa", "mainnet"] {
            XCTAssertEqual(LiteGate.pins(for: setting, debug: false), .testnet, "Release: \(setting ?? "nil")")
        }
        XCTAssertEqual(LiteGate.pins(for: nil, debug: true), .testnet)
        XCTAssertEqual(LiteGate.pins(for: "testnet", debug: true), .testnet)
        XCTAssertEqual(LiteGate.pins(for: "mainnet", debug: true), .testnet, "no mainnet pins yet: never one the build doesn't have")
        #if STELLAR_QA_PINS
        XCTAssertEqual(LiteGate.pins(for: "testnet-qa", debug: true), .testnetQA)
        #else
        XCTAssertEqual(LiteGate.pins(for: "testnet-qa", debug: true), .testnet, "without testnet-qa pins, testnet's")
        #endif
    }

    // MARK: - Saved figures (§3.9)

    private struct Figures: Codable, Equatable, Sendable {
        let total: Int
    }

    private let owner = Address(data: Data(repeating: 1, count: 20))!
    private let other = Address(data: Data(repeating: 2, count: 20))!

    private func temporarySaved() -> StellarSaved {
        let folder = FileManager.default.temporaryDirectory.appending(path: "stellar-saved-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return StellarSaved(screens: SavedScreens(directory: folder, build: "test"))
    }

    /// Waits until every save asked for so far is written: saves are written in order, so a later one that lands says
    /// the earlier ones were dealt with. It saves `marker`'s My Launchpad to tell.
    private func settle(_ saved: StellarSaved, marker: Address = Address(data: Data(repeating: 9, count: 20))!) async throws {
        let stamp = Int.random(in: 1...Int.max)
        saved.save(Figures(total: stamp), .myLaunchpad, owner: marker, savedAt: Date(), epoch: saved.epoch(for: marker))
        for _ in 0..<200 {
            if saved.load(Figures.self, .myLaunchpad, owner: marker)?.value.total == stamp { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("the saves were never written")
    }

    func testTheFoldersArePerNetworkAndDeployment() {
        let name = StellarSaved.folderName(pinned: .testnet)
        XCTAssertTrue(name.hasPrefix("saved-screens-stellar-testnet-"), name)
        XCTAssertNotNil(name.split(separator: "-").last.flatMap { $0.count == 8 ? UInt32($0, radix: 16) : nil }, name)
        // A redeploy's contracts: another folder, so the old deployment's figures never show.
        let redeployed = PinnedContracts(network: .testnet, sponsor: PinnedContracts.testnet.sponsor, launchTokenWasmHash: "",
                                         roles: ["launchpad": [contract]], setupAsset: "", feePolicy: PinnedContracts.testnet.feePolicy)
        XCTAssertNotEqual(StellarSaved.folderName(pinned: redeployed), name)
        XCTAssertEqual(StellarSaved.folderName(pinned: .testnet), name, "the same pins, the same folder")
    }

    func testForgettingAnAccountErasesItsFiguresAndNoOneElses() async throws {
        let saved = temporarySaved()
        saved.save(Figures(total: 5), .home, owner: owner, savedAt: Date(), epoch: saved.epoch(for: owner))
        saved.save(Figures(total: 7), .home, owner: other, savedAt: Date(), epoch: saved.epoch(for: other))
        try await settle(saved)
        XCTAssertEqual(saved.load(Figures.self, .home, owner: owner)?.value, Figures(total: 5))

        saved.forget(owner)
        XCTAssertNil(saved.load(Figures.self, .home, owner: owner))
        XCTAssertEqual(saved.load(Figures.self, .home, owner: other)?.value, Figures(total: 7))

        // A save asked for just before the forget never lands after it.
        saved.save(Figures(total: 6), .portfolio, owner: owner, savedAt: Date(), epoch: saved.epoch(for: owner))
        saved.forget(owner)
        try await settle(saved)
        XCTAssertNil(saved.load(Figures.self, .portfolio, owner: owner))
    }

    func testAReadThatBeganBeforeAForgetSavesNothing() async throws {
        let saved = temporarySaved()
        let began = saved.epoch(for: owner)
        saved.forget(owner) // Sign out of Stellar while the read was under way
        saved.save(Figures(total: 9), .home, owner: owner, savedAt: Date(), epoch: began)
        try await settle(saved)
        XCTAssertNil(saved.load(Figures.self, .home, owner: owner))

        // A read that begins after it is saved as any other.
        saved.save(Figures(total: 10), .home, owner: owner, savedAt: Date(), epoch: saved.epoch(for: owner))
        try await settle(saved)
        XCTAssertEqual(saved.load(Figures.self, .home, owner: owner)?.value, Figures(total: 10))

        // An erase of the device's figures guards the same way.
        let beforeErase = saved.epoch(for: owner)
        saved.screens.erase()
        saved.save(Figures(total: 11), .home, owner: owner, savedAt: Date(), epoch: beforeErase)
        try await settle(saved)
        XCTAssertNil(saved.load(Figures.self, .home, owner: owner))
    }

    func testSignOutAndEraseForgetTheAccountsStellarFigures() async throws {
        // `DyorHQLiteKeys.forget` (sign-out, erase this device) on the build's own saved figures.
        let account = Address(data: Data((0..<20).map { _ in UInt8.random(in: 0...255) }))!
        let saved = StellarSaved.shared
        saved.save(Figures(total: 3), .home, owner: account, savedAt: Date(), epoch: saved.epoch(for: account))
        // The account's own marker, which the forget erases with the rest: the app's real folder keeps nothing of the test.
        try await settle(saved, marker: account)
        XCTAssertEqual(saved.load(Figures.self, .home, owner: account)?.value, Figures(total: 3))
        DyorHQLiteKeys.forget(evm: account)
        XCTAssertNil(saved.load(Figures.self, .home, owner: account))
        XCTAssertNil(saved.load(Figures.self, .myLaunchpad, owner: account))
    }

    // MARK: - Text tables (§10)

    func testLiteTextIsInTheLiteAndStellarTables() {
        XCTAssertTrue(LiteText.isLiteTable("Lite"))
        XCTAssertTrue(LiteText.isLiteTable("StellarCommon"))
        XCTAssertTrue(LiteText.isLiteTable("StellarReview"))
        XCTAssertFalse(LiteText.isLiteTable("Stellar"))
        XCTAssertFalse(LiteText.isLiteTable("Localizable"))
        XCTAssertFalse(LiteText.isLiteTable(nil))
    }
}
