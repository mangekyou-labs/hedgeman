// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {CrossPoolHedgeHook} from "../../src/CrossPoolHedgeHook.sol";
import {TestBaseCrossPoolHedge} from "../BaseTest.t.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";

/// @notice T3.3 — Fuzz the v1 placeholder notional math: for any (liqA, liqB),
///         notionalImbalanceUSDC == (liqA - liqB) * STATIC_USDC_PRICE and
///         absNotionalImbalanceUSDC == |liqA - liqB| * STATIC_USDC_PRICE.
///         Real notional math (LiquidityAmounts) is deferred to v2.x per F-19.
contract RebalanceV2FuzzTest is TestBaseCrossPoolHedge {
    address constant OWNER_ADDR = address(0x1);
    address constant MOCK_POOL_MANAGER_ADDR = address(0xdead);

    bytes32 constant V2_SELECTOR =
        keccak256("RebalanceRequiredV2(bytes32,bytes32,bytes32,int256,uint256,address,bytes32)");

    function setUp() public {
        poolManager = IPoolManager(MOCK_POOL_MANAGER_ADDR);
        _deployHook(poolManager, OWNER_ADDR);
    }

    function _dummyPoolKey(Currency c0, Currency c1) internal pure returns (PoolKey memory) {
        if (c0 > c1) (c0, c1) = (c1, c0);
        return PoolKey({currency0: c0, currency1: c1, fee: 500, tickSpacing: 10, hooks: IHooks(address(0))});
    }

    /// @notice Fuzz — placeholder contract holds across the full uint128 range, including
    ///         balanced (liqA == liqB) and one-sided (liqB == 0) extremes.
    function testFuzz_usdcNotional_isLiqImbalanceTimesStaticUsdcPrice(uint128 liqA, uint128 liqB) public {
        PoolKey memory keyA = _dummyPoolKey(Currency.wrap(address(0x100)), Currency.wrap(address(0x200)));
        PoolKey memory keyB = _dummyPoolKey(Currency.wrap(address(0x300)), Currency.wrap(address(0x400)));

        bytes32 posA =
            hook.exposed_positionId(keyA, address(0xA11CE), keyA.tickSpacing, keyA.tickSpacing * 2, bytes32(0));
        bytes32 posB = hook.exposed_positionId(keyB, address(0xB0B), keyB.tickSpacing, keyB.tickSpacing * 2, bytes32(0));

        bytes32 hedgeId = hook.exposed_seedHedge(posA, posB, liqA, liqB, keyA, keyB);

        int256 expectedSigned = int256(uint256(liqA)) - int256(uint256(liqB));
        int256 expectedNotional = expectedSigned * int256(1e6);
        uint256 expectedAbs = (liqA >= liqB ? uint256(liqA - liqB) : uint256(liqB - liqA)) * 1e6;

        vm.recordLogs();
        hook.exposed_executeCrossPoolHedge(hedgeId);

        Vm.Log[] memory entries = vm.getRecordedLogs();
        int256 actualNotional;
        uint256 actualAbs;
        bool found;
        for (uint256 i; i < entries.length; i++) {
            if (entries[i].topics[0] == V2_SELECTOR) {
                (actualNotional, actualAbs,,) = abi.decode(entries[i].data, (int256, uint256, address, bytes32));
                found = true;
                break;
            }
        }
        assertTrue(found, "V2 event not emitted");
        assertEq(actualNotional, expectedNotional, "signed notional mismatch");
        assertEq(actualAbs, expectedAbs, "abs notional mismatch");
    }

    /// @notice F-19 Pool spot price — for any (sqrtPriceX96, liquidity) within TickMath bounds,
    ///         the USDC-involved notional emitted equals the USDC amount from
    ///         `LiquidityAmounts.getAmountsForLiquidity` (deterministic, no oracle).
    ///         Sentinel lands at currency0 in both pool keys (sentinel addr < others),
    ///         so `amount0` is the USDC amount for both sides; prod branch picks
    ///         `amount0` via `currency0 == usdc` check.
    function testFuzz_PoolSpotPrice_notionalEqualsUsdcAmount_overUint128Range(
        uint160 sqrtPriceX96,
        uint128 liquidityA,
        uint128 liquidityB
    ) public {
        // Bound to valid sqrtPrice range (MIN_SQRT_RATIO is exact-min, add 1 to avoid
        // TickMath revert on the boundary at 0; cap below MAX_SQRT_RATIO for same reason).
        sqrtPriceX96 = uint160(bound(uint256(sqrtPriceX96), TickMath.MIN_SQRT_PRICE + 1, TickMath.MAX_SQRT_PRICE - 1));
        liquidityA = uint128(bound(uint256(liquidityA), 1, type(uint128).max));
        liquidityB = uint128(bound(uint256(liquidityB), 1, type(uint128).max));

        // Sentinel at low addr so it lands at currency0 after v4 sort.
        uint160 sentinelU = 0x01;
        address sentinel = address(sentinelU);
        hook.exposed_setUsdcSentinel(sentinel);

        // otherA / otherB use high-bit-XOR so they're > sentinel regardless of sentinel's value.
        address otherA = address(sentinelU ^ uint160(0xA100000000000000000000000000000000000000));
        address otherB = address(sentinelU ^ uint160(0xB100000000000000000000000000000000000000));

        PoolKey memory keyA = _dummyPoolKey(Currency.wrap(sentinel), Currency.wrap(otherA));
        PoolKey memory keyB = _dummyPoolKey(Currency.wrap(sentinel), Currency.wrap(otherB));

        bytes32 posA =
            hook.exposed_positionId(keyA, address(0xA11CE), keyA.tickSpacing, keyA.tickSpacing * 2, bytes32(0));
        bytes32 posB = hook.exposed_positionId(keyB, address(0xB0B), keyB.tickSpacing, keyB.tickSpacing * 2, bytes32(0));

        bytes32 hedgeId = hook.exposed_seedHedge(posA, posB, liquidityA, liquidityB, keyA, keyB);

        // Inject cached sqrtPriceX96 (MockPoolManager reverts on getSlot0).
        hook.exposed_setSqrtPriceX96Cached(posA, sqrtPriceX96);
        hook.exposed_setSqrtPriceX96Cached(posB, sqrtPriceX96);

        // Compute expected USDC amount per side via LiquidityAmounts (sentinel at currency0).
        (int256 expectedNotional, uint256 expectedAbs) =
            _expectedUsdcImbalance(sqrtPriceX96, keyA.tickSpacing, liquidityA, liquidityB);

        vm.recordLogs();
        hook.exposed_executeCrossPoolHedge(hedgeId);

        Vm.Log[] memory entries = vm.getRecordedLogs();
        int256 actualNotional;
        uint256 actualAbs;
        bytes32 actualTag;
        bool found;
        for (uint256 i; i < entries.length; i++) {
            if (entries[i].topics[0] == V2_SELECTOR) {
                (actualNotional, actualAbs,, actualTag) =
                    abi.decode(entries[i].data, (int256, uint256, address, bytes32));
                found = true;
                break;
            }
        }
        assertTrue(found, "V2 event not emitted");
        assertEq(actualTag, keccak256("PoolSpotPriceV1"), "Pool spot price tag mismatch");
        assertEq(actualNotional, expectedNotional, "Pool spot price signed notional mismatch (LiquidityAmounts)");
        assertEq(actualAbs, expectedAbs, "Pool spot price abs notional mismatch");
    }

    /// @dev Extracted to keep the fuzz body within Solidity's stack-depth limit.
    ///      Sentinel lands at currency0 in both pool keys, so `amount0` is the USDC amount.
    function _expectedUsdcImbalance(uint160 sqrtPriceX96, int24 tickSpacing, uint128 liquidityA, uint128 liquidityB)
        internal
        pure
        returns (int256 signedNotional, uint256 absNotional)
    {
        uint160 sqrtPriceLower = TickMath.getSqrtPriceAtTick(tickSpacing);
        uint160 sqrtPriceUpper = TickMath.getSqrtPriceAtTick(tickSpacing * 2);
        (uint256 amt0A,) =
            LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtPriceLower, sqrtPriceUpper, liquidityA);
        (uint256 amt0B,) =
            LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtPriceLower, sqrtPriceUpper, liquidityB);
        signedNotional = int256(amt0A) - int256(amt0B);
        absNotional = signedNotional >= 0 ? uint256(signedNotional) : uint256(-signedNotional);
    }
}
