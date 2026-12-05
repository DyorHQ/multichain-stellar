import Crypto
import Foundation

public struct StellarNetwork: Equatable, Hashable, Sendable {
    public let name: String
    public let passphrase: String

    public static let testnet = StellarNetwork(name: "testnet", passphrase: "Test SDF Network ; September 2015")
    public static let mainnet = StellarNetwork(name: "mainnet", passphrase: "Public Global Stellar Network ; September 2015")

    /// sha256(passphrase): the network id every signature commits to.
    public var networkID: [UInt8] { Array(SHA256.hash(data: Data(passphrase.utf8))) }
}

/// What a user-paid transaction calls, which decides its fee ceiling (docs/DESIGN-stellar-native.md §2.4): read from the
/// transaction itself, never from the server's step kind, per call (the contract's role and the function), so a launch's
/// buy isn't held to its creation's ceiling, nor a Blend withdrawal to a deposit's. verify.ts `FeeClass` is the same list.
public enum FeeClass: String, CaseIterable, Hashable, Sendable {
    case classic, token, swap, aquarius, earnDeposit, earnWithdraw, launchCreate, launchTrade, launchGraduate, launchHarvest, launchClaim,
         disperse, restore

    /// The functions each role's contracts may be called with, and each call's class (verify.ts `CALL_CLASSES` is the same
    /// table): a rule applies only to the role it was written for. The roles are the pins', and two the app recognises
    /// rather than pins: `launchToken` (a v1 launch token, verified by its WASM) and v2's runtime contracts by the name of
    /// their pinned WASM hash (`launchTokenV2`). The executors are never called directly: they have no functions here. A
    /// Blend `submit` that only withdraws is `earnWithdraw` (`TxVerifier.feeClass` reads its requests).
    public static let callClasses: [String: [String: FeeClass]] = [
        "token": ["transfer": .token],
        "launchToken": ["transfer": .token],
        "launchTokenV2": ["transfer": .token, "claim": .launchClaim],
        "soroswapRouter": ["swap_exact_tokens_for_tokens": .swap],
        "aquariusRouter": ["swap_chained": .aquarius],
        "blendPool": ["submit": .earnDeposit],
        "launchpad": ["launch": .launchCreate, "buy": .launchTrade, "sell": .launchTrade, "graduate": .launchGraduate, "claim_creator_fees": .launchClaim],
        "launchpadV2": [
            "launch": .launchCreate, "buy": .launchTrade, "sell": .launchTrade, "refund": .launchTrade,
            "graduate": .launchGraduate, "graduate_fallback": .launchGraduate,
            "mark_stuck": .launchClaim, "rescue": .launchClaim, "claim_creator_fees": .launchClaim, "claim_owed": .launchClaim,
            "execute_recipient_change": .launchClaim, "transfer_creator_fee_recipient": .launchClaim, "cancel_recipient_change": .launchClaim,
        ],
        "lpLocker": ["harvest": .launchHarvest],
        "disperse": ["disperse": .disperse],
    ]

    /// The roles that exist only once v2 is pinned: without v2's pins, a contract of one of them is no call target.
    public static let v2OnlyRoles: Set<String> = ["launchpadV2", "lpLocker", "execSoroswap", "execAquarius", "launchTokenV2"]

    /// Every step kind the server builds, with the class its transaction calls (verify.ts `STEP_KIND_CLASSES` is the same
    /// table). Exact: a kind not listed has no class.
    public static let stepKinds: [String: FeeClass] = [
        "payment": .classic, "trust": .classic, "activate": .classic, "swap_sdex": .classic, "limit_order": .classic,
        "payment_token": .token,
        "swap_soroswap": .swap, "swap_aquarius": .aquarius,
        "blend_submit_deposit": .earnDeposit, "blend_submit_withdraw": .earnWithdraw,
        "launch_create": .launchCreate, "launch_v2_create": .launchCreate,
        "launch_buy": .launchTrade, "launch_sell": .launchTrade, "launch_v2_buy": .launchTrade, "launch_v2_sell": .launchTrade,
        "launch_v2_refund": .launchTrade,
        "launch_graduate": .launchGraduate, "launch_v2_graduate": .launchGraduate, "launch_v2_graduate_fallback": .launchGraduate,
        "launch_v2_harvest": .launchHarvest,
        "launch_claim": .launchClaim, "launch_v2_mark_stuck": .launchClaim, "launch_v2_rescue": .launchClaim, "launch_v2_claim": .launchClaim,
        "launch_v2_claim_owed": .launchClaim, "launch_v2_claim_rewards": .launchClaim, "launch_v2_recipient_transfer": .launchClaim,
        "launch_v2_recipient_cancel": .launchClaim, "launch_v2_recipient_execute": .launchClaim,
        "disperse": .disperse, "restore": .restore,
    ]

