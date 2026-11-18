// The retired v1 contracts' economics file (backend/scripts/economics/v1.<name>.json), as deploy-contracts.ts reads it:
// the launchpad's curve and the Moments contract's minimum price per quote asset. v1 is never redeployed; this stays
// with the script that made the v1 deployments.
import type { AssetInfo, NetworkConfig } from "../../supabase/functions/_shared/networks.ts";

/** One quote asset's launch curve: the launchpad's set_quote arguments, in base units. */
export interface CurveQuote {
  asset: AssetInfo;
  phantom: bigint;
  threshold: bigint;
  enabled: boolean;
}

/** One quote asset's minimum Moment price: Moments' set_quote arguments, in base units. */
export interface MomentsQuote {
  asset: AssetInfo;
  minPrice: bigint;
  enabled: boolean;
}

/** What deploy-contracts.ts configures a new deployment with, from economics.<name>.json. */
export interface Economics {
  launchpad: CurveQuote[];
  moments: MomentsQuote[];
}

/** economics.<name>.json, checked against the network's asset registry (networks.ts): throws on anything unexpected,
 *  so a deploy never sets a quote nobody meant. Amounts are base units, as strings:
 *    {"launchpad": {"XLM": {"phantom": "…", "threshold": "…", "enabled": true}, …},
 *     "moments": {"XLM": {"minPrice": "…", "enabled": true}, …}} */
export function parseEconomics(file: string, raw: unknown, net: Pick<NetworkConfig, "name" | "assets">): Economics {
  const bad = (what: string): never => {
    throw new Error(`${file}: ${what}`);
  };
  const object = (v: unknown, what: string, keys: string[]): Record<string, unknown> => {
    if (typeof v !== "object" || v === null || Array.isArray(v)) bad(`${what} must be an object`);
    const extra = Object.keys(v as object).filter((k) => !keys.includes(k));
    if (extra.length) bad(`${what}: unknown ${extra.join(", ")} (expected ${keys.join(", ")})`);
    return v as Record<string, unknown>;
  };
  const amount = (v: unknown, what: string): bigint => {
    if (typeof v !== "string" || !/^[1-9][0-9]{0,29}$/.test(v)) {
      bad(`${what} must be a positive whole number of base units, as a string`);
    }
    return BigInt(v as string);
  };
  const quotes = (section: string, fields: string[]): [AssetInfo, Record<string, unknown>][] => {
    const byAsset = (raw as Record<string, unknown>)[section];
    if (typeof byAsset !== "object" || byAsset === null || Array.isArray(byAsset)) {
      bad(`"${section}" must map asset ids to their settings`);
    }
    const entries = Object.entries(byAsset as object);
    if (!entries.length) bad(`"${section}" lists no quote asset`);
    return entries.map(([id, v]) => {
      const asset = net.assets.find((a) => a.id === id) ??
        bad(`${section}.${id}: not an asset of ${net.name} (networks.ts)`);
      const settings = object(v, `${section}.${id}`, [...fields, "enabled"]);
      if (typeof settings.enabled !== "boolean") bad(`${section}.${id}.enabled must be true or false`);
      return [asset, settings];
    });
  };
  object(raw, file, ["launchpad", "moments"]);
  const launchpad = quotes("launchpad", ["phantom", "threshold"]).map(([asset, v]) => ({
    asset,
    phantom: amount(v.phantom, `launchpad.${asset.id}.phantom`),
    threshold: amount(v.threshold, `launchpad.${asset.id}.threshold`),
    enabled: v.enabled as boolean,
  }));
  const moments = quotes("moments", ["minPrice"]).map(([asset, v]) => ({
    asset,
    minPrice: amount(v.minPrice, `moments.${asset.id}.minPrice`),
    enabled: v.enabled as boolean,
  }));
  return { launchpad, moments };
}
