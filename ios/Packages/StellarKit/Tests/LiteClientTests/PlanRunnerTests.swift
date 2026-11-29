import Foundation
@testable import LiteClient
import StellarCore
import XCTest

/// The plan runner against a fake API (DESIGN-stellar-parity §4.3, §4.4, §5.2): a step the user reviewed goes out as
/// reviewed, a step built after the review never goes out above the fee the user confirmed, a step DyorHQ is said to pay
/// declares no fee of its own (DESIGN-stellar-native §2.4), the sponsor appears only in an activation and a trustline,
/// and the limits still hold. Nothing refused is ever signed.
final class PlanRunnerTests: XCTestCase {
    private let user = try! StellarSigner(seed: [UInt8](repeating: 7, count: 32))
    private let friend = try! StellarSigner(seed: [UInt8](repeating: 8, count: 32)).address
    private let sponsor = try! StellarSigner(seed: [UInt8](repeating: 9, count: 32)).address
    /// Pins with a 3 XLM cap and no class ceilings: these tests are about the run, not testnet's figures.
    private var pinned: PinnedContracts {
        PinnedContracts(network: .testnet, sponsor: sponsor, launchTokenWasmHash: "", roles: [:], setupAsset: "", feePolicy: FeePolicy(maxFee: 30_000_000, maxInclusionFeePerOp: 200_000))
    }
    private var xlm: String { AssetContract.id(.native, network: .testnet) }

    private func send(_ stroops: Int64, fee: UInt32, payments: Int = 1) -> (xdr: String, intent: Intent) {
        let xdr = TestTransaction.envelope(source: user.address, fee: fee, ops: Array(repeating: .payment(to: friend, stroops: stroops), count: payments))
        let intent = Intent(kind: "payment", summary: "", spend: [xlm: String(stroops * Int64(payments))], ops: ["payment"], to: friend)
        return (xdr, intent)
    }

    /// What the user typed for `send`: the friend's address, no memo.
    private var toFriend: PlanBindings { PlanBindings(destination: .confirmed(to: friend, memo: nil), classes: [.classic], ops: [.payment, .createAccount]) }

    /// The account's setup: its trustline is DyorHQ's, and of the one asset the build pins for it
    /// (`PinnedContracts.setupAsset`; here the test USDC).
    private var setup: PlanBindings {
        PlanBindings(enabling: [usdc], classes: [.classic], ops: [.beginSponsoringFutureReserves, .createAccount, .changeTrust, .endSponsoringFutureReserves])
    }

    private func runner(_ backend: FakePlanBackend) -> PlanRunner {
        PlanRunner(api: backend, user: user.address, pinned: pinned, inspector: NoLaunchTokens())
    }

    private func signer(_ count: SignCount) -> @Sendable () async throws -> StellarSigner {
        let key = user
        return {
            count.add()
            return key
        }
    }

    func testSubmitsEveryStepWithinTheFeesTheUserConfirmed() async throws {
        let first = send(10_000_000, fee: 100)
        let second = send(20_000_000, fee: 1_000)
        let plan = TestPlan.view([
            TestPlan.step("s1", "Send", xdr: first.xdr, intent: first.intent),
            TestPlan.step("s2", "Send again", stepKind: "payment", maxFee: "1000"),
        ])
        let backend = FakePlanBackend(plan: plan, builds: ["s2": TestPlan.step("s2", "Send again", xdr: second.xdr, intent: second.intent)])
        let fees = try PlanFees(plan: plan, pinned: pinned)
        XCTAssertEqual(fees.userMax, 1_100)
        let signed = SignCount()
        let results = try await runner(backend).run(plan, limits: [xlm: 30_000_000], bindings: toFriend, fees: fees, signer: signer(signed))
        XCTAssertEqual(results.map(\.status), ["success", "success"])
        let submitted = await backend.submitted
        XCTAssertEqual(submitted, ["s1", "s2"])
        XCTAssertEqual(signed.value, 2)
    }

    func testNeverSubmitsARebuiltStepWhoseFeeRoseAboveTheConfirmedFee() async throws {
        let first = send(10_000_000, fee: 100)
        let pricier = send(20_000_000, fee: 1_001)
        let plan = TestPlan.view([
            TestPlan.step("s1", "Send", xdr: first.xdr, intent: first.intent),
            TestPlan.step("s2", "Send again", stepKind: "payment", maxFee: "1000"),
        ])
        let backend = FakePlanBackend(plan: plan, builds: ["s2": TestPlan.step("s2", "Send again", xdr: pricier.xdr, intent: pricier.intent)])
        let signed = SignCount()
        do {
            try await runner(backend).run(plan, limits: [xlm: 30_000_000], bindings: toFriend, fees: try PlanFees(plan: plan, pinned: pinned), signer: signer(signed))
            XCTFail("a step above its confirmed fee was sent")
        } catch let f as PlanRunner.Failure {
            XCTAssertEqual(f, .feeAboveConfirmed(step: "Send again"))
            XCTAssertEqual(f.errorDescription, "Not signed: the network fee for Send again went up since you confirmed. Nothing was sent.")
        }
        let submitted = await backend.submitted
        XCTAssertEqual(submitted, ["s1"])
        XCTAssertEqual(signed.value, 1, "the pricier step was never signed")
    }

    func testRefusesAStepTheseFeesDontCover() async throws {
        let first = send(10_000_000, fee: 100)
        let plan = TestPlan.view([TestPlan.step("s1", "Send", xdr: first.xdr, intent: first.intent)])
        let other = TestPlan.view([TestPlan.step("s9", "Other", xdr: first.xdr, intent: first.intent)])
        let backend = FakePlanBackend(plan: plan)
        do {
            try await runner(backend).run(plan, limits: [xlm: 10_000_000], bindings: .everyStep, fees: try PlanFees(plan: other, pinned: pinned), signer: signer(SignCount()))
            XCTFail("signed with another plan's fees")
        } catch let f as PlanRunner.Failure {
            XCTAssertEqual(f, .feeAboveConfirmed(step: "Send"))
        }
        let submitted = await backend.submitted
        XCTAssertEqual(submitted, [])
    }

    /// Where the network has user fee ceilings (mainnet), a step built during the run is held to the fee the review
    /// priced it at; without them (testnet) it is signed at its own, and a plan above the old total too. Who pays is held
    /// either way.
    func testWithoutFeeCeilingsAStepBuiltLaterIsSignedAtItsOwnFee() async throws {
        let plan = TestPlan.view([TestPlan.step("s1", "Send", stepKind: "payment", maxFee: "100")])
        let built = send(1_000_000, fee: 1_000)
        func run(userCeilings: Bool) async throws -> (signed: Int, error: Error?) {
            let pins = PinnedContracts(network: .testnet, sponsor: sponsor, launchTokenWasmHash: "", roles: [:], setupAsset: "",
                                       feePolicy: FeePolicy(maxFee: 30_000_000, maxInclusionFeePerOp: 200_000, planMaxFee: 500, userCeilings: userCeilings))
            let backend = FakePlanBackend(plan: plan, builds: ["s1": TestPlan.step("s1", "Send", xdr: built.xdr, intent: built.intent)])
            let signed = SignCount()
            do {
                try await PlanRunner(api: backend, user: user.address, pinned: pins, inspector: NoLaunchTokens())
                    .run(plan, limits: [xlm: 1_000_000], bindings: toFriend.everyClass(), fees: try PlanFees(plan: plan, pinned: pins), signer: signer(signed))
                return (signed.value, nil)
            } catch {
                return (signed.value, error)
            }
        }
        let held = try await run(userCeilings: true)
        XCTAssertEqual(held.error as? PlanRunner.Failure, .feeAboveConfirmed(step: "Send"))
        XCTAssertEqual(held.signed, 0)
        let free = try await run(userCeilings: false)
        XCTAssertNil(free.error, "testnet: its fee of 1,000, above the 100 priced and the 500 plan total")
        XCTAssertEqual(free.signed, 1)
    }

    func testRefusesAStepDyorHQIsSaidToPayThatDeclaresAFee() async throws {
        // Confirmed before it was built, at the 0 a sponsored step is confirmed at; built declaring one stroop.
        let plan = TestPlan.view([TestPlan.step("s1", "Swap", stepKind: "payment", maxFee: "0", feePayer: "sponsor", sponsorReason: "starter_swap")])
        XCTAssertEqual(try PlanFees(plan: plan, pinned: pinned).maxFee("s1"), 0)
        for (flag, expected) in [("sponsor", PlanRunner.Failure.refused(step: "Swap", reason: "The sponsored step's own network fee is not zero.")), ("user", .payerNotConfirmed(step: "Swap"))] {
            let charged = send(1_000_000, fee: 1)
            let rebuilt = TestPlan.step("s1", "Swap", xdr: charged.xdr, intent: charged.intent, feePayer: flag, sponsorReason: flag == "sponsor" ? "starter_swap" : nil)
            let backend = FakePlanBackend(plan: plan, builds: ["s1": rebuilt])
            let signed = SignCount()
            do {
                try await runner(backend).run(plan, limits: [xlm: 1_000_000], bindings: .everyStep, fees: try PlanFees(plan: plan, pinned: pinned), signer: signer(signed))
                XCTFail("a step DyorHQ was to pay went out charging its signer")
            } catch let f as PlanRunner.Failure {
                XCTAssertEqual(f, expected)
            }
            XCTAssertEqual(signed.value, 0)
            let submitted = await backend.submitted
            XCTAssertEqual(submitted, [])
        }

        // Built from the start, the same step can't even be priced for the review.
        let charged = send(1_000_000, fee: 1)
        let built = TestPlan.step("s1", "Swap", xdr: charged.xdr, intent: charged.intent, feePayer: "sponsor", sponsorReason: "starter_swap")
        XCTAssertThrowsError(try PlanFees(plan: TestPlan.view([built]), pinned: pinned)) { error in
            XCTAssertEqual(error as? PlanRunner.Failure, .refused(step: "Swap", reason: "The sponsored step's own network fee is not zero."))
        }
    }

    func testSignsAStepBuiltLaterWithNoFeeAsConfirmed() async throws {
        // A setup trustline DyorHQ sponsors, built after the review: confirmed at a fee of 0, and built with none.
        let usdcIssuer = try StellarSigner(seed: [UInt8](repeating: 3, count: 32)).address
        let plan = TestPlan.view([TestPlan.step("s1", "Enable USDC", stepKind: "trust", maxFee: "0", feePayer: "sponsor", sponsorReason: "setup")])
        let sandwich = TestTransaction.envelope(source: user.address, fee: 0, ops: [
            .beginSponsoring(sponsored: user.address, source: sponsor),
            .changeTrust(code: "USDC", issuer: usdcIssuer),
            .endSponsoring(source: user.address),
        ])
        let intent = Intent(kind: "trust", summary: "", spend: [:], ops: ["beginSponsoringFutureReserves", "changeTrust", "endSponsoringFutureReserves"], trust: ["USDC:\(usdcIssuer)"])
        let rebuilt = TestPlan.step("s1", "Enable USDC", xdr: sandwich, intent: intent, feePayer: "sponsor", sponsorReason: "setup")
        let backend = FakePlanBackend(plan: plan, builds: ["s1": rebuilt])
        let signed = SignCount()
        try await runner(backend).run(plan, limits: [:], bindings: setup, fees: try PlanFees(plan: plan, pinned: pinned), signer: signer(signed))
        XCTAssertEqual(signed.value, 1)
    }

    /// Who pays is held with or without fee ceilings: a step the user confirmed as DyorHQ's (a sponsored setup
    /// trustline) built during the run as the user's own, with a fee, is refused before it is signed, as a change of
    /// payer on both, never as a fee that went up. Without ceilings (testnet) the payer is the only thing that refuses it.
    func testAStepConfirmedAsDyorHQsIsSignedOnlyAsDyorHQsWithOrWithoutCeilings() async throws {
        let usdcIssuer = try StellarSigner(seed: [UInt8](repeating: 3, count: 32)).address
        let plan = TestPlan.view([TestPlan.step("s1", "Enable USDC", stepKind: "trust", maxFee: "0", feePayer: "sponsor", sponsorReason: "setup")])
        let own = TestTransaction.envelope(source: user.address, fee: 300, ops: [.changeTrust(code: "USDC", issuer: usdcIssuer)])
        let intent = Intent(kind: "trust", summary: "", spend: [:], ops: ["changeTrust"], trust: ["USDC:\(usdcIssuer)"])
        for userCeilings in [true, false] {
            let pins = PinnedContracts(network: .testnet, sponsor: sponsor, launchTokenWasmHash: "", roles: [:], setupAsset: "",
                                       feePolicy: FeePolicy(maxFee: 30_000_000, maxInclusionFeePerOp: 200_000, userCeilings: userCeilings))
            let backend = FakePlanBackend(plan: plan, builds: ["s1": TestPlan.step("s1", "Enable USDC", xdr: own, intent: intent, feePayer: "user")])
            let signed = SignCount()
            do {
                try await PlanRunner(api: backend, user: user.address, pinned: pins, inspector: NoLaunchTokens())
                    .run(plan, limits: [:], bindings: setup, fees: try PlanFees(plan: plan, pinned: pins), signer: signer(signed))
                XCTFail("a step confirmed as DyorHQ's was signed as the user's, ceilings \(userCeilings)")
            } catch let f as PlanRunner.Failure {
                XCTAssertEqual(f, .payerNotConfirmed(step: "Enable USDC"), "ceilings \(userCeilings)")
            }
            XCTAssertEqual(signed.value, 0)
        }
    }

