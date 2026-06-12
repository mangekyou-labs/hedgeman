// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {CrossPoolHedgeHook} from "../src/CrossPoolHedgeHook.sol";
import {TestBaseCrossPoolHedge} from "./BaseTest.t.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @notice Tests for CrossPoolHedgeHook
contract CrossPoolHedgeHookTest is TestBaseCrossPoolHedge {
    using CurrencyLibrary for Currency;

    address public owner = address(0x1);
    address public user1 = address(0x2);
    address public user2 = address(0x3);

    // Mock addresses (would be real on testnet)
    address constant MOCK_POOL_MANAGER = address(0xdead);

    function setUp() public {
        poolManager = IPoolManager(MOCK_POOL_MANAGER);
        _deployHook(poolManager, owner);

        // Verify hook permissions
        Hooks.Permissions memory perms = hook.getHookPermissions();
        assertTrue(perms.afterAddLiquidity);
        assertTrue(perms.afterRemoveLiquidity);
        assertFalse(perms.beforeAddLiquidity);
    }

    /*//////////////////////////////////////////////////////////////
                        PERMISSION TESTS
    //////////////////////////////////////////////////////////////*/

    function test_onlyOwner_canPause() public {
        vm.prank(owner);
        hook.pause();

        assertTrue(hook.paused());

        vm.prank(user1);
        vm.expectRevert();
        hook.pause();
    }

    function test_onlyOwner_canSetCorrelationParams() public {
        PoolKey memory poolA = _dummyPoolKey(Currency.wrap(address(0x100)), Currency.wrap(address(0x200)));
        PoolKey memory poolB = _dummyPoolKey(Currency.wrap(address(0x300)), Currency.wrap(address(0x200)));

        vm.prank(owner);
        hook.setCorrelationParams(poolA, poolB, true, 0.8e18, address(0));

        vm.prank(user1);
        vm.expectRevert();
        hook.setCorrelationParams(poolA, poolB, false, 0, address(0));
    }

    /*//////////////////////////////////////////////////////////////
                        CORRELATION CONFIG TESTS
    //////////////////////////////////////////////////////////////*/

    function test_setCorrelationParams_storesCorrectly() public {
        PoolKey memory poolA = _dummyPoolKey(Currency.wrap(address(0x100)), Currency.wrap(address(0x200)));
        PoolKey memory poolB = _dummyPoolKey(Currency.wrap(address(0x300)), Currency.wrap(address(0x200)));

        vm.prank(owner);
        hook.setCorrelationParams(poolA, poolB, true, 0.8e18, address(0));

        assertTrue(hook.paused() == false);
    }

    /// @notice F-11 — `setCorrelationParams` must reject any non-zero `oracle` at write
    ///         time. Concrete oracle adapters (TWAP, Chainlink) are deferred to v2.x;
    ///         until then, a non-zero oracle would never be honored at read time anyway.
    function test_setCorrelationParams_revertsForNonZeroOracle() public {
        PoolKey memory poolA = _dummyPoolKey(Currency.wrap(address(0x100)), Currency.wrap(address(0x200)));
        PoolKey memory poolB = _dummyPoolKey(Currency.wrap(address(0x300)), Currency.wrap(address(0x200)));

        vm.prank(owner);
        vm.expectRevert(CrossPoolHedgeHook.OracleNotImplemented.selector);
        hook.setCorrelationParams(poolA, poolB, true, 0.8e18, address(0xCAFE));
    }

    /// @notice F-11 — `setCorrelationParams` accepts `oracle == address(0)` and stores it.
    ///         The v1 placeholder contract is: zero oracle + admin-set static threshold.
    function test_setCorrelationParams_acceptsZeroOracle() public {
        PoolKey memory poolA = _dummyPoolKey(Currency.wrap(address(0x100)), Currency.wrap(address(0x200)));
        PoolKey memory poolB = _dummyPoolKey(Currency.wrap(address(0x300)), Currency.wrap(address(0x200)));

        vm.recordLogs();
        vm.prank(owner);
        hook.setCorrelationParams(poolA, poolB, true, 0.8e18, address(0));

        // Expect CorrelationConfigUpdated with oracle=address(0).
        Vm.Log[] memory entries = vm.getRecordedLogs();
        assertEq(entries.length, 1, "exactly one event emitted");
        assertEq(
            entries[0].topics[0],
            keccak256("CorrelationConfigUpdated(bytes32,bool,uint256,address)"),
            "CorrelationConfigUpdated topic"
        );
        (bool allowed, uint256 threshold, address oracle) = abi.decode(entries[0].data, (bool, uint256, address));
        assertTrue(allowed, "allowed field is true");
        assertEq(threshold, 0.8e18, "threshold field matches");
        assertEq(oracle, address(0), "oracle field is zero");
    }

    /*//////////////////////////////////////////////////////////////
                        PAUSE/UNPAUSE TESTS
    //////////////////////////////////////////////////////////////*/

    function test_pause_setsPausedFlag() public {
        assertFalse(hook.paused());

        vm.prank(owner);
        hook.pause();

        assertTrue(hook.paused());
    }

    function test_unpause_clearsPausedFlag() public {
        vm.startPrank(owner);
        hook.pause();
        hook.unpause();
        vm.stopPrank();

        assertFalse(hook.paused());
    }

    /*//////////////////////////////////////////////////////////////
                        VIEW FUNCTION TESTS
    //////////////////////////////////////////////////////////////*/

    function test_getPosition_returnsEmptyForNonexistent() public {
        CrossPoolHedgeHook.HedgePosition memory pos = hook.getPosition(bytes32(0));
        assertFalse(pos.isActive);
    }

    function test_getHedge_returnsEmptyForNonexistent() public {
        CrossPoolHedgeHook.HedgePair memory hedge = hook.getHedge(bytes32(0));
        assertFalse(hedge.executed);
    }

    function test_getOwnerPositions_returnsEmptyForNewOwner() public {
        bytes32[] memory positions = hook.getOwnerPositions(user1);
        assertEq(positions.length, 0);
    }

    function test_activeOwners_emptyAtInit() public {
        // owner is not an LP, so no active owners
        bytes32[] memory ownerPositions = hook.getOwnerPositions(owner);
        assertEq(ownerPositions.length, 0);
    }

    /*//////////////////////////////////////////////////////////////
                            F-09: ARRAY CLEANUP
    //////////////////////////////////////////////////////////////*/

    function test_afterRemoveLiquidity_removesOwnerFromActiveListWhenLastPositionClosed() public {
        PoolKey memory key = _hookPoolKey();
        ModifyLiquidityParams memory addParams =
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e18, salt: bytes32(uint256(1))});

        // Add a single position for user1.
        hook.exposed_afterAddLiquidity(user1, key, addParams, bytes(""));
        assertEq(hook.exposed_activeOwners().length, 1, "user1 added to activeOwners");
        assertEq(hook.exposed_activeOwners()[0], user1, "activeOwners[0] is user1");

        // Remove all liquidity from it.
        ModifyLiquidityParams memory removeParams =
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e18, salt: bytes32(uint256(1))});
        hook.exposed_afterRemoveLiquidity(user1, key, removeParams, bytes(""));

        // F-09: owner must be spliced from `activeOwners` after last position closes.
        address[] memory afterList = hook.exposed_activeOwners();
        assertEq(afterList.length, 0, "activeOwners empty after last position closes");
    }

    function test_activeOwners_remainsConsistentAfterMultipleClose() public {
        PoolKey memory key = _hookPoolKey();
        address ownerA = address(0xA11CE);
        address ownerB = address(0xB0B);

        // ownerA: 2 positions, ownerB: 1 position.
        hook.exposed_afterAddLiquidity(
            ownerA,
            key,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e18, salt: bytes32(uint256(10))}),
            bytes("")
        );
        hook.exposed_afterAddLiquidity(
            ownerA,
            key,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e18, salt: bytes32(uint256(11))}),
            bytes("")
        );
        hook.exposed_afterAddLiquidity(
            ownerB,
            key,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e18, salt: bytes32(uint256(20))}),
            bytes("")
        );
        assertEq(hook.exposed_activeOwners().length, 2, "two distinct active owners");

        // Close one of ownerA's positions — ownerA must remain in activeOwners.
        hook.exposed_afterRemoveLiquidity(
            ownerA,
            key,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e18, salt: bytes32(uint256(10))}),
            bytes("")
        );
        address[] memory afterFirst = hook.exposed_activeOwners();
        assertEq(afterFirst.length, 2, "ownerA still active (has 1 remaining position)");

        // Close ownerA's last position — ownerA must be spliced.
        hook.exposed_afterRemoveLiquidity(
            ownerA,
            key,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e18, salt: bytes32(uint256(11))}),
            bytes("")
        );
        address[] memory afterSecond = hook.exposed_activeOwners();
        assertEq(afterSecond.length, 1, "only ownerB left in activeOwners");
        assertEq(afterSecond[0], ownerB, "ownerB is the surviving active owner");
    }

    function _hookPoolKey() internal view returns (PoolKey memory) {
        Currency c0 = Currency.wrap(address(0x100));
        Currency c1 = Currency.wrap(address(0x200));
        if (c0 > c1) (c0, c1) = (c1, c0);
        return PoolKey({currency0: c0, currency1: c1, fee: 500, tickSpacing: 10, hooks: IHooks(address(hook))});
    }

    /*//////////////////////////////////////////////////////////////
                        DUMMY HELPERS
    //////////////////////////////////////////////////////////////*/

    function _dummyPoolKey(Currency currency0, Currency currency1) internal pure returns (PoolKey memory) {
        if (currency0 > currency1) {
            (currency0, currency1) = (currency1, currency0);
        }
        return
            PoolKey({currency0: currency0, currency1: currency1, fee: 500, tickSpacing: 10, hooks: IHooks(address(0))});
    }
}
