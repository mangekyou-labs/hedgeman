# hedgeman

Uniswap v4 hook for cross-pool hedging via opposing liquidity matching.

## Overview

`CrossPoolHedgeHook` is an observational hook that pairs LP positions across correlated pools sharing a quote asset (e.g., WETH/USDC ↔ WBTC/USDC). When one side of a pair is removed, the hook emits a rebalance signal. An off-chain keeper consumes the signal and routes swaps through an allowlisted `LiquidityRebalancer` contract. The hook never moves tokens in-callback.

## Architecture

```
LP → PoolManager → Hook (register + pair + emit)
                           ↓
                      RebalanceRequiredV2 (canonical)
                           ↓
                   Keeper (off-chain)
                           ↓
             LiquidityRebalancer (swap via unlock callback)
                           ↓
                      PoolManager.swap
```

Three concerns colocated in `CrossPoolHedgeHook`:
- **Hook** — v4 callbacks via `BaseHook`
- **Registry** — position/pair state in mappings
- **Signal emitter** — emits `RebalanceRequiredV2` with USDC notional

## Structure

```
cross-pool-hedging-router/
├── src/
│   ├── CrossPoolHedgeHook.sol      # Hook + registry + signal emitter
│   ├── LiquidityRebalancer.sol     # Off-hook swap executor
│   ├── interfaces/
│   │   └── ILiquidityRebalancer.sol
│   └── libraries/
│       └── CorrelationLib.sol      # Pure helpers (unwired in v1)
├── test/                           # 92 tests (73 RPC-free + 19 fork)
├── script/
│   ├── DeployAll.s.sol             # Single-tx deploy + gate wiring
│   ├── DeployCrossPoolHedgeHook.s.sol
│   └── DeployLiquidityRebalancer.s.sol
└── docs/ai/
    ├── design/                     # Design spec, audit, deploy runbook
    └── requirements/               # Locked requirements
```

## Quickstart

```bash
cd cross-pool-hedging-router
forge build
forge test --no-match-path "test/integration/*Fork*.t.sol"
```

Fork tests self-skip without RPC:
```bash
# Sepolia (chain 1301)
forge test --match-contract Fork --fork-url "$UNICHAIN_SEPOLIA_RPC_URL"

# Mainnet (chain 130)
forge test --match-contract ForkMainnet --fork-url "$UNICHAIN_RPC_URL"
```

## Deploy

```bash
forge script script/DeployAll.s.sol --rpc-url unichain --broadcast
```

Requires:
- `UNICHAIN_PM_ADDRESS` — `0x1F98400000000000000000000000000000000004` (Unichain mainnet v4 PM)
- `UNICHAIN_DEPLOYER_PK`
- `UNICHAIN_SAFE_ADDRESS`
- `UNICHAIN_RPC_URL`
- `ETHERSCAN_API_KEY`

Post-deploy: call `setUsdcSentinel(0x078D782b760474a361dDA0AF3839290b0EF57AD6)` before transferring ownership. See `docs/ai/design/mainnet-deploy-runbook.md` for the full operator procedure.

## Hook Permissions

`AFTER_ADD_LIQUIDITY | AFTER_REMOVE_LIQUIDITY` = `0x0500`. No swap flags.

## Key Constraints

- **No in-hook token movement** — observational by design
- **No upgradeability** — OZ `Ownable2Step` for admin
- **Static-threshold correlation** — binary allowlist in v1; `CorrelationLib` unwired
- **Two-way allowlist gate** — `hook.rebalancers[addr]` AND `rebalancer.allowedHooks[hook]`
- **Pool spot price USDC notional** — USDC-involved pools emit real notional via cached `sqrtPriceX96`; non-USDC pairs fallback to raw-liquidity placeholder

## Events

| Event | Status |
|---|---|
| `PositionRegistered` / `PositionRemoved` | Frozen |
| `HedgePairCreated` / `HedgeExecuted` | Frozen |
| `RebalanceRequired` | Deprecated |
| `RebalanceRequiredV2` | Canonical |
| `RebalanceExecuted` | Rebalancer-side |
| `UsdcSentinelUpdated` / `MaxNotionalUpdated` | Admin |

## License

MIT
