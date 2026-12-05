// GET /v1/config: the network, its contracts and policy, and what the app pins against them (public; §6.2). Where the
// app's own pins overlap (fee caps, RPC, media base, explorer), the pins win. Its rpcUrl is the network's keyless
// public RPC, the one the app pins, never the API's own STELLAR_RPC_URL, which can carry a provider's key.
import { sql } from "../../_shared/db.ts";
import { env } from "../../_shared/env.ts";
import { json, PUBLIC_CACHE, Router } from "../../_shared/http.ts";
import { starterSwapOffered } from "../../_shared/fees.ts";
import { contractAllowlist } from "../../_shared/networks.ts";
import { sponsorAddress } from "../../_shared/stellar.ts";

export function register(router: Router): void {
  router.on("GET /v1/config", async () => {
    const net = env.network;
    const fees = net.feePolicy;
    const cfg = await sql()`select value from lite.app_config where key = 'lite'`;
    return json({
      network: net.name,
      passphrase: net.passphrase,
      // The network's keyless public RPC (networks.ts phoneRpcUrl), the one the app pins: never net.rpcUrl, which is
      // STELLAR_RPC_URL when that is set. Empty where the network has none yet (mainnet), so the app, which decodes a
      // string, still reads it.
      rpcUrl: net.phoneRpcUrl ?? "",
      horizonUrl: net.horizonUrl,
      activation: net.activation,
      sponsor: sponsorAddress(),
      deployment: { id: net.deployment?.id ?? env.deployment, launchpad: net.contracts.launchpad },
      explorer: net.explorer,
      // Users pay their own network fees; DyorHQ sponsors only an account's setup and, on mainnet, its first swap into
      // XLM (DESIGN-stellar-native §2.4).
      fees: {
        payer: "user",
        maxFee: fees.maxFee,
        maxInclusionPerOp: fees.maxInclusionPerOp,
        starterInnerFeeMax: fees.starterInnerFeeMax,
        starterSwap: starterSwapOffered(),
        fundingFloor: fees.fundingFloor,
      },
      faucet: net.faucet,
      limits: net.limits,
      pricing: { kind: net.pricing.kind, source: net.reference.provider, network: net.pricing.network, note: net.pricing.note },
      assets: net.assets,
      contracts: net.contracts,
      allowlist: contractAllowlist(net),
      // The Stellar USDC bridge is removed: builds from before it decode this, and are told it has no routes.
      bridge: { routes: [], monad: null },
      flags: cfg[0]?.value ?? { enabled: false },
      minBuild: env.minBuild,
      inviteRequired: env.inviteRequired,
      privyWallets: env.privyWallets,
    }, 200, PUBLIC_CACHE);
  });
}
