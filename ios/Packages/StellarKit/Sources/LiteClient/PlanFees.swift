import Foundation
import StellarCore

/// A plan's network fees as the phone works them out (docs/DESIGN-stellar-parity.md §4.4; docs/DESIGN-stellar-native.md
/// §2.4): from each built step's own transaction, and for a step the server hasn't built yet, from its ceiling. This is
/// what the review shows and what the user confirms: `PlanRunner` refuses any step whose fee comes out above its figure
/// here. The user pays every step's fee, at the network's going rate and never above the pinned caps, except an
/// account's setup and a mainnet starter swap, which DyorHQ pays. The phone reads that from the transaction, never from
/// the server's word: a built step is DyorHQ's when it is the pinned sponsor's setup, or a setup trustline or a starter
/// swap whose own fee is 0. A step the server hasn't built yet and says DyorHQ's fee-bump will pay is confirmed at a fee
/// of 0, so the runner signs it only if it is built with none.
public struct PlanFees: Equatable, Sendable {
    public struct Step: Equatable, Sendable {
        public let id: String
        /// What the step does, as fees are estimated ("swap_soroswap", "trust", …); nil from older servers.
        public let stepKind: String?
        /// The most the step may charge, in stroops: a built step's `tx.fee`, an unbuilt step's ceiling. 0 for a step
        /// DyorHQ's fee-bump pays (a setup trustline, a starter swap).
        public let maxFee: Int64
        /// Whether `maxFee` is the transaction's own fee (else the server's ceiling, or the pinned cap without one).
        public let built: Bool
        /// Who pays: a built step's payer as its transaction shows it; an unbuilt step's as the server says, DyorHQ only
        /// at a ceiling of 0, which the runner holds the built transaction to.
        public let payer: StellarFeePayer
        /// New base reserves the step holds back on the user's own balance: the server's figure (a trustline's 1; 0 for
        /// a setup trustline, whose reserve DyorHQ sponsors).
        public let reserveDelta: Int
    }

    public let steps: [Step]

    /// The most the user's own steps may charge together, in stroops.
    public var userMax: Int64 {
        steps.filter { $0.payer == .user }.reduce(0) { $0 + $1.maxFee }
    }

    /// The base reserves the plan adds.
    public var newReserves: Int {
        steps.reduce(0) { $0 + $1.reserveDelta }
    }

    /// Whether DyorHQ pays a step, checked on the phone: the review says "Paid by DyorHQ" only then.
    public var sponsorVerified: Bool {
        steps.contains { $0.payer != .user }
    }

    /// Whether nothing of the plan is the user's to pay: every step is DyorHQ's, as its transaction shows or, for one
    /// not built yet, as the fee of 0 it is confirmed at will hold it to.
    public var paidByDyorHQ: Bool {
        !steps.isEmpty && steps.allSatisfy { $0.payer != .user }
    }

    /// The user's steps the server hasn't built yet: the review says "+ n more steps" for them.
    public var unbuiltUserSteps: Int {
        steps.filter { !$0.built && $0.payer == .user }.count
    }

    public func step(_ id: String) -> Step? { steps.first { $0.id == id } }

    /// The fee the user confirmed for a step, in stroops.
    public func maxFee(_ stepId: String) -> Int64? { step(stepId)?.maxFee }

    public init(steps: [Step]) {
        self.steps = steps
    }

