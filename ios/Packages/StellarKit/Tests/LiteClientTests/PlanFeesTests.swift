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
    /// Pins with a 3 XLM cap and no class ceilings: these tests are about how a plan is priced, not testnet's figures.
    private var pinned: PinnedContracts {
        PinnedContracts(network: .testnet, sponsor: sponsor, launchTokenWasmHash: "", roles: [:], setupAsset: "", feePolicy: FeePolicy(maxFee: 30_000_000, maxInclusionFeePerOp: 200_000))
    }
    private var xlm: String { AssetContract.id(.native, network: .testnet) }

    private func payment(fee: UInt32, payments: Int = 1, source: String? = nil) -> String {
        TestTransaction.envelope(source: source ?? user, fee: fee, ops: Array(repeating: .payment(to: friend, stroops: 1), count: payments))
    }

    private var paymentIntent: Intent { Intent(kind: "payment", summary: "", spend: [xlm: "6"], ops: ["payment"], to: friend) }

    func testTheServersPlanFixtureAddsUpAsItsOwnFigures() throws {
        // A built trust step the user pays (its own fee, and its reserve on their balance) and a swap the server hasn't
        // built yet, at its ceiling (testnet has no user fee ceilings: twice its estimate, 0.1 XLM).
        let plan = try ApiFixtures.decode("plan", as: PlanView.self)
        let fees = try PlanFees(plan: plan, pinned: .testnet)
        XCTAssertEqual(fees.step("s1"), PlanFees.Step(id: "s1", stepKind: "trust", maxFee: 10_000, built: true, payer: .user, reserveDelta: 1))
        XCTAssertEqual(fees.step("s2"), PlanFees.Step(id: "s2", stepKind: "swap_soroswap", maxFee: 1_000_000, built: false, payer: .user, reserveDelta: 0))
        XCTAssertEqual(String(fees.userMax), plan.fees?.userMax)
        XCTAssertEqual(fees.userMax, 1_010_000)
        XCTAssertEqual(fees.newReserves, plan.fees?.newReserves)
        XCTAssertEqual(fees.unbuiltUserSteps, 1)
        XCTAssertFalse(fees.sponsorVerified)
        XCTAssertFalse(fees.paidByDyorHQ)
        // The send's fixture too: one built step, at the user's own fee.
        let send = try PlanFees(plan: ApiFixtures.decode("plan-send", as: PlanView.self), pinned: .testnet)
        XCTAssertEqual(send.steps.map(\.payer), [.user])
        XCTAssertEqual(send.userMax, 10_000)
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
            TestPlan.step("s4", "Swap", stepKind: "swap_soroswap", maxFee: "-5"),
        ])
        let fees = try PlanFees(plan: plan, pinned: pinned, estimates: estimates)
        XCTAssertEqual(fees.maxFee("s1"), 700_000)
        XCTAssertEqual(fees.maxFee("s2"), 500_000)
        XCTAssertEqual(fees.maxFee("s4"), 500_000, "a ceiling that isn't a whole number of stroops is ignored")
        XCTAssertEqual(fees.userMax, 700_000 + 500_000 + 500_000)
        XCTAssertEqual(try PlanFees(plan: plan, pinned: pinned).maxFee("s2"), 30_000_000)
        // An unbuilt step of a kind the phone doesn't know, or of none, is never priced: nothing would hold its
        // transaction to what the review shows.
        for kind in ["unheard_of", nil] {
            let unknown = TestPlan.view([TestPlan.step("s3", "Something new", stepKind: kind)])
            XCTAssertThrowsError(try PlanFees(plan: unknown, pinned: pinned, estimates: estimates)) { error in
                XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "Something new", reason: PlanBindings.unknownKind), kind ?? "no kind")
            }
        }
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
        let tight = PinnedContracts(network: .testnet, sponsor: sponsor, launchTokenWasmHash: "", roles: [:], setupAsset: "",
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
        // (b) A setup trustline: the user's changeTrust inside the pinned sponsor's sandwich, its own fee 0.
        let usdc = "GBBD47IF6LWK7P7MDEVSCWR7DPUWV3NY3DTQEVFL4NAT4AQH3ZLLFLA5"
        let setupTrust = TestTransaction.envelope(source: user, fee: 0, ops: [
            .beginSponsoring(sponsored: user, source: sponsor),
            .changeTrust(code: "USDC", issuer: usdc),
            .endSponsoring(source: user),
        ])
        let trust = Intent(kind: "trust", summary: "", spend: [:], ops: ["beginSponsoringFutureReserves", "changeTrust", "endSponsoringFutureReserves"],
                           trust: ["USDC:\(usdc)"])
        // (c) A starter swap the server hasn't built and says DyorHQ's fee-bump pays: confirmed at 0, whatever ceiling it
        // names.
        let plan = TestPlan.view([
            TestPlan.step("s1", "Set up", xdr: activation, intent: activate, feePayer: "sponsor", sponsorReason: "setup"),
            TestPlan.step("s2", "Enable USDC", xdr: setupTrust, intent: trust, feePayer: "sponsor", sponsorReason: "setup", reserveDelta: 0),
            TestPlan.step("s3", "Swap", stepKind: "swap_soroswap", maxFee: "500000", feePayer: "sponsor", sponsorReason: "starter_swap"),
        ])
        let fees = try PlanFees(plan: plan, pinned: pinned)
        XCTAssertEqual(fees.step("s1")?.payer, .dyorHQ(.setup))
        XCTAssertEqual(fees.step("s2"), PlanFees.Step(id: "s2", stepKind: nil, maxFee: 0, built: true, payer: .dyorHQ(.setup), reserveDelta: 0))
        XCTAssertEqual(fees.step("s3"), PlanFees.Step(id: "s3", stepKind: "swap_soroswap", maxFee: 0, built: false, payer: .dyorHQ(.starterSwap), reserveDelta: 0))
        XCTAssertTrue(fees.sponsorVerified)
        XCTAssertTrue(fees.paidByDyorHQ)
        XCTAssertEqual(fees.userMax, 0)
        XCTAssertEqual(fees.unbuiltUserSteps, 0)
        XCTAssertEqual(fees.newReserves, 0)

        // Read from the transaction, not from the server's word: a fee of 0 on any other step is refused, whoever the
        // server says pays it (DyorHQ pays for nothing else).
        for flag in ["user", "sponsor"] {
            let plan = TestPlan.view([TestPlan.step("s1", "Send", xdr: payment(fee: 0), intent: paymentIntent, feePayer: flag)])
            XCTAssertThrowsError(try PlanFees(plan: plan, pinned: pinned), flag) { error in
                XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "Send", reason: "DyorHQ pays the network fee only of an account's setup and a starter swap."))
            }
        }
        // Every other step is its signer's to pay, at the fee it declares or, unbuilt, at its ceiling.
        let own = try PlanFees(plan: TestPlan.view([
            TestPlan.step("s1", "Send", xdr: payment(fee: 100), intent: paymentIntent, feePayer: "user"),
            TestPlan.step("s2", "Enable EURC", xdr: payment(fee: 100), intent: paymentIntent, feePayer: "user", reserveDelta: 1),
            TestPlan.step("s3", "Swap", stepKind: "swap_soroswap", maxFee: "500000"),
        ]), pinned: pinned)
        XCTAssertEqual(own.steps.map(\.payer), [.user, .user, .user])
        XCTAssertFalse(own.sponsorVerified)
        XCTAssertFalse(own.paidByDyorHQ)
        XCTAssertEqual(own.userMax, 100 + 100 + 500_000)
        XCTAssertEqual(own.unbuiltUserSteps, 1)
        XCTAssertEqual(own.newReserves, 1)
        XCTAssertFalse(PlanFees(steps: []).paidByDyorHQ)
    }

    func testAPlansUserFeesTogetherStayWithinThePinnedTotal() throws {
        // Mainnet's pins: 12,000,000 stroops for one plan's user-paid steps (one approval signs them all).
        let total = PinnedContracts.mainnetCeilings.feePolicy.planMaxFee
        XCTAssertEqual(total, 12_000_000)
        // Twelve swaps of 1,000,000 each (within a swap's class ceiling): the total exactly, and a stroop more refused.
        let fits = TestPlan.view((1...12).map { TestPlan.step("s\($0)", "Batch \($0)", stepKind: "swap_soroswap", maxFee: "1000000") })
        XCTAssertEqual(try PlanFees(plan: fits, pinned: .mainnetCeilings).userMax, total)
        let over = TestPlan.view((1...12).map { TestPlan.step("s\($0)", "Batch \($0)", stepKind: "swap_soroswap", maxFee: $0 == 12 ? "1000001" : "1000000") })
        XCTAssertThrowsError(try PlanFees(plan: over, pinned: .mainnetCeilings)) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "Batch 1", reason: PlanFees.planAboveCap))
        }
        // Testnet has no user fee ceilings: the same plan is priced, whatever its total, even under a policy that states
        // one.
        XCTAssertFalse(PinnedContracts.testnet.feePolicy.userCeilings)
        XCTAssertEqual(try PlanFees(plan: over, pinned: .testnet).userMax, total + 1)
        let t = PinnedContracts.testnet
        let stated = PinnedContracts(network: t.network, sponsor: t.sponsor, launchTokenWasmHash: t.launchTokenWasmHash, roles: t.roles, setupAsset: t.setupAsset,
                                     feePolicy: FeePolicy(maxFee: 6_000_000, maxInclusionFeePerOp: 10_000, planMaxFee: 1_000_000, userCeilings: false))
        XCTAssertEqual(try PlanFees(plan: over, pinned: stated).userMax, total + 1)
    }

    /// Mainnet-style pins built with mainnet's policy hold user fee ceilings, a ceiling for every fee class and a plan
    /// total, and a plan above that total is refused on them. That pins can't be built without naming a policy (so none
    /// falls back to testnet's, which has no user fee ceilings) is the compiler's to refuse, which no test here can
    /// observe: v2_errors.test.ts reads PinnedContracts' declaration and fails if feePolicy gets a default.
    func testMainnetStylePinsBuiltWithMainnetsPolicyHoldUserFeeCeilings() throws {
        let mainnet = PinnedContracts(network: .mainnet, sponsor: PinnedContracts.testnet.sponsor, launchTokenWasmHash: "", roles: [:], setupAsset: "",
                                      feePolicy: .mainnetCeilings, rpcURL: try XCTUnwrap(URL(string: "https://rpc.mainnet.example/soroban")))
        XCTAssertTrue(mainnet.feePolicy.userCeilings)
        XCTAssertEqual(Set(mainnet.feePolicy.caps.keys), Set(FeeClass.allCases))
        XCTAssertEqual(mainnet.feePolicy.planMaxFee, 12_000_000)
        XCTAssertTrue(PinnedContracts.mainnetCeilings.feePolicy.userCeilings)
        let over = TestPlan.view((1...13).map { TestPlan.step("s\($0)", "Batch \($0)", stepKind: "swap_soroswap", maxFee: "1000000") })
        XCTAssertThrowsError(try PlanFees(plan: over, pinned: mainnet)) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "Batch 1", reason: PlanFees.planAboveCap))
        }
        // A policy written out without saying otherwise holds the ceilings; only testnet's says it has none.
        XCTAssertTrue(FeePolicy(maxFee: 6_000_000, maxInclusionFeePerOp: 10_000).userCeilings)
        XCTAssertFalse(PinnedContracts.testnet.feePolicy.userCeilings)
    }

    func testAnUnbuiltUserStepIsBoundByTheHighestClassCeiling() throws {
        // With ceilings (mainnet), before it is built its kind's class ceiling bounds it (a launch's creation:
        // 5,000,000), and its transaction's own class once built. The highest ceiling is a graduation's.
        let mainnet = PinnedContracts.mainnetCeilings
        XCTAssertEqual(mainnet.feePolicy.maxUserFee, 5_480_000)
        let at = TestPlan.view([TestPlan.step("s1", "Launch", stepKind: "launch_v2_create", maxFee: "5000000")])
        XCTAssertEqual(try PlanFees(plan: at, pinned: mainnet).maxFee("s1"), 5_000_000)
        let over = TestPlan.view([TestPlan.step("s1", "Launch", stepKind: "launch_v2_create", maxFee: "5000001")])
        XCTAssertThrowsError(try PlanFees(plan: over, pinned: mainnet)) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "Launch", reason: "The network fee is above the limit."))
        }
        // A built classic payment above the classic ceiling (20,000), though far under the highest.
        let classic = TestPlan.view([TestPlan.step("s1", "Send", xdr: payment(fee: 20_001, payments: 3), intent: paymentIntent)])
        XCTAssertThrowsError(try PlanFees(plan: classic, pinned: mainnet)) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "Send", reason: "The network fee is above the limit."))
        }
        // Testnet has no user fee ceilings: both are priced at their own figures, and a kind it doesn't know is still
        // refused (what a step calls is checked everywhere).
        XCTAssertEqual(try PlanFees(plan: over, pinned: .testnet).maxFee("s1"), 5_000_001)
        let far = TestPlan.view([TestPlan.step("s1", "Launch", stepKind: "launch_v2_create", maxFee: "40000000")])
        XCTAssertEqual(try PlanFees(plan: far, pinned: .testnet).maxFee("s1"), 40_000_000, "above maxFee too: nothing bounds a user step's fee")
        XCTAssertEqual(try PlanFees(plan: classic, pinned: .testnet).maxFee("s1"), 20_001)
        XCTAssertThrowsError(try PlanFees(plan: TestPlan.view([TestPlan.step("s1", "Mystery", stepKind: "launch_mystery", maxFee: "100")]), pinned: .testnet))
    }

    func testAStepMarkedAsSponsoredThatDeclaresAFeeIsRefused() {
        let activate = Intent(kind: "activate", summary: "", spend: [:], ops: ["payment"])
        // The server's word alone pays nothing: any fee of the user's under a "sponsor" flag, even one stroop, and
        // "setup" on the user's own transaction.
        let claims: [(xdr: String, intent: Intent, reason: String)] = [
            (payment(fee: 100), paymentIntent, "starter_swap"),
            (payment(fee: 1), paymentIntent, "starter_swap"),
            (payment(fee: 1_000_000, payments: 6), paymentIntent, "starter_swap"),
            (payment(fee: 100), paymentIntent, "setup"),
            (payment(fee: 100), activate, "setup"),
        ]
        for claim in claims {
            let plan = TestPlan.view([TestPlan.step("s1", "Swap", xdr: claim.xdr, intent: claim.intent, feePayer: "sponsor", sponsorReason: claim.reason)])
            XCTAssertThrowsError(try PlanFees(plan: plan, pinned: pinned)) { error in
                XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "Swap", reason: "The sponsored step's own network fee is not zero."))
            }
        }
    }
}
