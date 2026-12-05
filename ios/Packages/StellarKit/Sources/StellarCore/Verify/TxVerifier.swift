import Foundation

/// What the user confirmed, as the API describes it. The phone checks the transaction against these fields; the
/// summary text is never trusted on its own (the confirmation sheet builds its own words from `display`).
public struct Intent: Codable, Equatable, Sendable {
    public struct Call: Codable, Equatable, Sendable {
        public let contract: String
        public let fn: String
        public init(contract: String, fn: String) {
            self.contract = contract
            self.fn = fn
        }
    }

    public let kind: String
    public let summary: String
    /// Max outflow per asset contract id, base units as decimal strings.
    public let spend: [String: String]
    public let receive: [String: String]?
    public let calls: [Call]?
    public let ops: [String]?
    public let trust: [String]?
    public let display: [String: StellarJSON]?
    /// The destination the user typed or confirmed: a G… or C… address. Absent from older servers' intents.
    public let to: String?
    /// The memo the user typed or confirmed. Absent when the transaction carries none, and from older servers' intents.
    public let memo: Memo?
    /// A dispersal's recipients as the user confirmed them, in order: the call's list and the transfers the user
    /// authorizes must be exactly these. Absent from every other intent.
    public let payouts: [Payout]?
    /// A limit order as the user confirmed it: the one native Stellar DEX offer its transaction may place, change or
    /// cancel. Absent from every other intent.
    public let order: Order?

    /// A limit order: the offer operation, the two assets as CODE:ISSUER or "native", the amount (base units of
    /// `selling` for a sell offer, of `buying` for a buy offer; 0 cancels), the exact price n/d and the offer id ("0"
    /// for a new offer). verify.ts OrderIntent is the same.
    public struct Order: Codable, Equatable, Sendable {
        public struct Price: Codable, Equatable, Sendable {
            public let n: Int64
            public let d: Int64
            public init(n: Int64, d: Int64) {
                self.n = n
                self.d = d
            }
        }
        /// "manageSellOffer" or "manageBuyOffer".
        public let op: String
        public let selling: String
        public let buying: String
        public let amount: String
        public let price: Price
        public let offerId: String
        public init(op: String, selling: String, buying: String, amount: String, price: Price, offerId: String) {
            self.op = op
            self.selling = selling
            self.buying = buying
            self.amount = amount
            self.price = price
            self.offerId = offerId
        }
    }

    /// One recipient of a dispersal: its address (G… or C…) and what it receives, in base units as a decimal string.
    public struct Payout: Codable, Equatable, Sendable {
        public let to: String
        public let amount: String
        public init(to: String, amount: String) {
            self.to = to
            self.amount = amount
        }
    }

    /// A transaction memo as the user confirmed it.
    public struct Memo: Codable, Equatable, Sendable {
        /// "text", "id" or "hash".
        public let type: String
        public let value: String
        public init(type: String, value: String) {
            self.type = type
            self.value = value
        }
    }

    public init(kind: String, summary: String, spend: [String: String], receive: [String: String]? = nil, calls: [Call]? = nil, ops: [String]? = nil, trust: [String]? = nil, display: [String: StellarJSON]? = nil, to: String? = nil, memo: Memo? = nil, payouts: [Payout]? = nil, order: Order? = nil) {
        self.kind = kind
        self.summary = summary
        self.spend = spend
        self.receive = receive
        self.calls = calls
        self.ops = ops
        self.trust = trust
        self.display = display
        self.to = to
        self.memo = memo
        self.payouts = payouts
        self.order = order
    }
}

/// A JSON scalar (display fields).
public enum StellarJSON: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null } else if let b = try? c.decode(Bool.self) { self = .bool(b) } else if let n = try? c.decode(Double.self) { self = .number(n) } else { self = .string(try c.decode(String.self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n): try c.encode(n)
        case .bool(let b): try c.encode(b)
        case .null: try c.encodeNil()
        }
    }

    public var text: String {
        switch self {
        case .string(let s): return s
        case .number(let n): return n == n.rounded() ? String(Int64(n)) : String(n)
        case .bool(let b): return b ? "yes" : "no"
        case .null: return ""
        }
    }
}

public struct VerificationFailure: Error, Equatable, CustomStringConvertible {
    public let reason: String
    public var description: String { reason }
}

/// Who pays a step's network fee, read from the transaction itself, never from the server's word
/// (docs/DESIGN-stellar-native.md §2.4).
public enum StellarFeePayer: Equatable, Sendable {
    /// The transaction declares a fee of its signer's own (the user pays every step but these two, never above the
    /// pinned caps).
    case user
    /// DyorHQ, and the phone checked it: an activation the pinned sponsor is the source of, or a setup trustline or a
    /// starter swap whose own fee is 0.
    case dyorHQ(StellarSponsorReason)
}

public enum StellarSponsorReason: String, Equatable, Sendable {
    /// The account's setup: the sponsor's own transaction (`activate`), or a setup trustline, the user's changeTrust
    /// inside the pinned sponsor's sandwich with a fee of 0.
    case setup
    /// A mainnet account's one starter swap into XLM, with a fee of 0. The network takes a transaction with a fee of 0
    /// only inside a fee-bump, whose source pays its resource fee and its inclusion bid, so no copy of it can charge its
    /// signer.
    case starterSwap = "starter_swap"
}

extension OperationBody {
    /// A Soroban operation: the network takes it only as its transaction's one operation.
    var isSoroban: Bool {
        switch self {
        case .invokeHostFunction, .restoreFootprint, .extendFootprintTTL: true
        default: false
        }
    }
}

/// Checks a transaction before the user's key signs it. Same rules as backend/.../verify.ts, with the same reasons
/// (capitalised here, with a full stop); both are tested against the same vectors (Tests/StellarCoreTests/Vectors).
///
/// The rules (docs/DESIGN-stellar-parity.md §4.4, §4.9, §5.2; docs/DESIGN-stellar-native.md §2.4): the user's own
/// source; a short expiry; the pinned fee caps, or a fee of 0 (a step DyorHQ's fee-bump pays); the memo the user
/// confirmed; only the operation types the intent names; the sponsor only in an account's activation and as the
/// sponsor of a trustline's reserve; payments and new accounts only to the address the user confirmed; contract calls only to pinned
/// contracts (and verified launch tokens), only the functions the intent names, each bound by its call rule; Soroban
/// auth only through the source account, of the call itself only, with nothing beneath it but spends of the user's own
/// tokens; a positive minimum wherever a trade encodes one; restores only as their own intent, of the app's own data;
/// a trustline only for an asset the user's action needs (`enables`); and the user's total outflow per asset never
/// above what the intent declares.
///
/// Contracts v2 (docs/DESIGN-stellar-contracts-v2.md §20.4): the live generation's contracts are pinned by role, and
/// the ones it creates at runtime (launch tokens) are allowed only by their pinned WASM hash. A call to launchpad-v2 or
/// the lp-locker is judged by that contract's own rules, since v1's launchpad uses some of the same function names
/// with other arguments: a launch binds its terms to the pins (the executors, the locker, the token's WASM and the
/// durations) and pays exactly its terms' fee, at most the pinned bound, to the launchpad, and the creator-fee
/// recipient, exemptions, creator fee and sharing are the ones the intent shows; refunds and claims act for the user;
/// a call anyone may make carries none of the user's authorization.
///
/// Disperse (docs/DESIGN-stellar-native.md §3.4): a call to the pinned Disperse contract is judged by its own rule. It
/// pays for the user, the payouts are the ones the user confirmed, in order, and the user's authorization holds exactly
/// one transfer of the token per payout, to that payout's address, of that payout's amount.
public struct TxVerifier {
    public let user: String
    public let pinned: PinnedContracts
    /// Launch tokens the app has confirmed were deployed from the pinned launch-token WASM (checked on-chain by
    /// LiteClient before it asks for a signature).
    public var verifiedLaunchTokens: Set<String>
    /// Contracts v2 created at runtime, each with the WASM hash (hex) the chain says it runs, as LiteClient read them.
    /// One counts as pinned only when that hash is one of `pinned.runtimeWasmHashes`.
    public var runtimeContracts: [String: String]
    /// The assets a changeTrust may enable, by contract id (`AssetContract.id`), as the phone's own form implies them
    /// (`PlanBindings.enables`): a swap's bought token, an Earn withdrawal's asset, the token the user chose to enable;
    /// none for a send. A trustline holds the user's reserve and costs a fee, so a step may not enable one the action
    /// doesn't need, whatever its intent declares. Nil binds nothing.
    public var enables: Set<String>?
    /// The classic assets a limit order may trade, as CODE:ISSUER or "native": the network's listed assets. Nil takes
    /// every asset whose Stellar Asset Contract the pins name as a token (`isListed(_:)`). verify.ts
    /// `listedClassicSpecs` is the server's list.
    public var listedClassic: Set<String>?
    public var now: () -> Date