    /// The class a step kind's transaction calls (`stepKinds`): what an unbuilt step will be, by the server's word,
    /// before its transaction exists. Once built, the transaction itself decides. Nil for a kind the table doesn't list:
    /// such a step is refused, never classed.
    public static func of(stepKind kind: String) -> FeeClass? { stepKinds[kind] }
}

/// A fee class's ceiling for a user-paid transaction, in stroops: its whole fee, and the resource fee it declares.
public struct FeeCap: Equatable, Hashable, Sendable {
    public let maxFee: Int64
    public let maxResourceFee: Int64

    public init(maxFee: Int64, maxResourceFee: Int64) {
        self.maxFee = maxFee
        self.maxResourceFee = maxResourceFee
    }
}

/// The most a transaction may declare, in stroops (docs/DESIGN-stellar-parity.md §4.2; docs/DESIGN-stellar-native.md
/// §2.4). Pinned, because a cap the server served couldn't bound the server. Generated with the contracts from
/// networks.ts's `feePolicy`. The user pays their own network fees: where the network has user fee ceilings
/// (`userCeilings`: mainnet), a user-paid transaction declares at most its fee class's ceiling (`caps`), near the
/// legitimate worst case of that kind of call, and one plan's user-paid steps at most `planMaxFee` together, so one
/// approval can't sign many transactions at the most each may declare. Without them (testnet), a user-paid step is
/// checked for what it calls, never for its fee. A step DyorHQ's fee-bump pays (a setup trustline, a starter swap)
/// declares 0, and `maxFee` bounds the resource fee it may ask its payer for, everywhere.
public struct FeePolicy: Equatable, Hashable, Sendable {
    /// With user fee ceilings (mainnet), the most any transaction may declare (`tx.fee`); without them (testnet), a
    /// user-paid step is checked for what it calls, not held to it. Everywhere, the most a sponsored step's resource fee
    /// may be, and the bound of `activationMaxFee`.
    public let maxFee: Int64
    /// With user fee ceilings (mainnet), the most a user-paid transaction may bid for inclusion, per operation: a
    /// classic transaction's whole fee, a Soroban transaction's fee above its resource fee. Without them (testnet), none.
    public let maxInclusionFeePerOp: Int64
    /// With user fee ceilings (mainnet), a user-paid transaction's ceiling by what it calls; a class without one is
    /// bounded by `maxFee` alone.
    public let caps: [FeeClass: FeeCap]
    /// With user fee ceilings (mainnet), the most one plan's user-paid steps may declare together.
    public let planMaxFee: Int64
    /// The most the sponsor's own account activation may declare (four operations of DyorHQ's): held to this alone, not
    /// to a user's classic ceiling nor to the inclusion cap per operation.
    public let activationMaxFee: Int64
    /// Spendable XLM, in stroops, below which a mainnet account's swap of USDC into XLM may be DyorHQ's starter swap
    /// (networks.ts `starterThreshold`), before the phone binds a starter swap's built step to the quote's SDEX minimum
    /// (`LiteStore.isStarterSwap`). The spendable XLM is the phone's own read of the account's ledger entry through the
    /// pinned RPC, at `baseReserve` (`ContractInspector.reserve(of:pinned:)`), never the server's account view. 0 binds
    /// none.
    public let starterThreshold: Int64
    /// The network's base reserve, in stroops (networks.ts `baseReserve`): what the phone's own read of an account's
    /// entry counts its reserves at. 0 when not pinned: no account read is then trusted for a starter.
    public let baseReserve: Int64
    /// Whether user-paid transactions have fee ceilings (networks.ts `userCaps` set: mainnet). False (testnet): no
    /// `maxFee`, class ceiling, inclusion cap or `planMaxFee` applies to a user-paid step, and no step built during the
    /// run is held to the fee the review priced it at; the sponsor's limits hold either way.
    public let userCeilings: Bool

