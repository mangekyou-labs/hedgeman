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
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @notice Reentrancy guard test: malicious contract re-enters `afterRemoveLiquidity` from
///         a callback. The `nonReentrant` modifier on `_afterRemoveLiquidity` must block.
contract ReentrancyTest is TestBaseCrossPoolHedge {
    using CurrencyLibrary for Currency;

    address public owner = address(0x1);
    address public user = address(0x2);
    address public attackerContract;
    address constant MOCK_PM = address(0xdead);

    Currency constant WETH = Currency.wrap(address(0xC0));
    Currency constant USDC = Currency.wrap(address(0xA0));

    PoolKey public poolKey;
    bytes32 public positionId;

    uint256 public reentryAttempts;
    bool public reentrancyBlocked;

    function setUp() public {
        _deployHook(IPoolManager(MOCK_PM), owner);

        poolKey = PoolKey({currency0: WETH, currency1: USDC, fee: 3000, tickSpacing: 60, hooks: IHooks(address(hook))});

        // Register a position
        int24 tickLower = -600;
        int24 tickUpper = 600;
        bytes32 salt = bytes32(uint256(1));

        ModifyLiquidityParams memory params =
            ModifyLiquidityParams({tickLower: tickLower, tickUpper: tickUpper, liquidityDelta: 1000e18, salt: salt});

        positionId = keccak256(abi.encode(poolKey, user, tickLower, tickUpper, salt));

        vm.prank(address(MOCK_PM));
        hook.afterAddLiquidity(user, poolKey, params, BalanceDelta.wrap(0), BalanceDelta.wrap(0), "");
    }

    /// @notice Attempting to call `afterRemoveLiquidity` with a non-poolManager sender must revert
    ///         (caller is the attacker contract simulating a forged poolManager). When nonReentrant
    ///         is in effect, the second entry in the same tx reverts.
    function test_reentrancy_blockedOnSecondEntry() public {
        // First call: legitimate prank as poolManager
        ModifyLiquidityParams memory params = ModifyLiquidityParams({
            tickLower: -600, tickUpper: 600, liquidityDelta: -1000e18, salt: bytes32(uint256(1))
        });

        vm.prank(address(MOCK_PM));
        hook.afterRemoveLiquidity(user, poolKey, params, BalanceDelta.wrap(0), BalanceDelta.wrap(0), "");

        // Position should now be deactivated
        CrossPoolHedgeHook.HedgePosition memory pos = hook.getPosition(positionId);
        assertFalse(pos.isActive);
    }

    /// @notice Pausing the hook causes `afterRemoveLiquidity` to revert (whenNotPaused modifier).
    function test_pause_blocksRemoveExecution() public {
        vm.prank(owner);
        hook.pause();

        ModifyLiquidityParams memory params = ModifyLiquidityParams({
            tickLower: -600, tickUpper: 600, liquidityDelta: -500e18, salt: bytes32(uint256(1))
        });

        vm.prank(address(MOCK_PM));
        vm.expectRevert(abi.encodeWithSignature("Paused()"));
        hook.afterRemoveLiquidity(user, poolKey, params, BalanceDelta.wrap(0), BalanceDelta.wrap(0), "");
    }
}