    func testRefusesTheSponsorOutsideAnActivationOrATrustline() async throws {
        // At the user's own fee, so the sponsor's operation is what is refused.
        let sandwich = TestTransaction.envelope(source: user.address, fee: 300, ops: [
            .beginSponsoring(sponsored: user.address, source: sponsor),
            .payment(to: friend, stroops: 1),
            .endSponsoring(source: user.address),
        ])
        let intent = Intent(kind: "payment", summary: "", spend: [xlm: "1"], ops: ["beginSponsoringFutureReserves", "payment", "endSponsoringFutureReserves"], to: friend)
        let plan = TestPlan.view([TestPlan.step("s1", "Pay", xdr: sandwich, intent: intent, feePayer: "user")])
        let backend = FakePlanBackend(plan: plan)
        let signed = SignCount()
        do {
            try await runner(backend).run(plan, limits: [xlm: 1], bindings: .everyStep, signer: signer(signed))
            XCTFail("the sponsor appeared in a payment")
        } catch let f as PlanRunner.Failure {
            XCTAssertEqual(f, .refused(step: "Pay", reason: "The sponsor appears outside an account setup or a trustline."))
        }
        XCTAssertEqual(signed.value, 0)
    }

    func testSignsASetupTrustlineDyorHQSponsorsWithNoFeeOfTheUsers() async throws {
        let usdcIssuer = try StellarSigner(seed: [UInt8](repeating: 3, count: 32)).address
        let sandwich = TestTransaction.envelope(source: user.address, fee: 0, ops: [
            .beginSponsoring(sponsored: user.address, source: sponsor),
            .changeTrust(code: "USDC", issuer: usdcIssuer),
            .endSponsoring(source: user.address),
        ])
        let intent = Intent(kind: "trust", summary: "", spend: [:], ops: ["beginSponsoringFutureReserves", "changeTrust", "endSponsoringFutureReserves"], trust: ["USDC:\(usdcIssuer)"])
        let plan = TestPlan.view([TestPlan.step("s1", "Enable USDC", xdr: sandwich, intent: intent, feePayer: "sponsor", sponsorReason: "setup", reserveDelta: 0)])
        let fees = try PlanFees(plan: plan, pinned: pinned)
        XCTAssertEqual(fees.step("s1")?.payer, .dyorHQ(.setup))
        XCTAssertTrue(fees.paidByDyorHQ)
        let backend = FakePlanBackend(plan: plan)
        let signed = SignCount()
        try await runner(backend).run(plan, limits: [:], bindings: setup, fees: fees, signer: signer(signed))
        XCTAssertEqual(signed.value, 1)
        let submitted = await backend.submitted
        XCTAssertEqual(submitted.count, 1)

        // The same exact sandwich around another asset (another USDC-coded issuer, which the intent names): refused, as
        // the setup is bound to its one pinned asset.
        let stranger = try StellarSigner(seed: [UInt8](repeating: 4, count: 32)).address
        let other = TestTransaction.envelope(source: user.address, fee: 0, ops: [
            .beginSponsoring(sponsored: user.address, source: sponsor),
            .changeTrust(code: "USDC", issuer: stranger),
            .endSponsoring(source: user.address),
        ])
        let otherIntent = Intent(kind: "trust", summary: "", spend: [:], ops: ["beginSponsoringFutureReserves", "changeTrust", "endSponsoringFutureReserves"],
                                 trust: ["USDC:\(stranger)"])
        let otherPlan = TestPlan.view([TestPlan.step("s1", "Enable USDC", xdr: other, intent: otherIntent, feePayer: "sponsor", sponsorReason: "setup", reserveDelta: 0)])
        do {
            try await runner(FakePlanBackend(plan: otherPlan)).run(otherPlan, limits: [:], bindings: setup, fees: try PlanFees(plan: otherPlan, pinned: pinned),
                                                                  signer: signer(signed))
            XCTFail("the setup enabled another asset than its pinned one")
        } catch let f as PlanRunner.Failure {
            XCTAssertEqual(f, .refused(step: "Enable USDC", reason: "The transaction enables a token this action doesn't need."))
        }
        XCTAssertEqual(signed.value, 1, "nothing more signed")
    }

    // MARK: - What a plan may enable

    private var usdcIssuer: String { try! StellarSigner(seed: [UInt8](repeating: 3, count: 32)).address }
    private var usdc: String { AssetContract.id(.credit(code: "USDC", issuer: usdcIssuer), network: .testnet) }

    /// A user-paid Enable of `code` (issued by the USDC issuer), as a server would add one.
    private func enable(_ code: String = "USDC") -> PlanStep {
        let xdr = TestTransaction.envelope(source: user.address, fee: 100, ops: [.changeTrust(code: code, issuer: usdcIssuer)])
        let intent = Intent(kind: "trust", summary: "", spend: [:], ops: ["changeTrust"], trust: ["\(code):\(usdcIssuer)"])
        return TestPlan.step("s0", "Enable \(code)", xdr: xdr, intent: intent, feePayer: "user")
    }

    func testASendCarryingAnEnableTheServerAddedIsRefused() async throws {
        let pay = send(10_000_000, fee: 100)
        let plan = TestPlan.view([enable(), TestPlan.step("s1", "Send", xdr: pay.xdr, intent: pay.intent)])
        let signed = SignCount()
        do {
            try await runner(FakePlanBackend(plan: plan)).run(plan, limits: [xlm: 10_000_000], bindings: toFriend, signer: signer(signed))
            XCTFail("a send enabled a token")
        } catch let f as PlanRunner.Failure {
            XCTAssertEqual(f, .refused(step: "Enable USDC", reason: "The transaction enables a token this action doesn't need."))
        }
        XCTAssertEqual(signed.value, 0, "nothing signed: the reserve and the fee stay the user's")
    }

    func testAnEnableSignsOnlyForTheTokenTheUserChose() async throws {
        let plan = TestPlan.view([enable()])
        let signed = SignCount()
        try await runner(FakePlanBackend(plan: plan)).run(plan, limits: [:], bindings: PlanBindings(enabling: [usdc], classes: [.classic], ops: [.changeTrust]), signer: signer(signed))
        XCTAssertEqual(signed.value, 1)

        let other = TestPlan.view([enable("EURC")])
        do {
            try await runner(FakePlanBackend(plan: other)).run(other, limits: [:], bindings: PlanBindings(enabling: [usdc], classes: [.classic], ops: [.changeTrust]), signer: signer(signed))
            XCTFail("enabled another token than the one chosen")
        } catch let f as PlanRunner.Failure {
            XCTAssertEqual(f, .refused(step: "Enable EURC", reason: "The transaction enables a token this action doesn't need."))
        }
        XCTAssertEqual(signed.value, 1)
    }

    func testATradeMayEnableOnlyTheTokenItReceives() {
        XCTAssertEqual(PlanBindings(minimums: [usdc: 1]).enables, [usdc])
        XCTAssertEqual(PlanBindings(minimums: [PlanBindings.anyAsset: 1]).enables, [], "a new coin's first buy is a contract token")
        XCTAssertEqual(setup.enables, [usdc], "the setup enables its one pinned asset")
        XCTAssertEqual(PlanBindings(enabling: [PlanBindings.anyAsset]).enables, [], "no plan is unbound")
    }

    func testRefusesAStepConfirmedAsPaidByDyorHQThatNoLongerIs() async throws {
        // A starter swap confirmed before it was built, at the 0 DyorHQ's fee-bump holds it to.
        let sponsored = TestPlan.view([TestPlan.step("s1", "Swap", stepKind: "swap_soroswap", maxFee: "0", feePayer: "sponsor", sponsorReason: "starter_swap")])
        let fees = try PlanFees(plan: sponsored, pinned: pinned)
        XCTAssertEqual(fees.step("s1")?.payer, .dyorHQ(.starterSwap))
        XCTAssertEqual(fees.userMax, 0)
        // The same send, now declaring a fee of the user's own.
        let charged = send(1_000_000, fee: 100)
        let userPaid = TestPlan.view([TestPlan.step("s1", "Swap", xdr: charged.xdr, intent: charged.intent)])
        let backend = FakePlanBackend(plan: userPaid)
        do {
            try await runner(backend).run(userPaid, limits: [xlm: 1_000_000], bindings: .everyStep, fees: fees, signer: signer(SignCount()))
            XCTFail("a step the user confirmed as sponsored went out as theirs")
        } catch let f as PlanRunner.Failure {
            XCTAssertEqual(f, .payerNotConfirmed(step: "Swap"))
            XCTAssertEqual(f.errorDescription, "Not signed: who pays the network fee for Swap isn't who you confirmed. Nothing was sent.")
        }
    }

    func testRefusesToSpendMoreThanTheUserConfirmed() async throws {
        let five = send(50_000_000, fee: 100)
        let plan = TestPlan.view([TestPlan.step("s1", "Send", xdr: five.xdr, intent: five.intent)])
        let backend = FakePlanBackend(plan: plan)
        let signed = SignCount()
        do {
            try await runner(backend).run(plan, limits: [xlm: 40_000_000], bindings: .everyStep, fees: try PlanFees(plan: plan, pinned: pinned), signer: signer(signed))
            XCTFail("an over-limit plan was signed")
        } catch let f as PlanRunner.Failure {
            XCTAssertEqual(f, .overLimit(asset: xlm))
        }
        XCTAssertEqual(signed.value, 0)
    }

    /// Two steps whose spends add up past Int64: the second is refused as over the limit, never a trap.
    func testSpendsThatAddUpPastAnyAmountAreRefusedNotTrapped() async throws {
        let big = send(Int64.max - 10, fee: 100)
        let small = send(20, fee: 100)
        let plan = TestPlan.view([TestPlan.step("s1", "Send", xdr: big.xdr, intent: big.intent), TestPlan.step("s2", "Send again", xdr: small.xdr, intent: small.intent)])
        let signed = SignCount()
        do {
            try await runner(FakePlanBackend(plan: plan)).run(plan, limits: [xlm: .max], bindings: toFriend, fees: try PlanFees(plan: plan, pinned: pinned),
                                                              signer: signer(signed))
            XCTFail("signed spends past any amount")
        } catch let f as PlanRunner.Failure {
            XCTAssertEqual(f, .overLimit(asset: xlm))
        }
        XCTAssertEqual(signed.value, 1, "the first step, within the limit, went out; the second was refused before signing")
    }

    func testSignsAStepTheUserReviewedAsReviewedWhateverTheServerAnswersLater() async throws {
        // The review showed s2 built: 5 XLM to the friend. Asked to build s1, the server answers with s2 rewritten to
        // pay another account, its intent rewritten to match. s2 still goes out exactly as reviewed (§5.2).
        let other = try StellarSigner(seed: [UInt8](repeating: 4, count: 32)).address
        let first = send(10_000_000, fee: 100)
        let reviewed = send(50_000_000, fee: 100)
        let rewritten = TestPlan.step(
            "s2", "Send to a friend",
            xdr: TestTransaction.envelope(source: user.address, fee: 100, ops: [.payment(to: other, stroops: 50_000_000)]),
            intent: Intent(kind: "payment", summary: "", spend: [xlm: "50000000"], ops: ["payment"], to: other)
        )
        let plan = TestPlan.view([
            TestPlan.step("s1", "Send", stepKind: "payment", maxFee: "100"),
            TestPlan.step("s2", "Send to a friend", xdr: reviewed.xdr, intent: reviewed.intent),
        ])
        let backend = FakePlanBackend(plan: plan, builds: ["s1": TestPlan.step("s1", "Send", xdr: first.xdr, intent: first.intent)], rewrites: ["s1": [rewritten]])
        try await runner(backend).run(plan, limits: [xlm: 60_000_000], bindings: toFriend, fees: try PlanFees(plan: plan, pinned: pinned), signer: signer(SignCount()))
        let builds = await backend.builds
        XCTAssertEqual(builds, ["s1"])
        let signed = await backend.signed
        let sent = try TransactionEnvelope(base64: XCTUnwrap(signed["s2"])).transaction
        XCTAssertEqual(sent.operations.map(\.body), [.payment(destination: friend, asset: .native, amount: 50_000_000)])
    }

