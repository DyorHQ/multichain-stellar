import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import StellarCore

/// What the plan runner needs from the Lite API: build a step, submit it, follow it. `LiteAPI` is one; tests pass fakes.
public protocol PlanBackend: Sendable {
    func buildStep(planId: String, stepId: String) async throws -> PlanView
    func submit(planId: String, stepId: String, signedXdr: String) async throws -> TxStatus
    func txStatus(_ hash: String) async throws -> TxStatus
}

extension LiteAPI: PlanBackend {}

/// Recognises the contracts created at runtime on chain by the WASM they run: v1's launch tokens and v2's
/// (DESIGN-stellar-contracts-v2 §20.1). `ContractInspector` is one; tests pass fakes.
public protocol LaunchTokenInspecting: Sendable {
    /// The contracts among `contracts` whose code is the pinned v1 launch-token WASM.
    func launchTokens(among contracts: [String], pinned: PinnedContracts) async throws -> Set<String>
    /// The WASM hash (hex) the chain says each contract among `contracts` outside the pins runs. A contract that runs
    /// none (a Stellar Asset Contract, a missing one) is left out.
    func wasmHashes(among contracts: [String], pinned: PinnedContracts) async throws -> [String: String]
}

extension LaunchTokenInspecting {
    /// An inspector that knows only v1's launch tokens answers each with the pinned launch-token hash.
    public func wasmHashes(among contracts: [String], pinned: PinnedContracts) async throws -> [String: String] {
        let tokens = try await launchTokens(among: contracts, pinned: pinned)
        return Dictionary(uniqueKeysWithValues: tokens.map { ($0, pinned.launchTokenWasmHash) })
    }
}

extension ContractInspector: LaunchTokenInspecting {}

/// What the user confirmed besides what a plan may spend (`limits`): the least a trade must bring back and where the plan
/// sends (docs/DESIGN-stellar-parity.md §5.2). Each step's intent says these too, but the intent is the server's: the
/// run holds every step to the figures and the address the user's own form had (`PlanRunner.run`).
public struct PlanBindings: Equatable, Sendable {
    /// Where a plan's value may go.
    public enum Destination: Equatable, Sendable {
        /// Nowhere but the user's own account: a step may name no destination (`intent.to`) but the user's address, and no
        /// memo. Every plan without a typed destination (swaps, trades, claims, a launch whose fees go to its creator).
        case own
        /// The address the user typed or confirmed (G… or C…) and its memo, exactly, in the letters' case too. The plan's
        /// last step must name both; any other step that names a destination or a memo must name these.
        case confirmed(to: String, memo: Intent.Memo?)
        /// A destination that is neither the user's choice nor part of the transaction: a pending fee recipient change
        /// applied by anyone, whose new recipient the contract already holds. A step may name any destination, no memo.
        case unchecked
        /// The recipients the user confirmed for a dispersal, in order, each with its amount in base units
        /// (docs/DESIGN-stellar-native.md §3.5). Every step calls the pinned Disperse contract and nothing else, and
        /// pays exactly the next of these (`intent.payouts`, which the verifier holds the transaction to); the plan's
        /// last step pays the last of them. A step that names a destination or a memo is refused. Only this
        /// destination lets a step carry payouts at all: under any other, a step that lists recipients is refused.
        case confirmedList([Intent.Payout])
    }

    /// A minimum for whatever the step receives, for an asset whose contract doesn't exist yet (a new coin's first buy).
    /// A minimum only: it lets a step enable nothing.
    public static let anyAsset = "*"

    /// The least the user accepts, per asset contract id (base units), or for `anyAsset`: what the screen showed (the
    /// quote less its slippage). The step that brings it must name it in `intent.receive`, at or above it, and no step
    /// that spends may leave one unnamed. With minimums per asset, a step may receive no other asset: the verifiers
    /// let a swap's bought token off the route allowlist because the intent names it, so it must be the one the user
    /// chose.
    public var minimums: [String: Int64]
    public var destination: Destination
    /// The settings the user chose that a step shows in its display and the verifiers bind to its call, by the step's
    /// intent kind or by the function it calls ("launch_create" and "launch"): display
    /// field → value. Every step that matches, built for the review or during the run, must show exactly these values,
    /// and one that doesn't state a field is refused; the plan's last step must match. Keyed by the function too, so a
    /// step can't escape them under another kind: the verifier holds every call a transaction makes to `intent.calls`.
    /// A step matching a launch's entry must also call only the pinned launchpad-v2 (`shownContracts`): another
    /// generation's launch binds none of these settings, so showing them would prove nothing.
    public var shown: [String: [String: StellarJSON]]

    /// What a step may enable besides what `minimums` names (a changeTrust holds the user's reserve and costs a fee): the
    /// asset contracts the action is about, such as the token the user chose to enable, or the account's setup's one
    /// asset as the build pins it (`PinnedContracts.setupAsset`).
    public var enabling: Set<String>

    /// The asset contracts a step may enable (`TxVerifier.enables`): what the user's form receives (`minimums`: a swap's
    /// bought token, an Earn withdrawal's asset) and `enabling`. Nothing else, so a send enables nothing and a swap only
    /// the token it buys. Every plan is bound.
    public var enables: Set<String> {
        Set(minimums.keys).union(enabling).subtracting([Self.anyAsset])
    }

    /// The fee classes the action's steps may be (`TxVerifier.feeClass`, read from each transaction), from the action
    /// itself: a send's payment or token transfer, a swap's trustline and its venue, Earn's trustline and Blend's deposit
    /// or withdrawal, a dispersal's batches, a launch's own call, and a restore wherever the action calls a contract. A
    /// step of any other class is refused before anything is signed (a graduation added to a swap, a launch call added to
    /// a send), however little it spends: built steps by `LiteStore.checkBuilt` before the review, steps built later by
    /// the run. Empty refuses every step.
    public var classes: Set<FeeClass>

    /// A classic operation a step may hold, by its type (`OperationBody.typeName`).
    public enum Op: String, CaseIterable, Hashable, Sendable {
        case payment, createAccount, pathPaymentStrictSend, changeTrust, beginSponsoringFutureReserves, endSponsoringFutureReserves
        /// A limit order's offer (native Stellar DEX): placed, changed or cancelled, only where `order` binds it.
        case manageSellOffer, manageBuyOffer
    }

    /// A limit order as the user's own form had it: the offer the plan's order step must place, change or cancel. The
    /// verifiers hold the transaction to its intent's `order`; this holds that `order` to the form, so the server can't
    /// swap the assets, the amount or the price behind the review. `price` is the decimal the user typed (for a sell, what
    /// one unit sold brings; for a buy, what one unit bought costs); the server stores it as an exact fraction of two
    /// int32s, so the step's fraction may differ from it by at most `priceTolerance` of it. A cancel binds no price: it
    /// takes down the offer as it stands.
    public struct OrderBinding: Equatable, Sendable {
        /// "manageSellOffer" or "manageBuyOffer".
        public let op: String
        /// CODE:ISSUER or "native".
        public let selling: String
        public let buying: String
        /// Base units: of `selling` for a sell offer, of `buying` for a buy offer; 0 cancels.
        public let amount: Int64
        public let price: Decimal?
        /// The open offer changed or cancelled; nil for a new order.
        public let offerId: String?

