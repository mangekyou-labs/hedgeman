# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

`hedgeman` is a Uniswap v4 hook that pairs LP positions across correlated pools sharing one currency. Foundry (Solidity 0.8.26) project under `cross-pool-hedging-router/`. Observational hook — emits rebalance signals, never moves tokens in-callback. Off-chain keeper performs swaps via allowlisted `LiquidityRebalancer`.

## Commands

All run from `cross-pool-hedging-router/`. Fork tests + deploy need RPC; everything else does not.

- `forge build` — compile (solc 0.8.26, optimizer 200, `via_ir = false`).
- `forge fmt --check` — formatter (line 120, tab 4, no bracket spacing).
- `forge test --no-match-path "test/integration/*Fork*.t.sol"` — 73 RPC-free tests. Source of truth: `find cross-pool-hedging-router/test -name '*.sol' | xargs grep -cE 'function (test|invariant|testFuzz)' | awk -F: '{s+=$2} END {print s}'` (87 total currently, includes 14 fork self-skip without RPC). ~~66 RPC-free / 75 total (2026-06-09 F-20 closure)~~ **AMENDED 2026-06-10: 69 RPC-free / 78 total (F-19 closure), FURTHER AMENDED 2026-06-10 to 73 RPC-free / 87 total (F-21 Ownable2Step + F-19 Pool spot price fork file landed)**: +1 V2Emit unit test `test_PoolSpotPrice_usdcInvolved_emitsPoolSpotPriceV1`, +1 V2Fuzz unit test `testFuzz_PoolSpotPrice_notionalEqualsUsdcAmount_overUint128Range`, +1 HedgePairInvariants invariant `invariant_poolSpotPrice_notionalZeroWhenBalanced`, +3 hook Ownable2Step tests, +2 rebalancer Ownable2Step tests, +5 mainnet fork tests in `CrossPoolHedgeForkMainnet_PoolSpotPrice.t.sol` (F-19 Pool spot price).
- `forge test --match-contract <Name>` / `--match-test <name>` — targeted.
- `forge snapshot` — gas.
- `forge script script/DeployCrossPoolHedgeHook.s.sol --rpc-url unichain_sepolia --broadcast` — needs `SEPOLIA_PRIVATE_KEY`, `UNICHAIN_SEPOLIA_RPC_URL`, `ETHERSCAN_API_KEY`.
- `forge script script/DeployAll.s.sol --rpc-url unichain --broadcast` — **mainnet deploy** (chain 130). Sequences hook + rebalancer + same-tx two-way gate wiring (F-15 closure). Needs `UNICHAIN_PM_ADDRESS`, `UNICHAIN_DEPLOYER_PK`, `UNICHAIN_SAFE_ADDRESS`, `UNICHAIN_RPC_URL`, `ETHERSCAN_API_KEY`. Chain guard default 130; override `UNICHAIN_EXPECTED_CHAIN_ID=1301` for Sepolia dry-runs. **Post-deploy step (runbook §5.5)**: call `setUsdcSentinel(0x078D782b760474a361dDA0AF3839290b0EF57AD6)` (Unichain mainnet USDC) from the deployer EOA BEFORE ownership transfer to enable F-19 Pool spot price real USDC notional.
- `forge script script/DeployLiquidityRebalancer.s.sol --rpc-url unichain --broadcast` — standalone rebalancer deploy (no gate wiring; use `DeployAll.s.sol` for the full path).
- `cross-pool-hedging-router/docs/ai/design/mainnet-deploy-runbook.md` — **mainnet deploy runbook** (operator-facing end-to-end procedure: pre-flight, env, dry-run, broadcast, verify, ownership transfer, allowlist verification, post-deploy smoke, incident response). Read before executing the `DeployAll.s.sol` mainnet command.

## Architecture

Hook flags = `AFTER_ADD_LIQUIDITY | AFTER_REMOVE_LIQUIDITY` = `0x0500`. No swap flags. Inherits `BaseHook` (OZ) + `Ownable` + `ReentrancyGuard`. Deployed via `HookMiner` for permission-bit match.

State in `src/CrossPoolHedgeHook.sol`: `positions` (bytes32 → HedgePosition), `hedges` (bytes32 → HedgePair), `positionByOwner`, `correlationConfig`, `paused`, `activeOwners`, `rebalancers`. No upgradeability. `oracle` must be `address(0)` — non-zero reverts `OracleNotImplemented`. `rebalance(bytes32, uint256)` is `onlyRebalancer`-gated no-op.

Flow: `afterAddLiquidity` registers/upserts + caches `sqrtPriceX96` (for F-19 Pool spot price USDC notional) + scans for correlated match → `PositionRegistered` (+ `HedgePairCreated` on match). `afterRemoveLiquidity` (nonReentrant) decrements, deactivates at 0, calls `_executeCrossPoolHedge` on paired → `HedgeExecuted` + `RebalanceRequired` (deprecated) + `RebalanceRequiredV2` (real USDC notional via Pool spot price if `usdcSentinel` is set, raw-liquidity placeholder otherwise). Both callbacks enforce `address(poolKey.hooks) == address(this)`.

Two-way allowlist (F-15): `hook.rebalancers[addr]` AND `rebalancer.allowedHooks[hook]`. Rebalancer at `src/LiquidityRebalancer.sol` implements `IUnlockCallback` (F-18 closure 2026-06-03) — wraps `poolManager.swap` in `poolManager.unlock`. **F-20 closure 2026-06-09**: `settle`/`take` + slippage check moved INTO `unlockCallback` (the only window the global lock is held); real v4 PM's `pm.unlock` reverts with `CurrencyNotSettled` if any delta is still open at unlock end. Target chain: Unichain mainnet (130), PM `0x1F98400000000000000000000000000000000004` (NOT Sepolia PM `0x00B0…62AC`).