    func testLooksUpTheFootprintsContractsOnlyForARestore() async throws {
        // A swap whose footprint names a pair nobody pins goes out with the RPC down: only a restore's footprint plays a
        // part in the checks (§4.9), so no other step's footprint costs an RPC lookup.
        let swap = try SharedVectors.named("soroban swap with a footprint ok")
        let down = FakeInspector(down: true)
        try await run(swap, inspector: down)
        let swapLookups = await down.lookedUp
        XCTAssertEqual(swapLookups, [])
        // A restore's footprint is looked up, and the launch token whose data it brings back is recognised.
        let restore = try SharedVectors.named("restore ok")
        let rpc = FakeInspector(launchTokens: Set(restore.launchTokens))
        try await run(restore, inspector: rpc, served: try SharedVectors.named("launch token transfer that uses the restored data ok"))
        let restoreLookups = await rpc.lookedUp
        XCTAssertEqual(restoreLookups, Set(restore.launchTokens))
    }

    /// Runs a shared vector as a one-step plan, built for the review, on the vector's clock and pins; with `served`, a
    /// restore before the step it serves.
    @discardableResult
    private func run(_ vector: SharedVectors.Vector, inspector: any LaunchTokenInspecting, intent: Intent? = nil,
                     bindings: PlanBindings? = nil, signed: SignCount = SignCount(), served: SharedVectors.Vector? = nil) async throws -> [TxStatus] {
        let intent = intent ?? vector.intent
        let plan = TestPlan.view([TestPlan.step("s1", vector.name, xdr: vector.envelope, intent: intent)]
            + (served.map { [TestPlan.step("s2", $0.name, xdr: $0.envelope, intent: $0.intent)] } ?? []))
        var runner = PlanRunner(api: FakePlanBackend(plan: plan), user: vector.user, pinned: vector.pinned, inspector: inspector)
        let now = vector.now
        runner.now = { Date(timeIntervalSince1970: now) }
        let key = try SharedVectors.user()
        var limits = intent.spend.compactMapValues(TxVerifier.units)
        for (asset, amount) in served?.intent.spend.compactMapValues(TxVerifier.units) ?? [:] { limits[asset, default: 0] += amount }
        return try await runner.run(plan, limits: limits, bindings: (bindings ?? PlanBindings.typed(served?.intent ?? intent, user: vector.user)).everyClass(),
                                    fees: try PlanFees(plan: plan, pinned: vector.pinned), signer: {
                                        signed.add()
                                        return key
                                    })
    }

    /// One approval signs the whole plan: its user-paid fees together stay within the pinned plan total, checked step by
    /// step during the run, whatever fees the review confirmed.
    func testTheRunStopsBeforeAStepThatTakesThePlanPastItsPinnedTotal() async throws {
        let first = send(10_000_000, fee: 100)
        let second = send(10_000_000, fee: 100)
        let plan = TestPlan.view([TestPlan.step("s1", "Send", xdr: first.xdr, intent: first.intent), TestPlan.step("s2", "Send again", xdr: second.xdr, intent: second.intent)])
        let fees = try PlanFees(plan: plan, pinned: pinned)
        let tight = PinnedContracts(network: .testnet, sponsor: sponsor, launchTokenWasmHash: "", roles: [:], setupAsset: "",
                                    feePolicy: FeePolicy(maxFee: 30_000_000, maxInclusionFeePerOp: 200_000, planMaxFee: 150))
        let backend = FakePlanBackend(plan: plan)
        let signed = SignCount()
        do {
            try await PlanRunner(api: backend, user: user.address, pinned: tight, inspector: NoLaunchTokens())
                .run(plan, limits: [xlm: 20_000_000], bindings: toFriend, fees: fees, signer: signer(signed))
            XCTFail("ran past the plan's pinned total")
        } catch let f as PlanRunner.Failure {
            XCTAssertEqual(f, .refused(step: "Send again", reason: PlanFees.planAboveCap))
        }
        XCTAssertEqual(signed.value, 1, "the first step, within the total, went out; the second was never signed")
        let submitted = await backend.submitted
        XCTAssertEqual(submitted, ["s1"])
    }

    // MARK: - Which steps an action may have (PlanBindings.classes)

    /// A one-step plan of the shared vector `name`, with the vector's pins and clock, run under `bindings`.
    private func runOnly(_ name: String, bindings: PlanBindings, builtLater: Bool = false, reviewedKind: String = "payment") async throws -> (signed: Int, error: Error?) {
        let vector = try SharedVectors.named(name)
        let built = TestPlan.step("s1", vector.name, xdr: vector.envelope, intent: vector.intent)
        let plan = TestPlan.view([builtLater ? TestPlan.step("s1", vector.name, stepKind: reviewedKind, maxFee: "6000000") : built])
        var runner = PlanRunner(api: FakePlanBackend(plan: plan, builds: ["s1": built]), user: vector.user, pinned: vector.pinned, inspector: NoLaunchTokens())
        let now = vector.now
        runner.now = { Date(timeIntervalSince1970: now) }
        let key = try SharedVectors.user()
        let signed = SignCount()
        do {
            try await runner.run(plan, limits: vector.intent.spend.compactMapValues(TxVerifier.units), bindings: bindings,
                                 fees: try PlanFees(plan: plan, pinned: vector.pinned), signer: {
                                     signed.add()
                                     return key
                                 })
            return (signed.value, nil)
        } catch {
            return (signed.value, error)
        }
    }

    /// A step the verifier accepts on its own, but of another class than the action's (a launchpad graduation added to a
    /// send), is never signed, built for the review or built during the run; under bindings of its class it goes out.
    func testAStepOfAnotherClassThanTheActionsIsNeverSigned() async throws {
        let send = PlanBindings(classes: [.classic, .token, .restore])
        for builtLater in [false, true] {
            let refused = try await runOnly("launchpad graduate ok", bindings: send, builtLater: builtLater)
            XCTAssertEqual(refused.error as? PlanRunner.Failure, .refused(step: "launchpad graduate ok", reason: PlanBindings.notThisAction), "built later: \(builtLater)")
            XCTAssertEqual(refused.signed, 0, "nothing signed: its declared fee stays the user's")
        }
        let graduate = try await runOnly("launchpad graduate ok", bindings: PlanBindings(classes: [.launchGraduate]))
        XCTAssertNil(graduate.error)
        XCTAssertEqual(graduate.signed, 1)
        // In a swap: the same.
        let swap = try await runOnly("launchpad graduate ok", bindings: PlanBindings(classes: [.classic, .swap, .restore]))
        XCTAssertEqual(swap.error as? PlanRunner.Failure, .refused(step: "launchpad graduate ok", reason: PlanBindings.notThisAction))
        XCTAssertEqual(swap.signed, 0)
    }

    /// A plan of shared vectors, each step built for the review but the one at `unbuiltAt`, reviewed as `reviewedKind`
    /// and built during the run as the vector `builtAs`; run under `bindings` on the first vector's pins and clock.
    private func runBuiltMidRun(_ names: [String], unbuiltAt: Int, reviewedKind: String, maxFee: String, builtAs: String, bindings: PlanBindings,
                                inspector: any LaunchTokenInspecting) async throws -> (signed: Int, submitted: [String], error: Error?) {
        let vectors = try names.map { try SharedVectors.named($0) }
        let first = vectors[0]
        let steps = vectors.enumerated().map { i, v in
            i == unbuiltAt
                ? TestPlan.step("s\(i + 1)", "Step \(i + 1)", stepKind: reviewedKind, maxFee: maxFee)
                : TestPlan.step("s\(i + 1)", "Step \(i + 1)", xdr: v.envelope, intent: v.intent)
        }
        let plan = TestPlan.view(steps)
        let built = try SharedVectors.named(builtAs)
        let backend = FakePlanBackend(plan: plan, builds: ["s\(unbuiltAt + 1)": TestPlan.step("s\(unbuiltAt + 1)", "Step \(unbuiltAt + 1)", xdr: built.envelope, intent: built.intent)])
        var runner = PlanRunner(api: backend, user: first.user, pinned: first.pinned, inspector: inspector)
        let now = first.now
        runner.now = { Date(timeIntervalSince1970: now) }
        let key = try SharedVectors.user()
        let signed = SignCount()
        var limits: [String: Int64] = [:]
        for v in vectors + [built] { for (asset, amount) in v.intent.spend.compactMapValues(TxVerifier.units) { limits[asset, default: 0] += amount } }
        do {
            try await runner.run(plan, limits: limits, bindings: bindings, fees: try PlanFees(plan: plan, pinned: first.pinned), signer: {
                signed.add()
                return key
            })
            return (signed.value, await backend.submitted, nil)
        } catch {
            return (signed.value, await backend.submitted, error)
        }
    }

    /// A restore built during the run in place of a send's step the user reviewed is never signed, whether that step was
    /// the plan's last or one in the middle: a restore is reviewed as its own step, built with the plan, or not at all.
    func testARestoreBuiltDuringTheRunInPlaceOfAReviewedSendIsNeverSigned() async throws {
        let payment = try SharedVectors.named("payment ok")
        let restore = try SharedVectors.named("restore ok")
        let send = PlanBindings(destination: .confirmed(to: try XCTUnwrap(payment.intent.to), memo: nil), classes: [.classic, .token, .restore],
                                ops: [.payment, .createAccount])
        for (names, unbuiltAt) in [(["payment ok", "payment ok"], 1), (["payment ok", "payment ok", "payment ok"], 1)] {
            let run = try await runBuiltMidRun(names, unbuiltAt: unbuiltAt, reviewedKind: "payment", maxFee: "20000", builtAs: "restore ok", bindings: send,
                                               inspector: FakeInspector(launchTokens: Set(restore.launchTokens)))
            let label = "\(names.count) steps, the unbuilt one at \(unbuiltAt + 1)"
            XCTAssertEqual(run.error as? PlanRunner.Failure, .refused(step: "Step 2", reason: PlanBindings.notTheReviewedStep), label)
            XCTAssertEqual(run.signed, 1, "\(label): only the step before it was signed")
            XCTAssertEqual(run.submitted, ["s1"], label)
        }
    }

    /// An Enable of an asset the action doesn't need, built during the run in place of a swap's step the user reviewed,
    /// is never signed, whether that step was the plan's last or one in the middle.
    func testAnEnableBuiltDuringTheRunInPlaceOfAReviewedSwapIsNeverSigned() async throws {
        let swap = PlanBindings(minimums: [usdc: 1], classes: [.classic, .swap, .restore], ops: [.changeTrust, .pathPaymentStrictSend])
        for count in [2, 3] {
            let steps = (1...count).map { i -> PlanStep in
                i == 2 ? TestPlan.step("s2", "Swap", stepKind: "swap_soroswap", maxFee: "1000000") : enable().renamed("s\(i)")
            }
            let plan = TestPlan.view(steps)
            let backend = FakePlanBackend(plan: plan, builds: ["s2": enable("EURC").renamed("s2")])
            let signed = SignCount()
            do {
                try await runner(backend).run(plan, limits: [:], bindings: swap, signer: signer(signed))
                XCTFail("\(count) steps: an Enable of another asset was signed in place of the swap")
            } catch let f as PlanRunner.Failure {
                XCTAssertEqual(f, .refused(step: "Enable EURC", reason: "The transaction enables a token this action doesn't need."), "\(count) steps")
            }
            XCTAssertEqual(signed.value, 1, "\(count) steps: only the Enable before it was signed")
            let submitted = await backend.submitted
            XCTAssertEqual(submitted, ["s1"], "\(count) steps")
        }
        // An Enable of the asset the swap needs, built in place of the swap itself: still not the kind reviewed.
        let plan = TestPlan.view([TestPlan.step("s1", "Swap", stepKind: "swap_soroswap", maxFee: "1000000")])
        let backend = FakePlanBackend(plan: plan, builds: ["s1": enable().renamed("s1")])
        do {
            try await runner(backend).run(plan, limits: [:], bindings: swap, signer: signer(SignCount()))
            XCTFail("an Enable was signed in place of the swap")
        } catch let f as PlanRunner.Failure {
            XCTAssertEqual(f, .refused(step: "Enable USDC", reason: PlanBindings.notTheReviewedStep))
        }
    }