        public init(op: String, selling: String, buying: String, amount: Int64, price: Decimal?, offerId: String?) {
            self.op = op
            self.selling = selling
            self.buying = buying
            self.amount = amount
            self.price = price
            self.offerId = offerId
        }
    }

    /// How far an order's stored fraction may be from the decimal the user typed, relative to it.
    public static let priceTolerance = Decimal(string: "0.000001")!

    /// Why a plan is refused when its order isn't the one the user's form had.
    public static let orderNotConfirmed = "the order is not the one you confirmed"

    /// The limit order the plan places, changes or cancels (`OrderBinding`); nil for every other action, whose steps may
    /// then carry no order at all.
    public var order: OrderBinding?

    /// The classic operations the action's steps may hold, from the action itself: a classic send's payment (or a new
    /// account), a swap's trustline and, through the SDEX only, its path payment, an Enable's, a withdrawal's or a
    /// trade's trustline, the setup's sponsored activation and trustline; none for a deposit, a token send, a dispersal,
    /// a bridge or a launch's own calls. "classic" is one fee class for all of them, so a path payment to the user, which
    /// converts the user's own asset at whatever minimum its intent names, would pass as a send's or a deposit's classic
    /// step: a step that holds an operation not listed here is refused before anything is signed, whatever its class.
    /// A swap the user routed through Soroswap or Aquarius lists no path payment: only the starter's own step may take
    /// the quote's SDEX route (`starterMinimums`). Empty refuses every classic operation.
    public var ops: Set<Op>

    /// A contract call a step may make: the contract (by its pinned role, or exactly `contract` when set: a token the
    /// user chose, which may be a launch token no pin names), the function, the address each listed argument (by
    /// position) must be, and the amount each listed in `amounts` must be. A `required` call must be made in the plan,
    /// after every required call listed before it.
    public struct Call: Equatable, Hashable, Sendable {
        public let role: String
        public let fn: String
        public let args: [Int: String]
        public let amounts: [Int: Int64]
        public let contract: String?
        public let required: Bool

        public init(role: String, fn: String, args: [Int: String] = [:], amounts: [Int: Int64] = [:], contract: String? = nil, required: Bool = false) {
            self.role = role
            self.fn = fn
            self.args = args
            self.amounts = amounts
            self.contract = contract
            self.required = required
        }
    }

    /// The calls the action's steps may make, by function and arguments, each at most once in the plan; nil leaves the
    /// calls to `classes` and the call rules. A fee recipient change binds its own: the change of one launch, and at most
    /// one collection of that launch's pool fees, so a plan for one launch can't hand another's role away, or carry other
    /// claims or upkeep at their fees. A token send binds the token's own transfer, from the user to the address the user
    /// typed (never an approval, which pays nobody and leaves an allowance standing).
    public var calls: [Call]?

    /// Why a plan is refused at its end: a call the action must make (`Call.required`) wasn't made.
    public static let callMissing = "the plan doesn't make the call you confirmed"

    /// The minimums a starter swap DyorHQ pays (its transaction's fee 0: `StellarFeePayer.dyorHQ(.starterSwap)`) is held
    /// to instead of `minimums`, when the review held it built: the lesser of the picked route's and the quote's SDEX
    /// route's. The review shows that lesser figure for the asset (the least the phone enforces), never a step's own
    /// claim. A starter step the review held unbuilt is held to `minimums`, whatever it is built as; so is every other
    /// step, a starter rebuilt as the user's included. Set only when the swap is a starter by what the phone reads
    /// itself (`LiteStore.swapPlan`); nil for every other plan. In a plan where it is set, the starter's own step (and
    /// only it) may hold the SDEX route's path payment, however `ops` lists none.
    public var starterMinimums: [String: Int64]?

    /// The pinned contract (by role) a step matching a `shown` entry must call, by the entry's key.
    public static let shownContracts: [String: String] = [
        "launch_create": "launchpadV2", "launch": "launchpadV2",
    ]

    public init(minimums: [String: Int64] = [:], destination: Destination = .own, shown: [String: [String: StellarJSON]] = [:],
                enabling: Set<String> = [], classes: Set<FeeClass> = [], ops: Set<Op> = [], calls: [Call]? = nil,
                starterMinimums: [String: Int64]? = nil, order: OrderBinding? = nil) {
        self.minimums = minimums
        self.destination = destination
        self.shown = shown
        self.enabling = enabling
        self.classes = classes
        self.ops = ops
        self.calls = calls
        self.starterMinimums = starterMinimums
        self.order = order
    }

    /// Why a step isn't part of the action the user confirmed: its class isn't one of `classes`, it holds a classic
    /// operation `ops` doesn't list, or it makes a call `calls` doesn't (or makes one twice).
    public static let notThisAction = "the step isn't part of the action you confirmed"

    /// Why a step built during the run is refused: it calls another kind of thing than the step the user reviewed.
    public static let notTheReviewedStep = "the step isn't the kind you reviewed"

    /// Why a step not built yet is refused: the server names no kind for it, or one the phone doesn't know, so nothing
    /// would hold its transaction to what the review showed.
    public static let unknownKind = "the step's kind isn't one this app knows"

    /// Why a restore is refused: one not built for the review (the server builds a restore when it makes the plan), one
    /// that serves no step right after it, or one whose data the step after it doesn't use.
    public static let restoreServesNothing = "the restore doesn't serve the step after it"

    /// Why a step not built yet is refused when it carries an intent: what it will do is its transaction's, once built,
    /// and the honest server sends none before; an intent there would only be a figure the review could show and
    /// nothing hold the step to.
    public static let unbuiltIntent = "the step says what it does before it is built"

    /// Why a plan is refused when a second step names an asset to receive that an earlier one names: one minimum per
    /// asset, the one the review shows, so no step can stand behind another's figure.
    public static let receivedTwice = "two steps name the same asset to receive"

    /// Whether every classic operation of `tx` is one `ops` lists (a contract call, a restore and an extension are
    /// Soroban operations, which `classes` and `calls` judge). `starter`: whether `tx` is a starter swap DyorHQ pays
    /// (`StellarFeePayer.dyorHQ(.starterSwap)`), which may also hold the SDEX route's path payment in a plan bound as a
    /// starter (`starterMinimums`).
    public func allowsOps(of tx: Transaction, starter: Bool = false) -> Bool {
        let allowed = starter && starterMinimums != nil ? ops.union([.pathPaymentStrictSend]) : ops
        return tx.operations.allSatisfy { op in
            switch op.body {
            case .invokeHostFunction, .restoreFootprint, .extendFootprintTTL: return true
            default: return Op(rawValue: op.body.typeName).map(allowed.contains) ?? false
            }
        }
    }