    /// The token-spend functions (SEP-41 and the SAC), with the position of the account the tokens leave, of the
    /// amount, and their arity: transfer(from, to, amount) · burn(from, amount) · transfer_from(spender, from, to,
    /// amount) · burn_from(spender, from, amount). An approval is none of them: the app signs no allowance, at any depth.
    static let tokenSpends: [String: (from: Int, amount: Int, arity: Int)] = [
        "transfer": (0, 2, 3), "burn": (0, 1, 2), "transfer_from": (1, 3, 4), "burn_from": (1, 2, 3),
    ]
    static let maxValidity: TimeInterval = 30 * 60

    static let destination = "The destination is not the one you confirmed."
    static let forAnother = "The call acts for another account."
    static let arguments = "The call's arguments are not as expected."
    /// A restore that brings back nothing, or names data it only reads (verify.ts RESTORE_SHAPE).
    static let restoreShape = "A restore must bring back archived data and nothing else."
    static let belowMinimum = "The minimum received is lower than quoted."
    static let outOfRange = "Amount out of range."
    static let assetCode = "The transaction names an asset code Stellar doesn't allow."
    static let anyone = "A call anyone may make carries your authorization."
    static let claimSpends = "A claim must not spend anything."
    static let ticker = "The ticker is not 2 to 10 letters or digits."
    static let launchVenue = "The launch terms name a venue this app doesn't pin."
    static let launchTerms = "The launch terms are not the ones this app pins."
    static let launchFeeLimit = "The launch fee is above the limit."
    static let launchFeeTo = "The launch fee goes to another address than the launchpad."
    static let launchFeeAmount = "The launch fee is not the one in the terms."
    static let creation = "The transaction asks to authorize contract creation."
    /// An authorization entry whose root is not the call being judged (a second call the user would authorize).
    static let extraAuth = "The transaction asks you to authorize a call other than this one."
    /// A node beneath the call's own authorization that is not a spend of the user's own tokens.
    static let otherAuth = "The transaction asks you to authorize a call that is not a spend of your tokens."
    static let noMinimum = "The transaction sets no minimum received."
    static let route = "The swap route goes through a token this app doesn't list."
    static let launchRecipient = "The creator fees go to another address than the one you confirmed."
    static let launchSettings = "The launch settings are not the ones shown."
    /// v1's launch once v2 is pinned: its rule binds none of what v2's does (recipient, settings, minimum).
    static let v1Closed = "This generation no longer takes new launches."
    /// A dispersal whose list is not, payout for payout, the one the intent carries.
    static let payouts = "The payouts are not the ones you confirmed."
    /// A dispersal whose authorization is not exactly one transfer of the token per payout, in the list's order.
    static let payoutAuth = "The transaction doesn't authorize exactly one transfer per payout."
    /// A payout to the token's own contract or to Disperse itself: neither can ever send it back.
    static let payoutLost = "A payout goes to the token or to Disperse itself, where it would be lost."
    /// A contract call (or a restore) with other operations beside it: the network takes it alone, so anything else in
    /// the transaction is not what the review shows.
    static let sorobanAlone = "A contract call must be the transaction's only operation."
    /// A restore step that does anything but bring archived data back (a trustline would hold the user's reserve).
    static let restoreOnly = "A restore may only bring back archived data."
    /// A Blend request the app never makes (a borrow, a repayment, collateral): only deposits and withdrawals are signed.
    static let blendRequests = "A Blend request other than a deposit or a withdrawal."
    /// A Blend withdrawal request of an asset the intent doesn't show the user receiving (`withdrawsAsShown`).
    static let withdrawAsset = "The withdrawal asks for another asset than the one you confirmed."
    /// A trustline the user's action doesn't need (`enables`): it would hold the user's reserve and fee.
    static let trustNotNeeded = "The transaction enables a token this action doesn't need."
    /// A trustline added or changed at any limit but the maximum, the only one the server builds: a lower limit would
    /// cap what the account can hold, and the app has no way to raise it again. verify.ts TRUST_LIMIT is the same.
    static let trustLimit = "A trustline's limit must be the maximum."
    /// A fee of 0 on a trustline that isn't exactly the sponsor's sandwich around one changeTrust (`feePayer`).
    static let setupShape = "A setup trustline must be the sponsor's sandwich around one changeTrust."
    /// A limit order whose offer is not, field for field, the one the intent carries (verify.ts ORDER).
    static let order = "The order is not the one you confirmed."
    /// A limit order that trades an asset the app doesn't list (verify.ts ORDER_ASSET).
    static let orderAsset = "The order trades an asset this app doesn't list."
    /// A limit order with anything else in its transaction (verify.ts ORDER_ALONE).
    static let orderAlone = "A limit order must be the transaction's only operation."

    public init(
        user: String,
        pinned: PinnedContracts,
        verifiedLaunchTokens: Set<String> = [],
        runtimeContracts: [String: String] = [:],
        enables: Set<String>? = nil,
        listedClassic: Set<String>? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.user = user
        self.pinned = pinned
        self.verifiedLaunchTokens = verifiedLaunchTokens
        self.runtimeContracts = runtimeContracts
        self.enables = enables
        self.listedClassic = listedClassic
        self.now = now
    }

    private func fail(_ reason: String) -> VerificationFailure { VerificationFailure(reason: reason) }