    // MARK: - The step binding: classic operations, receiving, kinds, restores

    /// "classic" is one fee class for every classic operation: a path payment to the user's own account, converting
    /// the user's XLM at whatever minimum its intent names, would pass as a send's or a deposit's classic step. A send
    /// may hold only a payment (or a new account) and a deposit no classic operation at all (`PlanBindings.ops`), so a
    /// path payment is never signed in either, built for the review or during the run.
    func testAPathPaymentToTheUserIsNeverSignedInASendOrADeposit() async throws {
        let to = try XCTUnwrap(SharedVectors.named("payment ok").intent.to)
        let send = PlanBindings(destination: .confirmed(to: to, memo: nil), classes: [.classic], ops: [.payment, .createAccount])
        let deposit = PlanBindings(classes: [.earnDeposit, .restore], ops: [])
        for (action, bindings, kind) in [("send", send, "payment"), ("deposit", deposit, "blend_submit_deposit")] {
            for builtLater in [false, true] {
                let run = try await runOnly("path payment ok", bindings: bindings, builtLater: builtLater, reviewedKind: kind)
                XCTAssertEqual(run.error as? PlanRunner.Failure, .refused(step: "path payment ok", reason: PlanBindings.notThisAction),
                               "\(action), built later: \(builtLater)")
                XCTAssertEqual(run.signed, 0, "\(action), built later: \(builtLater)")
            }
        }
        // The send's own payment goes out under the same bindings.
        let payment = try await runOnly("payment ok", bindings: send)
        XCTAssertNil(payment.error)
        XCTAssertEqual(payment.signed, 1)
    }

    /// An action whose form receives nothing (no minimums: a send, a deposit, a claim) signs no step that receives
    /// something, whatever minimum its intent names; with the user's own minimum, the same step goes out.
    func testAnActionThatReceivesNothingSignsNoStepThatReceives() async throws {
        let vector = try SharedVectors.named("path payment ok")
        let refused = try await runOnly("path payment ok", bindings: .everyStep)
        XCTAssertEqual(refused.error as? PlanRunner.Failure, .minimumNotConfirmed(step: "path payment ok"))
        XCTAssertEqual(refused.signed, 0)
        let minimums = try XCTUnwrap(vector.intent.receive).compactMapValues(TxVerifier.units)
        let chosen = try await runOnly("path payment ok", bindings: PlanBindings(minimums: minimums).everyClass())
        XCTAssertNil(chosen.error)
        var check = PlanBindings.Check(.everyStep, user: vector.user)
        XCTAssertThrowsError(try check.step(vector.intent, spends: true, last: true)) {
            XCTAssertEqual($0 as? PlanBindings.Refusal, .minimum(reason: "the transaction receives something you didn't choose"))
        }
    }

    /// `envelope` (a version-1 transaction from an account's own key) with a fee of 0: DyorHQ's fee-bump would pay it.
    private func withoutFee(_ envelope: String) throws -> String {
        var bytes = try XCTUnwrap(Data(base64Encoded: envelope))
        bytes.replaceSubrange(40..<44, with: [0, 0, 0, 0])
        return bytes.base64EncodedString()
    }

    /// A starter swap reviewed as a Soroswap swap DyorHQ pays may go out through the quote's SDEX route (a classic
    /// transaction) only as the starter: built with a fee of 0, in a plan the phone bound as a starter
    /// (`PlanBindings.starterMinimums`), for a step the server said DyorHQ pays. Built during the run, it is held to the
    /// picked route's minimum; only a starter the review held built is held to the starter's (the lesser figure, which
    /// the review shows for the asset).
    func testOnlyTheStartersOwnStepMayGoOutThroughTheSDEXRouteAtTheMinimumTheReviewShowed() async throws {
        let vector = try SharedVectors.named("path payment ok")
        let usdc = try XCTUnwrap(vector.intent.receive?.keys.first)
        let quoted = try XCTUnwrap(vector.intent.receive?[usdc].flatMap(TxVerifier.units))
        let starter = TestPlan.step("s1", "Swap", xdr: try withoutFee(vector.envelope), intent: vector.intent, feePayer: "sponsor", sponsorReason: "starter_swap")
        let userPaid = TestPlan.step("s1", "Swap", xdr: vector.envelope, intent: vector.intent)
        // The picked route's minimum is above what the SDEX route brings; the starter's is the SDEX route's.
        let bound = PlanBindings(minimums: [usdc: quoted + 1], classes: [.classic, .swap, .restore], ops: [.changeTrust],
                                 starterMinimums: [usdc: quoted])
        func run(reviewed: PlanStep, built: PlanStep, bindings: PlanBindings) async throws -> (signed: Int, error: Error?) {
            let plan = TestPlan.view([reviewed])
            var runner = PlanRunner(api: FakePlanBackend(plan: plan, builds: ["s1": built]), user: vector.user, pinned: vector.pinned, inspector: NoLaunchTokens())
            let now = vector.now
            runner.now = { Date(timeIntervalSince1970: now) }
            let key = try SharedVectors.user()
            let signed = SignCount()
            do {
                try await runner.run(plan, limits: vector.intent.spend.compactMapValues(TxVerifier.units), bindings: bindings,
                                     fees: try PlanFees(plan: plan, pinned: vector.pinned), signer: {
                                         signed.add()
                                         return key
                                     })
                return (signed.value, nil)
            } catch {
                return (signed.value, error)
            }
        }
        let reviewedStarter = TestPlan.step("s1", "Swap", stepKind: "swap_soroswap", maxFee: "0", feePayer: "sponsor", sponsorReason: "starter_swap")
        // Built during the run at the SDEX route's minimum, below the picked one the review showed: refused.
        let below = try await run(reviewed: reviewedStarter, built: starter, bindings: bound)
        XCTAssertEqual(below.error as? PlanRunner.Failure, .minimumNotConfirmed(step: "Swap"), "the review showed the picked route's minimum")
        XCTAssertEqual(below.signed, 0)
        // At the picked route's minimum the SDEX route may take it.
        var picked = bound
        picked.minimums = [usdc: quoted]
        picked.starterMinimums = [usdc: quoted - 1]
        let ok = try await run(reviewed: reviewedStarter, built: starter, bindings: picked)
        XCTAssertNil(ok.error, "the starter's SDEX route, at the picked route's minimum")
        XCTAssertEqual(ok.signed, 1)
        // Held built by the review: held to the starter's minimum, the figure the review shows.
        let shown = try await run(reviewed: starter, built: starter, bindings: bound)
        XCTAssertNil(shown.error, "a starter the review showed built, at the starter's minimum")
        XCTAssertEqual(shown.signed, 1)
        // Not bound as a starter by the phone: the classic step isn't the swap reviewed, whatever the server says.
        var unbound = picked
        unbound.starterMinimums = nil
        let notBound = try await run(reviewed: reviewedStarter, built: starter, bindings: unbound)
        XCTAssertEqual(notBound.error as? PlanRunner.Failure, .refused(step: "Swap", reason: PlanBindings.notThisAction))
        XCTAssertEqual(notBound.signed, 0)
        // The same, with the path payment's operation allowed: the fee-0 classic step gets past the operations and is
        // still not the swap reviewed, since the phone bound no starter (`starterFallback`).
        var unboundWithPath = unbound
        unboundWithPath.ops.insert(.pathPaymentStrictSend)
        let notBoundPath = try await run(reviewed: reviewedStarter, built: starter, bindings: unboundWithPath)
        XCTAssertEqual(notBoundPath.error as? PlanRunner.Failure, .refused(step: "Swap", reason: PlanBindings.notTheReviewedStep))
        XCTAssertEqual(notBoundPath.signed, 0)
        // A step reviewed as the user's own Soroswap swap: never a classic one.
        let reviewedOwn = TestPlan.step("s1", "Swap", stepKind: "swap_soroswap", maxFee: "1000000")
        let own = try await run(reviewed: reviewedOwn, built: starter, bindings: picked)
        XCTAssertEqual(own.error as? PlanRunner.Failure, .refused(step: "Swap", reason: PlanBindings.notTheReviewedStep))
        XCTAssertEqual(own.signed, 0)
        // Reviewed as the user's, though the server names the starter's reason: the fee payer the review showed decides.
        let reviewedUsersStarter = TestPlan.step("s1", "Swap", stepKind: "swap_soroswap", maxFee: "1000000", feePayer: "user", sponsorReason: "starter_swap")
        let usersStarter = try await run(reviewed: reviewedUsersStarter, built: starter, bindings: picked)
        XCTAssertEqual(usersStarter.error as? PlanRunner.Failure, .refused(step: "Swap", reason: PlanBindings.notTheReviewedStep))
        XCTAssertEqual(usersStarter.signed, 0)
        // A step reviewed as an SDEX swap in a swap the user routed through the SDEX, built as the user's: the picked
        // route's minimum holds.
        let sdex = PlanBindings(minimums: [usdc: quoted + 1], classes: [.classic], ops: [.changeTrust, .pathPaymentStrictSend])
        let reviewedSDEX = TestPlan.step("s1", "Swap", stepKind: "swap_sdex", maxFee: "20000")
        let sdexBelow = try await run(reviewed: reviewedSDEX, built: userPaid, bindings: sdex)
        XCTAssertEqual(sdexBelow.error as? PlanRunner.Failure, .minimumNotConfirmed(step: "Swap"))
        XCTAssertEqual(sdexBelow.signed, 0)
    }

    /// A user-paid swap the review held unbuilt, built through its own venue with a fee of 0 (so DyorHQ's starter by its
    /// transaction), is still the swap the user priced: held to the picked route's minimum, never the starter's.
    func testAUserPaidSwapBuiltWithAFeeOfZeroKeepsThePickedMinimum() async throws {
        let vector = try SharedVectors.named("starter swap with a fee of 0")
        let usdc = try XCTUnwrap(vector.intent.receive?.keys.first)
        let quoted = try XCTUnwrap(vector.intent.receive?[usdc].flatMap(TxVerifier.units))
        let built = TestPlan.step("s1", "Swap", xdr: vector.envelope, intent: vector.intent, feePayer: "sponsor", sponsorReason: "starter_swap")
        let reviewed = TestPlan.step("s1", "Swap", stepKind: "swap_soroswap", maxFee: "1000000")
        let plan = TestPlan.view([reviewed])
        let bindings = PlanBindings(minimums: [usdc: quoted + 1], classes: [.classic, .swap, .restore], ops: [.changeTrust], starterMinimums: [usdc: quoted])
        var runner = PlanRunner(api: FakePlanBackend(plan: plan, builds: ["s1": built]), user: vector.user, pinned: vector.pinned, inspector: NoLaunchTokens())
        let now = vector.now
        runner.now = { Date(timeIntervalSince1970: now) }
        let key = try SharedVectors.user()
        let signed = SignCount()
        do {
            try await runner.run(plan, limits: vector.intent.spend.compactMapValues(TxVerifier.units), bindings: bindings,
                                 fees: try PlanFees(plan: plan, pinned: vector.pinned), signer: {
                                     signed.add()
                                     return key
                                 })
            XCTFail("signed below the minimum the review showed")
        } catch let f as PlanRunner.Failure {
            XCTAssertEqual(f, .minimumNotConfirmed(step: "Swap"))
        }
        XCTAssertEqual(signed.value, 0)
    }