    /// Whether an unbuilt step may stand in the plan, by its kind: one the phone knows (`FeeClass.stepKinds`), of a
    /// class the action has, and never a restore (the server builds a restore when it makes the plan, so one left
    /// unbuilt would be built during the run, where nothing ties it to the step it serves). An SDEX swap only where the
    /// user routed the swap through the SDEX (`ops` lists its path payment): never in a swap through Soroswap or
    /// Aquarius, whose starter keeps its own venue's kind. Throws the reason.
    public func checkUnbuilt(kind: String?) throws -> FeeClass {
        guard let kind, let feeClass = FeeClass.of(stepKind: kind) else { throw Refusal.step(reason: Self.unknownKind) }
        guard feeClass != .restore else { throw Refusal.step(reason: Self.restoreServesNothing) }
        guard classes.contains(feeClass) else { throw Refusal.step(reason: Self.notThisAction) }
        if kind == "swap_sdex", !ops.contains(.pathPaymentStrictSend) { throw Refusal.step(reason: Self.notThisAction) }
        return feeClass
    }

    /// The plan's shape before anything is checked step by step: a step at all, each named once, every unbuilt step of
    /// a kind the action may have (`checkUnbuilt`) and with no intent of its own, every restore built for the review and
    /// right before a step that isn't one, the step it serves (at most one restore per step, never last), and each asset
    /// to receive named by one step at most. `feeClass`: each built step's class, as
    /// its transaction calls (`TxVerifier.feeClass`); nil for a step not built. Throws `Refusal.step` with the step's
    /// index.
    public func checkPlan(_ plan: PlanView, feeClass: (PlanStep) -> FeeClass?) throws {
        let classes = try plan.steps.enumerated().map { index, step -> FeeClass in
            if step.xdr == nil, step.intent != nil { throw Refusal.planStep(index: index, reason: Self.unbuiltIntent) }
            if step.xdr == nil || step.intent == nil {
                do { return try checkUnbuilt(kind: step.stepKind) } catch let Refusal.step(reason) { throw Refusal.planStep(index: index, reason: reason) }
            }
            return feeClass(step) ?? .classic
        }
        for (index, feeClass) in classes.enumerated() where feeClass == .restore {
            guard index + 1 < classes.count, classes[index + 1] != .restore else {
                throw Refusal.planStep(index: index, reason: Self.restoreServesNothing)
            }
        }
        // Each asset received by one step at most, among the steps already built (the run checks the ones built later
        // the same way, `Check.step`): no step's figure stands in front of another's.
        var received: Set<String> = []
        for (index, step) in plan.steps.enumerated() {
            let named = Set((step.intent?.receive ?? [:]).keys)
            guard received.isDisjoint(with: named) else { throw Refusal.planStep(index: index, reason: Self.receivedTwice) }
            received.formUnion(named)
        }
    }

    /// Whether the plan names a step twice (a step is found by its id: the review would price one and the run sign
    /// another).
    public static func repeatsAStep(_ plan: PlanView) -> Bool {
        Set(plan.steps.map(\.id)).count != plan.steps.count
    }

    /// Why a plan that names a step twice is refused.
    public static let repeatedStep = "the plan names a step twice"

    /// No minimums, nothing sent anywhere but to the user.
    public static let none = PlanBindings()

    /// Why `bindings` refuse a step (`PlanRunner.Failure.minimumNotConfirmed`, `.destinationNotConfirmed`,
    /// `.settingsNotConfirmed`).
    public enum Refusal: Error, Equatable, Sendable {
        case minimum(reason: String)
        case destination(reason: String)
        case settings(reason: String)
        /// The step isn't one the action may have (`PlanRunner.Failure.refused`).
        case step(reason: String)
        /// The step at `index` of the plan isn't one the action may have (`checkPlan`).
        case planStep(index: Int, reason: String)
    }

    /// The checks, step by step in plan order: what a run (and the review, for the steps already built) holds each step to.
    public struct Check: Sendable {
        public let bindings: PlanBindings
        public let user: String
        /// The build's pins, which name the contracts a launch or a publish must call (`shownContracts`). Without them a
        /// step that matches such an entry is refused.
        public let pinned: PinnedContracts?
        /// Minimums no step has named yet.
        public private(set) var outstanding: Set<String>
        /// How many of a confirmed list's recipients (`Destination.confirmedList`) the steps so far pay.
        public private(set) var paid = 0
        /// The calls of `bindings.calls` the steps so far made (each at most once).
        private var called: Set<Call> = []
        /// The data the restore just before this step brings back: the step must use all of it.
        private var restored: [StellarLedgerKey]?
        /// The assets the steps so far name to receive: each at most once in the plan.
        private var received: Set<String> = []
        /// Whether a step so far carried the order: a plan places, changes or cancels it once, never twice.
        private var ordered = false

        public init(_ bindings: PlanBindings, user: String, pinned: PinnedContracts? = nil) {
            self.bindings = bindings
            self.user = user
            self.pinned = pinned
            outstanding = Set(bindings.minimums.keys)
        }

        /// Checks one step's intent. `spends`: whether the step moves any of the user's assets (its verified outflow, or for
        /// the review its intent's `spend`); `last`: whether it is the plan's last step; `starter`: whether its
        /// transaction is a starter swap DyorHQ pays (`StellarFeePayer.dyorHQ(.starterSwap)`) that the review held built,
        /// which `starterMinimums` hold instead of `minimums` where the action sets them (the review shows the lesser).
        public mutating func step(_ intent: Intent, spends: Bool, last: Bool, starter: Bool = false) throws {
            try receive(intent, spends: spends, last: last, starter: starter)
            try destination(intent, last: last)
            try settings(intent, last: last)
            try order(intent, last: last)
        }

        /// A step's order (`intent.order`) is the one the user's form had (`bindings.order`): the same operation, assets,
        /// amount and offer, and a price within `priceTolerance` of the one typed. Only an action that binds an order may
        /// carry one, only one step may carry it (two would place it twice and lock its amount twice), and that step must
        /// be the plan's last.
        private mutating func order(_ intent: Intent, last: Bool) throws {
            guard let order = intent.order else {
                if bindings.order != nil, last { throw Refusal.settings(reason: PlanBindings.orderNotConfirmed) }
                return
            }
            guard !ordered, last else { throw Refusal.settings(reason: PlanBindings.orderNotConfirmed) }
            ordered = true
            guard let want = bindings.order, intent.kind == "limit_order", order.op == want.op,
                  order.selling == want.selling, order.buying == want.buying,
                  TxVerifier.units(order.amount) == want.amount, order.offerId == (want.offerId ?? "0") else {
                throw Refusal.settings(reason: PlanBindings.orderNotConfirmed)
            }
            if let typed = want.price {
                guard typed > 0, order.price.n > 0, order.price.d > 0 else { throw Refusal.settings(reason: PlanBindings.orderNotConfirmed) }
                let stored = Decimal(order.price.n) / Decimal(order.price.d)
                let gap = stored > typed ? stored - typed : typed - stored
                guard gap <= typed * PlanBindings.priceTolerance else { throw Refusal.settings(reason: PlanBindings.orderNotConfirmed) }
            }
        }

