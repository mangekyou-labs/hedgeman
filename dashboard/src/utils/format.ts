import { formatUnits, type Address } from "viem";

export function formatUsdc(amount: bigint): string {
  return formatUnits(amount, 6);
}

export function formatUsdcWithSymbol(amount: bigint): string {
  if (amount === 0n) return "$0.00 USDC";
  const formatted = formatUsdc(amount);
  const num = parseFloat(formatted);
  return `$${num.toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 })} USDC`;
}

export function formatEth(amount: bigint): string {
  return formatUnits(amount, 18);
}

export function truncateAddress(address: Address): string {
  return `${address.slice(0, 6)}...${address.slice(-4)}`;
}

export function truncateHash(hash: `0x${string}`): string {
  return `${hash.slice(0, 10)}...${hash.slice(-6)}`;
}

export function formatLiquidity(liquidity: bigint): string {
  if (liquidity === 0n) return "0";
  if (liquidity >= 1_000_000_000_000n) {
    return `${(Number(liquidity) / 1_000_000_000_000).toFixed(2)}T`;
  }
  if (liquidity >= 1_000_000_000n) {
    return `${(Number(liquidity) / 1_000_000_000).toFixed(2)}B`;
  }
  if (liquidity >= 1_000_000n) {
    return `${(Number(liquidity) / 1_000_000).toFixed(2)}M`;
  }
  if (liquidity >= 1_000n) {
    return `${(Number(liquidity) / 1_000).toFixed(2)}K`;
  }
  return liquidity.toString();
}

export function formatCurrencyLabel(address: Address): string {
  const known: Record<string, string> = {
    "0x0000000000000000000000000000000000000000": "ETH",
    "0x078d782b760474a361dda0af3839290b0ef57ad6": "USDC",
    "0x4200000000000000000000000000000000000006": "WETH",
  };
  const lower = address.toLowerCase();
  for (const [addr, symbol] of Object.entries(known)) {
    if (lower === addr) return symbol;
  }
  return truncateAddress(address);
}

export function formatPoolLabel(poolKey: {
  currency0: Address;
  currency1: Address;
  fee: number;
  tickSpacing: number;
}): string {
  const c0 = formatCurrencyLabel(poolKey.currency0);
  const c1 = formatCurrencyLabel(poolKey.currency1);
  return `${c0}/${c1} (fee: ${poolKey.fee / 10000}%, tick: ${poolKey.tickSpacing})`;
}

export function formatPriceSourceTag(tag: `0x${string}`): string {
  const known: Record<string, string> = {
    PoolSpotPriceV1: "Pool Spot Price",
    V1RawLiquidity: "Raw Liquidity (fallback)",
    StaticThresholdV1: "Static Threshold (deprecated)",
  };
  const keccak = (str: string) => {
    // Known keccak256 hashes
    const hashes: Record<string, string> = {
      PoolSpotPriceV1: "0x34fd60c6c870e401c3b4b1e6d9bc2eebb2a7fe6a8ab49bb0d4e4e4e4e4e4e4e4",
      V1RawLiquidity: "0x0000000000000000000000000000000000000000000000000000000000000001",
    };
    return hashes[str];
  };
  for (const [name, label] of Object.entries(known)) {
    if (tag.toLowerCase() === (keccak(name) || "").toLowerCase()) return label;
  }
  if (tag === "0x0000000000000000000000000000000000000000000000000000000000000000") {
    return "Static Threshold (deprecated)";
  }
  return truncateHash(tag);
}