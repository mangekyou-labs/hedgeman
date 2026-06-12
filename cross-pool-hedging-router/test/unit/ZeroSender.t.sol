// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {CrossPoolHedgeHook} from "../../src/CrossPoolHedgeHook.sol";
import {TestBaseCrossPoolHedge} from "../BaseTest.t.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @notice F-14 — zero-sender guard on hook liquidity callbacks. Both `_afterAddLiquidity`
///         and `_afterRemoveLiquidity` must reject `sender == address(0)`. Without this
///         guard, an EOA-initiated zero-sender path (e.g., a malformed PoolManager
///         unlock callback) could pollute the `positions` mapping and `activeOwners` set.
contract ZeroSenderTest is TestBaseCrossPoolHedge {
    using CurrencyLibrary for Currency;

    address constant OWNER_ADDR = address(0x1);
    address constant MOCK_POOL_MANAGER_ADDR = address(0xdead);

    function setUp() public {
        poolManager = IPoolManager(MOCK_POOL_MANAGER_ADDR);
        _deployHook(poolManager, OWNER_ADDR);
    }

    function test_afterAddLiquidity_revertsForZeroSender() public {
        PoolKey memory key = _hookPoolKey();
        ModifyLiquidityParams memory params =
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e18, salt: bytes32(0)});

        vm.expectRevert(CrossPoolHedgeHook.ZeroAddress.selector);
        hook.exposed_afterAddLiquidity(address(0), key, params, bytes(""));
    }

    function test_afterRemoveLiquidity_revertsForZeroSender() public {
        PoolKey memory key = _hookPoolKey();
        ModifyLiquidityParams memory params =
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e18, salt: bytes32(0)});

        vm.expectRevert(CrossPoolHedgeHook.ZeroAddress.selector);
        hook.exposed_afterRemoveLiquidity(address(0), key, params, bytes(""));
    }

    function _hookPoolKey() internal view returns (PoolKey memory) {
        Currency c0 = Currency.wrap(address(0x100));
        Currency c1 = Currency.wrap(address(0x200));
        if (c0 > c1) (c0, c1) = (c1, c0);
        return PoolKey({currency0: c0, currency1: c1, fee: 500, tickSpacing: 10, hooks: IHooks(address(hook))});
    }
}