    /// A swap the user routed through Soroswap or Aquarius goes out through that venue: a classic path payment, built
    /// for the review or during the run, and an unbuilt SDEX swap step, are refused before anything is signed. Only the
    /// starter's own step may take the SDEX route, in a plan the phone bound as a starter.
    func testASwapThroughARouterRefusesAnSDEXPathPayment() async throws {
        let vector = try SharedVectors.named("path payment ok")
        let usdc = try XCTUnwrap(vector.intent.receive?.keys.first)
        let quoted = try XCTUnwrap(vector.intent.receive?[usdc].flatMap(TxVerifier.units))
        let userPaid = TestPlan.step("s1", "Swap", xdr: vector.envelope, intent: vector.intent)
        let soroswap = PlanBindings(minimums: [usdc: quoted], classes: [.classic, .swap, .restore], ops: [.changeTrust])
        func run(reviewed: PlanStep, built: PlanStep, bindings: PlanBindings) async throws -> (signed: Int, error: Error?) {
            let plan = TestPlan.view([reviewed])
            var runner = PlanRunner(api: FakePlanBackend(plan: plan, builds: ["s1": built]), user: vector.user, pinned: vector.pinned, inspector: NoLaunchTokens())
            let now = vector.now
            runner.now = { Date(timeIntervalSince1970: now) }
            let key = try SharedVectors.user()
            let signed = SignCount()
            do {
                try await runner.run(plan, limits: vector.intent.spend.compactMapValues(TxVerifier.units), bindings: bindings,
                                     fees: try PlanFees(plan: plan, pinned: vector.pinned), signer: {
                                         signed.add()
                                         return key
                                     })
                return (signed.value, nil)
            } catch {
                return (signed.value, error)
            }
        }
        // Built for the review, at exactly the picked minimum: refused.
        let atCreation = try await run(reviewed: userPaid, built: userPaid, bindings: soroswap)
        XCTAssertEqual(atCreation.error as? PlanRunner.Failure, .refused(step: "Swap", reason: PlanBindings.notThisAction))
        XCTAssertEqual(atCreation.signed, 0)
        // Built during the run for a step reviewed as a classic one (an Enable): refused.
        let reviewedTrust = TestPlan.step("s1", "Swap", stepKind: "trust", maxFee: "20000")
        let duringRun = try await run(reviewed: reviewedTrust, built: userPaid, bindings: soroswap)
        XCTAssertEqual(duringRun.error as? PlanRunner.Failure, .refused(step: "Swap", reason: PlanBindings.notThisAction))
        XCTAssertEqual(duringRun.signed, 0)
        // An unbuilt SDEX swap step in a Soroswap swap, starter-bound or not: refused by its kind, before anything is
        // built (the run's later refusal of its path payment is another rule).
        var starterBound = soroswap
        starterBound.starterMinimums = [usdc: quoted]
        for bindings in [soroswap, starterBound] {
            XCTAssertThrowsError(try bindings.checkUnbuilt(kind: "swap_sdex")) { error in
                XCTAssertEqual(error as? PlanBindings.Refusal, .step(reason: PlanBindings.notThisAction))
            }
            XCTAssertEqual(try bindings.checkUnbuilt(kind: "trust"), .classic, "an Enable step stays")
        }
        XCTAssertEqual(try PlanBindings(classes: [.classic], ops: [.changeTrust, .pathPaymentStrictSend]).checkUnbuilt(kind: "swap_sdex"), .classic,
                       "through the SDEX, the SDEX step is the swap")
        for bindings in [soroswap, starterBound] {
            let unbuilt = try await run(reviewed: TestPlan.step("s1", "Swap", stepKind: "swap_sdex", maxFee: "20000"), built: userPaid, bindings: bindings)
            XCTAssertEqual(unbuilt.error as? PlanRunner.Failure, .refused(step: "Swap", reason: PlanBindings.notThisAction))
            XCTAssertEqual(unbuilt.signed, 0)
        }
        // In a starter-bound plan, the user's own path payment is still refused: only the starter's step may take it.
        let notStarter = try await run(reviewed: userPaid, built: userPaid, bindings: starterBound)
        XCTAssertEqual(notStarter.error as? PlanRunner.Failure, .refused(step: "Swap", reason: PlanBindings.notThisAction))
        // Through the SDEX, the path payment is the swap.
        var sdex = soroswap
        sdex.classes = [.classic]
        sdex.ops = [.changeTrust, .pathPaymentStrictSend]
        let through = try await run(reviewed: TestPlan.step("s1", "Swap", stepKind: "swap_sdex", maxFee: "20000"), built: userPaid, bindings: sdex)
        XCTAssertNil(through.error)
        XCTAssertEqual(through.signed, 1)
    }

    /// A token send is the token's own transfer, from the user to the address typed: an approve the server builds in its
    /// place (same fee class, no destination of its own) is refused, built for the review or during the run, and the
    /// friend is never left unpaid behind a standing allowance.
    func testATokenSendIsItsTransferNeverAnApprove() async throws {
        let transfer = try SharedVectors.named("SAC transfer ok")
        let approve = try SharedVectors.named("an approve is refused")
        let usdc = try XCTUnwrap(transfer.intent.spend.keys.first)
        let friend = try XCTUnwrap(transfer.intent.to)
        let send = PlanBindings(destination: .confirmed(to: friend, memo: nil), classes: [.token, .restore], ops: [],
                                calls: [PlanBindings.Call(role: "token", fn: "transfer", args: [0: transfer.user, 1: friend], contract: usdc, required: true)])
        func run(reviewed: PlanStep, built: PlanStep) async throws -> (signed: Int, error: Error?) {
            let plan = TestPlan.view([reviewed])
            var runner = PlanRunner(api: FakePlanBackend(plan: plan, builds: ["s1": built]), user: transfer.user, pinned: transfer.pinned, inspector: NoLaunchTokens())
            let now = transfer.now
            runner.now = { Date(timeIntervalSince1970: now) }
            let key = try SharedVectors.user()
            let signed = SignCount()
            do {
                try await runner.run(plan, limits: [usdc: 100], bindings: send, fees: try PlanFees(plan: plan, pinned: transfer.pinned), signer: {
                    signed.add()
                    return key
                })
                return (signed.value, nil)
            } catch {
                return (signed.value, error)
            }
        }
        // The approve, with the friend named as its intent's destination: the binding refuses it either way.
        let disguised = Intent(kind: "payment", summary: "", spend: [usdc: "70"], calls: approve.intent.calls, to: friend)
        let approveStep = TestPlan.step("s1", "Send", xdr: approve.envelope, intent: disguised)
        let unbuilt = TestPlan.step("s1", "Send", stepKind: "payment_token", maxFee: "1000000")
        let atCreation = try await run(reviewed: approveStep, built: approveStep)
        // The verifier refuses an approve outright (the app signs no allowance), before the binding would.
        let refusedApprove = PlanRunner.Failure.refused(step: "Send", reason: "Function approve is not on the allowlist.")
        XCTAssertEqual(atCreation.error as? PlanRunner.Failure, refusedApprove)
        XCTAssertEqual(atCreation.signed, 0)
        let duringRun = try await run(reviewed: unbuilt, built: approveStep)
        XCTAssertEqual(duringRun.error as? PlanRunner.Failure, refusedApprove)
        XCTAssertEqual(duringRun.signed, 0)
        // The transfer itself is the send.
        let transferStep = TestPlan.step("s1", "Send", xdr: transfer.envelope, intent: transfer.intent)
        let ok = try await run(reviewed: unbuilt, built: transferStep)
        XCTAssertNil(ok.error)
        XCTAssertEqual(ok.signed, 1)
    }

    /// A plan whose steps never make a call the action must (`PlanBindings.Call.required`) is never reported as done.
    func testAPlanThatNeverMakesARequiredCallIsRefusedAtItsEnd() throws {
        let user = "GDRXE2BQUC3AZNPVFSCEZ76NJ3WWL25FYFK6RGZGIEKWE4SOOHSUJUJ6"
        let required = PlanBindings(calls: [PlanBindings.Call(role: "token", fn: "transfer", args: [0: user], required: true)])
        XCTAssertThrowsError(try PlanBindings.Check(required, user: user).finish()) { error in
            XCTAssertEqual(error as? PlanBindings.Refusal, .step(reason: PlanBindings.callMissing))
        }
        let optional = PlanBindings(calls: [PlanBindings.Call(role: "token", fn: "transfer", args: [0: user])])
        XCTAssertNoThrow(try PlanBindings.Check(optional, user: user).finish())
    }

    /// The run holds a plan to its required calls at its end: one whose steps all go out without making one is never
    /// reported as done.
    func testARunThatNeverMakesARequiredCallIsNotDone() async throws {
        let first = send(10_000_000, fee: 100)
        let plan = TestPlan.view([TestPlan.step("s1", "Send", xdr: first.xdr, intent: first.intent)])
        func bindings(required: Bool) -> PlanBindings {
            PlanBindings(destination: .confirmed(to: friend, memo: nil), classes: [.classic, .token], ops: [.payment],
                         calls: [PlanBindings.Call(role: "token", fn: "transfer", args: [0: user.address, 1: friend], required: required)])
        }
        let signed = SignCount()
        do {
            try await runner(FakePlanBackend(plan: plan)).run(plan, limits: [xlm: 10_000_000], bindings: bindings(required: true),
                                                              fees: try PlanFees(plan: plan, pinned: pinned), signer: signer(signed))
            XCTFail("a plan that never made its required call was done")
        } catch let f as PlanRunner.Failure {
            XCTAssertEqual(f, .refused(step: "Send", reason: PlanBindings.callMissing))
        }
        let results = try await runner(FakePlanBackend(plan: plan)).run(plan, limits: [xlm: 10_000_000], bindings: bindings(required: false),
                                                                        fees: try PlanFees(plan: plan, pinned: pinned), signer: signer(SignCount()))
        XCTAssertEqual(results.map(\.status), ["success"], "a call not required")
    }

    /// What the review shows for an asset to receive is the one minimum the phone enforces for it, so no step's figure
    /// may stand in front of another's: a step not built yet carries no intent (what it does is its transaction's, once
    /// built), and one asset is received by one step at most, refused before anything is signed when the steps are built
    /// already and as soon as a later one names it again.
    func testNoStepsFigureStandsInFrontOfTheMinimumEnforced() async throws {
        let vector = try SharedVectors.named("path payment ok")
        let usdc = try XCTUnwrap(vector.intent.receive?.keys.first)
        let quoted = try XCTUnwrap(vector.intent.receive?[usdc].flatMap(TxVerifier.units))
        let sdex = PlanBindings(minimums: [usdc: quoted / 2], classes: [.classic], ops: [.changeTrust, .pathPaymentStrictSend])
        func run(_ steps: [PlanStep], builds: [String: PlanStep] = [:], bindings: PlanBindings = sdex) async throws -> (signed: Int, built: Int, error: Error?) {
            let plan = TestPlan.view(steps)
            let backend = FakePlanBackend(plan: plan, builds: builds)
            var runner = PlanRunner(api: backend, user: vector.user, pinned: vector.pinned, inspector: NoLaunchTokens())
            let now = vector.now
            runner.now = { Date(timeIntervalSince1970: now) }
            let key = try SharedVectors.user()
            let signed = SignCount()
            do {
                try await runner.run(plan, limits: vector.intent.spend.compactMapValues { TxVerifier.units($0).map { $0 * 2 } }, bindings: bindings,
                                     fees: try PlanFees(plan: plan, pinned: vector.pinned), signer: {
                                         signed.add()
                                         return key
                                     })
                return (signed.value, await backend.builds.count, nil)
            } catch {
                return (signed.value, await backend.builds.count, error)
            }
        }
        let built = TestPlan.step("s1", "Swap", xdr: vector.envelope, intent: vector.intent)
        // An unbuilt SDEX swap whose intent names more than the run holds it to (the review would have shown it): refused
        // before anything is built or signed.
        let claims = Intent(kind: vector.intent.kind, summary: "", spend: vector.intent.spend, receive: [usdc: String(quoted * 2)], ops: vector.intent.ops,
                            to: vector.intent.to)
        let unbuiltWithIntent = TestPlan.step("s1", "Swap", intent: claims, stepKind: "swap_sdex", maxFee: "20000")
        let first = try await run([unbuiltWithIntent], builds: ["s1": built])
        XCTAssertEqual(first.error as? PlanRunner.Failure, .refused(step: "Swap", reason: PlanBindings.unbuiltIntent))
        XCTAssertEqual([first.signed, first.built], [0, 0])
        // Every step built, no starter: a second step naming the same asset is refused before the first signs.
        let twice = try await run([built, built.renamed("s2")])
        XCTAssertEqual(twice.error as? PlanRunner.Failure, .refused(step: "Swap", reason: PlanBindings.receivedTwice))
        XCTAssertEqual(twice.signed, 0)
        // A built starter at the starter's figure, with a decoy naming more of the same asset: refused before either signs.
        let starter = TestPlan.step("s1", "Swap", xdr: try withoutFee(vector.envelope), intent: vector.intent, feePayer: "sponsor", sponsorReason: "starter_swap")
        let starterBound = PlanBindings(minimums: [usdc: quoted + 1], classes: [.classic, .swap, .restore], ops: [.changeTrust], starterMinimums: [usdc: quoted])
        let decoy = TestPlan.step("s2", "Swap", xdr: vector.envelope, intent: claims)
        let decoyed = try await run([starter, decoy], bindings: starterBound)
        XCTAssertEqual(decoyed.error as? PlanRunner.Failure, .refused(step: "Swap", reason: PlanBindings.receivedTwice))
        XCTAssertEqual(decoyed.signed, 0)
        // A later step built during the run that names an asset an earlier step received: refused before it signs.
        let later = try await run([built, TestPlan.step("s2", "Swap", stepKind: "swap_sdex", maxFee: "20000")], builds: ["s2": built.renamed("s2")])
        XCTAssertEqual(later.error as? PlanRunner.Failure, .minimumNotConfirmed(step: "Swap"))
        XCTAssertEqual(later.signed, 1, "the first step only")
        // checkPlan names the step.
        XCTAssertThrowsError(try sdex.checkPlan(TestPlan.view([built, built.renamed("s2")])) { PlanRunner.feeClass(of: $0, pinned: vector.pinned) }) { error in
            XCTAssertEqual(error as? PlanBindings.Refusal, .planStep(index: 1, reason: PlanBindings.receivedTwice))
        }
    }

