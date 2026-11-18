import Foundation
@testable import LiteClient
import StellarCore
import XCTest

/// A plan's fees as the phone works them out (DESIGN-stellar-parity §4.4; DESIGN-stellar-native §2.4): built steps from
/// their own transaction, unbuilt ones from their ceiling, nothing the verifier's fee caps refuse, and "Paid by DyorHQ"
/// read from the transaction (a fee of 0, or the sponsor's own setup), never from the server's word.
final class PlanFeesTests: XCTestCase {
    private let user = try! StellarSigner(seed: [UInt8](repeating: 7, count: 32)).address
    private let friend = try! StellarSigner(seed: [UInt8](repeating: 8, count: 32)).address
    private let sponsor = try! StellarSigner(seed: [UInt8](repeating: 9, count: 32)).address
    private var pinned: PinnedContracts { PinnedContracts(network: .testnet, sponsor: sponsor, launchTokenWasmHash: "", roles: [:]) }
    private var xlm: String { AssetContract.id(.native, network: .testnet) }

    private func payment(fee: UInt32, payments: Int = 1, source: String? = nil) -> String {
        TestTransaction.envelope(source: source ?? user, fee: fee, ops: Array(repeating: .payment(to: friend, stroops: 1), count: payments))
    }

    private var paymentIntent: Intent { Intent(kind: "payment", summary: "", spend: [xlm: "6"], ops: ["payment"], to: friend) }

    func testTheServersPlanFixtureAddsUpAsItsOwnFigures() throws {
        // A built trust step (its transaction declares a fee of 0: DyorHQ's, and so is its reserve) and a swap the
        // server hasn't built yet and says it pays: confirmed at 0.
        let plan = try ApiFixtures.decode("plan", as: PlanView.self)
        let fees = try PlanFees(plan: plan, pinned: .testnet)
        XCTAssertEqual(fees.step("s1"), PlanFees.Step(id: "s1", stepKind: "trust", maxFee: 0, built: true, payer: .dyorHQ(.networkFee), reserveDelta: 0))
        XCTAssertEqual(fees.step("s2"), PlanFees.Step(id: "s2", stepKind: "swap_soroswap", maxFee: 0, built: false, payer: .dyorHQ(.networkFee), reserveDelta: 0))
        XCTAssertEqual(String(fees.userMax), plan.fees?.userMax)
        XCTAssertEqual(fees.userMax, 0)
        XCTAssertEqual(fees.newReserves, plan.fees?.newReserves)
        XCTAssertEqual(fees.unbuiltUserSteps, 0)
        XCTAssertTrue(fees.sponsorVerified)
        XCTAssertTrue(fees.paidByDyorHQ)
        // The send's fixture too: one built step, a fee of 0.
        let send = try PlanFees(plan: ApiFixtures.decode("plan-send", as: PlanView.self), pinned: .testnet)
        XCTAssertEqual(send.steps.map(\.payer), [.dyorHQ(.networkFee)])
        XCTAssertEqual(send.userMax, 0)
    }

    func testABuiltStepCountsItsOwnFeeNotTheServersFigure() throws {
        let plan = TestPlan.view([TestPlan.step("s1", "Send", xdr: payment(fee: 300), intent: paymentIntent, maxFee: "1", feePayer: "user")])
        XCTAssertEqual(try PlanFees(plan: plan, pinned: pinned).maxFee("s1"), 300)
    }

    func testAnUnbuiltStepIsPricedAtItsCeilingThenTheEstimateThenTheCap() throws {
        let estimates = try ApiFixtures.decode("fees", as: StellarFees.self)
        let plan = TestPlan.view([
            TestPlan.step("s1", "Swap", stepKind: "swap_soroswap", maxFee: "700000"),
            TestPlan.step("s2", "Swap", stepKind: "swap_soroswap"),
            TestPlan.step("s3", "Something new", stepKind: "unheard_of"),
            TestPlan.step("s4", "Swap", stepKind: "swap_soroswap", maxFee: "-5"),
        ])
        let fees = try PlanFees(plan: plan, pinned: pinned, estimates: estimates)
        XCTAssertEqual(fees.maxFee("s1"), 700_000)
        XCTAssertEqual(fees.maxFee("s2"), 500_000)
        XCTAssertEqual(fees.maxFee("s3"), 30_000_000)
        XCTAssertEqual(fees.maxFee("s4"), 500_000, "a ceiling that isn't a whole number of stroops is ignored")
        XCTAssertEqual(fees.userMax, 700_000 + 500_000 + 30_000_000 + 500_000)
        XCTAssertEqual(try PlanFees(plan: plan, pinned: pinned).maxFee("s2"), 30_000_000)
    }