    public init(maxFee: Int64, maxInclusionFeePerOp: Int64, caps: [FeeClass: FeeCap] = [:], planMaxFee: Int64? = nil, activationMaxFee: Int64? = nil,
                starterThreshold: Int64 = 0, baseReserve: Int64 = 0, userCeilings: Bool = true) {
        self.maxFee = maxFee
        self.maxInclusionFeePerOp = maxInclusionFeePerOp
        self.caps = caps
        self.planMaxFee = planMaxFee ?? .max
        self.activationMaxFee = min(activationMaxFee ?? maxFee, maxFee)
        self.starterThreshold = starterThreshold
        self.baseReserve = baseReserve
        self.userCeilings = userCeilings
    }

    /// `class`'s ceiling for a user-paid transaction: its own, within `maxFee`.
    public func cap(_ feeClass: FeeClass) -> FeeCap {
        let own = caps[feeClass]
        return FeeCap(maxFee: min(own?.maxFee ?? maxFee, maxFee), maxResourceFee: min(own?.maxResourceFee ?? maxFee, maxFee))
    }

    /// The most any one user-paid step may declare: the highest class ceiling (an unbuilt step's class isn't known yet).
    public var maxUserFee: Int64 {
        FeeClass.allCases.map { cap($0).maxFee }.max() ?? maxFee
    }

    /// Testnet's policy, as gen-pinned.ts writes it into PinnedContracts.testnet (no user fee ceilings). No pins fall
    /// back to it: PinnedContracts takes its policy by name, so pins built without one don't build.
    public static var standard: FeePolicy { PinnedContracts.testnet.feePolicy }
}

/// A v2 deployment's durations, in seconds (dyor_common::LaunchDurations; docs/DESIGN-stellar-contracts-v2.md §4,
/// §14.3). A launch's terms carry them, and the verifier holds them to these pins, so a server can't bind other
/// timings (§20.4). Generated with the contracts from the deployment file.
public struct PinnedDurations: Equatable, Hashable, Sendable {
    /// launchpad-v2's durations.
    public struct Launch: Equatable, Hashable, Sendable {
        public let grace: UInt64
        /// After `stuck_since`, how long only the creator's venue may be retried before `graduate_fallback` (F14).
        public let fallbackDelay: UInt64
        public let rescueAdmin: UInt64
        public let rescuePublic: UInt64
        public let lockedFallback: UInt64
        public let takeoverDelay: UInt64
        public let takeoverWindow: UInt64
        public let timelock: UInt64
        public let timelockWindow: UInt64
        /// The LP locker's harvest interval (F6).
        public let harvestInterval: UInt64

        public init(
            grace: UInt64, fallbackDelay: UInt64, rescueAdmin: UInt64, rescuePublic: UInt64, lockedFallback: UInt64,
            takeoverDelay: UInt64, takeoverWindow: UInt64, timelock: UInt64, timelockWindow: UInt64, harvestInterval: UInt64
        ) {
            self.grace = grace
            self.fallbackDelay = fallbackDelay
            self.rescueAdmin = rescueAdmin
            self.rescuePublic = rescuePublic
            self.lockedFallback = lockedFallback
            self.takeoverDelay = takeoverDelay
            self.takeoverWindow = takeoverWindow
            self.timelock = timelock
            self.timelockWindow = timelockWindow
            self.harvestInterval = harvestInterval
        }
    }

    public let launch: Launch

    public init(launch: Launch) {
        self.launch = launch
    }
}