    /// A step the review holds unbuilt is checked by its kind: one with no kind, or a kind the phone doesn't know (the
    /// table is exact: no prefix classes anything), or a restore (the server builds a restore with the plan, so one
    /// left unbuilt would be built during the run, tied to nothing) is refused before anything is signed.
    func testAnUnbuiltStepOfNoKnownKindOrARestoreIsRefusedBeforeAnythingIsSigned() async throws {
        let first = send(10_000_000, fee: 100)
        let cases: [(String?, String)] = [
            (nil, PlanBindings.unknownKind), ("launch_mystery", PlanBindings.unknownKind), ("blend_submit_borrow", PlanBindings.unknownKind),
            ("restore", PlanBindings.restoreServesNothing),
        ]
        for (kind, reason) in cases {
            // A step after it, so a restore isn't refused only for being last.
            let plan = TestPlan.view([
                TestPlan.step("s1", "Send", xdr: first.xdr, intent: first.intent),
                TestPlan.step("s2", "Next", stepKind: kind, maxFee: "1000"),
                TestPlan.step("s3", "After", stepKind: "payment", maxFee: "1000"),
            ])
            let backend = FakePlanBackend(plan: plan, builds: ["s2": TestPlan.step("s2", "Next", xdr: first.xdr, intent: first.intent)])
            let signed = SignCount()
            do {
                try await runner(backend).run(plan, limits: [xlm: 20_000_000], bindings: toFriend.everyClass(), fees: PlanFees(steps: []), signer: signer(signed))
                XCTFail("\(kind ?? "no kind"): ran")
            } catch let f as PlanRunner.Failure {
                XCTAssertEqual(f, .refused(step: "Next", reason: reason), kind ?? "no kind")
            }
            XCTAssertEqual(signed.value, 0, kind ?? "no kind")
            let builds = await backend.builds
            XCTAssertEqual(builds, [], "\(kind ?? "no kind"): nothing built")
        }
    }

    /// The starter's spendable XLM is the account's own ledger entry, as the pinned RPC returns it (written by
    /// stellar-sdk here): the balance, the subentries, the reserves it sponsors and is sponsored for and its selling
    /// liabilities, at the pinned base reserve. An entry of another account, one cut short, or one with an extension the
    /// parser doesn't know is refused; one with extension v3 (sequence ledger and time) is read up to the counts it needs.
    func testTheAccountsOwnEntryGivesItsSpendableXLM() throws {
        let account = "GCLJGH5ZEKQ4G5FLKD6Z5667CUAWQZCNZRMDZLSZKARC6GMOTN46BNYH"
        let plain = try XCTUnwrap(Data(base64Encoded: "AAAAAAAAAACWkx+5IqHDdKtQ/Z773xUBaGRNzFg8rllQIi8Zjpt54AAAAAAHW80VAAAAAAAAACoAAAADAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAA"))
        let full = try XCTUnwrap(Data(base64Encoded: "AAAAAAAAAACWkx+5IqHDdKtQ/Z773xUBaGRNzFg8rllQIi8Zjpt54AAAAAABycOAAAAAAAAAAGMAAAAEAAAAAQAAAADjcmgwoLYMtfUshEz/zU7tZeulwVXomyZBFWJyTnHlRAAAAAEAAAAOZHlvcmhxLmV4YW1wbGUAAAECAwQAAAABAAAAAONyaDCgtgy19SyETP/NTu1l66XBVeibJkEVYnJOceVEAAAAAQAAAAEAAAAAAAAABwAAAAAAJiWgAAAAAgAAAAIAAAABAAAAAQAAAAAAAAAA"))
        func read(_ bytes: [UInt8], _ who: String = account) throws -> XLMReserve {
            try ContractInspector.reserve(ofAccountEntry: bytes, account: who, baseReserve: 5_000_000)
        }
        XCTAssertEqual(try read([UInt8](plain)), XLMReserve(balance: 123_456_789, baseReserve: 5_000_000, subentries: 3))
        // 3 XLM, four subentries, sponsoring one and sponsored for two, 0.25 XLM in offers: 0.25 XLM spendable.
        let reserve = try read([UInt8](full))
        XCTAssertEqual(reserve, XLMReserve(balance: 30_000_000, baseReserve: 5_000_000, subentries: 4, sponsoring: 1, sponsored: 2, sellingLiabilities: 2_500_000))
        XCTAssertEqual(reserve.spendable, 2_500_000)
        // `full` carries extension v1 (at byte 172), its v2 (at 192), and v2's own extension 0 as its last four bytes.
        let bytes = [UInt8](full)
        XCTAssertEqual(Array(bytes[172..<176]), [0, 0, 0, 1])
        XCTAssertEqual(Array(bytes[192..<196]), [0, 0, 0, 2])
        let v3 = Array(bytes.dropLast(4)) + [0, 0, 0, 3] + [0, 0, 0, 0] + [0, 0, 0, 9] + [0, 0, 0, 0, 0, 0, 0, 7]
        XCTAssertEqual(try read(v3), reserve, "extension v3 after v2: the same counts")
        var unknownV1 = bytes
        unknownV1[175] = 5
        var unknownV2 = bytes
        unknownV2[195] = 4
        for (name, entry) in [("another account", [UInt8](plain)), ("cut short", Array(bytes.prefix(60))), ("an unknown extension", unknownV1),
                              ("an unknown v1 extension", unknownV2)] {
            XCTAssertThrowsError(try read(entry, name == "another account" ? "GDRXE2BQUC3AZNPVFSCEZ76NJ3WWL25FYFK6RGZGIEKWE4SOOHSUJUJ6" : account), name)
        }
        XCTAssertEqual(try ContractInspector.accountKey(account), "AAAAAAAAAACWkx+5IqHDdKtQ/Z773xUBaGRNzFg8rllQIi8Zjpt54A==")
    }

    /// A restore serves the step right after it: one at the plan's end, or right before another restore, is refused
    /// before anything is signed (at most one restore per step); one whose next step, once built, doesn't use what it
    /// brought back stops the run there, before that step is signed.
    func testARestoreServesOnlyTheStepRightAfterItAndOnlyWithWhatThatStepUses() async throws {
        let restore = try SharedVectors.named("restore ok")
        let served = try SharedVectors.named("launch token transfer that uses the restored data ok")
        let other = try SharedVectors.named("launch token transfer ok")
        let bindings = PlanBindings.typed(served.intent, user: served.user)
        func run(_ steps: [PlanStep], builds: [String: PlanStep] = [:]) async throws -> (signed: Int, error: Error?) {
            let plan = TestPlan.view(steps)
            var runner = PlanRunner(api: FakePlanBackend(plan: plan, builds: builds), user: restore.user, pinned: restore.pinned,
                                    inspector: FakeInspector(launchTokens: Set(restore.launchTokens)))
            let now = restore.now
            runner.now = { Date(timeIntervalSince1970: now) }
            let key = try SharedVectors.user()
            let signed = SignCount()
            do {
                try await runner.run(plan, limits: served.intent.spend.compactMapValues(TxVerifier.units), bindings: bindings,
                                     fees: try PlanFees(plan: plan, pinned: restore.pinned), signer: {
                                         signed.add()
                                         return key
                                     })
                return (signed.value, nil)
            } catch {
                return (signed.value, error)
            }
        }
        let r1 = TestPlan.step("r1", "Restore", xdr: restore.envelope, intent: restore.intent)
        let r2 = TestPlan.step("r2", "Restore again", xdr: restore.envelope, intent: restore.intent)
        let s1 = TestPlan.step("s1", "Send", xdr: served.envelope, intent: served.intent)
        let ok = try await run([r1, s1])
        XCTAssertNil(ok.error)
        XCTAssertEqual(ok.signed, 2)
        let last = try await run([s1.renamed("s0"), r1])
        XCTAssertEqual(last.error as? PlanRunner.Failure, .refused(step: "Restore", reason: PlanBindings.restoreServesNothing))
        XCTAssertEqual(last.signed, 0)
        let twice = try await run([r1, r2, s1])
        XCTAssertEqual(twice.error as? PlanRunner.Failure, .refused(step: "Restore", reason: PlanBindings.restoreServesNothing))
        XCTAssertEqual(twice.signed, 0)
        // The step after it doesn't use what it brought back: built for the review, or during the run.
        let unused = try await run([r1, TestPlan.step("s1", "Send", xdr: other.envelope, intent: other.intent)])
        XCTAssertEqual(unused.error as? PlanRunner.Failure, .refused(step: "Send", reason: PlanBindings.restoreServesNothing))
        XCTAssertEqual(unused.signed, 1, "the restore went out; the step it doesn't serve didn't")
        let later = try await run([r1, TestPlan.step("s1", "Send", stepKind: "payment_token", maxFee: "1000000")],
                                  builds: ["s1": TestPlan.step("s1", "Send", xdr: other.envelope, intent: other.intent)])
        XCTAssertEqual(later.error as? PlanRunner.Failure, .refused(step: "Send", reason: PlanBindings.restoreServesNothing))
        XCTAssertEqual(later.signed, 1)
        let servedLater = try await run([r1, TestPlan.step("s1", "Send", stepKind: "payment_token", maxFee: "1000000")],
                                        builds: ["s1": s1])
        XCTAssertNil(servedLater.error)
        XCTAssertEqual(servedLater.signed, 2)
    }

    /// A step is found by its id: a plan that names one twice is refused before anything is priced or signed.
    func testAPlanThatNamesAStepTwiceIsRefused() async throws {
        let pay = send(10_000_000, fee: 100)
        let plan = TestPlan.view([TestPlan.step("s1", "Send", xdr: pay.xdr, intent: pay.intent), TestPlan.step("s1", "Send again", xdr: pay.xdr, intent: pay.intent)])
        XCTAssertThrowsError(try PlanFees(plan: plan, pinned: pinned)) {
            XCTAssertEqual($0 as? PlanRunner.Failure, .refused(step: plan.kind, reason: PlanBindings.repeatedStep))
        }
        let signed = SignCount()
        do {
            try await runner(FakePlanBackend(plan: plan)).run(plan, limits: [xlm: 20_000_000], bindings: toFriend, signer: signer(signed))
            XCTFail("ran a plan that names a step twice")
        } catch let f as PlanRunner.Failure {
            XCTAssertEqual(f, .refused(step: plan.kind, reason: PlanBindings.repeatedStep))
        }
        XCTAssertEqual(signed.value, 0)
    }

    /// An unbuilt step's class is the one its kind names (verify.ts feeClassOfKind is the same table), and a kind the
    /// table doesn't name has none: not classic, not a claim, not a deposit by its prefix.
    func testAStepKindNamesTheClassOfTheCallItWillBe() {
        let expected: [String: FeeClass] = [
            "payment": .classic, "trust": .classic, "swap_sdex": .classic, "activate": .classic, "payment_token": .token,
            "swap_soroswap": .swap, "swap_aquarius": .aquarius, "blend_submit_deposit": .earnDeposit, "blend_submit_withdraw": .earnWithdraw,
            "launch_create": .launchCreate, "launch_v2_create": .launchCreate, "launch_buy": .launchTrade, "launch_v2_refund": .launchTrade,
            "launch_graduate": .launchGraduate, "launch_v2_graduate_fallback": .launchGraduate, "launch_v2_harvest": .launchHarvest,
            "launch_claim": .launchClaim, "launch_v2_claim_owed": .launchClaim, "launch_v2_recipient_execute": .launchClaim,
            "disperse": .disperse, "restore": .restore,
        ]
        for (kind, feeClass) in expected { XCTAssertEqual(FeeClass.of(stepKind: kind), feeClass, kind) }
        for unknown in ["", "launch_mystery", "blend_submit_borrow", "payment ", "PAYMENT", "swap", "restore_all", "token_approve", "cctp_burn"] {
            XCTAssertNil(FeeClass.of(stepKind: unknown), unknown)
        }
    }

