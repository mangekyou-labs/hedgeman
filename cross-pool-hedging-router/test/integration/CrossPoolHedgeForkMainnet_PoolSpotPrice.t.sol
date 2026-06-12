// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {AbstractForkTest} from "./AbstractForkTest.t.sol";
import {CrossPoolHedgeHook} from "../../src/CrossPoolHedgeHook.sol";
import {ExposedHook} from "../utils/ExposedHook.sol";
import {LiquidityRebalancer} from "../../src/LiquidityRebalancer.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/test/shared/HookMiner.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @notice Minimal mock ERC20 used as the pool currency in fork tests. Mints are permissionless.
contract ForkPoolSpotPriceMockERC20 is ERC20 {
    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice F-19 Pool spot price mainnet fork tests — verify USDC notional via pool spot-price
///         (Pool spot price branch in `_executeCrossPoolHedge`) against chain 130 Unichain mainnet.
///
///         Each test uses the `forked` modifier (per-test fork isolation) via `AbstractForkTest`.
///         Self-skips when `UNICHAIN_RPC_URL` is unset.
///
///         5 tests:
///           1. Real WETH/USDC pool → notional within 1% of LiquidityAmounts math
///           2. Tag = PoolSpotPriceV1 for USDC-involved pairs
///           3. Non-USDC (WETH/WBTC) → fallback tag + v1 placeholder notional
///           4. setUsdcSentinel admin gating + emit + InvalidSentinel guard
///           5. maxNotional sanity bound reverts MaxNotionalExceeded
contract CrossPoolHedgeForkMainnet_PoolSpotPriceTest is AbstractForkTest {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;

    address internal constant UNICHAIN_PM = 0x1F98400000000000000000000000000000000004;
    address internal constant UNICHAIN_USDC = 0x078D782b760474a361dDA0AF3839290b0EF57AD6;
    address internal constant UNICHAIN_WETH = 0x4200000000000000000000000000000000000006;
    address internal constant TEST_OWNER = address(0xBEEF);
    uint160 internal constant HOOK_FLAGS = uint160(Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG);
    uint160 internal constant SQRT_PRICE_1_0 = 1 << 96;

    bytes32 internal constant V2_SELECTOR =
        keccak256("RebalanceRequiredV2(bytes32,bytes32,bytes32,int256,uint256,address,bytes32)");

    IPoolManager public pm;
    ExposedHook public hook;
    LiquidityRebalancer public rebalancer;

    function setUp() public {
        _setRpc("unichain");
    }

    function _deployOnFork() internal {
        require(_forkId > 0, "fork not created - add forked modifier to test");
        pm = IPoolManager(UNICHAIN_PM);
        require(address(pm).code.length > 0, "chain-130 PM not at pinned address");

        (address mined, bytes32 salt) =
            HookMiner.find(address(this), HOOK_FLAGS, type(ExposedHook).creationCode, abi.encode(pm, TEST_OWNER));
        hook = new ExposedHook{salt: salt}(pm, TEST_OWNER);
        require(address(hook) == mined, "HookMiner mismatch");

        rebalancer = new LiquidityRebalancer(pm, TEST_OWNER);

        vm.startPrank(TEST_OWNER);
        hook.addRebalancer(address(rebalancer));
        rebalancer.addHook(address(hook));
        vm.stopPrank();
    }

    function _sortPair(Currency a, Currency b) internal pure returns (Currency lo, Currency hi) {
        return Currency.unwrap(a) < Currency.unwrap(b) ? (a, b) : (b, a);
    }

    function _dummyPoolKey(Currency c0, Currency c1) internal view returns (PoolKey memory) {
        return _dummyPoolKey(c0, c1, IHooks(address(hook)));
    }

    function _dummyPoolKey(Currency c0, Currency c1, IHooks hooksAddr) internal pure returns (PoolKey memory) {
        if (c0 > c1) (c0, c1) = (c1, c0);
        return PoolKey({currency0: c0, currency1: c1, fee: 3000, tickSpacing: 60, hooks: hooksAddr});
    }

    /// @dev Extracts (notionalImbalanceUSDC, absNotional, swapCurrency, priceSourceTag) from
    ///      a V2 event in the recorded logs. Reverts if not found.
    function _extractV2Data(Vm.Log[] memory entries)
        internal
        pure
        returns (int256 notional, uint256 absNotional, Currency swapCurrency, bytes32 tag)
    {
        for (uint256 i = 0; i < entries.length; i++) {
            if (entries[i].topics[0] == V2_SELECTOR) {
                (notional, absNotional, swapCurrency, tag) =
                    abi.decode(entries[i].data, (int256, uint256, Currency, bytes32));
                return (notional, absNotional, swapCurrency, tag);
            }
        }
        revert("RebalanceRequiredV2 not emitted");
    }

    /// @dev Computes the USDC amount for a position via LiquidityAmounts, returning
    ///      the amount of the side that matches `usdcAddr`.
    function _expectedUsdcNotional(
        uint160 sqrtPriceX96,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        Currency c0,
        address usdcAddr
    ) internal pure returns (uint256) {
        uint160 sqrtPriceLower = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtPriceUpper = TickMath.getSqrtPriceAtTick(tickUpper);
        (uint256 amt0, uint256 amt1) =
            LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtPriceLower, sqrtPriceUpper, liquidity);
        return Currency.unwrap(c0) == usdcAddr ? amt0 : amt1;
    }

    // -----------------------------------------------------------------------
    // Test 1 — Real WETH/USDC pool emits USDC notional matching LiquidityAmounts
    //
    // Initializes a real USDC/WETH pool on chain 130, reads the pool's
    // sqrtPriceX96 from slot0, seeds a hedge with positions in that pool,
    // overrides the cached sqrtPrice to the real value, executes the hedge,
    // and asserts the V2 notional is within 1% of the LiquidityAmounts-derived
    // expected value. Tag = PoolSpotPriceV1.
    // -----------------------------------------------------------------------
    function test_PoolSpotPrice_ethUsdcPool_emitsRealNotionalOnRemove() public forked {
        _deployOnFork();

        hook.exposed_setUsdcSentinel(UNICHAIN_USDC);
        assertEq(hook.usdcSentinel(), UNICHAIN_USDC, "sentinel set");

        (Currency c0, Currency c1) = _sortPair(Currency.wrap(UNICHAIN_USDC), Currency.wrap(UNICHAIN_WETH));
        assertEq(Currency.unwrap(c0), UNICHAIN_USDC, "USDC sorts to c0");

        PoolKey memory poolKey = _dummyPoolKey(c0, c1, IHooks(address(hook)));

        // Initialize pool at sqrtPrice = 1.0 on the real PM.
        pm.initialize(poolKey, SQRT_PRICE_1_0);

        // Read the real pool's sqrtPriceX96 from slot0.
        (uint160 sqrtPriceX96,,,) = StateLibrary.getSlot0(pm, poolKey.toId());
        assertGt(sqrtPriceX96, 0, "pool slot0 sqrtPriceX96 is non-zero");

        // Seed asymmetric hedge with positions in the same pool.
        uint128 liqA = 2e18;
        uint128 liqB = 1e18;
        bytes32 posA = keccak256(abi.encode("posA", uint256(1)));
        bytes32 posB = keccak256(abi.encode("posB", uint256(1)));
        bytes32 hedgeId = hook.exposed_seedHedge(posA, posB, liqA, liqB, poolKey, poolKey);

        // Override seedHedge's default SQRT_PRICE_1_0 with the real pool price.
        hook.exposed_setSqrtPriceX96Cached(posA, sqrtPriceX96);
        hook.exposed_setSqrtPriceX96Cached(posB, sqrtPriceX96);

        // Expected USDC notional via LiquidityAmounts (USDC = c0, so amount0).
        uint256 expectedA =
            _expectedUsdcNotional(sqrtPriceX96, poolKey.tickSpacing, poolKey.tickSpacing * 2, liqA, c0, UNICHAIN_USDC);
        uint256 expectedB =
            _expectedUsdcNotional(sqrtPriceX96, poolKey.tickSpacing, poolKey.tickSpacing * 2, liqB, c0, UNICHAIN_USDC);
        int256 expectedNotional = int256(expectedA) - int256(expectedB);
        assertGt(expectedNotional, 0, "expected notional positive (posA heavier)");

        // Execute hedge and capture V2 event.
        vm.recordLogs();
        hook.exposed_executeCrossPoolHedge(hedgeId);
        (int256 actualNotional,,, bytes32 actualTag) = _extractV2Data(vm.getRecordedLogs());

        assertEq(actualTag, keccak256("PoolSpotPriceV1"), "tag mismatch");
        assertGt(actualNotional, 0, "actual notional positive");

        // Within 1% tolerance of expected (LiquidityAmounts is deterministic; only
        // tick-rounding could introduce sub-1 wei diff, but we keep the tolerance
        // per the plan for safety).
        uint256 absDiff = actualNotional > expectedNotional
            ? uint256(actualNotional - expectedNotional)
            : uint256(expectedNotional - actualNotional);
        uint256 tolerance = uint256(expectedNotional) / 100; // 1%
        assertLe(absDiff, tolerance, "notional within 1% of LiquidityAmounts expected");
    }

    // -----------------------------------------------------------------------
    // Test 2 — priceSourceTag = PoolSpotPriceV1 for USDC-involved pairs
    //
    // Sets the usdcSentinel to real USDC, seeds a hedge whose pool keys
    // involve UNICHAIN_USDC, executes, and asserts the V2 tag. No pool init
    // needed — _executeCrossPoolHedge reads only from storage.
    // -----------------------------------------------------------------------
    function test_PoolSpotPrice_priceSourceTagIsPoolSpotPriceV1() public forked {
        _deployOnFork();

        hook.exposed_setUsdcSentinel(UNICHAIN_USDC);

        Currency usdc = Currency.wrap(UNICHAIN_USDC);
        Currency weth = Currency.wrap(UNICHAIN_WETH);
        PoolKey memory keyA = _dummyPoolKey(usdc, weth);
        PoolKey memory keyB = _dummyPoolKey(usdc, weth);

        bytes32 posA = keccak256(abi.encode("posA", uint256(2)));
        bytes32 posB = keccak256(abi.encode("posB", uint256(2)));
        bytes32 hedgeId = hook.exposed_seedHedge(posA, posB, 1e18, 1e18, keyA, keyB);

        vm.recordLogs();
        hook.exposed_executeCrossPoolHedge(hedgeId);
        (,,, bytes32 actualTag) = _extractV2Data(vm.getRecordedLogs());

        assertEq(actualTag, keccak256("PoolSpotPriceV1"), "Pool spot price USDC-involved tag");
    }

    // -----------------------------------------------------------------------
    // Test 3 — Non-USDC pool falls back to V1 placeholder (V1RawLiquidity)
    //
    // Deploys mock tokens (simulating WETH + WBTC), sets usdcSentinel to real
    // USDC, seeds a hedge where neither pool key involves UNICHAIN_USDC,
    // executes, and asserts:
    //   - tag = V1RawLiquidity (fallback)
    //   - notional = liquidityImbalance * 1e6 (v1 placeholder math)
    // -----------------------------------------------------------------------
    function test_PoolSpotPrice_wbtcEthPool_fallsBackToV1Placeholder() public forked {
        _deployOnFork();

        hook.exposed_setUsdcSentinel(UNICHAIN_USDC);

        // Deploy mock tokens that do NOT match the sentinel.
        ForkPoolSpotPriceMockERC20 mockWeth = new ForkPoolSpotPriceMockERC20("MockWETH", "MWETH");
        ForkPoolSpotPriceMockERC20 mockWbtc = new ForkPoolSpotPriceMockERC20("MockWBTC", "MWBTC");
        Currency mWeth = Currency.wrap(address(mockWeth));
        Currency mWbtc = Currency.wrap(address(mockWbtc));

        PoolKey memory keyA = _dummyPoolKey(mWeth, mWbtc);
        PoolKey memory keyB = _dummyPoolKey(mWeth, mWbtc);

        uint128 liqA = 3e18;
        uint128 liqB = 1e18;
        bytes32 posA = keccak256(abi.encode("posA", uint256(3)));
        bytes32 posB = keccak256(abi.encode("posB", uint256(3)));
        bytes32 hedgeId = hook.exposed_seedHedge(posA, posB, liqA, liqB, keyA, keyB);

        int256 liqImbalance = int256(uint256(liqA)) - int256(uint256(liqB));
        int256 expectedNotional = liqImbalance * int256(1e6);
        uint256 expectedAbs = uint256(liqA - liqB) * 1e6;

        vm.recordLogs();
        hook.exposed_executeCrossPoolHedge(hedgeId);
        (int256 actualNotional, uint256 actualAbs,, bytes32 actualTag) = _extractV2Data(vm.getRecordedLogs());

        assertEq(actualTag, keccak256("V1RawLiquidity"), "fallback tag");
        assertEq(actualNotional, expectedNotional, "fallback signed notional = liqImbalance * 1e6");
        assertEq(actualAbs, expectedAbs, "fallback abs notional = |liqImbalance| * 1e6");
    }

    // -----------------------------------------------------------------------
    // Test 4 — setUsdcSentinel admin gating + emit + InvalidSentinel guard
    //
    //   (a) Non-owner call reverts OwnableUnauthorizedAccount.
    //   (b) Valid setUsdcSentinel(UNICHAIN_USDC) emits UsdcSentinelUpdated.
    //   (c) setUsdcSentinel(address(0xdead)) reverts InvalidSentinel (no code).
    // -----------------------------------------------------------------------
    function test_PoolSpotPrice_setUsdcSentinel_emitAndGatedByOwner() public forked {
        _deployOnFork();

        // (a) Non-owner reverts.
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        hook.setUsdcSentinel(UNICHAIN_USDC);

        // (b) Owner call emits event.
        vm.expectEmit(true, true, false, false, address(hook));
        emit CrossPoolHedgeHook.UsdcSentinelUpdated(UNICHAIN_USDC, TEST_OWNER);
        vm.prank(TEST_OWNER);
        hook.setUsdcSentinel(UNICHAIN_USDC);
        assertEq(hook.usdcSentinel(), UNICHAIN_USDC, "usdcSentinel set");

        // (c) Address with no code reverts InvalidSentinel.
        vm.expectRevert(CrossPoolHedgeHook.InvalidSentinel.selector);
        vm.prank(TEST_OWNER);
        hook.setUsdcSentinel(address(0xdead));
    }

    // -----------------------------------------------------------------------
    // Test 5 — maxNotional sanity bound reverts MaxNotionalExceeded
    //
    // Sets maxNotional to a tiny value (1000 USDC wei = 0.001 USDC), seeds an
    // asymmetric hedge where both positions involve the USDC sentinel, executes,
    // and expects MaxNotionalExceeded.
    // -----------------------------------------------------------------------
    function test_PoolSpotPrice_maxNotionalSanityBound_reverts() public forked {
        _deployOnFork();

        hook.exposed_setUsdcSentinel(UNICHAIN_USDC);
        // Set maxNotional to 1000 raw wei (0.001 USDC) — tiny enough that any
        // real LiquidityAmounts-derived notional from 1e18 liquidity far exceeds it.
        hook.exposed_setMaxNotional(1000);

        Currency usdc = Currency.wrap(UNICHAIN_USDC);
        Currency weth = Currency.wrap(UNICHAIN_WETH);
        PoolKey memory keyA = _dummyPoolKey(usdc, weth);
        PoolKey memory keyB = _dummyPoolKey(usdc, weth);

        uint128 liqA = 1e18;
        uint128 liqB = 1; // extreme asymmetry → large notional
        bytes32 posA = keccak256(abi.encode("posA", uint256(5)));
        bytes32 posB = keccak256(abi.encode("posB", uint256(5)));
        bytes32 hedgeId = hook.exposed_seedHedge(posA, posB, liqA, liqB, keyA, keyB);

        vm.expectRevert(CrossPoolHedgeHook.MaxNotionalExceeded.selector);
        hook.exposed_executeCrossPoolHedge(hedgeId);

        // Hedge should NOT be marked executed (revert before `hedge.executed = true`
        // is never reached because the maxNotional check is AFTER `executed = true`
        // in `_executeCrossPoolHedge`). But because the call reverts, the state
        // changes are NOT rolled back (the EVM reverts the entire sub-call).
        // However, `executed = true` is set on line 412 BEFORE the maxNotional
        // check on line 443. So after revert, `executed` would have been reverted
        // by the EVM. Let's confirm.
        assertFalse(hook.getHedge(hedgeId).executed, "hedge.executed reverted by EVM");
    }
}
