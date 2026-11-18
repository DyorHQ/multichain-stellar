import Foundation
import StellarKit

/// An asset a plan spends, exactly as its review shows it: what the phone keys the plan's spending cap by
/// (`PreparedAction.limits`) and names it by, never the server's config. A compromised `/v1/config` that maps "USDC" to
/// the contract of another asset the user holds would otherwise get a signature moving that other asset while the
/// review shows USDC: the verifiers hold a step's transfers to its intent and to the cap, so the cap's key decides
/// which token may leave the account.
public enum LiteSpendAsset: Equatable, Sendable {
    /// A classic asset by its classic form, "native" or CODE:ISSUER, as the review shows its code and issuer. Its key is
    /// the asset contract Stellar derives from it, its code is its own and it has 7 decimals.
    case classic(String)
    /// Any other token by its contract (a DyorHQ coin, a SEP-41 token), which the review shows in full, with the code
    /// and the decimals the screen read the amount at.
    case token(contract: String, code: String, decimals: Int)

    /// The contract the cap is keyed by and the name the review gives it; nil when the value names no asset.
    public func key(network: StellarNetwork) -> (contract: String, name: LiteSpendName)? {
        switch self {
        case .classic(let classic):
            guard let contract = LiteStore.assetContract(classic, network: network) else { return nil }
            return (contract, LiteSpendName(code: Self.code(ofClassic: classic), decimals: Self.classicDecimals))
        case let .token(contract, code, decimals):
            guard StrKey.isValid(.contract, contract), (0...18).contains(decimals) else { return nil }
            return (contract, LiteSpendName(code: code, decimals: decimals))
        }
    }

    /// Every classic asset has 7 decimals: Stellar's amounts are in units of 10⁻⁷, whatever a server says.
    public static let classicDecimals = 7

    /// A classic asset's code: "XLM" for native, else the code of CODE:ISSUER.
    public static func code(ofClassic classic: String) -> String {
        classic == "native" ? "XLM" : String(classic.split(separator: ":", maxSplits: 1).first ?? Substring(classic))
    }
}

/// How a review names what a plan may spend: the code, and the decimals the phone read and signed the amount at.
public struct LiteSpendName: Equatable, Sendable {
    public let code: String
    public let decimals: Int

    public init(code: String, decimals: Int) {
        self.code = code
        self.decimals = decimals
    }
}

extension LiteStore {
    /// The asset a plan spends when the caller has only an id (Bridge, the legacy screens, a swap's id), worked out by
    /// the same rule as a review's: XLM and a pasted CODE:ISSUER are classic; a registry id is its classic asset only
    /// when the build pins that asset's contract (role `token`) and its code is the registry's; another registry token
    /// only by its pinned contract; a coin (C…) by its own contract. Nil for anything else, which no plan spends.
    func spendAsset(id: String) -> LiteSpendAsset? {
        if id == "XLM" || id == "native" { return .classic("native") }
        if id.contains(":") { return Self.assetContract(id, network: env.pinned.network) == nil ? nil : .classic(id) }
        let pinnedTokens = Set(env.pinned.contracts("token"))
        if StrKey.isValid(.contract, id) {
            if id == Self.assetContract("native", network: env.pinned.network) { return .classic("native") }
            if pinnedTokens.contains(id), let info = config?.assets.first(where: { $0.contract == id }) {
                if let classic = info.classic, Self.assetContract(classic, network: env.pinned.network) == id { return .classic(classic) }
                return .token(contract: id, code: info.code, decimals: info.decimals)
            }
            return .token(contract: id, code: code(id), decimals: StellarFormatDecimals.coin)
        }
        guard let info = config?.asset(id) else { return nil }
        if let classic = info.classic {
            guard let derived = Self.assetContract(classic, network: env.pinned.network), pinnedTokens.contains(derived),
                  LiteSpendAsset.code(ofClassic: classic) == info.code else { return nil }
            return .classic(classic)
        }
        guard pinnedTokens.contains(info.contract) else { return nil }
        return .token(contract: info.contract, code: info.code, decimals: info.decimals)
    }

    /// The asset a server names by `id` (a contract, or an id), only when this build pins its contract as a token (role
    /// `token`, which holds XLM's): what an Earn market, a launch's quote and launchpad v2's launch fee spend. Their
    /// contracts come from the server, so one it maps to any other token (a coin the user holds, an asset the pins don't
    /// know) names no asset here, and no plan spends it. Its name is the pinned value's (`spendAsset(id:)`).
    func pinnedSpend(id: String) -> LiteSpendAsset? {
        guard let spend = spendAsset(id: id), let key = spend.key(network: env.pinned.network),
              key.contract == Self.assetContract("native", network: env.pinned.network) || env.pinned.contracts("token").contains(key.contract)
        else { return nil }
        return spend
    }

    /// The cap and name of `amount` of the pinned asset `id` (`pinnedSpend`), which the screen showed as `shown` (its
    /// code and the decimals it read the amount at): refused when the pins don't know the asset, or know it by another
    /// code or decimals than the screen's, before the server is asked anything.
    func pinnedLimit(_ id: String, _ amount: Int64, shown: LiteSpendName?, step: String) throws -> (limits: [String: Int64], names: [String: LiteSpendName]) {
        let cap = try limit(pinnedSpend(id: id), String(amount), step: step)
        if let shown, cap.names.values.first != shown {
            throw PlanRunner.Failure.refused(step: step, reason: "the asset on screen isn't the one the plan spends")
        }
        return cap
    }

    /// The pinned asset `id`'s name, as a review names it (`pinnedSpend`); nil when the pins don't know it.
    public func pinnedName(_ id: String) -> LiteSpendName? {
        pinnedSpend(id: id)?.key(network: env.pinned.network)?.name
    }

    /// The cap on `amount` of `spend` and the review's name for it, keyed by the contract the phone derives from what the
    /// review shows (`LiteSpendAsset.key`). A value that names no asset is refused before the server is asked anything.
    func limit(_ spend: LiteSpendAsset?, _ amount: String, step: String) throws -> (limits: [String: Int64], names: [String: LiteSpendName]) {
        guard let spend, let key = spend.key(network: env.pinned.network) else {
            throw PlanRunner.Failure.refused(step: step, reason: "the asset you spend can't be checked")
        }
        return ([key.contract: Int64(amount) ?? 0], [key.contract: key.name])
    }

    /// Every step the server built already spends only the asset on screen: one that spends another (a config that maps
    /// the asset to another's contract) is refused before the review shows it, as the run would refuse it.
    nonisolated static func spendsOnly(_ limits: [String: Int64], plan: PlanView) throws {
        for step in plan.steps {
            guard let spend = step.intent?.spend else { continue }
            for (asset, amount) in spend where (Int64(amount) ?? 1) != 0 && limits[asset] == nil {
                throw PlanRunner.Failure.overLimit(asset: asset)
            }
        }
    }
}

/// The decimals of what a store can't read on chain: a DyorHQ coin's, which the launchpad mints at 7.
enum StellarFormatDecimals {
    static let coin = 7
}