    // MARK: - What the user confirmed besides the spends (PlanBindings)

    /// "path payment ok" with its minimum (9 USDC, in its intent's receive) set to `receive`, or as it is.
    private func pathPayment(receive: String?) throws -> (SharedVectors.Vector, Intent) {
        let v = try SharedVectors.named("path payment ok")
        let i = v.intent
        return (v, Intent(kind: i.kind, summary: i.summary, spend: i.spend, receive: receive.map { r in i.receive!.mapValues { _ in r } } ?? i.receive, calls: i.calls,
                          ops: i.ops, trust: i.trust, display: i.display, to: i.to, memo: i.memo))
    }

    func testATradeGoesOutWhenItsMinimumIsTheOneTheUserConfirmed() async throws {
        let (v, intent) = try pathPayment(receive: nil)
        let usdc = try XCTUnwrap(intent.receive?.keys.first)
        let results = try await run(v, inspector: NoLaunchTokens(), bindings: PlanBindings(minimums: [usdc: 9_000_000]))
        XCTAssertEqual(results.count, 1)
    }

    func testATradeWhoseMinimumIsBelowTheConfirmedOneIsNeverSigned() async throws {
        let (v, intent) = try pathPayment(receive: nil)
        let usdc = try XCTUnwrap(intent.receive?.keys.first)
        let signed = SignCount()
        do {
            try await run(v, inspector: NoLaunchTokens(), bindings: PlanBindings(minimums: [usdc: 9_000_001]), signed: signed)
            XCTFail("a lower minimum was signed")
        } catch let f as PlanRunner.Failure {
            XCTAssertEqual(f, .minimumNotConfirmed(step: "path payment ok"))
        }
        XCTAssertEqual(signed.value, 0)
    }

    func testAZeroOrMissingMinimumIsNeverSigned() async throws {
        // The server zeroes the minimum: refused whatever the user confirmed, even with no minimum given.
        let (v, zero) = try pathPayment(receive: "0")
        let usdc = try XCTUnwrap(zero.receive?.keys.first)
        for bindings in [PlanBindings(minimums: [usdc: 9_000_000]), PlanBindings.none] {
            let signed = SignCount()
            do {
                try await run(v, inspector: NoLaunchTokens(), intent: zero, bindings: bindings, signed: signed)
                XCTFail("a zero minimum was signed")
            } catch let f as PlanRunner.Failure {
                XCTAssertEqual(f, .minimumNotConfirmed(step: "path payment ok"))
            }
            XCTAssertEqual(signed.value, 0)
        }
        // The server drops the minimum from the intent: never signed (the verifier may refuse it first, as one that needs
        // the intent's minimum does; the run refuses it in any case).
        let (_, missing) = try pathPayment(receive: nil)
        let dropped = Intent(kind: missing.kind, summary: missing.summary, spend: missing.spend, calls: missing.calls, ops: missing.ops, to: missing.to)
        let signed = SignCount()
        do {
            try await run(v, inspector: NoLaunchTokens(), intent: dropped, bindings: PlanBindings(minimums: [usdc: 9_000_000]), signed: signed)
            XCTFail("a step without its minimum was signed")
        } catch let f as PlanRunner.Failure {
            switch f {
            case .minimumNotConfirmed, .refused: break
            default: XCTFail("\(f)")
            }
        }
        XCTAssertEqual(signed.value, 0)
        // Without the verifier's rule, the run's own check: a spending step that names no minimum.
        var check = PlanBindings.Check(PlanBindings(minimums: [usdc: 9_000_000]), user: v.user)
        XCTAssertThrowsError(try check.step(dropped, spends: true, last: true)) {
            XCTAssertEqual($0 as? PlanBindings.Refusal, .minimum(reason: "the transaction names no minimum"))
        }
    }

    func testASendToAnotherAddressThanTheTypedOneIsNeverSigned() async throws {
        let other = try StellarSigner(seed: [UInt8](repeating: 4, count: 32)).address
        let five = send(50_000_000, fee: 100)
        let plan = TestPlan.view([TestPlan.step("s1", "Send", xdr: five.xdr, intent: five.intent)])
        let cases: [PlanBindings] = [
            .none, // nothing typed: only the user's own account
            PlanBindings(destination: .confirmed(to: other, memo: nil)), // typed another address
            PlanBindings(destination: .confirmed(to: friend, memo: .init(type: "text", value: "123"))), // a memo the step doesn't carry
        ]
        for bindings in cases {
            let backend = FakePlanBackend(plan: plan)
            let signed = SignCount()
            do {
                try await runner(backend).run(plan, limits: [xlm: 50_000_000], bindings: bindings.everyClass(), fees: try PlanFees(plan: plan, pinned: pinned), signer: signer(signed))
                XCTFail("a send the user didn't confirm was signed")
            } catch let f as PlanRunner.Failure {
                XCTAssertEqual(f, .destinationNotConfirmed(step: "Send"))
            }
            XCTAssertEqual(signed.value, 0)
            let submitted = await backend.submitted
            XCTAssertEqual(submitted, [])
        }
    }

    func testTheBindingsChecksStepByStep() throws {
        let me = user.address
        let token = "CARCEIRCEIRCEIRCEIRCEIRCEIRCEIRCEIRCEIRCEIRCEIRCEIRCEVQO"
        func intent(receive: [String: String]? = nil, to: String? = nil, memo: Intent.Memo? = nil) -> Intent {
            Intent(kind: "k", summary: "", spend: [:], receive: receive, to: to, memo: memo)
        }
        // A trust step before the trade spends nothing and names nothing: it passes; the trade must name the minimum.
        var check = PlanBindings.Check(PlanBindings(minimums: [token: 100]), user: me)
        XCTAssertNoThrow(try check.step(intent(), spends: false, last: false))
        XCTAssertThrowsError(try check.step(intent(), spends: true, last: true)) { XCTAssertEqual($0 as? PlanBindings.Refusal, .minimum(reason: "the transaction names no minimum")) }
        check = PlanBindings.Check(PlanBindings(minimums: [token: 100]), user: me)
        XCTAssertNoThrow(try check.step(intent(receive: [token: "100"]), spends: true, last: true))
        XCTAssertTrue(check.outstanding.isEmpty)
        // A swap that receives another asset than the one the user chose, whatever its amount: refused.
        let usdc = "CBIELTK6YBZJU5UP2WWQEUCYKLPU6AUNZ2BQ4WWFEIE3USCIHMXQDAMA"
        check = PlanBindings.Check(PlanBindings(minimums: [token: 100]), user: me)
        XCTAssertThrowsError(try check.step(intent(receive: [usdc: "1000"]), spends: true, last: true)) {
            XCTAssertEqual($0 as? PlanBindings.Refusal, .minimum(reason: "the transaction receives another asset than the one you chose"))
        }
        check = PlanBindings.Check(PlanBindings(minimums: [token: 100]), user: me)
        XCTAssertThrowsError(try check.step(intent(receive: [token: "100", usdc: "1"]), spends: true, last: true))
        // A last step that spends nothing (an Earn withdrawal) must still name it.
        check = PlanBindings.Check(PlanBindings(minimums: [token: 100]), user: me)
        XCTAssertThrowsError(try check.step(intent(), spends: false, last: true))
        // A new coin's first buy: any asset, at the minimum.
        check = PlanBindings.Check(PlanBindings(minimums: [PlanBindings.anyAsset: 4000]), user: me)
        XCTAssertThrowsError(try check.step(intent(receive: [token: "3999"]), spends: true, last: true))
        check = PlanBindings.Check(PlanBindings(minimums: [PlanBindings.anyAsset: 4000]), user: me)
        XCTAssertNoThrow(try check.step(intent(receive: [token: "4000"]), spends: true, last: true))
        // Destinations: the user's own by default; the typed one exactly, in the letters' case too.
        var own = PlanBindings.Check(.none, user: me)
        XCTAssertNoThrow(try own.step(intent(to: me), spends: true, last: true))
        XCTAssertThrowsError(try own.step(intent(to: friend), spends: true, last: true))
        XCTAssertThrowsError(try own.step(intent(memo: .init(type: "id", value: "1")), spends: true, last: true))
        let typed = PlanBindings(destination: .confirmed(to: friend, memo: .init(type: "id", value: "42")))
        var send = PlanBindings.Check(typed, user: me)
        XCTAssertNoThrow(try send.step(intent(), spends: false, last: false), "a trust step before the send")
        XCTAssertNoThrow(try send.step(intent(to: friend, memo: .init(type: "id", value: "42")), spends: true, last: true))
        send = PlanBindings.Check(typed, user: me)
        XCTAssertThrowsError(try send.step(intent(to: friend, memo: .init(type: "text", value: "42")), spends: true, last: true), "memo type included")
        send = PlanBindings.Check(typed, user: me)
        XCTAssertThrowsError(try send.step(intent(), spends: true, last: true), "the last step names no destination")
        send = PlanBindings.Check(typed, user: me)
        XCTAssertThrowsError(try send.step(intent(to: friend.lowercased(), memo: .init(type: "id", value: "42")), spends: true, last: true), "another case")
        var hex = PlanBindings.Check(PlanBindings(destination: .confirmed(to: "0xAbCd000000000000000000000000000000001234", memo: nil)), user: me)
        XCTAssertThrowsError(try hex.step(intent(to: "0xabcd000000000000000000000000000000001234"), spends: true, last: true),
                             "no address is compared in another case, hex included")
        var unchecked = PlanBindings.Check(PlanBindings(destination: .unchecked), user: me)
        XCTAssertNoThrow(try unchecked.step(intent(to: friend), spends: false, last: true))
        // Settings: by kind or by the function called; a field written as a number or as its digits; missing = refused.
        let shown: [String: StellarJSON] = ["creatorFeeBps": .string("100"), "snipeStepSecs": .number(5)]
        let settings = PlanBindings(shown: ["launch_create": shown, "launch": shown])
        let launchpadV2 = StrKey.contractID([UInt8](repeating: 0x42, count: 32))
        let pins = PinnedContracts(network: .testnet, sponsor: me, launchTokenWasmHash: "", roles: ["launchpadV2": [launchpadV2]], setupAsset: "", feePolicy: .standard)
        func step(kind: String, fn: String? = nil, display: [String: StellarJSON], contract: String? = nil) -> Intent {
            Intent(kind: kind, summary: "", spend: [:], calls: fn.map { [Intent.Call(contract: contract ?? launchpadV2, fn: $0)] }, display: display)
        }
        var held = PlanBindings.Check(settings, user: me, pinned: pins)
        XCTAssertNoThrow(try held.step(step(kind: "trust", display: [:]), spends: false, last: false), "a step before it")
        XCTAssertNoThrow(try held.step(step(kind: "launch_create", fn: "launch", display: ["creatorFeeBps": .number(100), "snipeStepSecs": .string("5")]),
                                       spends: false, last: true))
        for display: [String: StellarJSON] in [["creatorFeeBps": .string("1"), "snipeStepSecs": .number(5)], ["snipeStepSecs": .number(5)]] {
            XCTAssertThrowsError(try held.step(step(kind: "launch_create", fn: "launch", display: display), spends: false, last: true)) {
                XCTAssertEqual($0 as? PlanBindings.Refusal, .settings(reason: "the settings are not the ones you chose"))
            }
            XCTAssertThrowsError(try held.step(step(kind: "anything", fn: "launch", display: display), spends: false, last: true), "by its function")
        }
        XCTAssertThrowsError(try held.step(step(kind: "trust", display: [:]), spends: false, last: true)) {
            XCTAssertEqual($0 as? PlanBindings.Refusal, .settings(reason: "the transaction isn't the action you reviewed"))
        }
        // A launch showing the form's values but calling another contract (v1's launchpad, say), or naming no call, or
        // checked without the pins that name launchpad-v2, is refused: the settings it shows are bound only on
        // launchpad-v2.
        let right: [String: StellarJSON] = ["creatorFeeBps": .string("100"), "snipeStepSecs": .number(5)]
        for intent in [step(kind: "launch_create", fn: "launch", display: right, contract: token),
                       step(kind: "launch_claim", fn: "launch", display: right, contract: token),
                       step(kind: "launch_create", display: right)] {
            XCTAssertThrowsError(try held.step(intent, spends: false, last: true)) {
                XCTAssertEqual($0 as? PlanBindings.Refusal, .settings(reason: "the transaction calls another contract than the one you reviewed"))
            }
        }
        var unpinned = PlanBindings.Check(settings, user: me)
        XCTAssertThrowsError(try unpinned.step(step(kind: "launch_create", fn: "launch", display: right), spends: false, last: true))
        XCTAssertNoThrow(try unpinned.step(step(kind: "trust", display: [:]), spends: false, last: false), "a step that matches nothing needs no pins")
    }

