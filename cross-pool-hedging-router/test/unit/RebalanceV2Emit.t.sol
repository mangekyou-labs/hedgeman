// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {CrossPoolHedgeHook} from "../../src/CrossPoolHedgeHook.sol";
import {TestBaseCrossPoolHedge} from "../BaseTest.t.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

/// @notice T3.2 — #43-46. RebalanceRequiredV2 dual-emit, priceSourceTag, v1 placeholder
///         notional math, and absence of V2 emit outside _executeCrossPoolHedge.
contract RebalanceV2EmitTest is TestBaseCrossPoolHedge {
    address constant OWNER_ADDR = address(0x1);
    address constant MOCK_POOL_MANAGER_ADDR = address(0xdead);

    bytes32 constant V2_SELECTOR =
        keccak256("RebalanceRequiredV2(bytes32,bytes32,bytes32,int256,uint256,address,bytes32)");

    bytes32 constant V0_SELECTOR = keccak256("RebalanceRequired(bytes32,bytes32,bytes32,int256,uint256,address)");

    function setUp() public {
        poolManager = IPoolManager(MOCK_POOL_MANAGER_ADDR);
        _deployHook(poolManager, OWNER_ADDR);
    }

    function _dummyPoolKey(Currency currency0, Currency currency1) internal pure returns (PoolKey memory) {
        if (currency0 > currency1) {
            (currency0, currency1) = (currency1, currency0);
        }
        return
            PoolKey({currency0: currency0, currency1: currency1, fee: 500, tickSpacing: 10, hooks: IHooks(address(0))});
    }

    function _seedPairedHedge(uint128 liqA, uint128 liqB)
        internal
        returns (bytes32 hedgeId, bytes32 positionA, bytes32 positionB, PoolKey memory keyA, PoolKey memory keyB)
    {
        keyA = _dummyPoolKey(Currency.wrap(address(0x100)), Currency.wrap(address(0x200)));
        keyB = _dummyPoolKey(Currency.wrap(address(0x300)), Currency.wrap(address(0x400)));

        positionA = hook.exposed_positionId(keyA, address(0xA11CE), keyA.tickSpacing, keyA.tickSpacing * 2, bytes32(0));
        positionB = hook.exposed_positionId(keyB, address(0xB0B), keyB.tickSpacing, keyB.tickSpacing * 2, bytes32(0));

        hedgeId = hook.exposed_seedHedge(positionA, positionB, liqA, liqB, keyA, keyB);
    }

    /// @notice T3.2 #43 — _executeCrossPoolHedge emits both RebalanceRequired (V0) and
    ///         RebalanceRequiredV2 (V2) in the same call. V2 is canonical, V0 is frozen/deprecated.
    ///         Uses vm.recordLogs + log inspection (not vm.expectEmit) to avoid LIFO matching
    ///         against the intermediate HedgeExecuted emit.
    function test_dualEmit_onPairedRemove() public {
        (bytes32 hedgeId, bytes32 positionA, bytes32 positionB, PoolKey memory keyA,) = _seedPairedHedge(1e18, 5e17);

        vm.recordLogs();
        hook.exposed_executeCrossPoolHedge(hedgeId);
        Vm.Log[] memory entries = vm.getRecordedLogs();

        bool foundV0;
        bool foundV2;
        for (uint256 i; i < entries.length; i++) {
            if (entries[i].topics[0] == V0_SELECTOR) foundV0 = true;
            if (entries[i].topics[0] == V2_SELECTOR) foundV2 = true;
        }
        assertTrue(foundV0, "RebalanceRequired (V0) must be emitted");
        assertTrue(foundV2, "RebalanceRequiredV2 (V2) must be emitted");
    }

    /// @notice T3.2 #44 — priceSourceTag in V2 emit equals keccak256("V1RawLiquidity")
    ///         when the fallback path is taken (no usdcSentinel set). The
    ///         keccak256("StaticThresholdV1") constant remains on prod as V0 back-compat
    ///         for off-chain consumers; new Pool spot price tags are additive.
    function test_priceSourceTag_matchesStaticThresholdV1() public {
        bytes32 expectedTag = keccak256("V1RawLiquidity");

        (bytes32 hedgeId, bytes32 positionA, bytes32 positionB, PoolKey memory keyA,) = _seedPairedHedge(2e18, 1e18);
        int256 liqImb = int256(uint256(2e18) - uint256(1e18));
        int256 expectedV2Notional = liqImb * int256(1e6);

        vm.expectEmit(true, true, true, true, address(hook));
        emit CrossPoolHedgeHook.RebalanceRequiredV2(
            hedgeId, positionA, positionB, expectedV2Notional, uint256(expectedV2Notional), keyA.currency1, expectedTag
        );

        hook.exposed_executeCrossPoolHedge(hedgeId);
    }

    /// @notice T3.2 #45 — fallback path contract: notional = liquidityImbalance * STATIC_USDC_PRICE (1e6).
    ///         Triggered when usdcSentinel == address(0). Real notional math
    ///         (LiquidityAmounts.getAmountsForLiquidity with stored sqrtPrice) lives on
    ///         the USDC-involved Pool spot price — see `test_PoolSpotPrice_usdcInvolved_emitsPoolSpotPriceV1`.
    function test_usdcNotional_isV1PlaceholderScaling() public {
        (bytes32 hedgeId, bytes32 positionA, bytes32 positionB, PoolKey memory keyA,) = _seedPairedHedge(2e18, 1e18);
        int256 liqImb = int256(uint256(2e18) - uint256(1e18));
        int256 expectedNotional = liqImb * int256(1e6);
        Currency expectedSwap = keyA.currency1;

        vm.expectEmit(true, true, true, true, address(hook));
        emit CrossPoolHedgeHook.RebalanceRequiredV2(
            hedgeId,
            positionA,
            positionB,
            expectedNotional,
            uint256(expectedNotional),
            expectedSwap,
            keccak256("V1RawLiquidity")
        );

        vm.recordLogs();
        hook.exposed_executeCrossPoolHedge(hedgeId);

        Vm.Log[] memory entries = vm.getRecordedLogs();
        int256 actualNotional;
        bool foundV2;
        for (uint256 i; i < entries.length; i++) {
            if (entries[i].topics[0] == V2_SELECTOR) {
                (actualNotional,,,) = abi.decode(entries[i].data, (int256, uint256, address, bytes32));
                foundV2 = true;
                break;
            }
        }
        assertTrue(foundV2, "V2 event not found in logs");
        assertEq(actualNotional, expectedNotional, "fallback: liqImbalance * 1e6");
        assertTrue(actualNotional > 0, "notional positive when posA heavier");
    }

    /// @notice F-19 Pool spot price — when usdcSentinel is set AND both pool keys involve the sentinel
    ///         currency, the V2 emit carries a real USDC notional (not raw-liquidity placeholder)
    ///         and tags with keccak256("PoolSpotPriceV1"). Off-chain keeper uses the real
    ///         notional for `absNotionalImbalanceUSDC`-based rebalance filtering.
    function test_PoolSpotPrice_usdcInvolved_emitsPoolSpotPriceV1() public {
        // Minimal contract so `setUsdcSentinel` passes the `code.length > 0` guard.
        MockSentinel sentinel = new MockSentinel();
        vm.prank(OWNER_ADDR);
        hook.setUsdcSentinel(address(sentinel));

        // Build pool keys where sentinel is one of the currencies on both sides.
        address sentinelAddr = address(sentinel);
        address otherA = address(uint160(sentinelAddr) ^ 0xA1);
        address otherB = address(uint160(sentinelAddr) ^ 0xB1);
        // _dummyPoolKey sorts (currency0 < currency1) so sentinel lands at currency0 only
        // when sentinelAddr < otherA; the test works for both orderings because Pool spot price
        // checks both currency0 and currency1 for sentinel membership.
        PoolKey memory keyA = _dummyPoolKey(Currency.wrap(sentinelAddr), Currency.wrap(otherA));
        PoolKey memory keyB = _dummyPoolKey(Currency.wrap(sentinelAddr), Currency.wrap(otherB));

        bytes32 positionA =
            hook.exposed_positionId(keyA, address(0xA11CE), keyA.tickSpacing, keyA.tickSpacing * 2, bytes32(0));
        bytes32 positionB =
            hook.exposed_positionId(keyB, address(0xB0B), keyB.tickSpacing, keyB.tickSpacing * 2, bytes32(0));
        bytes32 hedgeId = hook.exposed_seedHedge(positionA, positionB, 1e18, 5e17, keyA, keyB);

        // Set a deterministic cached price on each side (price = 1.0 in v4 sqrtPriceX96 terms).
        hook.exposed_setSqrtPriceX96Cached(positionA, uint160(1) << 96);
        hook.exposed_setSqrtPriceX96Cached(positionB, uint160(1) << 96);

        vm.recordLogs();
        hook.exposed_executeCrossPoolHedge(hedgeId);
        Vm.Log[] memory entries = vm.getRecordedLogs();

        int256 actualNotional;
        bytes32 actualTag;
        bool foundV2;
        for (uint256 i; i < entries.length; i++) {
            if (entries[i].topics[0] == V2_SELECTOR) {
                (actualNotional,,, actualTag) = abi.decode(entries[i].data, (int256, uint256, address, bytes32));
                foundV2 = true;
                break;
            }
        }
        assertTrue(foundV2, "V2 event not found in logs");
        assertEq(actualTag, keccak256("PoolSpotPriceV1"), "Pool spot price USDC-involved tag");
        // liqA=1e18, liqB=5e17 → posA heavier → notionalA > notionalB → positive imbalance.
        assertTrue(actualNotional > 0, "Pool spot price notional positive when posA heavier");
    }

    /// @notice T3.2 #46 — V2 is only emitted from _executeCrossPoolHedge. A view call (or
    ///         any non-execute path) does not emit it. The "unpaired remove" case (where
    ///         pos.hedgeId == 0 and _executeCrossPoolHedge is never called) shares the
    ///         same property: V2 is not emitted. Exhaustively testing that path would
    ///         require exposing _afterRemoveLiquidity; out of scope for v1 placeholder.
    function test_noV2Emit_whenNotExecuted() public {
        vm.recordLogs();
        hook.getPosition(bytes32(0)); // view call — emits nothing

        Vm.Log[] memory entries = vm.getRecordedLogs();
        for (uint256 i; i < entries.length; i++) {
            assertTrue(entries[i].topics[0] != V2_SELECTOR, "V2 must not be emitted outside execute");
            assertTrue(entries[i].topics[0] != V0_SELECTOR, "V0 must not be emitted outside execute");
        }
    }
}

/// @notice Test-only stub with non-zero code size, used as a stand-in USDC sentinel
///         in `setUsdcSentinel` tests. The hook only checks `sentinel.code.length > 0`,
///         never calls into the contract, so the body is empty.
contract MockSentinel {}
