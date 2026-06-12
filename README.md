# hedgeman

Uniswap v4 hook that pairs opposing LP positions across correlated pools sharing a quote asset (e.g. WETH/USDC ↔ WBTC/USDC). When one side exits, it emits a real-USDC rebalance signal. No oracles, no in-callback token movement, no off-chain keeper infra.

**Chain:** Unichain mainnet (130) · **PM:** `0x1F98400000000000000000000000000000000004` · **Solidity 0.8.26** · **Foundry**

## How it works

1. LPs add liquidity to correlated pools sharing a quote asset
2. Hook auto-pairs opposing positions → `HedgePairCreated`
3. When one side removes liquidity → hook emits `RebalanceRequiredV2` (USDC notional, pool spot price)
4. Reactive Network picks up the event → triggers `RebalanceCallbackReceiver` on Unichain
5. Callback receiver reads pool state, constructs swap params, calls `LiquidityRebalancer`
6. Rebalancer executes the swap via `PoolManager.unlock` → settle/take inside callback (F-20)

```
  LP → PoolManager → Hook (register/pair/emit)
                          ↓ RebalanceRequiredV2
                    Reactive Network (filter + dedup)
                          ↓ Callback
                  RebalanceCallbackReceiver → LiquidityRebalancer → PoolManager.swap
```

## Build & test

```bash
cd cross-pool-hedging-router
forge build
forge test --no-match-path "test/integration/*Fork*.t.sol"   # 73 RPC-free tests
```

Fork tests need `UNICHAIN_RPC_URL` or `UNICHAIN_SEPOLIA_RPC_URL`.

## Deploy

```bash
forge script script/DeployAll.s.sol --rpc-url unichain --broadcast --slow
```

Post-deploy: `hook.setUsdcSentinel(0x078D782b760474a361dDA0AF3839290b0EF57AD6)` before ownership transfer. See the [runbook](cross-pool-hedging-router/docs/ai/design/mainnet-deploy-runbook.md) for the full procedure.

## Contracts

| Contract | Purpose |
|---|---|
| `CrossPoolHedgeHook` | Observational v4 hook. Registers positions, pairs by correlation, emits signals. Flags `0x0500`. |
| `LiquidityRebalancer` | Allowlist-gated swap executor. Wraps `PM.swap` in unlock callback. Two-way gate with hook. |
| `RebalanceCallbackReceiver` | Receives Reactive Network callbacks, validates sender, reads pool state, calls rebalancer. |
| `HedgeReactiveContract` | On Reactive Network (1597). Subscribes to events, deduplicates, filters by threshold, triggers callbacks. |

## Key design decisions

- **Observational hook** — no `PoolManager.swap` inside callbacks. Zero token movement in hook.
- **Two-way allowlist** — `hook.rebalancers[addr]` AND `rebalancer.allowedHooks[hook]` must both be true.
- **Pool spot price** — no external oracle. Cached `sqrtPriceX96` + `LiquidityAmounts` for USDC pairs. Fallback tag for non-USDC.
- **Currency-pair index** — O(k) pairing by `(currency0, currency1)` instead of O(n·m) global scan.
- **`Ownable2Step`** on both contracts — no proxy, no timelock (deferred).

## Status

| Item | Status |
|---|---|
| F-07 O(n·m) DoS | Closed v1.1 (currency-pair index) |
| F-15 Two-way gate | Closed |
| F-19 USDC notional | Closed (pool spot price) |
| F-20 settle/take in callback | Closed |
| F-21 Ownable2Step | Closed |
| TimelockController | Deferred v1.x |
| ICorrelationOracle adapter | Deferred v1.x |
| Reactive Network keeper | v1.1 design complete |

## Docs

- [v1.1 Design (Reactive + Hardening)](docs/ai/design/2026-06-12-v1.1-reactive-keeper-and-hardening.md)
- [v1 Design](cross-pool-hedging-router/docs/ai/design/README.md)
- [Security Audit](cross-pool-hedging-router/docs/ai/design/security-audit.md)
- [Deploy Runbook](cross-pool-hedging-router/docs/ai/design/mainnet-deploy-runbook.md)