    func testAnythingAboveThePinnedCapThrows() {
        let ceiling = TestPlan.view([TestPlan.step("s1", "Launch", stepKind: "launch_create", maxFee: "30000001")])
        XCTAssertThrowsError(try PlanFees(plan: ceiling, pinned: pinned)) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "Launch", reason: "The network fee is above the limit."))
        }
        let built = TestPlan.view([TestPlan.step("s1", "Send", xdr: payment(fee: 30_000_001, payments: 8), intent: paymentIntent)])
        XCTAssertThrowsError(try PlanFees(plan: built, pinned: pinned)) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "Send", reason: "The network fee is above the limit."))
        }
        let tight = PinnedContracts(network: .testnet, sponsor: sponsor, launchTokenWasmHash: "", roles: [:],
                                    feePolicy: FeePolicy(maxFee: 299, maxInclusionFeePerOp: 200_000))
        XCTAssertThrowsError(try PlanFees(plan: TestPlan.view([TestPlan.step("s1", "Send", xdr: payment(fee: 300), intent: paymentIntent)]), pinned: tight))
        XCTAssertNoThrow(try PlanFees(plan: TestPlan.view([TestPlan.step("s1", "Send", xdr: payment(fee: 299), intent: paymentIntent)]), pinned: tight))
    }

    func testABuiltStepIsPricedOnlyWithinTheVerifiersFeeCaps() throws {
        // One payment declaring 0.03 XLM: under the 3 XLM cap, but over the 0.02 XLM one operation may bid. The review
        // can't show a fee the runner would refuse.
        let plan = TestPlan.view([TestPlan.step("s1", "Send", xdr: payment(fee: 300_000), intent: paymentIntent)])
        XCTAssertThrowsError(try PlanFees(plan: plan, pinned: pinned)) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "Send", reason: "The inclusion fee is above the limit."))
        }
        // Each shared vector the verifiers refuse for its fee (the cap, the resource fee's range, the inclusion bid),
        // PlanFees refuses for the same reason.
        let feeReasons: Set = ["the network fee is above the limit", "the resource fee is out of range", "the inclusion fee is above the limit"]
        let refused = try SharedVectors.all().filter { $0.expect.reason.map(feeReasons.contains) ?? false }
        XCTAssertGreaterThanOrEqual(refused.count, 4)
        for v in refused {
            let step = TestPlan.view([TestPlan.step("s1", v.name, xdr: v.envelope, intent: v.intent)])
            XCTAssertThrowsError(try PlanFees(plan: step, pinned: v.pinned), v.name) { error in
                XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: v.name, reason: SharedVectors.swiftReason(v.expect.reason ?? "")), v.name)
            }
        }
    }

    func testDyorHQPaysWhereTheTransactionShowsIt() throws {
        // (a) An activation whose source is the pinned sponsor.
        let activation = TestTransaction.envelope(source: sponsor, fee: 400, ops: [
            .createAccount(to: user, stroops: 0),
            .beginSponsoring(sponsored: user, source: sponsor),
            .endSponsoring(source: user),
        ])
        let activate = Intent(kind: "activate", summary: "", spend: [:], ops: ["createAccount", "beginSponsoringFutureReserves", "endSponsoringFutureReserves"])
        // (b) A step whose own fee is 0: the network takes it only inside a fee-bump, whose source pays.
        // (c) A step the server hasn't built and says it pays: confirmed at 0, whatever ceiling it names.
        let plan = TestPlan.view([
            TestPlan.step("s1", "Set up", xdr: activation, intent: activate, feePayer: "sponsor", sponsorReason: "setup"),
            TestPlan.step("s2", "Send", xdr: payment(fee: 0), intent: paymentIntent, feePayer: "sponsor", sponsorReason: "network_fee", reserveDelta: 0),
            TestPlan.step("s3", "Swap", stepKind: "swap_soroswap", maxFee: "500000", feePayer: "sponsor", sponsorReason: "network_fee"),
        ])
        let fees = try PlanFees(plan: plan, pinned: pinned)
        XCTAssertEqual(fees.step("s1")?.payer, .dyorHQ(.setup))
        XCTAssertEqual(fees.step("s2"), PlanFees.Step(id: "s2", stepKind: nil, maxFee: 0, built: true, payer: .dyorHQ(.networkFee), reserveDelta: 0))
        XCTAssertEqual(fees.step("s3"), PlanFees.Step(id: "s3", stepKind: "swap_soroswap", maxFee: 0, built: false, payer: .dyorHQ(.networkFee), reserveDelta: 0))
        XCTAssertTrue(fees.sponsorVerified)
        XCTAssertTrue(fees.paidByDyorHQ)
        XCTAssertEqual(fees.userMax, 0)
        XCTAssertEqual(fees.unbuiltUserSteps, 0)
        XCTAssertEqual(fees.newReserves, 0)

        // Read from the transaction, not from the server's word: a fee of 0 the server calls the user's is DyorHQ's all
        // the same.
        let mislabeled = try PlanFees(plan: TestPlan.view([TestPlan.step("s1", "Send", xdr: payment(fee: 0), intent: paymentIntent, feePayer: "user")]), pinned: pinned)
        XCTAssertEqual(mislabeled.step("s1")?.payer, .dyorHQ(.networkFee))
        // A transaction that declares a fee is its signer's to pay, and the plan is no longer all DyorHQ's.
        let own = try PlanFees(plan: TestPlan.view([
            TestPlan.step("s1", "Send", xdr: payment(fee: 0), intent: paymentIntent, feePayer: "sponsor", sponsorReason: "network_fee"),
            TestPlan.step("s2", "Enable EURC", xdr: payment(fee: 100), intent: paymentIntent, feePayer: "user", reserveDelta: 1),
            TestPlan.step("s3", "Swap", stepKind: "swap_soroswap", maxFee: "500000"),
        ]), pinned: pinned)
        XCTAssertEqual(own.steps.map(\.payer), [.dyorHQ(.networkFee), .user, .user])
        XCTAssertTrue(own.sponsorVerified)
        XCTAssertFalse(own.paidByDyorHQ)
        XCTAssertEqual(own.userMax, 100 + 500_000)
        XCTAssertEqual(own.unbuiltUserSteps, 1)
        XCTAssertEqual(own.newReserves, 1)
        XCTAssertFalse(PlanFees(steps: []).paidByDyorHQ)
    }

    func testAStepMarkedAsSponsoredThatDeclaresAFeeIsRefused() {
        let activate = Intent(kind: "activate", summary: "", spend: [:], ops: ["payment"])
        // The server's word alone pays nothing: any fee of the user's under a "sponsor" flag, even one stroop, and
        // "setup" on the user's own transaction.
        let claims: [(xdr: String, intent: Intent, reason: String)] = [
            (payment(fee: 100), paymentIntent, "network_fee"),
            (payment(fee: 1), paymentIntent, "network_fee"),
            (payment(fee: 1_000_000, payments: 6), paymentIntent, "network_fee"),
            (payment(fee: 100), paymentIntent, "setup"),
            (payment(fee: 100), activate, "setup"),
        ]
        for claim in claims {
            let plan = TestPlan.view([TestPlan.step("s1", "Swap", xdr: claim.xdr, intent: claim.intent, feePayer: "sponsor", sponsorReason: claim.reason)])
            XCTAssertThrowsError(try PlanFees(plan: plan, pinned: pinned)) { error in
                XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "Swap", reason: "The sponsored step's network fee is not zero."))
            }
        }
    }
}