    /// Returns the outflow per asset contract id when the transaction is acceptable; throws the reason otherwise.
    @discardableResult
    public func verify(_ envelope: TransactionEnvelope, intent: Intent) throws -> [String: Int64] {
        let tx = envelope.transaction
        let sponsor = pinned.sponsor
        let sourceOK = tx.source == user || (intent.kind == "activate" && tx.source == sponsor)
        guard sourceOK else { throw fail("The transaction is not from your account.") }
        guard let tb = tx.timeBounds, tb.maxTime != 0, Double(tb.maxTime) <= now().timeIntervalSince1970 + Self.maxValidity else {
            throw fail("The transaction has no short expiry.")
        }
        guard (1...8).contains(tx.operations.count) else { throw fail("Unexpected number of operations.") }
        if tx.operations.count > 1, tx.operations.contains(where: \.body.isSoroban) { throw fail(Self.sorobanAlone) }
        try checkFees(tx, intent: intent)
        guard Self.memo(tx.memo, matches: intent.memo) else { throw fail("The memo is not the one you confirmed.") }

        var outflow = Outflow()
        let allowedOps = Set(intent.ops ?? [])
        let allowedCalls = intent.calls ?? []
        let v2 = V2Pins(pinned)
        // A contract v2 created at runtime counts only when the WASM it runs is one of the pinned runtime hashes.
        let runtimeHashes = v2?.runtimeHashes ?? []
        let provenRuntime = runtimeContracts.filter { runtimeHashes.contains($0.value) }.keys
        let pinnedOrVerified = pinned.allContracts.union(verifiedLaunchTokens)
        let allowedContracts = pinnedOrVerified.union(provenRuntime)

        for op in tx.operations {
            let opSource = op.source ?? tx.source
            guard opSource == user || opSource == sponsor else { throw fail("An operation runs from a third account.") }
            if opSource == sponsor {
                // The sponsor acts in an account's setup (it creates the account and sponsors its reserves) and in a
                // setup trustline (it sponsors the reserve); anywhere else, the sponsor in a transaction is refused.
                guard intent.kind == "activate" || intent.kind == "trust" else {
                    throw fail("The sponsor appears outside an account setup or a trustline.")
                }
                switch op.body {
                case .beginSponsoringFutureReserves: break
                case .createAccount where intent.kind == "activate": break
                default: throw fail("The sponsor account runs an unexpected operation.")
                }
            }
            if case .invokeHostFunction = op.body {} else if !allowedOps.contains(op.body.typeName) {
                throw fail("Operation \(op.body.typeName) is not part of this action.")
            }
            if intent.kind == "restore", op.body != .restoreFootprint { throw fail(Self.restoreOnly) }
            switch op.body {
            case let .payment(destination, asset, amount):
                guard destination == intent.to else { throw fail(Self.destination) }
                try outflow.add(sac(asset), amount)
            case let .pathPaymentStrictSend(sendAsset, sendAmount, destination, destAsset, destMin, _):
                guard destination == user else { throw fail("Swap output goes to another account.") }
                try outflow.add(sac(sendAsset), sendAmount)
                // The intent must quote the minimum: a path payment without one is refused, not let through.
                guard destMin > 0 else { throw fail(Self.noMinimum) }
                guard let want = try Self.minimum(intent, for: sac(destAsset)), destMin >= want else { throw fail(Self.belowMinimum) }
            case let .changeTrust(asset, limit):
                try checkTrustline(asset, limit: limit, intent: intent)
            case let .beginSponsoringFutureReserves(sponsored):
                guard sponsored == user, opSource == sponsor else { throw fail("Unexpected sponsorship.") }
            case .endSponsoringFutureReserves:
                guard opSource == user else { throw fail("Unexpected sponsorship end.") }
            case let .createAccount(destination, startingBalance):
                if opSource == sponsor {
                    // Sponsored activation: only the user's own account, with 0 XLM.
                    guard destination == user, startingBalance == 0 else { throw fail("Unexpected account creation.") }
                } else {
                    // The user funds a new account (a send of XLM to an address that doesn't exist yet).
                    guard destination == intent.to else { throw fail(Self.destination) }
                    try outflow.add(sac(.native), startingBalance)
                }
            case let .invokeHostFunction(fn, auth):
                guard case let .invokeContract(call) = fn, case let .contract(contract) = call.contract else {
                    throw fail("Only contract calls are allowed.")
                }
                guard allowedContracts.contains(contract) else { throw fail("Contract \(contract) is not on the allowlist.") }
                guard allowedCalls.contains(where: { $0.contract == contract && $0.fn == call.function }) else {
                    throw fail("Call \(call.function) is not part of this action.")
                }
                try checkCall(call, intent: intent, allowed: pinnedOrVerified, listed: allowedContracts, auth: auth, v2: v2)
                for entry in auth {
                    guard entry.credentials == .sourceAccount else { throw fail("The transaction needs a signature from another address.") }
                    // Only the call itself, bound by its rule, with the user's own token spends beneath it.
                    try walk(entry, call: call, outflow: &outflow)
                }
            case .restoreFootprint:
                // Archived entries come back only as their own step, and only the app's own data (§4.9).
                guard intent.kind == "restore" else { throw fail("Restoring archived data is only allowed as its own action.") }
                // Only data to bring back, all of it written: none at all restores nothing, and data read only can't be
                // restored (stellar-core's own rule), so neither serves a step.
                guard let footprint = tx.footprint, !footprint.readWrite.isEmpty, footprint.readOnly.isEmpty else { throw fail(Self.restoreShape) }
                let keys = footprint.readOnly + footprint.readWrite
                for key in keys where !restorable(key, allowed: allowedContracts, runtimeHashes: runtimeHashes) {
                    throw fail("The restore touches data outside the allowlist.")
                }
            case let .manageSellOffer(selling, buying, amount, price, offerID):
                try checkOrder(tx, op: op.body, selling: selling, buying: buying, amount: amount, price: price, offerID: offerID, intent: intent)
            case let .manageBuyOffer(selling, buying, buyAmount, price, offerID):
                try checkOrder(tx, op: op.body, selling: selling, buying: buying, amount: buyAmount, price: price, offerID: offerID, intent: intent)
            case .manageData, .extendFootprintTTL:
                throw fail("Operation \(op.body.typeName) is not allowed.")
            }
        }

        for (asset, amount) in outflow.entries {
            guard let capText = intent.spend[asset] else { throw fail("The transaction spends an asset this action doesn't declare (\(asset)).") }
            guard let cap = Self.units(capText), amount <= cap else { throw fail("The transaction spends more than this action declares (\(asset)).") }
        }
        return outflow.byAsset
    }

    /// A limit order (verify.ts `checkOrder`, the same checks in the same order): only in a limit order's intent, the
    /// transaction's only operation, and exactly the offer the intent carries: its operation, its two assets (never the
    /// same), its amount, its offer id and its exact price, both terms positive. Placing or changing an offer trades only
    /// listed assets; a cancel (amount 0) may take down any of the user's offers. A new offer (id 0) must sell something.
    /// An offer adds no outflow: the network holds the amount as the account's selling liabilities, and the amount and
    /// price are the intent's own, which the review shows.
    func checkOrder(_ tx: Transaction, op: OperationBody, selling: Asset, buying: Asset, amount: Int64, price: OfferPrice, offerID: Int64, intent: Intent) throws {
        guard intent.kind == "limit_order", let order = intent.order else { throw fail("Operation \(op.typeName) is not part of this action.") }
        guard tx.operations.count == 1 else { throw fail(Self.orderAlone) }
        guard op.typeName == order.op else { throw fail(Self.order) }
        guard selling.spec == order.selling, buying.spec == order.buying, selling != buying else { throw fail(Self.order) }
        guard let want = Self.units(order.amount), amount == want else { throw fail(Self.order) }
        if amount != 0 {
            guard try isListed(selling), try isListed(buying) else { throw fail(Self.orderAsset) }
        }
        guard String(offerID) == order.offerId, order.offerId.range(of: "^(0|[1-9][0-9]{0,18})$", options: .regularExpression) != nil else {
            throw fail(Self.order)
        }
        if order.offerId == "0", amount == 0 { throw fail(Self.order) }
        guard Int64(price.n) == order.price.n, Int64(price.d) == order.price.d, price.n > 0, price.d > 0 else { throw fail(Self.order) }
    }

    /// Whether a limit order may trade `asset`: one of `listedClassic` when the app passes that list, else an asset whose
    /// Stellar Asset Contract the pins name as a `token` (the pins hold contract ids, not CODE:ISSUER).
    func isListed(_ asset: Asset) throws -> Bool {
        if let listedClassic { return listedClassic.contains(asset.spec) }
        return try pinned.contracts("token").contains(sac(asset))
    }

    /// One changeTrust: of an asset the intent declares and the user's action needs (`enables`), at the maximum limit,
    /// never a removal (a limit of 0) or a lower limit. verify.ts's changeTrust case is the same rule.
    public func checkTrustline(_ asset: Asset, limit: Int64, intent: Intent) throws {
        guard (intent.trust ?? []).contains(asset.spec) else { throw fail("Unexpected trustline \(asset.spec).") }
        if let enables, try !enables.contains(sac(asset)) { throw fail(Self.trustNotNeeded) }
        guard limit > 0 else { throw fail("The transaction removes a trustline.") }
        guard limit == .max else { throw fail(Self.trustLimit) }
    }

    /// Every changeTrust of a built step (`checkTrustline`), before anything of its plan is signed
    /// (`LiteStore.checkBuilt`): a plan whose later step enables what the action doesn't need is refused before its first
    /// step goes out.
    public func checkTrustlines(_ envelope: TransactionEnvelope, intent: Intent) throws {
        for op in envelope.transaction.operations {
            if case let .changeTrust(asset, limit) = op.body { try checkTrustline(asset, limit: limit, intent: intent) }
        }
    }

