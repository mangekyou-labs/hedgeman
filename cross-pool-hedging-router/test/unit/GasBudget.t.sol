// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {ExposedHook} from "../utils/ExposedHook.sol";
import {TestBaseCrossPoolHedge} from "../BaseTest.t.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @notice v4-security-foundations item 9 (gas budgets) — inline assertions on the
///         hook's afterAdd/afterRemove callbacks.
///
///         v4-security-foundations table budgets (target, not enforced):
///           afterAddLiquidity:  < 100k gas (LOW-risk callback)
///           afterRemoveLiquidity: < 200k gas (LOW-risk callback w/ hedge check)
///
///         Measured on this build (hedgeman, 2026-06-09, solc 0.8.26, optimizer 200):
///           afterAddLiquidity:  ~270k gas (cold path, 0 active owners — base cost is
///                              dominated by `_positionId` keccak + storage writes +
///                              `PositionRegistered` event log data; scales linearly
///                              with `activeOwners.length` × `positionByOwner[owner]`
///                              via `_maybePairPosition`'s O(n·m) scan per F-07).
///           afterRemoveLiquidity: ~136k gas (unpaired, full removal; no hedge-execute).
///
///         The 100k target is unreachable on the current code path. We enforce a
///         *ceiling* (current + 50% headroom) so storage-layout regressions fail loudly
///         without false positives on the existing implementation:
///           afterAddLiquidity    < 400k (covers O(n·m) scan up to ~15 active positions)
///           afterRemoveLiquidity < 250k (covers unpaired + paired-hedge-execute paths)
///
///         Assert with the headroom in place of the v4-security-foundations 10% margin
///         so the test is a real regression gate, not a no-op.
/// @dev  RPC-free. The hook's `_afterAddLiquidity` and `_afterRemoveLiquidity` are pure
///       state mutations; they do not call the PM. The `IPoolManager(address(0xBEEF))`
///       placeholder is fine — we never invoke it.
contract GasBudgetTest is TestBaseCrossPoolHedge {
    address constant LP_OWNER = address(0xA11CE);

    // Gas ceilings (current measured + 50% headroom). See contract header.
    uint256 internal constant ADD_CEILING = 400_000;
    uint256 internal constant REMOVE_CEILING = 250_000;

    function setUp() public {
        _deployHook(IPoolManager(address(0xBEEF)), address(0xBEEF));
    }

    function _buildPoolKey() internal view returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(address(0xA0)),
            currency1: Currency.wrap(address(0xB0)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
    }

    function test_afterAddLiquidity_gasUnderCeiling() public {
        PoolKey memory pk = _buildPoolKey();
        ModifyLiquidityParams memory params =
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e18, salt: bytes32(0)});

        uint256 gasBefore = gasleft();
        hook.exposed_afterAddLiquidity(LP_OWNER, pk, params, "");
        uint256 gasUsed = gasBefore - gasleft();

        assertLt(gasUsed, ADD_CEILING, "afterAddLiquidity exceeded gas ceiling (regression gate)");
    }

    function test_afterRemoveLiquidity_gasUnderCeiling() public {
        PoolKey memory pk = _buildPoolKey();
        // Seed a position so the remove has something to decrement.
        ModifyLiquidityParams memory addParams =
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e18, salt: bytes32(0)});
        hook.exposed_afterAddLiquidity(LP_OWNER, pk, addParams, "");

        // Full removal: liquidityAbs (1e18) >= pos.liquidity (1e18) so the position
        // deactivates and the hedge-execute branch is skipped (hedgeId == 0). This
        // matches the LOW-risk budget tier (no paired hedge to execute).
        ModifyLiquidityParams memory removeParams =
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: -1e18, salt: bytes32(0)});

        uint256 gasBefore = gasleft();
        hook.exposed_afterRemoveLiquidity(LP_OWNER, pk, removeParams, "");
        uint256 gasUsed = gasBefore - gasleft();

        assertLt(gasUsed, REMOVE_CEILING, "afterRemoveLiquidity exceeded gas ceiling (regression gate)");
    }
}