**Test harness** (F-16 closure 2026-06-05): `test/utils/ExposedHook.sol` subclasses `CrossPoolHedgeHook` and re-exposes `exposed_executeCrossPoolHedge(bytes32)` + `exposed_seedHedge(...)`. `BaseTest.t.sol` + `CrossPoolHedgeForkMainnet.t.sol` deploy the harness (not prod) via `HookMiner`. Pure-read `exposed_positionId` stays on prod. **Never deploy the harness on-chain.**

`src/libraries/CorrelationLib.sol` exists but is **not wired** into `_isCorrelated` — don't import without a design amendment.

## Testing

**73 RPC-free + 14 fork** (2 Sepolia / 12 mainnet, 14 self-skip without RPC) currently. **87 total**. Fork tests self-skip without `UNICHAIN_SEPOLIA_RPC_URL` / `UNICHAIN_RPC_URL`. Test mutator helpers (`exposed_seedHedge`, `exposed_executeCrossPoolHedge`, `exposed_afterAddLiquidity`, `exposed_afterRemoveLiquidity`, `exposed_activeOwners`, `exposed_rebalancerListLength`, `exposed_setUsdcSentinel`, `exposed_setMaxNotional`, `exposed_setSqrtPriceX96Cached`) are on `ExposedHook` only — call them via `hook.exposed_*(...)` where `hook` is the harness instance. The new F-19 Pool spot price mutators write storage directly (bypass `onlyOwner`) because the harness is trusted. ~~66 RPC-free / 7 fork (2026-06-09 F-20 closure)~~ **AMENDED 2026-06-10**: 69 RPC-free / 78 total (F-19 closure), further amended 2026-06-10 to **73 RPC-free / 87 total** (F-21 Ownable2Step closure + Pool spot price fork file landed; see design §19).

## Known gaps

- **F-15, F-16, F-18, F-19, F-20 CLOSED** — see `cross-pool-hedging-router/docs/ai/design/security-audit.md` for full audit history. F-19 = USDC notional via Pool spot price (pool spot-price, no external oracle; closed 2026-06-10). F-20 = settle/take must run inside unlock callback (MockPoolManager silently dropped the invariant; only the real PM enforced it; surfaced by 2026-06-09 mainnet fork tests).
- **F-03, F-09, F-09b, F-11, F-14, F-17 CLOSED 2026-06-05** — trivial audit fixes landed in `src/CrossPoolHedgeHook.sol`; 7 new tests across `CrossPoolHedgeHook.t.sol`, `HookRebalanceGate.t.sol`, `ZeroSender.t.sol`. 50 → 57 RPC-free tests. See `docs/ai/plans/2026-06-05-audit-trivial-fixes.md` (in plan archive).
- **F-14 ID collision RESOLVED 2026-06-06** — three-way collision (F-14 = address(0) sender, F-18 = USDC notional, F-18 = unlock-callback) resolved by renumbering USDC notional → F-19. ~~F-14 ID collision — source `src/CrossPoolHedgeHook.sol:378` refs `[[project_deferred_items]] F-18` (USDC notional) but audit F-18 = unlock-callback (closed) and audit F-14 = `address(0)` sender. Three-way collision. Renumber.~~ See [[feedback_audit_doc_self_drift_2026_06_05]] + [[project_rebalance_v2_event_gap]]. F-19 closed 2026-06-10 via Pool spot price (see design §18 + security-audit §F-19).
- **Open audit items**: F-07 (O(n·m) DoS in `_maybePairPosition` — needs `/review-design` first), owner hardening (`Ownable2Step` + `TimelockController`).
- **Forge lint**: pre-existing `unsafe-typecast` warnings in `src/CrossPoolHedgeHook.sol` `_executeCrossPoolHedge` body (safe per uint128 bound). Suppress with `// forge-lint: disable-next-line(unsafe-typecast)` when touching.

## Quick verification

```bash
cd cross-pool-hedging-router
forge fmt --check
forge build
forge test --no-match-path "test/integration/*Fork*.t.sol"
grep -nE 'function exposed_(executeCrossPoolHedge|seedHedge)' src/CrossPoolHedgeHook.sol   # must be 0
```

## Tooling

- **ai-devkit CLI** drives the dev lifecycle (`.ai-devkit.json`). 7 phases: requirements → design → planning → implementation → testing → deployment → monitoring. Use `npx ai-devkit@latest memory search --query "..."` for project knowledge; `npx ai-devkit@latest memory store ...` for new findings. Phases have matching skills: `dev-lifecycle`, `structured-debug`, `document-code`, `memory`, `simplify-implementation`, `technical-writer`, `verify`, `tdd`.
- **Custom slash commands** at `.claude/commands/` — 9 project-defined workflow commands: `check-implementation`, `code-review`, `execute-plan`, `new-requirement`, `remember`, `review-design`, `review-requirements`, `update-planning`, `writing-test`. Use these for the matching phase; do not reimplement the workflow inline.
- **Project memory** persists across sessions at `/Users/kyler/.claude/projects/-Users-kyler-repos-hedgeman/memory/`. Index: `MEMORY.md`. File-based, separate from the ai-devkit `memory` CLI store. Project-scoped Claude auto-memory — save when a finding is non-obvious, not derivable from current code, or corrects a recurring mistake. Don't save ephemeral state, code patterns, or git history.