    /// Who pays the step's fee, read from the transaction itself, never from the server's word
    /// (docs/DESIGN-stellar-native.md §2.4). DyorHQ pays an activation whose source is the pinned sponsor (`setup`),
    /// and a transaction whose own fee is 0, which the network takes only inside a fee-bump that pays for it: only a
    /// setup trustline (the pinned sponsor's sandwich around the user's changeTrust: `setup`) or a starter swap
    /// (`starterSwap`). The user pays every other step, at the fee it declares (`checkFees` caps it). A fee of 0 on any
    /// other step is refused (DyorHQ pays for nothing else), and so is a step the server marks as sponsored that declares
    /// a fee of the user's own. `sponsorReason` is the server's word and decides nothing.
    public func feePayer(_ envelope: TransactionEnvelope, intent: Intent?, flaggedPayer: String?, sponsorReason: String? = nil) throws -> StellarFeePayer {
        let tx = envelope.transaction
        if tx.source == pinned.sponsor, intent?.kind == "activate" { return .dyorHQ(.setup) }
        if tx.fee == 0 {
            if intent?.kind == "trust" {
                guard isSetupTrustline(tx, intent: intent) else { throw fail(Self.setupShape) }
                return .dyorHQ(.setup)
            }
            if intent?.kind == "swap" { return .dyorHQ(.starterSwap) }
            throw fail("DyorHQ pays the network fee only of an account's setup and a starter swap.")
        }
        guard flaggedPayer != "sponsor" else { throw fail("The sponsored step's own network fee is not zero.") }
        return .user
    }

    /// What `tx` calls (`FeeClass`): a classic transaction, a restore, or its one call's class (`FeeClass.callClasses`), by
    /// the called contract's pinned roles and the function (`PinnedContracts.feeClass(ofCall:function:)`). A Blend
    /// `submit` whose every request withdraws is a withdrawal. A call no role takes is classed as a token call here and
    /// refused by the call rules. verify.ts `feeClassOf` is the same rule.
    public func feeClass(_ tx: Transaction) -> FeeClass {
        guard let op = tx.operations.first(where: \.body.isSoroban) else { return .classic }
        if case .restoreFootprint = op.body { return .restore }
        guard case let .invokeHostFunction(fn, _) = op.body, case let .invokeContract(call) = fn, case let .contract(contract) = call.contract else {
            return .token
        }
        let feeClass = pinned.feeClass(ofCall: contract, function: call.function) ?? .token
        if feeClass == .earnDeposit, call.args.count == 4, let types = Self.blendRequestTypes(call.args[3]), !types.isEmpty,
           types.allSatisfy({ $0 == Self.blendWithdraw }) {
            return .earnWithdraw
        }
        return feeClass
    }

    /// Blend's RequestType (pool v2) for what the app offers: a deposit (Supply) and a withdrawal.
    static let blendSupply: UInt32 = 0
    static let blendWithdraw: UInt32 = 1

    /// One request of a Blend `submit`, as read: the asset it names (nil when that isn't a G… or C… address), its amount
    /// (nil when it isn't an integer within Int64) and its type.
    struct BlendRequest {
        let asset: String?
        let amount: Int64?
        let type: UInt32
    }

    /// A Blend `submit`'s requests (its fourth argument: Request { address, amount, request_type }, fields in order), or
    /// nil when the argument isn't a list of exactly such structs. verify.ts `blendRequests` reads them the same way.
    static func blendSubmitRequests(_ value: SCVal) -> [BlendRequest]? {
        guard case let .vec(items?) = value else { return nil }
        var requests: [BlendRequest] = []
        for item in items {
            guard case let .map(entries?) = item, entries.count == 3 else { return nil }
            let names = entries.map { entry -> String? in
                if case let .symbol(name) = entry.0 { return name }
                return nil
            }
            guard names == ["address", "amount", "request_type"], case let .u32(type) = entries[2].1 else { return nil }
            requests.append(BlendRequest(asset: entries[0].1.addressString, amount: entries[1].1.amount, type: type))
        }
        return requests
    }

    /// A Blend `submit`'s request types, or nil when its requests aren't a list of exactly Blend's Request structs.
    static func blendRequestTypes(_ value: SCVal) -> [UInt32]? {
        blendSubmitRequests(value)?.map(\.type)
    }

    /// A contract's roles, which decide what it may be called with (`FeeClass.callClasses`): its pinned ones (v2's only
    /// once v2 is pinned), Disperse and v2's singletons only as the pins name them, v2's runtime contracts by their pinned
    /// WASM, and a verified v1 launch token; in name order. verify.ts's `rolesOf` is the same.
    func roles(of contract: String, v2: V2Pins?) -> [String] {
        let special: Set<String> = ["disperse", "launchpadV2", "lpLocker"]
        var own = pinned.roles.compactMap { role, ids -> String? in
            ids.contains(contract) && !special.contains(role) && (v2 != nil || !FeeClass.v2OnlyRoles.contains(role)) ? role : nil
        }
        if let disperse = pinned.contracts("disperse").first, contract == disperse { own.append("disperse") }
        if let v2, contract == v2.launchpad { own.append("launchpadV2") }
        if let v2, contract == v2.locker { own.append("lpLocker") }
        if v2 != nil {
            for (role, hash) in pinned.runtimeWasmHashes where !hash.isEmpty && runtimeContracts[contract] == hash { own.append(role) }
        }
        if verifiedLaunchTokens.contains(contract) { own.append("launchToken") }
        return own.sorted()
    }

    /// A setup trustline exactly (docs/DESIGN-stellar-native.md §2.3): the pinned sponsor's beginSponsoringFutureReserves
    /// for the transaction's own account, that account's changeTrust of the one asset the intent names, and its
    /// endSponsoringFutureReserves, in that order and nothing else. Any other shape could hold the user's reserve while
    /// the review says DyorHQ pays.
    private func isSetupTrustline(_ tx: Transaction, intent: Intent?) -> Bool {
        let ops = tx.operations
        guard ops.count == 3, let trust = intent?.trust, trust.count == 1 else { return false }
        guard ops[0].source == pinned.sponsor, case let .beginSponsoringFutureReserves(sponsored) = ops[0].body, sponsored == tx.source else { return false }
        guard (ops[1].source ?? tx.source) == tx.source, case let .changeTrust(asset, _) = ops[1].body, asset.spec == trust[0] else { return false }
        guard (ops[2].source ?? tx.source) == tx.source, case .endSponsoringFutureReserves = ops[2].body else { return false }
        return true
    }

    /// The fee checks (§4.4). A fee of 0 is a step DyorHQ pays: it can't cost its signer anything, and the resource fee
    /// its payer is asked for still fits `maxFee`. The sponsor's own account activation (`intent` kind "activate", from
    /// the pinned sponsor) is held to `activationMaxFee` alone, not to a user's classic ceiling nor to the inclusion cap
    /// per operation. A user-paid step, with user fee ceilings (mainnet): the whole fee within its fee class's ceiling,
    /// then the resource fee's range and the inclusion bid per operation; without them (testnet), it is checked for what
    /// it calls only, with a resource fee within its own fee. `verify` runs them, and PlanFees prices a built step with
    /// them, so the review never shows a fee the runner would refuse.
    public func checkFees(_ tx: Transaction, intent: Intent? = nil) throws {
        let policy = pinned.feePolicy
        let fee = Int64(tx.fee)
        let ops = Int64(tx.operations.count)
        if fee == 0 {
            let resourceFee = tx.resourceFee ?? 0
            guard resourceFee >= 0, resourceFee <= policy.maxFee else { throw fail("The resource fee is out of range.") }
            return
        }
        // The sponsor's activation: DyorHQ's own fee, held to activationMaxFee alone (its bid per operation is DyorHQ's to
        // pay, so the inclusion cap, which protects the user's XLM, doesn't apply).
        if intent?.kind == "activate" && tx.source == pinned.sponsor {
            guard fee <= policy.activationMaxFee, tx.resourceFee == nil else { throw fail("The network fee is above the limit.") }
            return
        }
        // No user fee ceilings (testnet): a resource fee within the transaction's own fee, and nothing else.
        guard policy.userCeilings else {
            if let resourceFee = tx.resourceFee, resourceFee < 0 || resourceFee > fee { throw fail("The resource fee is out of range.") }
            return
        }
        // A user-paid transaction: its fee class's ceiling, read from what it calls.
        let cap = policy.cap(feeClass(tx))
        guard fee <= cap.maxFee else { throw fail("The network fee is above the limit.") }
        if let resourceFee = tx.resourceFee {
            guard resourceFee >= 0, resourceFee <= fee, resourceFee <= cap.maxResourceFee else { throw fail("The resource fee is out of range.") }
            guard fee - resourceFee <= policy.maxInclusionFeePerOp * ops else { throw fail("The inclusion fee is above the limit.") }
        } else {
            guard fee <= policy.maxInclusionFeePerOp * ops else { throw fail("The inclusion fee is above the limit.") }
        }
    }

