import Foundation

// What the account holds and how it did (docs/API-lite.md: holdings, portfolio). USD values are at today's prices,
// nil when unknown; a part that couldn't be read says so in `parts` and leaves the totals incomplete.

/// `GET /v1/holdings`: Home's balance card, My Holdings, the allocation and Portfolio's assets.
public struct StellarHoldings: Codable, Equatable, Sendable {
    /// A classic or registry asset in the account.
    public struct SpotHolding: Codable, Equatable, Sendable, Identifiable {
        public let id: String
        /// "registry", or "classic" for any other trustline (unverified).
        public let kind: String
        public let contract: String
        public let classic: String?
        public let code: String
        public let name: String?
        public let decimals: Int
        public let balance: String
        public let enabled: Bool
        public let verified: Bool
        public let badges: [String]
        public let note: String?
        public let logo: String?
        public let priceUsd: Double?
        public let valueUsd: Double?
        public let change24h: Double?
        public var units: Int64 { Int64(balance) ?? 0 }
    }

    /// A DyorHQ launch token in the account. Counted here only, never in `spot`.
    public struct LaunchHolding: Codable, Equatable, Sendable, Identifiable {
        public let token: String
        public let symbol: String
        public let name: String
        public let image: String?
        public let balance: String
        public let priceUsd: Double?
        public let valueUsd: Double?
        public let change24h: Double?
        /// "curve", "completed" or "graduated".
        public let phase: String
        public let progress: Double
        /// Its ticker reads as a reserved one, as its launch's row says: anyone can send a launch token to any account.
        /// Nil from a server that doesn't say.
        public let lookAlike: Bool?
        /// A look-alike's: the reserved ticker it reads as ("U5DC" reads as "USDC"); nil otherwise.
        public let imitates: String?
        public let costBasisUsd: Double?
        public let pnlUsd: Double?
        /// The live balance couldn't be read; this is the indexed one.
        public let stale: Bool
        public var id: String { token }
    }

    /// A v2 Moment the account has a stake in: editions of it, its coin in the account, or coins it is owed as a
    /// collector or as the Moment's creator. Its coins are counted here only, never in `spot` or `launch`.
    public struct MomentHolding: Codable, Equatable, Hashable, Sendable, Identifiable {
        /// The Moment's NFT contract: its id.
        public let nft: String
        /// DyorHQ's display number.
        public let number: Int?
        public let title: String
        /// The coin's ticker.
        public let symbol: String
        /// Its ticker reads as a reserved one, as its coin's market row says: the Moments contract takes any ticker. Nil
        /// from older servers.
        public let lookAlike: Bool?
        /// A look-alike's: the reserved ticker it reads as ("U5DC" reads as "USDC"); nil otherwise.
        public let imitates: String?
        /// The photo, or the video's cover frame.
        public let image: String?
        public let mediaType: String?
        /// "collecting", "graduation_pending", "graduated" or "expired".
        public let state: String
        /// How far it got to its threshold, 0 to 1.
        public let progress: Double
        /// The editions it holds: the NFT's token ids.
        public let editions: [Int]
        /// Its coin and pool, once graduated.
        public let coin: String?
        public let pool: String?
        /// Coins in the account, in the coin's base units (7 decimals).
        public let balance: String
        /// Coins promised and not claimed yet (vesting or claimable): as a collector, and as the creator.
        public let owed: String
        /// USD per coin at its pool's price; nil before graduation or when the pool couldn't be read.
        public let priceUsd: Double?
        /// The coin's 24-hour change, a fraction (0.0123 for +1.23%), against its pool's price a day before; nil without a
        /// price, in its first day after graduation, and from older servers.
        public let change24h: Double?
        /// (balance + owed) at `priceUsd`.
        public let valueUsd: Double?
        /// The live balance couldn't be read; this is the indexed one.
        public let stale: Bool
        public var id: String { nft }
    }

    public struct Moments: Codable, Equatable, Sendable {
        public let count: Int
        /// The retired v1 Moments' editions and v2's (a v2 edition's `contract` is its Moment's NFT).
        public let editions: [StellarEdition]
        /// The v2 Moments the account has a stake in, with their coins. Nil from older servers.
        public let holdings: [MomentHolding]?
    }

    /// USD per part. A part is nil, and `complete` false, when it couldn't be read. Moments are their coins' value
    /// (held and owed, at each pool's price once graduated).
    public struct Totals: Codable, Equatable, Sendable {
        public let spot: Double?
        public let earn: Double?
        public let launch: Double?
        public let moments: Double?
        public let total: Double?
        public let complete: Bool
    }

    /// The change over 24 hours across priced holdings.
    public struct Change: Codable, Equatable, Sendable {
        public let usd: Double?
        public let pct: Double?
        public let complete: Bool
    }

    public let address: String
    public let exists: Bool
    public let asOf: String
    public let pricing: StellarPricing
    public let xlm: StellarXLMPosition?
    public let spot: [SpotHolding]
    public let earn: [EarnPosition]
    public let launch: [LaunchHolding]
    public let moments: Moments
    public let totals: Totals
    public let change24h: Change
    /// "ok" or "failed", by part: "spot", "earn", "launch", "moments".
    public let parts: [String: String]
    /// "owner" (the session's own account) or "public" (the viewer's account, without a session: on-chain facts only,
    /// DyorHQ's history nil). Nil from older servers.
    public let view: String?
}

/// A section's figures over a period, in USD at today's prices. Network fees are counted apart, never in `fees`.
public struct StellarStats: Codable, Equatable, Sendable {
    public let volume: Double
    public let fees: Double
    public let pnl: Double
    public let claimedFees: Double
    public let trades: Int
    /// False when some trades' outcome is missing from `pnl`.
    public let pnlComplete: Bool
    /// In stroops.
    public let networkFeesXlm: String
    public let networkFeesUsd: Double?
}

/// `GET /v1/portfolio?period=`.
public struct StellarPortfolio: Codable, Equatable, Sendable {
    public struct Sections: Codable, Equatable, Sendable {
        public let spot: StellarStats
        public let earn: StellarStats
        public let launch: StellarStats
        public let moments: StellarStats
        public let bridge: StellarStats
    }

    /// One action in the period.
    public struct Item: Codable, Equatable, Sendable, Identifiable {
        /// The transaction hash, or a transfer's id.
        public let id: String
        public let section: String
        public let kind: String
        public let title: String
        public let subtitle: String?
        public let at: String
        public let usd: Double?
        public let hash: String?
    }

    /// What the figures cover.
    public struct Coverage: Codable, Equatable, Sendable {
        /// The first action DyorHQ recorded for this account.
        public let from: String?
        public let note: String?
    }

    public let period: VolumePeriodKey
    /// The period's start; nil for all time.
    public let since: String?
    public let asOf: String
    public let pricing: StellarPricing
    public let totals: StellarStats
    public let sections: Sections
    public let activity: [Item]
    public let coverage: Coverage
}