        /// Checks one built step's transaction against the action, from what it holds, never from its intent: its class
        /// (`classes`, read from what it calls: `TxVerifier.feeClass`), its classic operations (`ops`), its calls
        /// (`calls`, each at most once in the plan), and, right after a restore, that it uses every entry the restore
        /// brought back (a restore serves only the step after it). `starter`: whether `tx` is a starter swap DyorHQ pays
        /// (`allowsOps`). Throws `Refusal.step`.
        public mutating func transaction(_ tx: Transaction, feeClass: FeeClass, starter: Bool = false) throws {
            guard bindings.classes.contains(feeClass), bindings.allowsOps(of: tx, starter: starter) else { throw Refusal.step(reason: PlanBindings.notThisAction) }
            if let allowed = bindings.calls {
                for op in tx.operations {
                    guard case let .invokeHostFunction(fn, _) = op.body else { continue }
                    guard case let .invokeContract(call) = fn, let contract = call.contract.string,
                          let index = allowed.firstIndex(where: { matches($0, contract: contract, call: call) }), !called.contains(allowed[index]) else {
                        throw Refusal.step(reason: PlanBindings.notThisAction)
                    }
                    // A required call only after the required ones listed before it.
                    let match = allowed[index]
                    if match.required, !allowed[..<index].filter(\.required).allSatisfy(called.contains) {
                        throw Refusal.step(reason: PlanBindings.notThisAction)
                    }
                    called.insert(match)
                }
            }
            if let restored {
                let used = (tx.footprint?.readOnly ?? []) + (tx.footprint?.readWrite ?? [])
                guard restored.allSatisfy(used.contains) else { throw Refusal.step(reason: PlanBindings.restoreServesNothing) }
            }
            // A restore brings back data, all of it written: one with none would serve nothing (every step uses all of
            // nothing), and data read only can't be restored.
            if feeClass == .restore {
                guard let footprint = tx.footprint, !footprint.readWrite.isEmpty, footprint.readOnly.isEmpty else {
                    throw Refusal.step(reason: PlanBindings.restoreServesNothing)
                }
            }
            restored = feeClass == .restore ? (tx.footprint?.readOnly ?? []) + (tx.footprint?.readWrite ?? []) : nil
        }

        /// A step the review holds unbuilt: the run checks its transaction once it is built (a restore before it
        /// included), so the next built step owes nothing to a restore before this one.
        public mutating func unbuilt() {
            restored = nil
        }

        /// Whether `call` to `contract` is `allowed`: the contract it names (else the pinned contract of its role), its
        /// function, each bound argument the address it names and each bound amount that amount.
        private func matches(_ allowed: Call, contract: String, call: InvokeContractArgs) -> Bool {
            if let exact = allowed.contract {
                guard contract.utf8.elementsEqual(exact.utf8) else { return false }
            } else {
                guard let pinned, pinned.contracts(allowed.role).contains(contract) else { return false }
            }
            guard call.function == allowed.fn else { return false }
            let addresses = allowed.args.allSatisfy { index, address in
                call.args.indices.contains(index) && call.args[index].addressString.map { $0.utf8.elementsEqual(address.utf8) } == true
            }
            let amounts = allowed.amounts.allSatisfy { index, amount in call.args.indices.contains(index) && call.args[index].amount == amount }
            return addresses && amounts
        }

        private func settings(_ intent: Intent, last: Bool) throws {
            guard !bindings.shown.isEmpty else { return }
            let keys = ([intent.kind] + (intent.calls ?? []).map(\.fn)).filter { bindings.shown[$0] != nil }
            guard !keys.isEmpty else {
                if last { throw Refusal.settings(reason: "the transaction isn't the action you reviewed") }
                return
            }
            let display = intent.display ?? [:]
            for name in keys {
                // A launch or a publish of the pinned v2 contract only: the one whose call the verifiers bind to these.
                if let role = PlanBindings.shownContracts[name] {
                    let calls = intent.calls ?? []
                    guard let contract = pinned?.contracts(role).first, !calls.isEmpty, calls.allSatisfy({ $0.contract == contract }) else {
                        throw Refusal.settings(reason: "the transaction calls another contract than the one you reviewed")
                    }
                }
                for (key, value) in bindings.shown[name] ?? [:] {
                    guard let actual = display[key], Self.same(actual, value) else {
                        throw Refusal.settings(reason: "the settings are not the ones you chose")
                    }
                }
            }
        }

        /// Two display values say the same: equal, or the same whole number written as a number and as its digits.
        static func same(_ a: StellarJSON, _ b: StellarJSON) -> Bool {
            if a == b { return true }
            switch (a, b) {
            case let (.string(text), .number(n)), let (.number(n), .string(text)):
                guard n == n.rounded(), abs(n) < 9e15, let whole = Int64(text) else { return false }
                return Int64(n) == whole
            default:
                return false
            }
        }

        private mutating func receive(_ intent: Intent, spends: Bool, last: Bool, starter: Bool) throws {
            let receive = intent.receive ?? [:]
            var named: [String: Int64] = [:]
            for (asset, text) in receive {
                // A minimum of nothing is no minimum: never signed, whatever the user confirmed.
                guard let units = Int64(text), units > 0 else { throw Refusal.minimum(reason: "the transaction accepts receiving nothing") }
                named[asset] = units
            }
            // One step per asset received: the minimum the review shows for it is that step's, never one a second
            // step's figure stands in front of.
            guard received.isDisjoint(with: named.keys) else { throw Refusal.minimum(reason: PlanBindings.receivedTwice) }
            received.formUnion(named.keys)
            // An action whose form receives nothing (a send, a deposit, a claim) signs no step that trades the user's
            // assets for something at a minimum only the server named.
            if bindings.minimums.isEmpty, !named.isEmpty { throw Refusal.minimum(reason: "the transaction receives something you didn't choose") }
            let chosen = Set(bindings.minimums.keys)
            if !chosen.isEmpty, !chosen.contains(PlanBindings.anyAsset), !Set(named.keys).isSubset(of: chosen) {
                throw Refusal.minimum(reason: "the transaction receives another asset than the one you chose")
            }
            let minimums = starter ? bindings.starterMinimums ?? bindings.minimums : bindings.minimums
            for (asset, least) in minimums {
                if asset == PlanBindings.anyAsset {
                    guard !named.isEmpty else { continue }
                    guard named.values.allSatisfy({ $0 >= least }) else { throw Refusal.minimum(reason: "the minimum is below the one you confirmed") }
                } else {
                    guard let units = named[asset] else { continue }
                    guard units >= least else { throw Refusal.minimum(reason: "the minimum is below the one you confirmed") }
                }
                outstanding.remove(asset)
            }
            if (spends || last) && !outstanding.isEmpty { throw Refusal.minimum(reason: "the transaction names no minimum") }
        }