    /// The transaction's memo is the intent's, compared as bytes (text), as a decimal (id) or as hex (hash); a
    /// transaction without a memo matches an intent without one.
    static func memo(_ memo: StellarMemo, matches want: Intent.Memo?) -> Bool {
        guard let want else { return memo == .none }
        switch memo {
        case .none, .returnHash: return false
        case let .text(bytes): return want.type == "text" && Array(want.value.utf8) == bytes
        case let .id(id): return want.type == "id" && want.value == String(id)
        case let .hash(bytes): return want.type == "hash" && want.value.lowercased() == hex(bytes)
        }
    }

    /// A footprint entry a restore may bring back: the data of an allowlisted contract (a verified launch token or a v2
    /// runtime contract included), or a pinned WASM (the launch token's, or one v2 creates contracts from).
    private func restorable(_ key: StellarLedgerKey, allowed: Set<String>, runtimeHashes: Set<String>) -> Bool {
        switch key {
        case let .contractData(.contract(contract), _, _): return allowed.contains(contract)
        case let .contractCode(hash):
            let code = hex(hash)
            return (!pinned.launchTokenWasmHash.isEmpty && code == pinned.launchTokenWasmHash) || runtimeHashes.contains(code)
        default: return false
        }
    }

    /// Adds every token outflow the user authorizes in one authorization entry, and refuses anything else in it. The
    /// user's authorization moves their tokens, but it also lets a contract act for them in any other way (a Blend
    /// withdrawal to a third party, a creator-fee recipient change), which no outflow shows. So the entry's root must be
    /// the call being judged, byte for byte (InvokeContractArgs ==, as verify.ts compares them), which its own rule
    /// binds, and every node beneath it, at any depth, a spend of the user's own tokens (transfer, burn,
    /// transfer_from or burn_from from the user), counted toward the outflow the intent declares.
    private func walk(_ entry: AuthorizationEntry, call: InvokeContractArgs, outflow: inout Outflow) throws {
        guard case let .contractFn(c) = entry.rootInvocation.function else { throw fail(Self.creation) }
        guard c == call else { throw fail(Self.extraAuth) }
        // The call itself may be a spend (a token send); its rule has checked its arguments.
        if let l = Self.tokenSpends[c.function], c.args.count > l.amount, c.args[l.from].addressString == user, let contract = c.contract.string {
            guard let n = c.args[l.amount].amount else { throw fail(Self.outOfRange) }
            try outflow.add(contract, n)
        }
        for sub in entry.rootInvocation.subInvocations { try walkSpends(sub, outflow: &outflow) }
    }

    private func walkSpends(_ inv: AuthorizedInvocation, outflow: inout Outflow) throws {
        guard case let .contractFn(c) = inv.function, let contract = c.contract.string else { throw fail(Self.creation) }
        guard let l = Self.tokenSpends[c.function], c.args.count == l.arity, c.args[l.from].addressString == user else {
            throw fail(Self.otherAuth)
        }
        guard let n = c.args[l.amount].amount else { throw fail(Self.outOfRange) }
        try outflow.add(contract, n)
        for sub in inv.subInvocations { try walkSpends(sub, outflow: &outflow) }
    }

    /// The Stellar Asset Contract id of a classic asset on this network. An asset whose code Stellar doesn't allow
    /// (`Asset.isCode`) is refused: it names no asset, and `AssetContract.id` can't write it.
    public func sac(_ asset: Asset) throws -> String {
        if case let .credit(code, _) = asset, !Asset.isCode(code) { throw fail(Self.assetCode) }
        return AssetContract.id(asset, network: pinned.network)
    }

    /// Base units written as a decimal string: digits only, within Int64. Anything else is nil.
    public static func units(_ text: String) -> Int64? {
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(text)
    }

    /// Whether `value` is the G… or C… address the user confirmed.
    static func isConfirmed(_ value: SCVal, _ intent: Intent) -> Bool {
        guard let address = value.addressString else { return false }
        return address == intent.to
    }

    /// The minimum the intent quotes for `asset`, or nil when it quotes none.
    static func minimum(_ intent: Intent, for asset: String) -> Int64? {
        guard let text = intent.receive?[asset] else { return nil }
        return units(text)
    }

    /// The user's outflow per asset, in the order the assets first appear (the first one over its cap is the one named).
    struct Outflow {
        private(set) var byAsset: [String: Int64] = [:]
        private var order: [String] = []

        var entries: [(String, Int64)] { order.map { ($0, byAsset[$0]!) } }

        mutating func add(_ asset: String, _ amount: Int64) throws {
            let (sum, overflow) = (byAsset[asset] ?? 0).addingReportingOverflow(amount)
            guard !overflow, amount >= 0 else { throw VerificationFailure(reason: TxVerifier.outOfRange) }
            if byAsset[asset] == nil { order.append(asset) }
            byAsset[asset] = sum
        }
    }
}

// ------------------------------------------------------------------------------------------------------ call rules

extension TxVerifier {
    /// The call rule of each function the app signs (§5.2): what the call's arguments must say for this action. Each was
    /// written from the contract's own signature: contracts/launchpad (the deployed v1 WASM), contracts/launchpad-v2,
    /// contracts/launch-token-v2 and contracts/lp-locker (v2), contracts/disperse, the Soroswap and Aquarius routers'
    /// published ABIs, Blend's pool and SEP-41. A function without a rule is not signed. The pinned Disperse and v2's
    /// singletons have their own rules, every other contract v1's. Same order of checks as verify.ts's rule tables.
    func checkCall(_ call: InvokeContractArgs, intent: Intent, allowed: Set<String>, listed: Set<String>, auth: [AuthorizationEntry], v2: V2Pins?) throws {
        let rules = CallRules(verifier: self, call: call, intent: intent, auth: auth, listed: listed)
        // The rule of the contract's role that takes this function, or none: each rule applies only to the role it was
        // written for, and the executors are never called directly.
        guard let contract = call.contract.string,
              let role = roles(of: contract, v2: v2).first(where: { FeeClass.callClasses[$0]?[call.function] != nil }) else {
            throw VerificationFailure(reason: "Function \(call.function) is not on the allowlist.")
        }
        switch role {
        case "disperse": try rules.disperse()
        case "launchpadV2": try rules.launchpadV2(v2!)
        case "lpLocker": try rules.locker()
        default: try rules.v1(allowed: allowed)
        }
    }

    /// v2's pins (DESIGN-stellar-contracts-v2 §20.1), as PinnedContracts holds them: nil until the deployment's v2 is
    /// pinned, and then every call is judged by v1's rules.
    struct V2Pins {
        let launchpad: String
        let locker: String
        /// The executors a launch's terms may name: the pinned ones (never testnet-qa's qa-exec-fail, finding F4).
        let executors: Set<String>
        let launchTokenWasm: String
        let durations: PinnedDurations
        let maxLaunchFeeStroops: Int64

        /// The pinned runtime WASM hashes: a contract running one of them counts as pinned.
        var runtimeHashes: Set<String> { [launchTokenWasm] }

