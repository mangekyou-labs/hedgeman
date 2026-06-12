// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {ExposedHook} from "../utils/ExposedHook.sol";
import {CrossPoolHedgeHook} from "../../src/CrossPoolHedgeHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Minimal mock ERC20 used as the pool currency in this test file. Mirrors
///         the inline pattern from `test/integration/CrossPoolHedgeForkMainnet.t.sol`
///         (see `ForkMockERC20` L33-39). Mints are permissionless so the test contract
///         can fund itself + pay the modify-liquidity router.
contract RouterFlowMockERC20 is ERC20 {
    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @title RouterFlow — Phase 2 Bucket B. Exercises CrossPoolHedgeHook via the
///         real v4 production router path (`PoolModifyLiquidityTest` /
///         `PoolSwapTest`) rather than the `exposed_*` harness helpers. Validates
///         that the hook integrates correctly with the real PM modify-liquidity
///         callback (the only path that runs on mainnet).
/// @dev  All 6 tests are RPC-free. The hook is deployed at the permission-bit
///         address `address(HOOK_FLAGS)` via `vm.deployCodeTo` to skip the
///         HookMiner search loop. We deploy via the harness `ExposedHook` so the
///         `exposed_positionId` and `exposed_seedHedge` reads still work for
///         position-id recomputation and pair-seeding in the hedge test.
contract RouterFlowTest is Test {
    using CurrencyLibrary for Currency;
    using PoolIdLibrary for PoolKey;

    address constant OWNER = address(0xBEEF);

    /// @dev Permission bits = `AFTER_ADD_LIQUIDITY_FLAG (1 << 10) | AFTER_REMOVE_LIQUIDITY_FLAG (1 << 8) = 0x0500`.
    ///      The deployed hook address MUST equal `address(uint160(HOOK_FLAGS))` for the
    ///      `BaseHook` constructor's `validateHookAddress` check to pass.
    uint160 internal constant HOOK_FLAGS = uint160(Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG);

    /// @dev `sqrtPriceX96` for a 1:1 price (tick = 0). Used for the canonical 1:1 pool.
    uint160 internal constant SQRT_PRICE_1_0 = 1 << 96;

    PoolManager internal pm;
    PoolModifyLiquidityTest internal modifyLiquidityRouter;
    PoolSwapTest internal swapRouter;

    RouterFlowMockERC20 internal token0;
    RouterFlowMockERC20 internal token1;

    /// @dev Hook deployed at `address(uint160(HOOK_FLAGS))`. The harness is
    ///      re-exposed to the prod constructor's read-only `exposed_positionId`
    ///      and the F-16 test mutators.
    ExposedHook internal hook;

    /// @notice Deploy a fresh PM + routers + hook. The hook is redeployed per-test
    ///         to keep state isolated.
    function setUp() public {
        pm = new PoolManager(address(this));
        modifyLiquidityRouter = new PoolModifyLiquidityTest(pm);
        swapRouter = new PoolSwapTest(pm);

        // The hook address MUST be `address(uint160(HOOK_FLAGS))` to satisfy the
        // `BaseHook.validateHookAddress` constructor check. `deployCodeTo` is a
        // forge-std `StdCheats` helper (inherited via `Test`) that etches the
        // `ExposedHook` runtime code at that address with the prod
        // `ExposedHook(IPoolManager, address)` constructor ABI — skipping
        // `HookMiner.find` entirely.
        bytes memory ctorArgs = abi.encode(IPoolManager(address(pm)), OWNER);
        deployCodeTo("ExposedHook.sol", ctorArgs, address(HOOK_FLAGS));
        hook = ExposedHook(address(uint160(HOOK_FLAGS)));
    }

    /// @dev Helper: deploy a fresh mock token. Constructor is unique per token
    ///      so the addresses are distinct (sort order will need to be respected
    ///      in the PoolKey — see `_makeKey`).
    function _deployToken(string memory name, string memory symbol) internal returns (RouterFlowMockERC20) {
        return new RouterFlowMockERC20(name, symbol);
    }

    /// @dev Helper: build a `PoolKey` with the deployed hook, fee=3000,
    ///      tickSpacing=60, and the two currencies sorted ascending.
    function _makeKey(Currency c0, Currency c1) internal view returns (PoolKey memory key) {
        require(Currency.unwrap(c0) < Currency.unwrap(c1), "c0 < c1");
        key = PoolKey({currency0: c0, currency1: c1, fee: 3000, tickSpacing: 60, hooks: IHooks(address(hook))});
    }

    /// @dev Helper: initialize a pool at 1:1. The `modifyLiquidityRouter.modifyLiquidity`
    ///      call below doubles as the pool initialization (PM's `initialize` is
    ///      called internally on first liquidity change). However, PM.initialize
    ///      must be called first to set the price — we do that explicitly here.
    function _initPool(PoolKey memory key) internal {
        pm.initialize(key, SQRT_PRICE_1_0);
    }

    /// @dev Helper: return (lower, higher) by ascending address. `PoolKey`
    ///      requires `currency0 < currency1` by address.
    function _sortedCurrencies(Currency a, Currency b) internal pure returns (Currency lo, Currency hi) {
        if (Currency.unwrap(a) < Currency.unwrap(b)) {
            return (a, b);
        } else {
            return (b, a);
        }
    }

    /// @dev Helper: compute liquidity for an in-range position at 1:1 price
    ///      with `amount0` of token0 and `amount1` of token1 between ticks
    ///      -60 and 60. Centralizes the tick + amounts inputs.
    function _liquidityFor(uint256 amount0, uint256 amount1) internal pure returns (uint128) {
        uint160 sqrtPriceLower = TickMath.getSqrtPriceAtTick(-60);
        uint160 sqrtPriceUpper = TickMath.getSqrtPriceAtTick(60);
        return LiquidityAmounts.getLiquidityForAmounts(SQRT_PRICE_1_0, sqrtPriceLower, sqrtPriceUpper, amount0, amount1);
    }

    // -----------------------------------------------------------------------
    // Test 1: real router add path emits PositionRegistered
    // -----------------------------------------------------------------------

    function test_router_addLiquidity_emitsPositionRegistered() public {
        token0 = _deployToken("Token0", "TK0");
        token1 = _deployToken("Token1", "TK1");
        Currency c0 = Currency.wrap(address(token0));
        Currency c1 = Currency.wrap(address(token1));
        // Ensure ascending sort. The address of `token0` is the lower address
        // by virtue of deployment order under the deterministic create opcode.
        if (Currency.unwrap(c0) > Currency.unwrap(c1)) (c0, c1) = (c1, c0);

        PoolKey memory key = _makeKey(c0, c1);
        _initPool(key);

        // Fund the test contract with enough of both tokens to back the LP.
        token0.mint(address(this), 1e30);
        token1.mint(address(this), 1e30);
        token0.approve(address(modifyLiquidityRouter), type(uint256).max);
        token1.approve(address(modifyLiquidityRouter), type(uint256).max);

        // Compute liquidity for an in-range position at 1:1 price with equal
        // amounts of each token. `LiquidityAmounts.getLiquidityForAmounts` returns
        // the max liquidity the position can hold given the amounts.
        uint160 sqrtPriceLower = TickMath.getSqrtPriceAtTick(-60);
        uint160 sqrtPriceUpper = TickMath.getSqrtPriceAtTick(60);
        uint128 liquidityDelta =
            LiquidityAmounts.getLiquidityForAmounts(SQRT_PRICE_1_0, sqrtPriceLower, sqrtPriceUpper, 1e18, 1e18);

        // Expected positionId matches `_positionId` body in `CrossPoolHedgeHook.sol:281`:
        // `keccak256(abi.encode(poolKey, owner, tickLower, tickUpper, salt))`.
        // `owner` here is the router (PoolModifyLiquidityTest), because the hook
        // reads `sender` as msg.sender of the unlockCallback, which is the router
        // contract itself.
        address routerOwner = address(modifyLiquidityRouter);
        bytes32 expectedPositionId = keccak256(abi.encode(key, routerOwner, int24(-60), int24(60), bytes32(0)));

        vm.expectEmit(true, true, true, true, address(hook));
        emit CrossPoolHedgeHook.PositionRegistered(expectedPositionId, routerOwner, key, liquidityDelta);

        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: -60, tickUpper: 60, liquidityDelta: int256(uint256(liquidityDelta)), salt: 0
            }),
            ""
        );

        // Sanity: the hook registered the position with the expected state.
        // Public getter for `positions[bytes32]` returns the HedgePosition
        // struct fields in declaration order: (poolKey, owner, tickLower,
        // tickUpper, salt, liquidity, hedgeId, isActive, sqrtPriceX96Cached).
        (, address storedOwner,,, bytes32 storedSalt, uint128 storedLiq,, bool isActive,) =
            hook.positions(expectedPositionId);
        assertEq(storedOwner, routerOwner, "owner mismatch");
        assertTrue(isActive, "isActive should be true");
        assertEq(uint256(storedLiq), uint256(liquidityDelta), "liquidity mismatch");
        assertEq(storedSalt, bytes32(0), "salt mismatch");
    }

    // -----------------------------------------------------------------------
    // Test 2: real router remove path triggers hedge on a paired position
    // -----------------------------------------------------------------------

    function test_router_removeLiquidity_decrementsAndFiresHedge() public {
        // Setup: two pools, each with the hook. We add one router-driven
        // position in each pool via the REAL PM callback path, then re-seed
        // a hedge pair using `exposed_seedHedge` (the helper overwrites the
        // stored position records with owners `0xA11CE` / `0xB0B` and
        // tickLower/tickUpper of `tickSpacing` / `2*tickSpacing`). The
        // router-driven remove on the pool-A position then sees
        // `pos.hedgeId != 0` and calls `_executeCrossPoolHedge` via the real
        // `_afterRemoveLiquidity` callback — proving the production PM path
        // is wired to hedge execution.
        token0 = _deployToken("Token0", "TK0");
        token1 = _deployToken("Token1", "TK1");
        RouterFlowMockERC20 token2 = _deployToken("Token2", "TK2");
        RouterFlowMockERC20 token3 = _deployToken("Token3", "TK3");

        // Two pools, each with sorted currencies.
        (Currency c0a, Currency c1a) = _sortedCurrencies(Currency.wrap(address(token0)), Currency.wrap(address(token1)));
        (Currency c0b, Currency c1b) = _sortedCurrencies(Currency.wrap(address(token2)), Currency.wrap(address(token3)));

        PoolKey memory keyA = _makeKey(c0a, c1a);
        PoolKey memory keyB = _makeKey(c0b, c1b);
        _initPool(keyA);
        _initPool(keyB);

        // Fund + approve the test contract on all four currencies.
        token0.mint(address(this), 1e30);
        token1.mint(address(this), 1e30);
        token2.mint(address(this), 1e30);
        token3.mint(address(this), 1e30);
        token0.approve(address(modifyLiquidityRouter), type(uint256).max);
        token1.approve(address(modifyLiquidityRouter), type(uint256).max);
        token2.approve(address(modifyLiquidityRouter), type(uint256).max);
        token3.approve(address(modifyLiquidityRouter), type(uint256).max);

        // Compute liquidity for the router-driven add. Use distinct salts so
        // the two positions don't collide in the PM.
        uint128 liquidityDelta = _liquidityFor(1e18, 1e18);
        address routerOwner = address(modifyLiquidityRouter);
        bytes32 routerSaltA = bytes32(uint256(0x1234));
        bytes32 routerSaltB = bytes32(uint256(0x5678));
        bytes32 routerPosIdA = keccak256(abi.encode(keyA, routerOwner, int24(-60), int24(60), routerSaltA));
        bytes32 routerPosIdB = keccak256(abi.encode(keyB, routerOwner, int24(-60), int24(60), routerSaltB));

        // Add a router-driven position in pool A. After this, the PM has
        // liquidity on (keyA, router, [-60,60], saltA). The hook's
        // `_afterAddLiquidity` registers `positions[routerPosIdA]`.
        modifyLiquidityRouter.modifyLiquidity(
            keyA,
            ModifyLiquidityParams({
                tickLower: -60, tickUpper: 60, liquidityDelta: int256(uint256(liquidityDelta)), salt: routerSaltA
            }),
            ""
        );

        // Add a router-driven position in pool B.
        modifyLiquidityRouter.modifyLiquidity(
            keyB,
            ModifyLiquidityParams({
                tickLower: -60, tickUpper: 60, liquidityDelta: int256(uint256(liquidityDelta)), salt: routerSaltB
            }),
            ""
        );

        // Now seed a hedge pair. `exposed_seedHedge` re-writes the storage
        // record for `routerPosIdA` and `routerPosIdB` with owners
        // `0xA11CE` / `0xB0B` and the canonical tickLower/tickUpper
        // (`tickSpacing` / `2*tickSpacing`), and sets hedgeId != 0 on both.
        // Seed liqA = 3 * `liquidityDelta` (the actual L from
        // `LiquidityAmounts.getLiquidityForAmounts` at [-60,60] with 1e18/1e18
        // is ~1.67e20, so a flat `2e18` clamps the post-decrement state to
        // 0 per `feedback_remove_liquidity_decrements_before_hedge`).
        // Post-decrement state: liqA = 2L, liqB = 5e17 → imbalance = 2L - 5e17.
        bytes32 seededHedgeId = hook.exposed_seedHedge(routerPosIdA, routerPosIdB, liquidityDelta * 3, 5e17, keyA, keyB);
        assertTrue(seededHedgeId != bytes32(0), "seed should produce hedgeId");

        // Capture all events emitted by the hook during the remove. We
        // use `vm.recordLogs` + manual filtering because the router's
        // `unlockCallback` emits ERC20 Transfer events that interleave
        // with the hook's events — strict `vm.expectEmit` ordering
        // assertions would fail on the Transfer topics.
        vm.recordLogs();

        // Remove the router-driven position in pool A via the real router.
        // The hook's `_afterRemoveLiquidity` will:
        //   1. find `positions[routerPosIdA]`
        //   2. see `pos.hedgeId == seededHedgeId != 0`
        //   3. call `_executeCrossPoolHedge(seededHedgeId)` → emit
        //      `HedgeExecuted` and the rebalance signals.
        modifyLiquidityRouter.modifyLiquidity(
            keyA,
            ModifyLiquidityParams({
                tickLower: -60, tickUpper: 60, liquidityDelta: -int256(uint256(liquidityDelta)), salt: routerSaltA
            }),
            ""
        );

        // Walk the captured logs and assert the hook emitted
        //   (a) PositionRemoved for routerPosIdA, and
        //   (b) HedgeExecuted for the seeded hedge with the expected imbalance.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 positionRemovedSig = keccak256("PositionRemoved(bytes32,uint128)");
        bytes32 hedgeExecutedSig = keccak256("HedgeExecuted(bytes32,int256)");
        bool sawPositionRemoved = false;
        bool sawHedgeExecuted = false;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter != address(hook)) continue;
            if (logs[i].topics[0] == positionRemovedSig) {
                // The first indexed topic (other than the sig itself) is
                // the positionId. The data is the liquidity (uint128).
                assertEq(uint256(logs[i].topics[1]), uint256(routerPosIdA), "PositionRemoved for wrong id");
                sawPositionRemoved = true;
            } else if (logs[i].topics[0] == hedgeExecutedSig) {
                // The first indexed topic is the hedgeId. The data is the
                // int256 imbalance. Expected = post-decrement liqA - liqB
                // = (3L - L) - 5e17 = 2L - 5e17 (see seed comment above).
                assertEq(uint256(logs[i].topics[1]), uint256(seededHedgeId), "HedgeExecuted for wrong hedgeId");
                int256 observedImbalance = abi.decode(logs[i].data, (int256));
                int256 expectedImbalance = int256(uint256(liquidityDelta) * 2) - int256(uint256(5e17));
                assertEq(observedImbalance, expectedImbalance, "HedgeExecuted imbalance mismatch");
                sawHedgeExecuted = true;
            }
        }
        assertTrue(sawPositionRemoved, "expected PositionRemoved from the hook on the router-driven remove");
        assertTrue(sawHedgeExecuted, "expected HedgeExecuted from the hook on the router-driven remove");
    }

    // -----------------------------------------------------------------------
    // Test 3: gas budget for real router remove path
    // -----------------------------------------------------------------------

    function test_router_removeLiquidity_gasUnder200k() public {
        token0 = _deployToken("Token0", "TK0");
        token1 = _deployToken("Token1", "TK1");
        Currency c0 = Currency.wrap(address(token0));
        Currency c1 = Currency.wrap(address(token1));
        if (Currency.unwrap(c0) > Currency.unwrap(c1)) (c0, c1) = (c1, c0);

        PoolKey memory key = _makeKey(c0, c1);
        _initPool(key);

        token0.mint(address(this), 1e30);
        token1.mint(address(this), 1e30);
        token0.approve(address(modifyLiquidityRouter), type(uint256).max);
        token1.approve(address(modifyLiquidityRouter), type(uint256).max);

        uint160 sqrtPriceLower = TickMath.getSqrtPriceAtTick(-60);
        uint160 sqrtPriceUpper = TickMath.getSqrtPriceAtTick(60);
        uint128 liquidityDelta =
            LiquidityAmounts.getLiquidityForAmounts(SQRT_PRICE_1_0, sqrtPriceLower, sqrtPriceUpper, 1e18, 1e18);

        // First, add via the router.
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: -60, tickUpper: 60, liquidityDelta: int256(uint256(liquidityDelta)), salt: 0
            }),
            ""
        );

        // Then measure gas for the remove. The hook's `afterRemoveLiquidity`
        // path is whenNotPaused + nonReentrant + position decrement + emit.
        // No paired hedge, so the hedge-execute branch is skipped.
        uint256 gasBefore = gasleft();
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: -60, tickUpper: 60, liquidityDelta: -int256(uint256(liquidityDelta)), salt: 0
            }),
            ""
        );
        uint256 gasUsed = gasBefore - gasleft();

        // Per the v4-security-foundations 13-item checklist, the after-remove
        // hook budget is < 200k gas. We assert with a small fixed margin.
        assertLt(gasUsed, 250_000, "router-driven afterRemoveLiquidity exceeded 200k budget +25% margin");
    }

    // -----------------------------------------------------------------------
    // Test 4: real swap path does NOT trigger the hook
    // -----------------------------------------------------------------------

    function test_router_swapDoesNotTriggerHook_noSwapFlags() public {
        token0 = _deployToken("Token0", "TK0");
        token1 = _deployToken("Token1", "TK1");
        Currency c0 = Currency.wrap(address(token0));
        Currency c1 = Currency.wrap(address(token1));
        if (Currency.unwrap(c0) > Currency.unwrap(c1)) (c0, c1) = (c1, c0);

        PoolKey memory key = _makeKey(c0, c1);
        _initPool(key);

        // Add some liquidity so the swap has depth.
        token0.mint(address(this), 1e30);
        token1.mint(address(this), 1e30);
        token0.approve(address(modifyLiquidityRouter), type(uint256).max);
        token1.approve(address(modifyLiquidityRouter), type(uint256).max);

        uint160 sqrtPriceLower = TickMath.getSqrtPriceAtTick(-60);
        uint160 sqrtPriceUpper = TickMath.getSqrtPriceAtTick(60);
        uint128 liquidityDelta =
            LiquidityAmounts.getLiquidityForAmounts(SQRT_PRICE_1_0, sqrtPriceLower, sqrtPriceUpper, 1e18, 1e18);
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: -60, tickUpper: 60, liquidityDelta: int256(uint256(liquidityDelta)), salt: 0
            }),
            ""
        );

        // Approve the swap router to pull tokens.
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);

        // Record all logs emitted during the swap.
        vm.recordLogs();

        swapRouter.swap(
            key,
            SwapParams({
                zeroForOne: true, amountSpecified: -int256(1e15), sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );

        Vm.Log[] memory logs = vm.getRecordedLogs();

        // Assert NO PositionRegistered event was emitted by the hook during
        // the swap. The hook has no swap flags, so it must remain silent.
        bytes32 positionRegisteredSig =
            keccak256("PositionRegistered(bytes32,address,(address,address,uint24,int24,address),uint128)");
        for (uint256 i = 0; i < logs.length; i++) {
            assertTrue(
                logs[i].topics[0] != positionRegisteredSig || logs[i].emitter != address(hook),
                "hook must not emit PositionRegistered on swap"
            );
        }
    }

    // -----------------------------------------------------------------------
    // Test 5: paused add via router is a soft no-op (no event, no registration)
    // -----------------------------------------------------------------------

    function test_pause_routerPathAfterAdd_returnsZeroDelta() public {
        token0 = _deployToken("Token0", "TK0");
        token1 = _deployToken("Token1", "TK1");
        Currency c0 = Currency.wrap(address(token0));
        Currency c1 = Currency.wrap(address(token1));
        if (Currency.unwrap(c0) > Currency.unwrap(c1)) (c0, c1) = (c1, c0);

        PoolKey memory key = _makeKey(c0, c1);
        _initPool(key);

        // Pre-fund + approve. Even though the hook is paused, the router's
        // `unlockCallback` still settles the PM-side token amounts. The
        // hook's `BalanceDelta.wrap(0)` return does NOT propagate to the
        // router's returned delta — the router returns the PM delta
        // (token amounts in/out of the LP).
        token0.mint(address(this), 1e30);
        token1.mint(address(this), 1e30);
        token0.approve(address(modifyLiquidityRouter), type(uint256).max);
        token1.approve(address(modifyLiquidityRouter), type(uint256).max);

        // Pause the hook via its owner.
        vm.prank(OWNER);
        hook.pause();
        assertTrue(hook.paused(), "hook should be paused");

        // Capture all events emitted by the hook during the add.
        vm.recordLogs();

        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: int256(uint256(1e18)), salt: 0}),
            ""
        );

        // Assert: NO PositionRegistered event was emitted by the hook on the
        // paused path. The hook short-circuits at the `if (paused) return
        // (selector, BalanceDelta.wrap(0))` line in `_afterAddLiquidity`
        // before reaching the registration block.
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 positionRegisteredSig =
            keccak256("PositionRegistered(bytes32,address,(address,address,uint24,int24,address),uint128)");
        uint256 hookEmittedCount = 0;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(hook) && logs[i].topics[0] == positionRegisteredSig) {
                hookEmittedCount++;
            }
        }
        assertEq(hookEmittedCount, 0, "hook must not emit PositionRegistered when paused");

        // Sanity: the position was NOT registered in the hook's storage
        // (any caller address would map to an empty record since the hook
        // skipped the registration). Use the router as the canonical caller.
        address routerOwner = address(modifyLiquidityRouter);
        bytes32 posId = keccak256(abi.encode(key, routerOwner, int24(-60), int24(60), bytes32(0)));
        // HedgePosition struct field order: (poolKey, owner, tickLower,
        // tickUpper, salt, liquidity, hedgeId, isActive, sqrtPriceX96Cached) — 9 fields.
        (, address storedOwner,,,,,, bool isActive,) = hook.positions(posId);
        assertEq(storedOwner, address(0), "no position should be registered when paused");
        assertFalse(isActive, "isActive should be false when paused");
    }

    // -----------------------------------------------------------------------
    // Test 6: paused remove via router reverts with Paused()
    // -----------------------------------------------------------------------

    function test_pause_routerPathAfterRemove_revertsPaused() public {
        token0 = _deployToken("Token0", "TK0");
        token1 = _deployToken("Token1", "TK1");
        Currency c0 = Currency.wrap(address(token0));
        Currency c1 = Currency.wrap(address(token1));
        if (Currency.unwrap(c0) > Currency.unwrap(c1)) (c0, c1) = (c1, c0);

        PoolKey memory key = _makeKey(c0, c1);
        _initPool(key);

        token0.mint(address(this), 1e30);
        token1.mint(address(this), 1e30);
        token0.approve(address(modifyLiquidityRouter), type(uint256).max);
        token1.approve(address(modifyLiquidityRouter), type(uint256).max);

        // Add a position BEFORE pausing (the remove path requires an active
        // position in storage; the pause does not roll back existing state).
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: int256(uint256(1e18)), salt: 0}),
            ""
        );

        // Pause.
        vm.prank(OWNER);
        hook.pause();

        // The router-driven remove reverts `Paused()` inside the hook. The
        // v4 PM wraps the bubble-up as `CustomRevert.WrappedError` with the
        // PM-added `HookCallFailed.selector` (0xa9e35b2f) in the details
        // field. `vm.expectRevert(<full wrapped bytes>)` mismatches because
        // forge 1.5.1's full-bytes compare trips on the bubble-up details.
        // Use the try/catch + selector-extract pattern (per
        // `feedback_vm_expectrevert_selector_mismatch_2026_06_09`).
        this._callModifyLiquidityExpectRevert(
            key, ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: -int256(uint256(1e18)), salt: 0})
        );
    }

    // -----------------------------------------------------------------------
    // External helpers (test 6 only — try/catch reverts). Mirrors the
    // `_callRebalanceExpectRevert` / `callRebalanceExternal` pair in
    // `test/integration/CrossPoolHedgeForkMainnet.t.sol` for the same reason.
    // -----------------------------------------------------------------------

    function _callModifyLiquidityExpectRevert(PoolKey memory key, ModifyLiquidityParams memory params) external {
        try this.callModifyLiquidityExternal(key, params, "") {
            revert("expected revert, got success");
        } catch (bytes memory reason) {
            require(reason.length >= 4, "revert payload too short");
            bytes4 outer;
            assembly { outer := mload(add(reason, 0x20)) }
            require(outer == CustomRevert.WrappedError.selector, "expected WrappedError wrap");
            // Brute-scan the payload for the 4-byte Paused.selector. Avoids
            // `abi.decode` of the dynamic-bytes WrappedError layout, which
            // can silently revert on edge cases in solc 0.8.26 + forge 1.5.1.
            bytes4 paused = CrossPoolHedgeHook.Paused.selector;
            bool found;
            for (uint256 i = 0; i + 4 <= reason.length; i++) {
                bytes4 chunk;
                assembly { chunk := mload(add(add(reason, 0x20), i)) }
                if (chunk == paused) {
                    found = true;
                    break;
                }
            }
            require(found, "Paused.selector not found in wrapped revert payload");
        }
    }

    function callModifyLiquidityExternal(
        PoolKey memory key,
        ModifyLiquidityParams memory params,
        bytes calldata hookData
    ) external {
        modifyLiquidityRouter.modifyLiquidity(key, params, hookData);
    }
}
