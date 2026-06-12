// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {CrossPoolHedgeHook} from "../../src/CrossPoolHedgeHook.sol";
import {TestBaseCrossPoolHedge} from "../BaseTest.t.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

/// @notice Integration tests for CrossPoolHedgeHook — 2-pool hedge pairing + execution
contract CrossPoolHedgeIntegrationTest is TestBaseCrossPoolHedge {
    using CurrencyLibrary for Currency;

    address public owner = address(0x1);
    address public user1 = address(0x2);
    address public user2 = address(0x3);

    address constant MOCK_PM = address(0xdead);

    Currency constant USDC = Currency.wrap(address(0xA0));
    Currency constant WETH = Currency.wrap(address(0xC0));
    Currency constant WBTC = Currency.wrap(address(0xB0));

    PoolKey public poolETH_USDC;
    PoolKey public poolWBTC_USDC;

    function setUp() public {
        poolManager = IPoolManager(MOCK_PM);
        _deployHook(poolManager, owner);

        poolETH_USDC =
            PoolKey({currency0: WETH, currency1: USDC, fee: 3000, tickSpacing: 60, hooks: IHooks(address(hook))});

        poolWBTC_USDC =
            PoolKey({currency0: WBTC, currency1: USDC, fee: 3000, tickSpacing: 60, hooks: IHooks(address(hook))});

        vm.prank(owner);
        hook.setCorrelationParams(poolETH_USDC, poolWBTC_USDC, true, 0.5e18, address(0));
    }

    function test_hookPermissions_correctlySet() public {
        Hooks.Permissions memory perms = hook.getHookPermissions();
        assertTrue(perms.afterAddLiquidity);
        assertTrue(perms.afterRemoveLiquidity);
        assertFalse(perms.beforeAddLiquidity);
    }

    function test_twoUsers_addLiquidity_crossPool_paired() public {
        bytes32 positionIdA = _simulateAddLiquidity(user1, poolETH_USDC, int256(1000e18));
        assertTrue(hook.getPosition(positionIdA).isActive);
        assertTrue(hook.getPosition(positionIdA).hedgeId == bytes32(0));

        bytes32 positionIdB = _simulateAddLiquidity(user2, poolWBTC_USDC, int256(500e18));

        assertTrue(hook.getPosition(positionIdB).hedgeId != bytes32(0));
        assertEq(hook.getPosition(positionIdA).hedgeId, hook.getPosition(positionIdB).hedgeId);

        CrossPoolHedgeHook.HedgePair memory hedge = hook.getHedge(hook.getPosition(positionIdA).hedgeId);
        assertFalse(hedge.executed);
    }

    function test_removeLiquidity_triggersHedgeExecution() public {
        bytes32 positionIdA = _simulateAddLiquidity(user1, poolETH_USDC, int256(1000e18));
        bytes32 positionIdB = _simulateAddLiquidity(user2, poolWBTC_USDC, int256(500e18));

        bytes32 hedgeId = hook.getPosition(positionIdA).hedgeId;
        assertTrue(hedgeId != bytes32(0));

        _simulateRemoveLiquidity(user1, poolETH_USDC, positionIdA, int256(1000e18));

        CrossPoolHedgeHook.HedgePair memory hedge = hook.getHedge(hedgeId);
        assertTrue(hedge.executed);
    }

    function _simulateAddLiquidity(address user, PoolKey memory poolKey, int256 liquidityAmount)
        internal
        returns (bytes32 positionId)
    {
        int24 tickLower = -600;
        int24 tickUpper = 600;
        bytes32 salt = bytes32(uint256(1));

        ModifyLiquidityParams memory params = ModifyLiquidityParams({
            tickLower: tickLower, tickUpper: tickUpper, liquidityDelta: liquidityAmount, salt: salt
        });

        positionId = keccak256(abi.encode(poolKey, user, tickLower, tickUpper, salt));

        vm.prank(address(poolManager));
        (bytes4 selector, BalanceDelta delta) =
            hook.afterAddLiquidity(user, poolKey, params, BalanceDelta.wrap(0), BalanceDelta.wrap(0), "");
        assertEq(selector, hook.afterAddLiquidity.selector);
    }

    function _simulateRemoveLiquidity(address user, PoolKey memory poolKey, bytes32 positionId, int256 removeAmount)
        internal
    {
        CrossPoolHedgeHook.HedgePosition memory pos = hook.getPosition(positionId);
        require(pos.isActive, "Position not active");

        ModifyLiquidityParams memory params = ModifyLiquidityParams({
            tickLower: pos.tickLower, tickUpper: pos.tickUpper, liquidityDelta: -removeAmount, salt: pos.salt
        });

        vm.prank(address(poolManager));
        (bytes4 selector, BalanceDelta delta) =
            hook.afterRemoveLiquidity(user, poolKey, params, BalanceDelta.wrap(0), BalanceDelta.wrap(0), "");
        assertEq(selector, hook.afterRemoveLiquidity.selector);
    }
}