        init?(_ pinned: PinnedContracts) {
            guard let launchpad = pinned.contracts("launchpadV2").first,
                  let locker = pinned.contracts("lpLocker").first,
                  let launchToken = pinned.runtimeWasmHashes["launchTokenV2"], !launchToken.isEmpty,
                  let durations = pinned.durations else { return nil }
            self.launchpad = launchpad
            self.locker = locker
            executors = Set(pinned.contracts("execSoroswap") + pinned.contracts("execAquarius"))
            launchTokenWasm = launchToken
            self.durations = durations
            maxLaunchFeeStroops = pinned.maxLaunchFeeStroops
        }
    }

    /// Contract structs as their ScVal maps name their fields (contracts/launchpad-v2/src/storage.rs,
    /// contracts/common/src/types.rs). A struct is read only when it has exactly these fields.
    static let launchParams = [
        "quote", "name", "symbol", "uri", "creator_fee_bps", "venue", "holder_sharing", "creator_fee_recipient", "snipe_exempt",
        "initial_buy", "min_tokens_out", "nonce",
    ]
    static let launchTermsFields = [
        "supply", "fee_bps", "protocol_share_bps", "max_creator_fee_bps", "snipe_schedule", "snipe_step_secs", "launch_fee",
        "fee_asset", "quote", "phantom", "threshold", "venue", "fallback", "venue_locked", "locker", "token_wasm_hash", "durations",
    ]
    static let venueInfo = ["id", "kind", "executor", "params", "enabled"]
    /// contracts/disperse/src/lib.rs Payout.
    static let payoutFields = ["to", "amount"]

    /// A contract struct's fields by name, compared as bytes (Swift's `==` on text would also match another Unicode
    /// normalization of a name).
    struct Fields {
        let byName: [[UInt8]: SCVal]
        subscript(_ name: String) -> SCVal? { byName[Array(name.utf8)] }

        /// A struct (a map with symbol keys) that has exactly the fields `names`; nil for anything else.
        init?(_ value: SCVal?, _ names: [String]) {
            guard let value, case let .map(entries?) = value else { return nil }
            var byName: [[UInt8]: SCVal] = [:]
            for (key, field) in entries {
                guard case let .symbol(name) = key, byName[Array(name.utf8)] == nil else { return nil }
                byName[Array(name.utf8)] = field
            }
            guard byName.count == names.count, names.allSatisfy({ byName[Array($0.utf8)] != nil }) else { return nil }
            self.byName = byName
        }
    }

    /// The rules of one call, with what they read: the call, the intent and the operation's authorizations.
    struct CallRules {
        let verifier: TxVerifier
        let call: InvokeContractArgs
        let intent: Intent
        let auth: [AuthorizationEntry]
        /// The allowlist: pinned contracts, verified launch tokens and v2 runtime contracts with a pinned WASM.
        let listed: Set<String>

        var args: [SCVal] { call.args }
        var user: String { verifier.user }
        private func fail(_ reason: String) -> VerificationFailure { VerificationFailure(reason: reason) }

        func arity(_ n: Int) throws { guard args.count == n else { throw fail(TxVerifier.arguments) } }
        func actsForUser(_ indices: Int...) throws {
            for i in indices where args[i].addressString != user { throw fail(TxVerifier.forAnother) }
        }
        @discardableResult
        func address(_ i: Int) throws -> String {
            guard let a = args[i].addressString else { throw fail(TxVerifier.arguments) }
            return a
        }
        /// The call's minimum is positive and at least the intent's quote: a minimum of 0 protects nothing, whatever
        /// the intent says.
        func atLeast(_ min: Int64?, _ quoted: Int64?) throws {
            guard let min else { throw fail(TxVerifier.arguments) }
            guard min > 0 else { throw fail(TxVerifier.noMinimum) }
            guard let quoted, min >= quoted else { throw fail(TxVerifier.belowMinimum) }
        }
        /// A swap's tokens (a Soroswap path, an Aquarius chain's hops) run their code inside the user's swap, so each
        /// must be on the allowlist; only the token sold, when the intent spends it, and the token bought, when the
        /// intent quotes its minimum, may be outside it (the user's own choice, which the phone binds to its form).
        func routeListed(_ tokens: [String], sold: String, bought: String) throws {
            var ends: Set<String> = []
            if intent.spend[sold] != nil { ends.insert(sold) }
            if intent.receive?[bought] != nil { ends.insert(bought) }
            for t in tokens where !listed.contains(t) && !ends.contains(t) { throw fail(TxVerifier.route) }
        }
        /// A display field of the intent, when it has it.
        func shown(_ key: String) -> StellarJSON? { intent.display?[key] }
        /// A displayed whole number equal to the call's `n`.
        func sameNumber(_ value: StellarJSON?, _ n: Int64?) -> Bool {
            guard case let .number(d)? = value, let n, d.rounded() == d, abs(d) <= 9_007_199_254_740_991 else { return false }
            return Int64(d) == n
        }
        /// The intent's one quoted minimum, for a call whose output asset isn't among its arguments.
        var soleMinimum: Int64? { intent.receive.flatMap { $0.count == 1 ? $0.values.first.flatMap(TxVerifier.units) : nil } }
        /// A call anyone may make needs nobody's authorization: it must carry none of the user's (§20.4).
        func anyone() throws { guard auth.isEmpty else { throw fail(TxVerifier.anyone) } }
        /// A claim pays the user and takes nothing: its intent declares no spend (§20.4).
        func spendsNothing() throws { guard intent.spend.isEmpty else { throw fail(TxVerifier.claimSpends) } }
        /// The intent declares at least `amount` of `asset`, with the reasons the outflow check gives.
        func declares(_ asset: String, _ amount: Int64) throws {
            guard let capText = intent.spend[asset] else { throw fail("The transaction spends an asset this action doesn't declare (\(asset)).") }
            guard let cap = TxVerifier.units(capText), amount <= cap else { throw fail("The transaction spends more than this action declares (\(asset)).") }
        }
        /// A call anyone may make, of one address: a launch token or a pool.
        func byAnyone() throws {
            try arity(1)
            try address(0)
            try anyone()
        }

        /// The token transfers from the user inside the authorization of the call itself, in the order the call makes
        /// them.
        func ownTransfers() -> [(token: String?, to: String?, amount: Int64?)] {
            var out: [(token: String?, to: String?, amount: Int64?)] = []
            func walk(_ inv: AuthorizedInvocation) {
                if case let .contractFn(c) = inv.function, c.function == "transfer", c.args.count == 3, c.args[0].addressString == user {
                    out.append((c.contract.string, c.args[1].addressString, c.args[2].amount))
                }
                inv.subInvocations.forEach(walk)
            }
            for entry in auth where entry.rootInvocation.function == .contractFn(call) { walk(entry.rootInvocation) }
            return out
        }

        // ------------------------------------------------------------------------------------------ v1 and the rest