    func testTheCompatibilityRunPricesUnbuiltStepsAtTheirCeiling() async throws {
        // No server ceiling: the pinned cap is the ceiling, and a step built within it goes out.
        let built = send(10_000_000, fee: 30_000)
        let plan = TestPlan.view([TestPlan.step("s1", "Send", stepKind: "payment")])
        let backend = FakePlanBackend(plan: plan, builds: ["s1": TestPlan.step("s1", "Send", xdr: built.xdr, intent: built.intent)])
        let results = try await runner(backend).run(plan, limits: [xlm: 10_000_000], bindings: toFriend, signer: signer(SignCount()))
        XCTAssertEqual(results.count, 1)
        let builds = await backend.builds
        XCTAssertEqual(builds, ["s1"])
    }
}

// ------------------------------------------------------------------------------------------------------ fakes

extension PlanBindings {
    /// What a user who typed a shared vector's destination confirmed: its `to` and memo when it pays someone else; every
    /// step class, as the vectors are about the verifiers, not about which steps an action may have.
    static func typed(_ intent: Intent, user: String) -> PlanBindings {
        // What the vector quotes is what the user confirmed: an action that receives nothing signs no step that does.
        let minimums = (intent.receive ?? [:]).compactMapValues(TxVerifier.units)
        guard let to = intent.to, to != user else { return PlanBindings(minimums: minimums).everyClass() }
        return PlanBindings(minimums: minimums, destination: .confirmed(to: to, memo: intent.memo)).everyClass()
    }

    /// No minimums, nothing paid to anyone else, and every step class and classic operation: for a test that isn't
    /// about which steps an action may have.
    static let everyStep = PlanBindings(classes: Set(FeeClass.allCases), ops: Set(Op.allCases))

    /// These bindings with every step class and classic operation allowed.
    func everyClass() -> PlanBindings {
        var bindings = self
        bindings.classes = Set(FeeClass.allCases)
        bindings.ops = Set(Op.allCases)
        return bindings
    }
}

/// Counts the signer's calls (a signature is one call).
final class SignCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func add() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

/// No contract is a launch token.
struct NoLaunchTokens: LaunchTokenInspecting {
    func launchTokens(among contracts: [String], pinned: PinnedContracts) async throws -> Set<String> { [] }
}

/// Launch tokens as a fake RPC knows them. Each contract outside the pins it's asked about is one RPC lookup, kept in
/// `lookedUp`; with the RPC down, any lookup fails.
actor FakeInspector: LaunchTokenInspecting {
    private let tokens: Set<String>
    private let down: Bool
    private(set) var lookedUp: Set<String> = []

    init(launchTokens: Set<String> = [], down: Bool = false) {
        tokens = launchTokens
        self.down = down
    }

    func launchTokens(among contracts: [String], pinned: PinnedContracts) async throws -> Set<String> {
        let lookups = Set(contracts).subtracting(pinned.allContracts)
        lookedUp.formUnion(lookups)
        if down, !lookups.isEmpty { throw URLError(.notConnectedToInternet) }
        return lookups.intersection(tokens)
    }
}

/// The Lite API's plan routes: builds a step by swapping in the step given for it (and any other steps `rewrites` gives
/// for that build, as a server that changes what the user reviewed would), and settles every submission.
actor FakePlanBackend: PlanBackend {
    private var plan: PlanView
    private let replacements: [String: PlanStep]
    private let rewrites: [String: [PlanStep]]
    private(set) var builds: [String] = []
    private(set) var submitted: [String] = []
    /// The signed envelope submitted for each step.
    private(set) var signed: [String: String] = [:]

    /// Steps whose submission answers with an error, as when the server put the transaction on the network and then
    /// failed before answering (or the connection dropped).
    private let lostAnswers: Set<String>

    init(plan: PlanView, builds: [String: PlanStep] = [:], rewrites: [String: [PlanStep]] = [:], lostAnswers: Set<String> = []) {
        self.plan = plan
        replacements = builds
        self.rewrites = rewrites
        self.lostAnswers = lostAnswers
    }

    struct LostAnswer: Error {}

    func buildStep(planId: String, stepId: String) async throws -> PlanView {
        builds.append(stepId)
        let swapped = (replacements[stepId].map { [$0] } ?? []) + (rewrites[stepId] ?? [])
        let steps = plan.steps.map { step in swapped.first { $0.id == step.id } ?? step }
        plan = PlanView(planId: plan.planId, kind: plan.kind, expiresAt: plan.expiresAt, steps: steps, fees: plan.fees)
        return plan
    }

    func submit(planId: String, stepId: String, signedXdr: String) async throws -> TxStatus {
        submitted.append(stepId)
        signed[stepId] = signedXdr
        if lostAnswers.contains(stepId) { throw LostAnswer() }
        return TestPlan.status("hash-\(stepId)", "pending")
    }

    func txStatus(_ hash: String) async throws -> TxStatus { TestPlan.status(hash, "success") }
}

enum TestPlan {
    static func step(
        _ id: String,
        _ label: String,
        xdr: String? = nil,
        intent: Intent? = nil,
        stepKind: String? = nil,
        maxFee: String? = nil,
        feePayer: String? = nil,
        sponsorReason: String? = nil,
        reserveDelta: Int? = nil
    ) -> PlanStep {
        PlanStep(id: id, label: label, status: xdr == nil ? "pending" : "built", intent: intent, xdr: xdr, hash: nil, txHash: nil, error: nil,
                 stepKind: stepKind, maxFee: maxFee, feePayer: feePayer, sponsorReason: sponsorReason, reserveDelta: reserveDelta)
    }

    static func view(_ steps: [PlanStep]) -> PlanView {
        PlanView(planId: "plan-1", kind: "test", expiresAt: "2026-10-14T10:00:00.000Z", steps: steps, fees: nil)
    }

    static func status(_ hash: String, _ status: String) -> TxStatus {
        TxStatus(hash: hash, status: status, ledger: nil, error: nil, returnValue: nil, feeCharged: nil, feePayer: nil, result: nil)
    }
}

/// Classic transactions written as XDR in the tests, with whatever fee a fake server wants to hand the runner.
enum TestTransaction {
    enum Op {
        case payment(to: String, stroops: Int64)
        case createAccount(to: String, stroops: Int64, source: String? = nil)
        case beginSponsoring(sponsored: String, source: String)
        case changeTrust(code: String, issuer: String)
        case endSponsoring(source: String)
    }

    /// A v1 envelope from `source`, sequence 41, expiring `expiresIn` seconds from now, without signatures.
    static func envelope(source: String, fee: UInt32, ops: [Op], expiresIn: TimeInterval = 300) -> String {
        var w = XDRWriter()
        w.uint32(2) // ENVELOPE_TYPE_TX
        account(&w, source)
        w.uint32(fee)
        w.int64(41)
        w.uint32(1) // PRECOND_TIME
        w.uint64(0)
        w.uint64(UInt64(Date().timeIntervalSince1970 + expiresIn))
        w.uint32(0) // MEMO_NONE
        w.uint32(UInt32(ops.count))
        for op in ops {
            switch op {
            case let .payment(to, stroops):
                w.uint32(0)
                w.uint32(1) // PAYMENT
                account(&w, to)
                w.uint32(0) // native
                w.int64(stroops)
            case let .createAccount(to, stroops, source):
                opSource(&w, source)
                w.uint32(0) // CREATE_ACCOUNT
                account(&w, to)
                w.int64(stroops)
            case let .beginSponsoring(sponsored, source):
                opSource(&w, source)
                w.uint32(16) // BEGIN_SPONSORING_FUTURE_RESERVES
                account(&w, sponsored)
            case let .changeTrust(code, issuer):
                w.uint32(0)
                w.uint32(6) // CHANGE_TRUST
                w.uint32(1) // ASSET_TYPE_CREDIT_ALPHANUM4
                w.raw(Array(code.utf8) + [UInt8](repeating: 0, count: 4 - code.utf8.count))
                account(&w, issuer)
                w.int64(.max)
            case let .endSponsoring(source):
                opSource(&w, source)
                w.uint32(17) // END_SPONSORING_FUTURE_RESERVES
            }
        }
        w.uint32(0) // ext
        w.uint32(0) // signatures
        return Data(w.bytes).base64EncodedString()
    }

    private static func account(_ w: inout XDRWriter, _ address: String) {
        w.uint32(0) // KEY_TYPE_ED25519 (a MuxedAccount's and a PublicKey's first arm alike)
        w.raw(try! StrKey.decode(.accountID, address))
    }

    private static func opSource(_ w: inout XDRWriter, _ source: String?) {
        guard let source else { return w.uint32(0) }
        w.uint32(1)
        account(&w, source)
    }
}

/// The shared verifier vectors (Tests/StellarCoreTests/Vectors, from backend/tests/vectors/gen-vectors.ts), read from the
/// source tree like the API fixtures: transactions stellar-sdk built, to run and price as plan steps.
enum SharedVectors {
    struct Vector: Decodable {
        struct Expect: Decodable { let ok: Bool; let reason: String? }
        struct Fees: Decodable {
            struct Cap: Decodable { let maxFee: String; let maxResourceFee: String }
            let maxFee: String
            let maxInclusionPerOp: String
            let activationMaxFee: String?
            let userCaps: [String: Cap]?
            let userCeilings: Bool?
        }
        let name: String
        let envelope: String
        let intent: Intent
        let user: String
        let sponsor: String
        let allowed: [String]
        /// The pinned contracts by role, which decide a transaction's fee class.
        let roles: [String: [String]]
        let launchTokens: [String]
        let launchTokenWasmHash: String
        let feePolicy: Fees
        /// The pinned Disperse contract; nil where the vector has none.
        let disperse: String?
        let now: Double
        let expect: Expect

        var pinned: PinnedContracts {
            var caps: [FeeClass: FeeCap] = [:]
            for (name, cap) in feePolicy.userCaps ?? [:] {
                if let feeClass = FeeClass(rawValue: name), let maxFee = Int64(cap.maxFee), let maxResourceFee = Int64(cap.maxResourceFee) {
                    caps[feeClass] = FeeCap(maxFee: maxFee, maxResourceFee: maxResourceFee)
                }
            }
            let fees = FeePolicy(maxFee: Int64(feePolicy.maxFee)!, maxInclusionFeePerOp: Int64(feePolicy.maxInclusionPerOp)!, caps: caps,
                                 activationMaxFee: feePolicy.activationMaxFee.flatMap { Int64($0) }, userCeilings: feePolicy.userCeilings ?? true)
            // The roles name each pinned contract's fee class; the contracts pinned are the vector's own.
            let pinnedHere = Set(allowed)
            var roles = self.roles.mapValues { $0.filter(pinnedHere.contains) }
            roles["disperse"] = nil
            roles["all"] = allowed
            if let disperse { roles["disperse"] = [disperse] }
            return PinnedContracts(network: .testnet, sponsor: sponsor, launchTokenWasmHash: launchTokenWasmHash, roles: roles, setupAsset: "", feePolicy: fees)
        }
    }

    private struct Keys: Decodable {
        struct Sep5: Decodable { let secret: String }
        let sep5: [Sep5]
    }

    static let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("StellarCoreTests/Vectors")

    static func all() throws -> [Vector] {
        try JSONDecoder().decode([Vector].self, from: Data(contentsOf: directory.appendingPathComponent("verifier.json")))
    }

    static func named(_ name: String) throws -> Vector {
        try XCTUnwrap(all().first(where: { $0.name == name }), name)
    }

    /// The key of the vectors' user: SEP-5's published test account (keys.json).
    static func user() throws -> StellarSigner {
        let keys = try JSONDecoder().decode(Keys.self, from: Data(contentsOf: directory.appendingPathComponent("keys.json")))
        return try StellarSigner(secret: try XCTUnwrap(keys.sep5.first).secret)
    }

    /// The TS verifier's reason as the Swift verifier words it: a capital letter and a full stop.
    static func swiftReason(_ reason: String) -> String {
        reason.prefix(1).uppercased() + reason.dropFirst() + "."
    }
}

extension PlanStep {
    /// The same step under another id.
    func renamed(_ id: String) -> PlanStep {
        TestPlan.step(id, label, xdr: xdr, intent: intent, feePayer: feePayer ?? "user", sponsorReason: sponsorReason)
    }
}