    /// Works out every step of `plan`. Throws `PlanRunner.Failure.refused` for a step the runner would refuse anyway: a
    /// built step outside the verifier's fee checks (`TxVerifier.checkFees`), a step marked as sponsored that declares a
    /// fee of its own, and, with user fee ceilings (mainnet), an unbuilt user step's ceiling above its class's ceiling or
    /// a plan whose user-paid steps together may declare more than the pinned plan total (one approval signs them all).
    /// Without user fee ceilings (testnet), a user step's figure is shown and counted, and the step is checked for what
    /// it calls, never refused for its fee.
    /// `estimates` prices an unbuilt step the server sent no ceiling for and doesn't say it pays; without either, its
    /// ceiling is the pinned cap.
    public init(plan: PlanView, pinned: PinnedContracts, estimates: StellarFees? = nil) throws {
        // A step is found by its id: a plan that names one twice would be priced by one and run by another.
        guard !PlanBindings.repeatsAStep(plan) else { throw PlanRunner.Failure.refused(step: plan.kind, reason: PlanBindings.repeatedStep) }
        steps = try plan.steps.map { step in
            if step.xdr != nil { return try Self.step(step, pinned: pinned) }
            let sponsored = step.feePayer == "sponsor"
            if sponsored, step.stepKind != "activate" {
                // DyorHQ's word for a step of the user's it hasn't built (a setup trustline, a starter swap), taken at a
                // ceiling of 0: built as the user's own, with a fee, the runner refuses it on every network
                // (`PlanRunner.Failure.payerNotConfirmed`), so the promise is free to believe.
                let reason: StellarSponsorReason = step.sponsorReason == StellarSponsorReason.starterSwap.rawValue ? .starterSwap : .setup
                return Step(id: step.id, stepKind: step.stepKind, maxFee: 0, built: false, payer: .dyorHQ(reason), reserveDelta: max(0, step.reserveDelta ?? 0))
            }
            // An unbuilt user step is bounded by its kind's class ceiling (FeeClass.of(stepKind:)). One with no kind, or
            // a kind the phone doesn't know, is refused: nothing would hold its transaction to what the review shows. The
            // run holds the built transaction to its own class.
            guard let feeClass = step.stepKind.flatMap(FeeClass.of(stepKind:)) else {
                throw PlanRunner.Failure.refused(step: step.label, reason: PlanBindings.unknownKind)
            }
            // Without user fee ceilings (testnet) a user step is bounded by nothing but what it calls: its figure here is
            // the server's (or the estimate), shown and counted, never a refusal.
            let bounded = sponsored || pinned.feePolicy.userCeilings
            let bound = sponsored ? pinned.feePolicy.maxFee : pinned.feePolicy.cap(feeClass).maxFee
            let ceiling: Int64 = step.maxFee.flatMap(TxVerifier.units)
                ?? step.stepKind.flatMap { estimates?.estimate($0) }.flatMap { $0 >= 0 ? $0 : nil }
                ?? bound
            guard !bounded || ceiling <= bound else {
                throw PlanRunner.Failure.refused(step: step.label, reason: Self.aboveCap)
            }
            // An account's setup is the sponsor's own transaction: its ceiling is the sponsor's fee, and the runner signs
            // it only if, once built, it is still the pinned sponsor's (the same payer as confirmed).
            return Step(id: step.id, stepKind: step.stepKind, maxFee: ceiling, built: false, payer: sponsored ? .dyorHQ(.setup) : .user,
                        reserveDelta: max(0, step.reserveDelta ?? 0))
        }
        guard !pinned.feePolicy.userCeilings || userMax <= pinned.feePolicy.planMaxFee else {
            throw PlanRunner.Failure.refused(step: plan.steps.first?.label ?? plan.kind, reason: Self.planAboveCap)
        }
    }

    /// A built step, from its own transaction: its declared fee, and who pays it.
    public static func step(_ step: PlanStep, pinned: PinnedContracts) throws -> Step {
        guard let xdr = step.xdr else { throw PlanRunner.Failure.refused(step: step.label, reason: "missing transaction") }
        let envelope: TransactionEnvelope
        do {
            envelope = try TransactionEnvelope(base64: xdr)
        } catch {
            throw PlanRunner.Failure.refused(step: step.label, reason: "\(error)")
        }
        return try Self.step(step, envelope: envelope, pinned: pinned)
    }

    static func step(_ step: PlanStep, envelope: TransactionEnvelope, pinned: PinnedContracts) throws -> Step {
        let verifier = TxVerifier(user: "", pinned: pinned)
        let payer: StellarFeePayer
        do {
            // The verifier's own fee caps (the whole fee, the resource fee's range, the inclusion bid), then who pays.
            try verifier.checkFees(envelope.transaction, intent: step.intent)
            payer = try verifier.feePayer(envelope, intent: step.intent, flaggedPayer: step.feePayer)
        } catch let f as VerificationFailure {
            throw PlanRunner.Failure.refused(step: step.label, reason: f.reason)
        }
        return Step(id: step.id, stepKind: step.stepKind, maxFee: Int64(envelope.transaction.fee), built: true, payer: payer, reserveDelta: max(0, step.reserveDelta ?? 0))
    }

    /// The verifier's reason for a fee above the cap, so an unbuilt step's ceiling reads the same.
    static let aboveCap = "The network fee is above the limit."
    /// A plan whose user-paid steps may declare more than the pinned plan total together.
    public static let planAboveCap = "The network fees of this action together are above the limit."
}

public extension XLMReserve {
    /// The account's XLM position as the API sends it (`AccountView.xlm`), recomputed from its parts; nil when a part
    /// isn't a whole number of stroops.
    init?(_ position: StellarXLMPosition) {
        guard let balance = TxVerifier.units(position.balance),
              let baseReserve = TxVerifier.units(position.baseReserve),
              let liabilities = TxVerifier.units(position.sellingLiabilities) else { return nil }
        self.init(
            balance: balance,
            baseReserve: baseReserve,
            subentries: position.reserves.subentries,
            sponsoring: position.reserves.sponsoring,
            sponsored: position.reserves.sponsored,
            sellingLiabilities: liabilities
        )
    }
}
