import Foundation
import StellarCore

extension PinnedContracts {
    /// Testnet's pins with user fee ceilings, as mainnet's pins will carry them (networks.ts MAINNET_USER_CAPS and
    /// MAINNET_PLAN_MAX_FEE): testnet has none, so the ceiling path is tested against this.
    static var mainnetCeilings: PinnedContracts {
        let t = PinnedContracts.testnet
        return PinnedContracts(network: t.network, sponsor: t.sponsor, launchTokenWasmHash: t.launchTokenWasmHash, roles: t.roles, setupAsset: t.setupAsset,
                               feePolicy: .mainnetCeilings, rpcURL: t.rpcURL, runtimeWasmHashes: t.runtimeWasmHashes,
                               durations: t.durations, maxLaunchFeeStroops: t.maxLaunchFeeStroops)
    }
}

extension FeePolicy {
    /// Mainnet's user fee ceilings (networks.ts MAINNET_USER_CAPS), with testnet's other figures.
    static var mainnetCeilings: FeePolicy {
        let t = PinnedContracts.testnet.feePolicy
        return FeePolicy(maxFee: 6_000_000, maxInclusionFeePerOp: 10_000, caps: [
            .classic: FeeCap(maxFee: 20_000, maxResourceFee: 0),
            .token: FeeCap(maxFee: 1_820_000, maxResourceFee: 1_810_000),
            .swap: FeeCap(maxFee: 1_240_000, maxResourceFee: 1_230_000),
            .aquarius: FeeCap(maxFee: 120_000, maxResourceFee: 110_000),
            .earnDeposit: FeeCap(maxFee: 1_470_000, maxResourceFee: 1_460_000),
            .earnWithdraw: FeeCap(maxFee: 1_890_000, maxResourceFee: 1_880_000),
            .launchCreate: FeeCap(maxFee: 5_000_000, maxResourceFee: 4_990_000),
            .launchTrade: FeeCap(maxFee: 4_790_000, maxResourceFee: 4_780_000),
            .launchGraduate: FeeCap(maxFee: 5_480_000, maxResourceFee: 5_470_000),
            .launchHarvest: FeeCap(maxFee: 1_100_000, maxResourceFee: 1_090_000),
            .launchClaim: FeeCap(maxFee: 3_300_000, maxResourceFee: 3_290_000),
            .disperse: FeeCap(maxFee: 590_000, maxResourceFee: 580_000),
            .restore: FeeCap(maxFee: 1_010_000, maxResourceFee: 1_000_000),
        ], planMaxFee: 12_000_000, activationMaxFee: t.activationMaxFee, starterThreshold: t.starterThreshold, baseReserve: t.baseReserve)
    }
}
