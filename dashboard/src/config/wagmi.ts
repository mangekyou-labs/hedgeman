import { getDefaultConfig } from "@rainbow-me/rainbowkit";
import { http } from "viem";
import { unichainConfig } from "./chains";

const UNICHAIN_RPC_URL = "https://mainnet.unichain.org";

export const wagmiConfig = getDefaultConfig({
  appName: "Hedgeman Dashboard",
  projectId: "hedgeman-local",
  chains: [unichainConfig],
  transports: {
    [unichainConfig.id]: http(UNICHAIN_RPC_URL),
  },
  ssr: false,
});

export type Config = typeof wagmiConfig;