        func v1(allowed: Set<String>) throws {
            switch call.function {
            case "transfer":
                // SEP-41 / SAC transfer(from, to, amount): a send, to the address the user confirmed.
                try arity(3)
                try actsForUser(0)
                guard TxVerifier.isConfirmed(args[1], intent) else { throw fail(TxVerifier.destination) }
            case "swap_exact_tokens_for_tokens":
                // Soroswap router swap_exact_tokens_for_tokens(amount_in, amount_out_min, path, to, deadline).
                try arity(5)
                guard args[3].addressString == user else { throw fail("Swap output goes to another account.") }
                guard case let .vec(path?) = args[2], !path.isEmpty else { throw fail(TxVerifier.arguments) }
                let tokens = path.compactMap(\.addressString)
                guard tokens.count == path.count, let out = tokens.last else { throw fail(TxVerifier.arguments) }
                try routeListed(tokens, sold: tokens[0], bought: out)
                try atLeast(args[1].amount, TxVerifier.minimum(intent, for: out))
            case "swap_chained":
                // Aquarius router swap_chained(user, swaps_chain, token_in, in_amount, out_min); each hop is
                // (tokens, pool_index, token_out), so the last hop's token_out is what the user receives.
                try arity(5)
                try actsForUser(0)
                guard case let .vec(chain?) = args[1], !chain.isEmpty, let tokenIn = args[2].addressString else { throw fail(TxVerifier.arguments) }
                var tokens = [tokenIn]
                var bought: String?
                for h in chain {
                    guard case let .vec(hop?) = h, hop.count == 3, case let .vec(pair?) = hop[0], let out = hop[2].addressString else {
                        throw fail(TxVerifier.arguments)
                    }
                    let pairTokens = pair.compactMap(\.addressString)
                    guard pairTokens.count == pair.count else { throw fail(TxVerifier.arguments) }
                    tokens += pairTokens + [out]
                    bought = out
                }
                guard let out = bought else { throw fail(TxVerifier.arguments) }
                try routeListed(tokens, sold: tokenIn, bought: out)
                try atLeast(args[4].amount, TxVerifier.minimum(intent, for: out))
            case "launch":
                // Launchpad launch(creator, quote, name, symbol, uri, creator_fee_bps, initial_buy, min_tokens_out).
                // Refused once v2 is pinned: new launches are v2's, whose rule binds what the user typed; v1's launches
                // keep trading and claiming.
                guard V2Pins(verifier.pinned) == nil else { throw fail(TxVerifier.v1Closed) }
                try arity(8)
                try actsForUser(0)
            case "buy":
                try buy()
            case "sell":
                try sell()
            case "graduate", "claim_creator_fees":
                // Launchpad graduate(token) and claim_creator_fees(token): anyone may call them, and they pay only the
                // launch's own creator, pair and treasury, never from the caller.
                try arity(1)
                try address(0)
            case "submit":
                // Blend pool submit(from, spender, to, requests): only what the app offers, deposits and withdrawals, never
                // a borrow (a debt in the user's name) or anything else.
                try arity(4)
                try actsForUser(0, 1, 2)
                guard let requests = TxVerifier.blendSubmitRequests(args[3]), !requests.isEmpty,
                      requests.allSatisfy({ $0.type == TxVerifier.blendSupply || $0.type == TxVerifier.blendWithdraw }) else {
                    throw fail(TxVerifier.blendRequests)
                }
                try withdrawsAsShown(requests)
            case "claim":
                // Launch token v2 claim(holder): the holder's rewards in the quote and the token, paid to the holder.
                try arity(1)
                try actsForUser(0)
                try spendsNothing()
            default:
                throw fail("Function \(call.function) is not on the allowlist.")
            }
        }

        /// A Blend withdrawal asks for what the review shows (verify.ts `withdrawsAsShown` is the same rule): every
        /// withdrawal request names an asset the intent receives, for an amount above 0, and the withdrawal requests of
        /// each asset the intent receives ask, together, for at least the minimum it shows for that asset. Blend takes no
        /// minimum of its own: it pays a withdrawal request in full, or the whole supply when the request is larger, so
        /// the request is what binds the review's minimum. A request of 1 stroop, or of another asset in the user's
        /// position, under a review that shows the amount, is refused; so is an intent that shows a receive no request
        /// asks for. A deposit's intent receives nothing, and its requests ask for nothing here (what it spends is the
        /// outflow its authorization holds). The assets are compared as bytes, as verify.ts compares them (Swift's `==`
        /// on text would also match another Unicode normalization of a key).
        func withdrawsAsShown(_ requests: [TxVerifier.BlendRequest]) throws {
            var receive: [[UInt8]: String] = [:]
            for (asset, amount) in intent.receive ?? [:] { receive[Array(asset.utf8)] = amount }
            var asked: [[UInt8]: Int64] = [:]
            for r in requests where r.type == TxVerifier.blendWithdraw {
                guard let asset = r.asset, let amount = r.amount, amount > 0 else { throw fail(TxVerifier.arguments) }
                let key = Array(asset.utf8)
                guard receive[key] != nil else { throw fail(TxVerifier.withdrawAsset) }
                let (sum, overflow) = (asked[key] ?? 0).addingReportingOverflow(amount)
                guard !overflow else { throw fail(TxVerifier.outOfRange) }
                asked[key] = sum
            }
            for (key, text) in receive {
                guard let min = TxVerifier.units(text), (asked[key] ?? 0) >= min else { throw fail(TxVerifier.belowMinimum) }
            }
        }

        /// Launchpad buy(buyer, token, quote_in, min_tokens_out), v1 and v2.
        func buy() throws {
            try arity(4)
            try actsForUser(0)
            let token = try address(1)
            try atLeast(args[3].amount, TxVerifier.minimum(intent, for: token))
        }

        /// Launchpad sell(seller, token, tokens_in, min_quote_out), v1 and v2: the quote asset isn't an argument, so the
        /// intent quotes exactly one minimum.
        func sell() throws {
            try arity(4)
            try actsForUser(0)
            try address(1)
            try atLeast(args[3].amount, soleMinimum)
        }

        // ------------------------------------------------------------------------------------------ launchpad-v2

        /// launchpad-v2's functions (contracts/launchpad-v2/src/lib.rs). buy and sell keep v1's arguments and rules.
        func launchpadV2(_ v2: V2Pins) throws {
            switch call.function {
            case "launch": try launchV2(v2)
            case "buy": try buy()
            case "sell": try sell()
            case "refund":
                // refund(holder, token, tokens_in): the holder's own tokens are burned, and the intent declares the burn.
                try arity(3)
                try actsForUser(0)
                let token = try address(1)
                guard let tokens = args[2].amount, tokens > 0 else { throw fail(TxVerifier.arguments) }
                try declares(token, tokens)
            case "graduate", "graduate_fallback", "mark_stuck", "rescue", "claim_creator_fees", "execute_recipient_change":
                try byAnyone()
            case "claim_owed":
                // claim_owed(account, asset): anyone may pay an account what recipient changes left it; the app asks for
                // the user's.
                try arity(2)
                try actsForUser(0)
                try address(1)
                try spendsNothing()
                try anyone()
            case "transfer_creator_fee_recipient":
                // transfer_creator_fee_recipient(token, new): the current recipient hands the fees to the address the
                // user confirmed.
                try arity(2)
                try address(0)
                guard TxVerifier.isConfirmed(args[1], intent) else { throw fail(TxVerifier.destination) }
            case "cancel_recipient_change":
                // cancel_recipient_change(token, caller): the current recipient's veto, as the user.
                try arity(2)
                try actsForUser(1)
                try address(0)
            default:
                throw fail("Function \(call.function) is not on the allowlist.")
            }
        }