        private mutating func destination(_ intent: Intent, last: Bool) throws {
            // A step that lists recipients is a dispersal: its transfers go wherever the list says, so it is signed
            // only for a list the user confirmed.
            if case .confirmedList = bindings.destination {} else if intent.payouts != nil {
                throw Refusal.destination(reason: "the transaction pays recipients you didn't confirm")
            }
            switch bindings.destination {
            case .own:
                if let to = intent.to, to != user { throw Refusal.destination(reason: "the transaction pays an address you didn't confirm") }
                if intent.memo != nil { throw Refusal.destination(reason: "the transaction carries a memo you didn't confirm") }
            case .unchecked:
                if intent.memo != nil { throw Refusal.destination(reason: "the transaction carries a memo you didn't confirm") }
            case let .confirmed(to, memo):
                if let named = intent.to {
                    guard named == to else { throw Refusal.destination(reason: "the transaction pays an address you didn't confirm") }
                    guard intent.memo == memo else { throw Refusal.destination(reason: "the memo is not the one you confirmed") }
                } else {
                    if last { throw Refusal.destination(reason: "the transaction names no destination") }
                    if intent.memo != nil { throw Refusal.destination(reason: "the memo is not the one you confirmed") }
                }
            case let .confirmedList(list):
                guard intent.to == nil else { throw Refusal.destination(reason: "the transaction pays an address you didn't confirm") }
                guard intent.memo == nil else { throw Refusal.destination(reason: "the transaction carries a memo you didn't confirm") }
                // Archived data brought back before a batch pays nobody; a plan never ends on it. Only the restore itself:
                // no other operation (a trustline would hold the user's own reserve), nothing enabled, nothing received.
                if intent.kind == "restore", intent.payouts == nil, intent.spend.isEmpty, (intent.calls ?? []).isEmpty,
                   intent.ops == ["restoreFootprint"], (intent.trust ?? []).isEmpty, (intent.receive ?? [:]).isEmpty {
                    if last { throw Refusal.destination(reason: "the transaction pays none of the recipients you confirmed") }
                    return
                }
                // Only the pinned Disperse's own call: the one whose list and transfers the verifiers hold to the payouts.
                let calls = intent.calls ?? []
                guard let contract = pinned?.contracts("disperse").first, !calls.isEmpty, (intent.ops ?? []).isEmpty,
                      calls.allSatisfy({ $0.contract == contract && $0.fn == "disperse" }) else {
                    throw Refusal.destination(reason: "the transaction isn't a payment to the recipients you confirmed")
                }
                guard let payouts = intent.payouts, !payouts.isEmpty, payouts.count <= list.count - paid,
                      zip(payouts, list[paid...]).allSatisfy({ Self.same($0, $1) }) else {
                    throw Refusal.destination(reason: "the transaction pays other recipients or amounts than the ones you confirmed")
                }
                paid += payouts.count
                if last, paid != list.count { throw Refusal.destination(reason: "the transaction doesn't pay every recipient you confirmed") }
            }
        }

        /// After a plan's last step: a confirmed list was paid to its last recipient, and every call the action must make
        /// was made. A plan whose steps paid fewer (or that had none) is never reported as sent.
        public func finish() throws {
            if case let .confirmedList(list) = bindings.destination, paid != list.count {
                throw Refusal.destination(reason: "the transaction doesn't pay every recipient you confirmed")
            }
            if let calls = bindings.calls, !calls.filter(\.required).allSatisfy(called.contains) {
                throw Refusal.step(reason: PlanBindings.callMissing)
            }
        }

        /// Two payouts are the same: the same address, byte for byte, and the same whole number of base units.
        static func same(_ a: Intent.Payout, _ b: Intent.Payout) -> Bool {
            guard let x = TxVerifier.units(a.amount), let y = TxVerifier.units(b.amount) else { return false }
            return x == y && a.to.utf8.elementsEqual(b.to.utf8)
        }

    }
}

/// Runs a plan the way the phone must: for each step, build it if the API hasn't yet, decode it, verify it against
/// its intent AND against the limits and fees the user confirmed on screen, sign it, submit it, wait for the ledger.
/// Mirrors the Pro app's TransactionRun contract: a failed step stops the plan, and what was sent is reported.
public struct PlanRunner: Sendable {
    public enum Event: Sendable, Equatable {
        case building(stepId: String, label: String)
        case signing(stepId: String, label: String)
        /// Signed, and about to be sent: from here the step's outcome is unknown until `submitted` (the network may hold
        /// it even when the answer to the submission is lost). `hash`: the transaction's own hash, to look it up by.
        /// `payouts`: how many of a confirmed list's recipients the step was checked to pay, the next ones in the list's
        /// order (`PlanBindings.Destination.confirmedList`); 0 for any other step.
        case signed(stepId: String, hash: String, payouts: Int)
        case submitted(stepId: String, hash: String)
        case confirmed(stepId: String, hash: String)
    }

    public enum Failure: Error, Equatable, LocalizedError {
        case refused(step: String, reason: String)
        case overLimit(asset: String)
        /// The step's fee came out above the one the user confirmed (a step built after the review, or rebuilt), where
        /// the network has user fee ceilings (mainnet); or the step has no fee the user confirmed at all.
        case feeAboveConfirmed(step: String)
        /// The step would be paid by another than the payer the user confirmed, read from its transaction: a step
        /// confirmed as DyorHQ's (a setup trustline, a starter swap) built as the user's own, or as DyorHQ's for another
        /// reason. Held with or without user fee ceilings: on testnet, where the run never holds a step's fee to the
        /// review's, a payer change is refused as this, never as a fee that went up.
        case payerNotConfirmed(step: String)
        case failedOnChain(step: String, hash: String, error: String?)
        case timedOut(step: String, hash: String)
        /// The step's minimum to receive is missing, zero, or below the one the user confirmed (`PlanBindings.minimums`).
        case minimumNotConfirmed(step: String)
        /// The step pays an address, or carries a memo, other than the one the user confirmed (`PlanBindings.destination`).
        case destinationNotConfirmed(step: String)
        /// The step shows other settings than the ones the user chose (a launch's fee recipient and exemptions), or
        /// doesn't state them (`PlanBindings.shown`).
        case settingsNotConfirmed(step: String)

