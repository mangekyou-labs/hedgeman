export type PositionRegisteredEvent = {
  positionId: `0x${string}`;
  owner: `0x${string}`;
  poolKey: {
    currency0: `0x${string}`;
    currency1: `0x${string}`;
    fee: number;
    tickSpacing: number;
    hooks: `0x${string}`;
  };
  liquidity: bigint;
  blockNumber: bigint;
  transactionHash: `0x${string}`;
};

export type PositionRemovedEvent = {
  positionId: `0x${string}`;
  liquidity: bigint;
  blockNumber: bigint;
  transactionHash: `0x${string}`;
};

export type HedgePairCreatedEvent = {
  hedgeId: `0x${string}`;
  positionA: `0x${string}`;
  positionB: `0x${string}`;
  correlationScore: bigint;
  blockNumber: bigint;
  transactionHash: `0x${string}`;
};

export type HedgeExecutedEvent = {
  hedgeId: `0x${string}`;
  netDelta: bigint;
  blockNumber: bigint;
  transactionHash: `0x${string}`;
};

export type RebalanceRequiredEvent = {
  hedgeId: `0x${string}`;
  positionA: `0x${string}`;
  positionB: `0x${string}`;
  liquidityImbalance: bigint;
  absImbalance: bigint;
  swapCurrency: `0x${string}`;
  blockNumber: bigint;
  transactionHash: `0x${string}`;
  source: "v1-deprecated";
};

export type RebalanceRequiredV2Event = {
  hedgeId: `0x${string}`;
  positionA: `0x${string}`;
  positionB: `0x${string}`;
  notionalImbalanceUSDC: bigint;
  absNotionalImbalanceUSDC: bigint;
  swapCurrency: `0x${string}`;
  priceSourceTag: `0x${string}`;
  blockNumber: bigint;
  transactionHash: `0x${string}`;
  source: "v2";
};

export type RebalanceSignal =
  | RebalanceRequiredV2Event
  | RebalanceRequiredEvent;

export type HedgePosition = {
  poolKey: {
    currency0: `0x${string}`;
    currency1: `0x${string}`;
    fee: number;
    tickSpacing: number;
    hooks: `0x${string}`;
  };
  owner: `0x${string}`;
  tickLower: number;
  tickUpper: number;
  salt: `0x${string}`;
  liquidity: bigint;
  hedgeId: `0x${string}`;
  isActive: boolean;
  sqrtPriceX96Cached: bigint;
};

export type HedgePair = {
  positionA: `0x${string}`;
  positionB: `0x${string}`;
  targetNetDelta: bigint;
  correlationScore: bigint;
  executed: boolean;
};

export type CorrelationParams = {
  allowed: boolean;
  threshold: bigint;
  oracle: `0x${string}`;
};

export type RebalanceExecutedEvent = {
  hedgeId: `0x${string}`;
  hook: `0x${string}`;
  amountIn: bigint;
  amountOut: bigint;
  blockNumber: bigint;
  transactionHash: `0x${string}`;
};