/// The contracts this build will sign calls to, by role. Generated per deployment (PinnedContracts+Testnet.swift);
/// a server can't add to it. Launch tokens are created at runtime, so they are recognised by their WASM hash. Once the
/// deployment's v2 file exists it also pins v2's roles (launchpadV2, lpLocker, execSoroswap, execAquarius where the
/// deployment has it, and disperse once it is deployed), the runtime contract's WASM hash and the durations.
/// testnet-qa's test contract (qa-exec-fail) is never pinned, in any build.
public struct PinnedContracts: Equatable, Sendable {
    public let network: StellarNetwork
    /// The DyorHQ sponsor account: the only other account allowed to appear in a transaction, and only in an account's
    /// activation (as the creator of the account and the sponsor of its reserves), never as a sender.
    public let sponsor: String
    /// v1's launch token.
    public let launchTokenWasmHash: String
    public let roles: [String: [String]]
    /// The asset contract (its SAC) of the one trustline DyorHQ's setup adds: the network's USDC, from the deployment's
    /// network config at build time, never from the server's answer. The setup may enable it and nothing else. It has
    /// no default, so pins made without it don't build; empty (tests' pins) lets a setup enable nothing.
    public let setupAsset: String
    /// The fee caps every transaction is checked against before it is signed. It has no default: pins built without
    /// naming a policy don't build, so a missing policy can never fall back to one without user fee ceilings
    /// (testnet's), on mainnet or anywhere else.
    public let feePolicy: FeePolicy
    /// The keyless Stellar RPC the phone reads contracts from (launch tokens' code, activation). A different RPC in the
    /// server's config is ignored (§5.5).
    public let rpcURL: URL
    /// The WASM hashes of the contracts v2 creates at runtime, by role (`launchTokenV2`): they have no fixed address,
    /// so the phone recognises them by hash. Empty until v2 is pinned.
    public let runtimeWasmHashes: [String: String]
    /// The v2 deployment's durations; nil until v2 is pinned.
    public let durations: PinnedDurations?
    /// The most a v2 launch's fee may be, in stroops. The verifier refuses terms that state a higher `launch_fee`, so a
    /// server can't make the phone sign a larger fee than the owner set (decision O6, F18).
    public let maxLaunchFeeStroops: Int64

    public init(
        network: StellarNetwork,
        sponsor: String,
        launchTokenWasmHash: String,
        roles: [String: [String]],
        setupAsset: String,
        feePolicy: FeePolicy,
        rpcURL: URL = PinnedContracts.testnetRPC,
        runtimeWasmHashes: [String: String] = [:],
        durations: PinnedDurations? = nil,
        maxLaunchFeeStroops: Int64 = PinnedContracts.standardMaxLaunchFeeStroops
    ) {
        self.network = network
        self.sponsor = sponsor
        self.launchTokenWasmHash = launchTokenWasmHash
        self.roles = roles
        self.setupAsset = setupAsset
        self.feePolicy = feePolicy
        self.rpcURL = rpcURL
        self.runtimeWasmHashes = runtimeWasmHashes
        self.durations = durations
        self.maxLaunchFeeStroops = maxLaunchFeeStroops
    }

    /// The Stellar Development Foundation's public testnet RPC.
    public static let testnetRPC = URL(string: "https://soroban-testnet.stellar.org")!

    /// 10 XLM, the launch fee on testnet and mainnet (decision O6).
    public static let standardMaxLaunchFeeStroops: Int64 = 100_000_000

    public var allContracts: Set<String> { Set(roles.values.flatMap { $0 }) }

    public func contracts(_ role: String) -> [String] { roles[role] ?? [] }

    /// The fee class of a call of `function` to `contract` (`FeeClass.callClasses`), by the contract's pinned roles in name
    /// order. A contract no role pins (a launch token, a contract v2 made at runtime) is classed as a launch token's call:
    /// `claim` a claim, `transfer` a token call. Nil for a call no role takes, which the call rules refuse.
    public func feeClass(ofCall contract: String, function: String) -> FeeClass? {
        let own = roles.compactMap { role, ids in ids.contains(contract) ? role : nil }.sorted()
        for role in own.isEmpty ? ["launchTokenV2"] : own {
            if let feeClass = FeeClass.callClasses[role]?[function] { return feeClass }
        }
        return nil
    }
}