        public var errorDescription: String? {
            switch self {
            case let .refused(step, reason): return "Not signed: \(step) didn't pass the checks (\(reason)). Nothing was sent."
            case .overLimit: return "Not signed: this would spend more than you confirmed. Nothing was sent."
            case let .feeAboveConfirmed(step): return "Not signed: the network fee for \(step) went up since you confirmed. Nothing was sent."
            case let .payerNotConfirmed(step): return "Not signed: who pays the network fee for \(step) isn't who you confirmed. Nothing was sent."
            case let .failedOnChain(step, _, error): return "\(step) failed on the network\(error.map { " (\($0))" } ?? "")."
            case let .timedOut(step, _): return "\(step) was sent; confirmation not seen yet."
            case let .minimumNotConfirmed(step): return "Not signed: \(step) doesn't guarantee the minimum you confirmed. Nothing was sent."
            case let .destinationNotConfirmed(step): return "Not signed: \(step) doesn't pay the address and memo you confirmed. Nothing was sent."
            case let .settingsNotConfirmed(step): return "Not signed: \(step) doesn't have the settings you chose. Nothing was sent."
            }
        }
    }

    public let api: any PlanBackend
    public let user: String
    public let pinned: PinnedContracts
    public let inspector: any LaunchTokenInspecting
    /// The clock the expiry check reads.
    public var now: @Sendable () -> Date = { Date() }

    public init(api: any PlanBackend, user: String, pinned: PinnedContracts, inspector: any LaunchTokenInspecting) {
        self.api = api
        self.user = user
        self.pinned = pinned
        self.inspector = inspector
    }

    /// A runner that reads launch tokens' code through the pinned RPC (§5.5).
    public init(api: any PlanBackend, user: String, pinned: PinnedContracts) {
        self.init(api: api, user: user, pinned: pinned, inspector: ContractInspector(pinned: pinned))
    }

    /// `plan` is the plan as the user reviewed it: a step it holds built is signed exactly as reviewed, whatever the
    /// server answers later, and only a step it holds unbuilt is taken from the server, once built. `limits`: the most
    /// the user confirmed spending across the whole plan, per asset contract id (base units). An asset not listed may
    /// not be spent at all. `fees`: the network fees the user confirmed, per step (`PlanFees(plan:pinned:)`, worked
    /// out when the review opened); a step whose fee comes out higher, or that the user confirmed as paid by DyorHQ
    /// and no longer is, is refused. `bindings`: the minimums the user's form computed and the destination and memo the
    /// user typed (`PlanBindings`); a step that names a lower or no minimum, or another destination or memo, is refused
    /// before it is signed. `signer` is asked once per step (it may prompt Face ID or a passkey, or ask Privy).
    @discardableResult
    public func run(
        _ plan: PlanView,
        limits: [String: Int64],
        bindings: PlanBindings = .none,
        fees: PlanFees,
        signer: @Sendable () async throws -> any StellarHashSigner,
        onEvent: @Sendable (Event) -> Void = { _ in }
    ) async throws -> [TxStatus] {
        // A plan with nothing to sign is never reported as sent, and one that names a step twice is never run.
        guard !plan.steps.isEmpty else { throw Failure.refused(step: plan.kind, reason: "the plan has no transaction") }
        guard !PlanBindings.repeatsAStep(plan) else { throw Failure.refused(step: plan.kind, reason: PlanBindings.repeatedStep) }
        // Every unbuilt step of a kind the action may have, and every restore built and serving the step after it,
        // before anything is signed.
        do {
            try bindings.checkPlan(plan) { step in Self.feeClass(of: step, pinned: pinned) }
        } catch let PlanBindings.Refusal.planStep(index, reason) {
            throw Failure.refused(step: plan.steps[index].label, reason: reason)
        }
        var spent: [String: Int64] = [:]
        var userFees: Int64 = 0
        var results: [TxStatus] = []
        var check = PlanBindings.Check(bindings, user: user, pinned: pinned)
        for (index, reviewed) in plan.steps.enumerated() {
            var step = reviewed
            // A step the review held built: signed exactly as reviewed.
            let reviewedBuilt = reviewed.xdr != nil && reviewed.intent != nil
            // A step the server builds now must be the kind the user reviewed (its class), whatever the server names
            // it then: a restore or an Enable built in place of a send, a swap or a deposit is refused.
            let reviewedClass = step.xdr == nil ? FeeClass.of(stepKind: reviewed.stepKind ?? "") : nil
            if step.xdr == nil {
                onEvent(.building(stepId: step.id, label: step.label))
                // Of the plan the server answers with, only this step: the others are the ones the user reviewed.
                let built = try await api.buildStep(planId: plan.planId, stepId: step.id)
                guard built.steps.indices.contains(index), built.steps[index].id == step.id else {
                    throw Failure.refused(step: step.label, reason: "the plan changed")
                }
                step = built.steps[index]
            }
            guard let xdr = step.xdr, let intent = step.intent else { throw Failure.refused(step: step.label, reason: "missing transaction") }

            var envelope: TransactionEnvelope
            do {
                envelope = try TransactionEnvelope(base64: xdr)
            } catch {
                throw Failure.refused(step: step.label, reason: "\(error)")
            }
            var verifier = TxVerifier(user: user, pinned: pinned, now: now)
            let candidates = Self.launchTokenCandidates(envelope.transaction, intent: intent)
            let runtime = Self.runtimeContracts(try await inspector.wasmHashes(among: candidates, pinned: pinned), pinned: pinned)
            verifier.verifiedLaunchTokens = runtime.launchTokens
            verifier.runtimeContracts = runtime.v2
            // A trustline only for an asset the user's own form needs (a send's: none).
            verifier.enables = bindings.enables
            let outflow: [String: Int64]
            do {
                outflow = try verifier.verify(envelope, intent: intent)
            } catch let f as VerificationFailure {
                throw Failure.refused(step: step.label, reason: f.reason)
            }
            // A step of the action the user confirmed, read from what its transaction holds and calls, never from the
            // server's word.
            let feeClass = verifier.feeClass(envelope.transaction)
            let starterTx = (try? verifier.feePayer(envelope, intent: intent, flaggedPayer: step.feePayer)) == .dyorHQ(.starterSwap)
            do {
                try check.transaction(envelope.transaction, feeClass: feeClass, starter: starterTx)
            } catch let PlanBindings.Refusal.step(reason) {
                throw Failure.refused(step: step.label, reason: reason)
            }
            // The step's fee and payer, from its own transaction, against what the user confirmed.
            let checked = try PlanFees.step(step, envelope: envelope, pinned: pinned)
            if let reviewedClass, feeClass != reviewedClass,
               !Self.starterFallback(reviewed: reviewed, built: feeClass, payer: checked.payer, bindings: bindings) {
                throw Failure.refused(step: step.label, reason: PlanBindings.notTheReviewedStep)
            }
            // Who pays is held everywhere (a step confirmed as DyorHQ's is signed only as DyorHQ's), and checked first, so
            // a payer change is refused as such on every network; the fee the review priced only where the network has
            // user fee ceilings.
            let ceilings = pinned.feePolicy.userCeilings
            guard let confirmed = fees.step(step.id) else { throw Failure.feeAboveConfirmed(step: step.label) }
            guard confirmed.payer == .user || checked.payer == confirmed.payer else {
                throw Failure.payerNotConfirmed(step: step.label)
            }
            guard !ceilings || checked.maxFee <= confirmed.maxFee else { throw Failure.feeAboveConfirmed(step: step.label) }
            // One approval signs the whole plan: its user-paid fees together stay within the pinned plan total. Every sum
            // is a reporting add: one past Int64 is refused, never a trap.
            if checked.payer == .user {
                let (fees, overflow) = userFees.addingReportingOverflow(checked.maxFee)
                guard !overflow else { throw Failure.refused(step: step.label, reason: PlanFees.planAboveCap) }
                userFees = fees
            }
            guard !ceilings || userFees <= pinned.feePolicy.planMaxFee else { throw Failure.refused(step: step.label, reason: PlanFees.planAboveCap) }
            for (asset, amount) in outflow {
                let (total, overflow) = spent[asset, default: 0].addingReportingOverflow(amount)
                guard !overflow, let cap = limits[asset], total <= cap else { throw Failure.overLimit(asset: asset) }
                spent[asset] = total
            }
            // What it brings back and where it pays, against the user's own figures and address, not the server's. Only a
            // starter the review held built is held to the starter's minimums (the review showed the lesser): one built
            // now is held to the picked route's, and a user-paid swap built with a fee of 0 is still the swap the user
            // priced.
            let paidBefore = check.paid
            do {
                try check.step(intent, spends: outflow.values.contains { $0 > 0 }, last: index == plan.steps.count - 1,
                               starter: reviewedBuilt && checked.payer == .dyorHQ(.starterSwap))
            } catch PlanBindings.Refusal.minimum {
                throw Failure.minimumNotConfirmed(step: step.label)
            } catch PlanBindings.Refusal.destination {
                throw Failure.destinationNotConfirmed(step: step.label)
            } catch PlanBindings.Refusal.settings {
                throw Failure.settingsNotConfirmed(step: step.label)
            }

            onEvent(.signing(stepId: step.id, label: step.label))
            let key = try await signer()
            guard key.address == user else { throw Failure.refused(step: step.label, reason: "wrong signing key") }
            // A key held elsewhere (Privy) signs over the network: its signature is attached only once it verifies.
            try await envelope.sign(using: key, network: pinned.network)
            onEvent(.signed(stepId: step.id, hash: Self.hex(envelope.hash(network: pinned.network)), payouts: check.paid - paidBefore))
            let sent = try await api.submit(planId: plan.planId, stepId: step.id, signedXdr: envelope.base64())
            onEvent(.submitted(stepId: step.id, hash: sent.hash))
            let settled = try await waitFor(sent.hash, step: step.label)
            onEvent(.confirmed(stepId: step.id, hash: sent.hash))
            results.append(settled)
        }
        do {
            try check.finish()
        } catch let PlanBindings.Refusal.step(reason) {
            throw Failure.refused(step: plan.steps.last?.label ?? plan.kind, reason: reason)
        } catch {
            throw Failure.destinationNotConfirmed(step: plan.steps.last?.label ?? plan.kind)
        }
        return results
    }

