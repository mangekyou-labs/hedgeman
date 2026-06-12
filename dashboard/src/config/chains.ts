import { defineChain } from "viem";

export const unichain = defineChain({
  id: 130,
  name: "Unichain",
  network: "unichain",
  nativeCurrency: {
    name: "Ethereum",
    symbol: "ETH",
    decimals: 18,
  },
  rpcUrls: {
    default: {
      http: ["https://mainnet.unichain.org"],
    },
  },
  blockExplorers: {
    default: {
      name: "Uniscan",
      url: "https://uniscan.xyz",
    },
  },
});

export const USDC_SENTINEL_MAINNET = "0x078D782b760474a361dDA0AF3839290b0EF57AD6" as const;
export const POOL_MANAGER_MAINNET = "0x1F98400000000000000000000000000000004" as const;

export const DEPLOYED_ADDRESSES = {
  // Set these after mainnet deploy
  hook: "" as `0x${string}`,
  rebalancer: "" as `0x${string}`,
} as const;

const UNICHAIN_RPC_URL = "https://mainnet.unichain.org";

export const unichainConfig = defineChain({
  ...unichain,
  rpcUrls: {
    default: {
      http: [UNICHAIN_RPC_URL],
    },
  },
});