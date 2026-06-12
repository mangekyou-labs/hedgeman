import { type Address, type Abi } from "viem";
import { DEPLOYED_ADDRESSES } from "./chains";
import abiJson from "./abi.json";

export const HOOK_ADDRESS = DEPLOYED_ADDRESSES.hook as Address;
export const REBALANCER_ADDRESS = DEPLOYED_ADDRESSES.rebalancer as Address;

export const HOOK_ABI = abiJson.CrossPoolHedgeHook as Abi;
export const REBALANCER_ABI = abiJson.LiquidityRebalancer as Abi;

export const PRICE_SOURCE_TAGS = {
  PoolSpotPriceV1: "0x54683b06a7e68d6de557c62e0e0d7778e2e8ef7f8ce0ed2e6d4e3e6a1f4a5b6c",
  V1RawLiquidity: "0x0000000000000000000000000000000000000000000000000000000000000001",
  StaticThresholdV1: "0x0000000000000000000000000000000000000000000000000000000000000000",
} as const;

export const PRICE_SOURCE_LABELS: Record<string, string> = {
  [PRICE_SOURCE_TAGS.PoolSpotPriceV1]: "Pool Spot Price",
  [PRICE_SOURCE_TAGS.V1RawLiquidity]: "Raw Liquidity (fallback)",
  [PRICE_SOURCE_TAGS.StaticThresholdV1]: "Static Threshold (deprecated)",
};