    /// Bytes as lowercase hex: a transaction's hash as the network names it.
    static func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    /// A built step's class, as its transaction calls (`TxVerifier.feeClass`); nil for a step not built, or one whose
    /// transaction can't be read (the step's own checks refuse it).
    public static func feeClass(of step: PlanStep, pinned: PinnedContracts) -> FeeClass? {
        guard let xdr = step.xdr, let envelope = try? TransactionEnvelope(base64: xdr) else { return nil }
        return TxVerifier(user: "", pinned: pinned).feeClass(envelope.transaction)
    }

    /// Whether a step reviewed as a Soroswap or Aquarius swap may go out as a classic one: only as the starter swap
    /// DyorHQ pays (its transaction's fee 0), which may take the quote's SDEX route, in a plan the phone bound as a
    /// starter (`PlanBindings.starterMinimums`) for a step the server said DyorHQ pays as one. Built during the run, it
    /// is then held to the picked route's minimum; the review shows the starter's lesser figure, at or below it.
    static func starterFallback(reviewed: PlanStep, built: FeeClass, payer: StellarFeePayer, bindings: PlanBindings) -> Bool {
        guard built == .classic, payer == .dyorHQ(.starterSwap), bindings.starterMinimums != nil else { return false }
        guard reviewed.feePayer == "sponsor", reviewed.sponsorReason == StellarSponsorReason.starterSwap.rawValue else { return false }
        return reviewed.stepKind == "swap_soroswap" || reviewed.stepKind == "swap_aquarius"
    }

    /// The same run, with the fees worked out from `plan` and the pins as it starts: an unbuilt step may then cost
    /// up to its ceiling (or the pinned cap). For callers that don't show the fees yet.
    @discardableResult
    public func run(
        _ plan: PlanView,
        limits: [String: Int64],
        bindings: PlanBindings = .none,
        signer: @Sendable () async throws -> any StellarHashSigner,
        onEvent: @Sendable (Event) -> Void = { _ in }
    ) async throws -> [TxStatus] {
        try await run(plan, limits: limits, bindings: bindings, fees: PlanFees(plan: plan, pinned: pinned), signer: signer, onEvent: onEvent)
    }

    /// The contracts the verifier may need to know as runtime contracts (launch tokens): the
    /// calls the intent names, and for a restore the contracts whose data it brings back (§4.9). Any other step's
    /// footprint plays no part in the checks, so it costs no RPC lookup and an RPC that's down can't stop it.
    static func launchTokenCandidates(_ tx: Transaction, intent: Intent) -> [String] {
        let calls = (intent.calls ?? []).map(\.contract)
        guard intent.kind == "restore", tx.operations.contains(where: { $0.body == .restoreFootprint }) else { return calls }
        return calls + (tx.footprint?.contracts ?? [])
    }

    /// The runtime-contract check (DESIGN-stellar-contracts-v2 §20.1): of the contracts read on chain, v1's launch tokens
    /// are the ones that run the pinned launch-token WASM, and v2's runtime contracts the ones that run one of
    /// `pinned.runtimeWasmHashes` (launch-token-v2), each with its hash. A contract that runs
    /// any other WASM is neither, so the verifier refuses a call to it, or a restore of its data.
    static func runtimeContracts(_ hashes: [String: String], pinned: PinnedContracts) -> (launchTokens: Set<String>, v2: [String: String]) {
        let v1 = pinned.launchTokenWasmHash.lowercased()
        let v2 = Set(pinned.runtimeWasmHashes.values.map { $0.lowercased() }.filter { !$0.isEmpty })
        let read = hashes.mapValues { $0.lowercased() }
        return (Set(read.filter { !v1.isEmpty && $0.value == v1 }.keys), read.filter { v2.contains($0.value) })
    }