        /// launch(creator, p: LaunchParams, expected: LaunchTerms): the terms are this app's pins, and the creator pays
        /// exactly their fee, at most the pinned bound, to the launchpad (§20.4, decision O6, finding F18).
        func launchV2(_ v2: V2Pins) throws {
            try arity(3)
            try actsForUser(0)
            let p = Fields(args[1], TxVerifier.launchParams)
            let t = Fields(args[2], TxVerifier.launchTermsFields)
            let venue = Fields(t?["venue"], TxVerifier.venueInfo)
            let fallback = Fields(t?["fallback"], TxVerifier.venueInfo)
            guard let p, let t, let venue, let fallback, let fee = t["launch_fee"]?.amount, fee >= 0,
                  let initialBuy = p["initial_buy"]?.amount, let minOut = p["min_tokens_out"]?.amount else {
                throw fail(TxVerifier.arguments)
            }
            guard TxVerifier.isTicker(p["symbol"]) else { throw fail(TxVerifier.ticker) }
            for v in [venue, fallback] {
                guard let executor = v["executor"]?.addressString, v2.executors.contains(executor) else { throw fail(TxVerifier.launchVenue) }
            }
            let xlm = try verifier.sac(.native)
            let pinnedTerms = t["locker"]?.addressString == v2.locker
                && TxVerifier.hash32(t["token_wasm_hash"]) == v2.launchTokenWasm
                && TxVerifier.sameDurations(t["durations"], v2.durations.launch.fields)
                && t["fee_asset"]?.addressString == xlm
            guard pinnedTerms else { throw fail(TxVerifier.launchTerms) }
            guard fee <= v2.maxLaunchFeeStroops else { throw fail(TxVerifier.launchFeeLimit) }
            // The fee is the first XLM the launch takes; anything else it takes (the initial buy) goes to the launchpad
            // too.
            let launchpad = call.contract.string
            let transfers = ownTransfers()
            let feeAt = fee > 0 ? transfers.firstIndex(where: { $0.token == xlm }) : nil
            if fee > 0 {
                guard let feeAt else { throw fail(TxVerifier.launchFeeAmount) }
                guard transfers[feeAt].to == launchpad else { throw fail(TxVerifier.launchFeeTo) }
                guard transfers[feeAt].amount == fee else { throw fail(TxVerifier.launchFeeAmount) }
            }
            for (i, x) in transfers.enumerated() where i != feeAt && x.to != launchpad { throw fail(TxVerifier.destination) }
            if initialBuy > 0 { try atLeast(minOut, soleMinimum) }
            // What the user chose: the creator fees go to the address they confirmed (intent.to), or to themselves when
            // it is absent, for the launch's whole life; the displayed exemptions, creator fee and sharing are the
            // call's.
            let recipient = p["creator_fee_recipient"]
            let isVoid = recipient == .void
            let recipientOK: Bool
            if let to = intent.to {
                recipientOK = !isVoid && recipient?.addressString == to
            } else {
                recipientOK = isVoid || recipient?.addressString == user
            }
            guard recipientOK, case let .string(shownRecipient)? = shown("recipient"),
                  shownRecipient.utf8.elementsEqual((intent.to ?? user).utf8) else { throw fail(TxVerifier.launchRecipient) }
            var exemptShown: [String]?
            if case let .string(list)? = shown("snipeExempt") {
                exemptShown = list.isEmpty ? [] : list.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            }
            var settingsOK = false
            if case let .vec(exempt?)? = p["snipe_exempt"], let exemptShown, exempt.count == exemptShown.count,
               zip(exempt, exemptShown).allSatisfy({ value, address in value.addressString?.utf8.elementsEqual(address.utf8) ?? false }),
               sameNumber(shown("creatorFeeBps"), p["creator_fee_bps"]?.amount),
               case let .bool(sharing)? = p["holder_sharing"], case let .bool(sharingShown)? = shown("holderSharing"), sharing == sharingShown {
                settingsOK = true
            }
            guard settingsOK else { throw fail(TxVerifier.launchSettings) }
        }

        // ------------------------------------------------------------------------------------------ disperse

        /// Disperse's function (contracts/disperse/src/lib.rs): disperse(from, token, payouts: Vec<Payout{to, amount}>).
        /// The user pays the payouts they confirmed, in order, and authorizes exactly one transfer of the token per
        /// payout, to its address and of its amount, with nothing beneath it.
        func disperse() throws {
            guard call.function == "disperse" else { throw fail("Function \(call.function) is not on the allowlist.") }
            try arity(3)
            try actsForUser(0)
            let token = try address(1)
            guard case let .vec(list?) = args[2], !list.isEmpty else { throw fail(TxVerifier.arguments) }
            var payouts: [(to: String, amount: Int64)] = []
            for item in list {
                guard let p = Fields(item, TxVerifier.payoutFields), let to = p["to"]?.addressString, let amount = p["amount"]?.amount, amount > 0 else {
                    throw fail(TxVerifier.arguments)
                }
                guard to != token, to != call.contract.string else { throw fail(TxVerifier.payoutLost) }
                payouts.append((to, amount))
            }
            guard let confirmed = intent.payouts, confirmed.count == payouts.count else { throw fail(TxVerifier.payouts) }
            // The total, or nil once it is past Int64: above anything an intent can declare.
            var total: Int64? = 0
            for (p, want) in zip(payouts, confirmed) {
                guard want.to.utf8.elementsEqual(p.to.utf8), TxVerifier.units(want.amount) == p.amount else { throw fail(TxVerifier.payouts) }
                if let sum = total {
                    let (next, overflow) = sum.addingReportingOverflow(p.amount)
                    total = overflow ? nil : next
                }
            }
            // The call's own authorization, once, and beneath it one transfer per payout and nothing else.
            let own = auth.filter { $0.rootInvocation.function == .contractFn(call) }
            guard own.count == 1, own[0].rootInvocation.subInvocations.count == payouts.count else { throw fail(TxVerifier.payoutAuth) }
            for (sub, p) in zip(own[0].rootInvocation.subInvocations, payouts) {
                guard case let .contractFn(c) = sub.function, sub.subInvocations.isEmpty, c.contract.string == token, c.function == "transfer",
                      c.args.count == 3, c.args[0].addressString == user, c.args[1].addressString == p.to, c.args[2].amount == p.amount else {
                    throw fail(TxVerifier.payoutAuth)
                }
            }
            guard let total else {
                guard intent.spend[token] != nil else { throw fail("The transaction spends an asset this action doesn't declare (\(token)).") }
                throw fail("The transaction spends more than this action declares (\(token)).")
            }
            try declares(token, total)
        }

        // ------------------------------------------------------------------------------------------ lp-locker

        /// lp-locker's functions (contracts/lp-locker/src/lib.rs): harvest(pool), once per interval, by anyone.
        func locker() throws {
            switch call.function {
            case "harvest": try byAnyone()
            default: throw fail("Function \(call.function) is not on the allowlist.")
            }
        }
    }

    /// A durations struct (u64 seconds, these fields) equal, field by field, to the pinned values.
    static func sameDurations(_ value: SCVal?, _ pinned: [(String, UInt64)]) -> Bool {
        guard let got = Fields(value, pinned.map(\.0)) else { return false }
        return pinned.allSatisfy { name, secs in
            if case let .u64(v)? = got[name] { return v == secs }
            return false
        }
    }

    /// 32 bytes as lowercase hex (a WASM hash); nil for any other value.
    static func hash32(_ value: SCVal?) -> String? {
        guard case let .bytes(b)? = value, b.count == 32 else { return nil }
        return hex(b)
    }

    /// A launch's ticker: 2 to 10 ASCII letters or digits, as the contracts take it (Soroswap reads a pair's
    /// symbols as UTF-8).
    static func isTicker(_ value: SCVal?) -> Bool {
        guard case let .string(text)? = value else { return false }
        let bytes = Array(text.utf8)
        return (2...10).contains(bytes.count) && bytes.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
    }

}

/// Lowercase hex.
func hex(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

/// Deterministic Stellar Asset Contract ids: sha256(HashIDPreimage{ENVELOPE_TYPE_CONTRACT_ID, networkID, fromAsset}).
public enum AssetContract {
    /// The id of `asset`'s contract. A credit asset's code must be one Stellar allows (`Asset.isCode`): its caller checks
    /// first, as `TxVerifier.sac` and `LiteStore.assetContract` do, since a code over 12 bytes can't be written.
    public static func id(_ asset: Asset, network: StellarNetwork) -> String {
        var w = XDRWriter()
        w.uint32(8) // HashIDPreimage: ENVELOPE_TYPE_CONTRACT_ID
        w.raw(network.networkID)
        w.uint32(1) // CONTRACT_ID_PREIMAGE_FROM_ASSET
        switch asset {
        case .native: w.uint32(0)
        case let .credit(code, issuer):
            let bytes = Array(code.utf8)
            let width = bytes.count <= 4 ? 4 : 12
            w.uint32(bytes.count <= 4 ? 1 : 2)
            w.raw(bytes + [UInt8](repeating: 0, count: width - bytes.count))
            w.uint32(0)
            w.raw((try? StrKey.decode(.accountID, issuer)) ?? [])
        }
        return StrKey.contractID(Array(SHA256Bridge.hash(w.bytes)))
    }
}

private extension PinnedDurations.Launch {
    /// The fields as dyor_common::LaunchDurations names them, in its order.
    var fields: [(String, UInt64)] {
        [
            ("grace", grace), ("fallback_delay", fallbackDelay), ("rescue_admin", rescueAdmin), ("rescue_public", rescuePublic),
            ("locked_fallback", lockedFallback), ("takeover_delay", takeoverDelay), ("takeover_window", takeoverWindow),
            ("timelock", timelock), ("timelock_window", timelockWindow), ("harvest_interval", harvestInterval),
        ]
    }
}
