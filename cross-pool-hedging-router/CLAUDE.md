# CLAUDE.md

Project-local additions for `cross-pool-hedging-router/`. Top-level `/Users/kyler/repos/hedgeman/CLAUDE.md` mirrors these for repo-root work.

## What this is

Uniswap v4 hook that pairs LP positions across correlated pools sharing one currency. Foundry (solc 0.8.26, optimizer 200, `via_ir = false`). Observational hook — emits rebalance signals, never moves tokens in-callback. Off-chain keeper performs swaps via allowlisted `LiquidityRebalancer`.

Target chain: Unichain mainnet (130). PM: `0x1F98400000000000000000000000000000004` (NOT `0x00B0…62AC` — that's Sepolia chain 1301).

## Commands

All run from `cross-pool-hedging-router/`. Fork tests + deploy need RPC; everything else does not.

- `forge build` / `forge fmt --check` (line 120, tab 4, no bracket spacing).
- `forge test --no-match-path "test/integration/*Fork*.t.sol"` — RPC-free suite.
- `forge test --match-contract <Name>` / `--match-test <name>` — targeted.
- `forge test --gas-report` — per-function gas. Enforced budget check in `test/unit/GasBudget.t.sol` (10% margin).
- `forge test --match-contract CrossPoolHedgeFork --fork-url "$UNICHAIN_SEPOLIA_RPC_URL"` — Sepolia fork (chain 1301). Self-skips.
- `forge test --match-contract CrossPoolHedgeForkMainnet --fork-url "$UNICHAIN_RPC_URL"` — mainnet fork (chain 130). Self-skips.
- `forge test --match-contract CrossPoolHedgeForkMainnet_PoolSpotPrice --fork-url "$UNICHAIN_RPC_URL"` — mainnet fork for F-19 Pool spot price (WETH/USDC + WBTC/USDC + non-USDC fallback + admin setter). Self-skips.
- `forge script script/DeployAll.s.sol --rpc-url unichain --broadcast --slow` — mainnet deploy. Needs `UNICHAIN_PM_ADDRESS`, `UNICHAIN_DEPLOYER_PK`, `UNICHAIN_SAFE_ADDRESS`, `UNICHAIN_RPC_URL`, `ETHERSCAN_API_KEY`. Chain guard default 130. **Post-deploy step 5.5**: call `setUsdcSentinel(0x078D782b760474a361dDA0AF3839290b0EF57AD6)` (Unichain mainnet USDC) from the deployer EOA BEFORE ownership transfer — see `docs/ai/design/mainnet-deploy-runbook.md` §5.5.
- `forge verify-contract --chain-id 130 --rpc-url unichain <addr> <src>:<Contract>` — Uniscan v2 via Etherscan V2 API.

**Verbosity**: `-vv` test names + console, `-vvv` traces, `-vvvv` revert-cause (use for `expectRevert` mismatches), `-vvvvv` VM internals. Start `-vv`, escalate.

Read `docs/ai/design/mainnet-deploy-runbook.md` end-to-end before mainnet deploy.

## Architecture

Hook flags = `AFTER_ADD_LIQUIDITY | AFTER_REMOVE_LIQUIDITY` = `0x0500`. Inherits `BaseHook` (OZ) + `Ownable` + `ReentrancyGuard`. Deployed via `HookMiner` for permission-bit match.

State in `src/CrossPoolHedgeHook.sol`: `positions`, `hedges`, `positionByOwner`, `correlationConfig`, `paused`, `activeOwners`, `rebalancers`. No upgradeability. `oracle` must be `address(0)`.

Flow: `afterAddLiquidity` registers/upserts + caches `sqrtPriceX96` (for F-19 Pool spot price USDC notional) + scans for correlated match → `PositionRegistered` + `HedgePairCreated`. `afterRemoveLiquidity` (nonReentrant) decrements, deactivates at 0, calls `_executeCrossPoolHedge` on paired → `HedgeExecuted` + `RebalanceRequired` (deprecated) + `RebalanceRequiredV2` (USDC notional via Pool spot price if sentinel set, raw-liquidity placeholder otherwise; see F-19).

Two-way allowlist (F-15): `hook.rebalancers[addr]` AND `rebalancer.allowedHooks[hook]`. Rebalancer implements `IUnlockCallback` (F-18 + F-20 closures) — wraps `pm.swap` in `pm.unlock` + runs `settle`/`take` inside `unlockCallback`.

**Test harness** (F-16): `test/utils/ExposedHook.sol` subclasses prod and re-exposes mutators. **Never deploy the harness on-chain.** Pure-read `exposed_positionId` stays on prod.

`src/libraries/CorrelationLib.sol` exists but is **not wired** into `_isCorrelated` — don't import without a design amendment.

## Testing

**Current (post-§19 mainnet-hardening amendment 2026-06-10)**: 87 tests total (73 RPC-free + 14 fork self-skip without RPC; 2 Sepolia / 12 mainnet). +5 RPC-free from Ownable2Step closure (3 hook + 2 rebalancer). Withdrawable revert flipped 1 existing test (no net count change). Pool spot price fork file is included in the 14 fork count. Shell pipe is SoT:

```bash
find cross-pool-hedging-router/test -name '*.sol' | xargs grep -cE 'function (test|invariant|testFuzz)' | awk -F: '{s+=$2} END {print s}'
```

See `docs/ai/design/README.md` §15 for per-file breakdown and `docs/ai/requirements/2026-06-01-feature-cross-pool-hedge-hook.md` §12.2 for canonical count.

## Known gaps

- **F-19 USDC notional CLOSED 2026-06-10 via Pool spot price** — `_executeCrossPoolHedge` branches: USDC-involved (sentinel set + both pools touch sentinel) → real notional via cached `sqrtPriceX96` + `LiquidityAmounts`, tag `keccak256("PoolSpotPriceV1")`; else → v1 placeholder (renamed tag `keccak256("V1RawLiquidity")`, honest). Admin wires USDC via `setUsdcSentinel(0x078D…)` (Unichain mainnet USDC). See design §18 + security-audit §F-19 for full design + test coverage.
- **Open audit items**: F-07 (O(n·m) DoS in `_maybePairPosition`), owner hardening (`Ownable2Step` + `TimelockController`), oracle adapter (`ICorrelationOracle` concrete impl), `CorrelationLib` wiring into `_isCorrelated` (currently unused).
- **F-15/F-16/F-18/F-19/F-20 closed** — see `docs/ai/design/security-audit.md` for full audit history; F-20 = settle/take must run inside unlock callback (MockPoolManager silently dropped the invariant; only the real PM enforced it).
- **Forge lint**: pre-existing `unsafe-typecast` warnings in `src/CrossPoolHedgeHook.sol` `_executeCrossPoolHedge` body (safe per uint128 bound).

## Quick verification

```bash
forge fmt --check
forge build
forge test --no-match-path "test/integration/*Fork*.t.sol"
grep -nE 'function exposed_(executeCrossPoolHedge|seedHedge)' src/CrossPoolHedgeHook.sol   # must be 0
```