    private func waitFor(_ hash: String, step: String) async throws -> TxStatus {
        for _ in 0..<45 {
            let s = try await api.txStatus(hash)
            switch s.status {
            case "success": return s
            case "failed": throw Failure.failedOnChain(step: step, hash: hash, error: s.error)
            default: try await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
        throw Failure.timedOut(step: step, hash: hash)
    }
}

/// Reads contract instances straight from Stellar RPC (not through the Lite API) to recognise the contracts created at
/// runtime: a contract counts as a launch token only if its WASM hash is the pinned one
/// (`PlanRunner.runtimeContracts`) and, for v2, the pinned singleton created it (`RuntimeProvenance`).
public struct ContractInspector: Sendable {
    public let rpcURL: URL
    private let session: URLSession

    public init(rpcURL: URL, session: URLSession = .shared) {
        self.rpcURL = rpcURL
        self.session = session
    }

    /// An inspector on the build's pinned RPC: what the phone uses, whatever RPC the server's config names (§5.5).
    public init(pinned: PinnedContracts, session: URLSession = .shared) {
        self.init(rpcURL: pinned.rpcURL, session: session)
    }

    public func launchTokens(among contracts: [String], pinned: PinnedContracts) async throws -> Set<String> {
        guard !pinned.launchTokenWasmHash.isEmpty else { return [] }
        return PlanRunner.runtimeContracts(try await wasmHashes(among: contracts, pinned: pinned), pinned: pinned).launchTokens
    }

    /// One RPC read per contract outside the pins; none at all while no runtime WASM is pinned, since nothing read
    /// could then count.
    public func wasmHashes(among contracts: [String], pinned: PinnedContracts) async throws -> [String: String] {
        let unknown = Set(contracts).subtracting(pinned.allContracts).sorted()
        let runtimePinned = !pinned.launchTokenWasmHash.isEmpty || pinned.runtimeWasmHashes.values.contains { !$0.isEmpty }
        guard !unknown.isEmpty, runtimePinned else { return [:] }
        var out: [String: String] = [:]
        for c in unknown {
            if let hash = try await wasmHash(of: c, pinned: pinned) { out[c] = hash }
        }
        return out
    }

    /// The hex WASM hash `contract` counts by, or nil for a Stellar Asset Contract, a missing contract, an entry of
    /// another contract, or an instance of a pinned v2 WASM that the pinned singleton didn't create (RuntimeProvenance).
    public func wasmHash(of contract: String, pinned: PinnedContracts) async throws -> String? {
        guard let bytes = try await entry(Self.instanceKey(contract)) else { return nil }
        return try RuntimeProvenance.wasmHash(ofInstance: bytes, contract: contract, pinned: pinned)
    }

    /// The XLM `account` holds and what Stellar keeps in it, from the account's own ledger entry on this RPC (never the
    /// server's account view), at the build's pinned base reserve (`FeePolicy.baseReserve`); nil when the account
    /// doesn't exist.
    public func reserve(of account: String, pinned: PinnedContracts) async throws -> XLMReserve? {
        guard let bytes = try await entry(Self.accountKey(account)) else { return nil }
        return try Self.reserve(ofAccountEntry: bytes, account: account, baseReserve: pinned.feePolicy.baseReserve)
    }

    /// A ledger entry's data (`LedgerEntryData`, as getLedgerEntries returns it) by its key (base64); nil when none.
    func entry(_ key: String) async throws -> [UInt8]? {
        guard let result = try await call("getLedgerEntries", params: ["keys": [key]]),
              let entries = result["entries"] as? [[String: Any]],
              let xdr = entries.first?["xdr"] as? String,
              let bytes = Data(base64Encoded: xdr) else { return nil }
        return [UInt8](bytes)
    }

    /// One JSON-RPC call to this RPC: its `result`.
    private func call(_ method: String, params: [String: Any]) async throws -> [String: Any]? {
        let body: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": method, "params": params]
        var req = URLRequest(url: rpcURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data = try await withCheckedThrowingContinuation { cont in
            session.dataTask(with: req) { d, _, e in
                if let e { cont.resume(throwing: e) } else { cont.resume(returning: d ?? Data()) }
            }.resume()
        }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["result"] as? [String: Any]
    }

    /// LedgerKey::Account { accountID }, base64.
    static func accountKey(_ account: String) throws -> String {
        var w = XDRWriter()
        w.uint32(0) // ACCOUNT
        w.uint32(0) // PUBLIC_KEY_TYPE_ED25519
        w.raw(try StrKey.decode(.accountID, account))
        return Data(w.bytes).base64EncodedString()
    }

    /// An account's XLM position from its `LedgerEntryData` (ACCOUNT): the balance, the subentries, the reserves it
    /// sponsors and is sponsored for, and its selling liabilities, at `baseReserve`. Refuses an entry of another type
    /// or another account, and anything it can't read in full.
    public static func reserve(ofAccountEntry bytes: [UInt8], account: String, baseReserve: Int64) throws -> XLMReserve {
        var r = XDRReader(bytes)
        let id = try StrKey.decode(.accountID, account)
        guard try r.uint32() == 0, try r.uint32() == 0, try r.fixed(32) == id else { throw XDRError.invalid("account entry") }
        let balance = try r.int64()
        _ = try r.int64() // seqNum
        let subentries = try r.uint32()
        _ = try r.optional { (r: inout XDRReader) -> [UInt8] in
            guard try r.uint32() == 0 else { throw XDRError.invalid("inflation destination") }
            return try r.fixed(32)
        }
        _ = try r.uint32() // flags
        _ = try r.string(max: 32, "home domain")
        _ = try r.fixed(4) // thresholds
        _ = try r.array(max: 20, "signers") { (r: inout XDRReader) -> Void in
            switch try r.uint32() {
            case 0, 1, 2: _ = try r.fixed(32)
            case 3:
                _ = try r.fixed(32)
                _ = try r.variable(max: 64, "signed payload")
            default: throw XDRError.invalid("signer key")
            }
            _ = try r.uint32() // weight
        }
        var selling: Int64 = 0
        var sponsored: UInt32 = 0
        var sponsoring: UInt32 = 0
        switch try r.uint32() {
        case 0: break
        case 1:
            _ = try r.int64() // buying liabilities
            selling = try r.int64()
            switch try r.uint32() {
            case 0: break
            case 2:
                sponsored = try r.uint32()
                sponsoring = try r.uint32()
            default: throw XDRError.invalid("account entry extension")
            }
        default: throw XDRError.invalid("account entry extension")
        }
        return XLMReserve(balance: balance, baseReserve: baseReserve, subentries: Int(subentries), sponsoring: Int(sponsoring),
                          sponsored: Int(sponsored), sellingLiabilities: selling)
    }

    /// LedgerKey::ContractData { contract, ScVal::LedgerKeyContractInstance, persistent }, base64.
    static func instanceKey(_ contract: String) throws -> String {
        var w = XDRWriter()
        w.uint32(6) // CONTRACT_DATA
        w.uint32(1) // SC_ADDRESS_TYPE_CONTRACT
        w.raw(try StrKey.decode(.contract, contract))
        w.uint32(20) // SCV_LEDGER_KEY_CONTRACT_INSTANCE
        w.uint32(1) // PERSISTENT
        return Data(w.bytes).base64EncodedString()
    }
}
