// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {AbstractForkTest} from "./AbstractForkTest.t.sol";
import {ExposedHook} from "../utils/ExposedHook.sol";
import {ForkLiquidityOperator, ForkMockERC20} from "../utils/ForkHelpers.sol";
import {LiquidityRebalancer, RebalanceSwapParams} from "../../src/LiquidityRebalancer.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/test/shared/HookMiner.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title CrossPoolHedgeForkMainnet_E2E — zero-simulation end-to-end tests against Unichain mainnet.
/// @notice Exercises the full LP lifecycle through real v4 PoolManager callbacks:
///         add → _afterAddLiquidity → register + sqrtPriceX96 cache → _maybePairPosition →
///         HedgePairCreated → remove → _afterRemoveLiquidity → _executeCrossPoolHedge →
///         HedgeExecuted + RebalanceRequiredV2 → rebalancer.rebalance → RebalanceExecuted.
///
///         No `exposed_seedHedge` or `exposed_executeCrossPoolHedge` — all position
///         creation and hedge pairing runs through real PM callbacks. The only harness
///         methods used are `exposed_setUsdcSentinel` (trusted storage write) and
///         `exposed_positionId` (pure read, on prod).
///
///         Inherits `AbstractForkTest` for per-test fork isolation. Self-skips when
///         UNICHAIN_RPC_URL is unset.
contract CrossPoolHedgeForkMainnetE2ETest is AbstractForkTest {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;

    address internal constant UNICHAIN_PM = 0x1F98400000000000000000000000000000000004;
    address internal constant UNICHAIN_USDC = 0x078D782b760474a361dDA0AF3839290b0EF57AD6;
    address internal constant UNICHAIN_WETH = 0x4200000000000000000000000000000000000006;
    address internal constant UNICHAIN_WBTC = 0x0555E30da8f98308EdB960aa94C0Db47230d2B9c;
    address internal constant TEST_OWNER = address(0xBEEF);
    address internal constant KEEPER = address(0xCAFE);
    uint160 internal constant HOOK_FLAGS = uint160(Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG);
    uint160 internal constant SQRT_PRICE_1_0 = 1 << 96;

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
        if (c0 > c1) (c0, c1) = (c1, c0);
        return PoolKey({currency0: c0, currency1: c1, fee: 3000, tickSpacing: 60, hooks: IHooks(address(hook))});
    }

    function _impersonateAndPull(address token, address to, uint256 amount) internal {
        address whale = 0xb38A90f14b24ae81Ec0B8f1373694f5B59811D8A;
        if (IERC20(token).balanceOf(whale) < amount) {
            // Fork whale may not hold enough (e.g. USDC on Unichain mainnet fluctuates).
            // deal() writes the target balance directly — robust against whale balance drift.
            deal(token, whale, amount);
        }
        vm.startPrank(whale);
        // forge-lint: disable-next-line(erc20-unchecked-transfer)
        IERC20(token).transfer(to, amount);
        vm.stopPrank();
    }

    // -----------------------------------------------------------------------
    // T1 — Full LP lifecycle: Add → Auto-pair → Remove → Execute → Rebalance
    //
    // Exercises the complete automation workflow through real PM callbacks.
    // A single ForkLiquidityOperator adds two positions to the same
    // USDC/WETH pool. The hook's `_afterAddLiquidity` registers and caches
    // sqrtPriceX96 from slot0. `_maybePairPosition` scans activeOwners,
    // runs `_isCorrelated`, and pairs the two positions. A remove through
    // the real PM triggers `_executeCrossPoolHedge` which emits
    // HedgeExecuted + RebalanceRequiredV2. Finally the keeper rebalances
    // via LiquidityRebalancer against the real PM.
    //
    // Zero simulation — no exposed_seedHedge, no exposed_executeCrossPoolHedge.
    // -----------------------------------------------------------------------
    function test_e2e_fullLifecycle_samePool() public forked {
        _deployOnFork();

        hook.exposed_setUsdcSentinel(UNICHAIN_USDC);

        (Currency c0, Currency c1) = _sortPair(Currency.wrap(UNICHAIN_USDC), Currency.wrap(UNICHAIN_WETH));
        assertEq(Currency.unwrap(c0), UNICHAIN_USDC, "USDC sorts to c0");

        PoolKey memory poolKey = _dummyPoolKey(c0, c1);
        pm.initialize(poolKey, SQRT_PRICE_1_0);

        // correlationConfig allows same-pool pairing.
        vm.prank(TEST_OWNER);
        hook.setCorrelationParams(poolKey, poolKey, true, 0, address(0));

        // Deploy a single LP operator + pre-fund with USDC + WETH.
        ForkLiquidityOperator lp = new ForkLiquidityOperator(pm);
        _impersonateAndPull(UNICHAIN_USDC, address(lp), 5e10);
        _impersonateAndPull(UNICHAIN_WETH, address(lp), 1e17);

        // Add position 1 via real PM → afterAddLiquidity → PositionRegistered.
        lp.add(
            poolKey,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e13, salt: bytes32(uint256(1))})
        );
        bytes32 posId1 = hook.exposed_positionId(poolKey, address(lp), -60, 60, bytes32(uint256(1)));
        assertTrue(hook.getPosition(posId1).isActive, "pos1 active");
        assertEq(hook.getPosition(posId1).hedgeId, bytes32(0), "pos1 unpaired yet");
        // sqrtPriceX96 should be cached from real pool slot0.
        assertGt(hook.getPosition(posId1).sqrtPriceX96Cached, 0, "sqrtPriceX96 cached");

        // Add position 2 (different salt = different PM position).
        // afterAddLiquidity → _maybePairPosition scans → finds pos1 → pairs.
        lp.add(
            poolKey,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 5e12, salt: bytes32(uint256(2))})
        );
        bytes32 posId2 = hook.exposed_positionId(poolKey, address(lp), -60, 60, bytes32(uint256(2)));

        bytes32 hedgeId = hook.getPosition(posId2).hedgeId;
        assertTrue(hedgeId != bytes32(0), "pos2 paired by _maybePairPosition");
        assertEq(hook.getPosition(posId1).hedgeId, hedgeId, "pos1 paired to same hedge");
        assertFalse(hook.getHedge(hedgeId).executed, "hedge not yet executed");

        // Remove position 2 via real PM → afterRemoveLiquidity → _executeCrossPoolHedge.
        lp.remove(
            poolKey,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: -5e12, salt: bytes32(uint256(2))})
        );
        assertTrue(hook.getHedge(hedgeId).executed, "hedge executed by afterRemoveLiquidity");

        // Keeper rebalances through the rebalancer against the real PM.
        uint256 inputAmount = 1e9;
        _impersonateAndPull(UNICHAIN_USDC, address(rebalancer), inputAmount);
        assertEq(IERC20(UNICHAIN_USDC).balanceOf(address(rebalancer)), inputAmount, "rebalancer USDC pre-fund");

        RebalanceSwapParams memory params =
            RebalanceSwapParams({poolKey: poolKey, zeroForOne: true, amountIn: inputAmount, minAmountOut: 0});

        uint256 wethBefore = IERC20(UNICHAIN_WETH).balanceOf(KEEPER);
        vm.prank(KEEPER);
        uint256 amountOut = rebalancer.rebalance(hedgeId, address(hook), abi.encode(params));

        assertGt(amountOut, 0, "rebalance amountOut > 0");
        assertEq(IERC20(UNICHAIN_USDC).balanceOf(address(rebalancer)), 0, "rebalancer USDC settled");
        assertGt(IERC20(UNICHAIN_WETH).balanceOf(KEEPER), wethBefore, "keeper received WETH");
    }

    // -----------------------------------------------------------------------
    // T2 — Cross-pool pairing: WETH/USDC ↔ WBTC/USDC
    //
    // Initializes two pools (USDC/WETH + USDC/WBTC) on the real PM, sets
    // cross-pair correlationConfig, adds liquidity to both via separate
    // ForkLiquidityOperator instances (different owners). The hook's
    // _maybePairPosition scans across owners, finds the correlated pool via
    // _configKey + _isCorrelated, and pairs the cross-pool positions.
    //
    // After removing the WBTC side, _executeCrossPoolHedge computes real
    // USDC notional via Pool spot price (both pools touch USDC sentinel).
    // The keeper then rebalances against the WBTC/USDC pool.
    //
    // Uses a mock WBTC (ForkMockERC20) to avoid real-WBTC whale balance
    // constraints. The mock is deploy + mint permissionless, enabling
    // adequate pool liquidity for a non-zero rebalance swap output.
    // -----------------------------------------------------------------------
    function test_e2e_crossPool_WETH_USDC_WBTC_USDC() public forked {
        _deployOnFork();

        hook.exposed_setUsdcSentinel(UNICHAIN_USDC);

        // Deploy mock WBTC for the cross-pool. Correlation only requires
        // shared USDC sentinel — the non-USDC currency can be any ERC20.
        ForkMockERC20 mockWbtc = new ForkMockERC20("MockWBTC", "MWBTC");
        Currency mBtc = Currency.wrap(address(mockWbtc));

        // Init USDC/WETH pool.
        (Currency c0, Currency c1) = _sortPair(Currency.wrap(UNICHAIN_USDC), Currency.wrap(UNICHAIN_WETH));
        PoolKey memory ethPool = _dummyPoolKey(c0, c1);
        pm.initialize(ethPool, SQRT_PRICE_1_0);

        // Init USDC/WBTC pool with mock WBTC.
        (c0, c1) = _sortPair(Currency.wrap(UNICHAIN_USDC), mBtc);
        PoolKey memory btcPool = _dummyPoolKey(c0, c1);
        pm.initialize(btcPool, SQRT_PRICE_1_0);

        vm.prank(TEST_OWNER);
        hook.setCorrelationParams(ethPool, btcPool, true, 0, address(0));

        // LP1 adds to WETH/USDC.
        ForkLiquidityOperator lp1 = new ForkLiquidityOperator(pm);
        _impersonateAndPull(UNICHAIN_USDC, address(lp1), 5e10);
        _impersonateAndPull(UNICHAIN_WETH, address(lp1), 1e17);
        lp1.add(
            ethPool,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e13, salt: bytes32(uint256(1))})
        );
        bytes32 posIdEth = hook.exposed_positionId(ethPool, address(lp1), -60, 60, bytes32(uint256(1)));
        assertEq(hook.getPosition(posIdEth).hedgeId, bytes32(0), "eth pos unpaired yet");

        // LP2 adds to WBTC/USDC → _maybePairPosition scans → finds lp1's position →
        // _isCorrelated(ethPool, btcPool) returns true → cross-pool pairing.
        ForkLiquidityOperator lp2 = new ForkLiquidityOperator(pm);
        _impersonateAndPull(UNICHAIN_USDC, address(lp2), 5e10);
        mockWbtc.mint(address(lp2), 5e10); // permissionless mint — no whale needed
        lp2.add(
            btcPool,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 15000000000000, salt: bytes32(uint256(1))})
        );
        bytes32 posIdBtc = hook.exposed_positionId(btcPool, address(lp2), -60, 60, bytes32(uint256(1)));

        bytes32 hedgeId = hook.getPosition(posIdBtc).hedgeId;
        assertTrue(hedgeId != bytes32(0), "cross-pool paired");
        assertEq(hook.getPosition(posIdEth).hedgeId, hedgeId, "eth pos paired to same cross-pool hedge");

        // Partial remove triggers _executeCrossPoolHedge (sets hedge.executed)
        // while leaving 1e13 liquidity in the pool for the rebalance swap.
        bytes32 v2Sig = keccak256("RebalanceRequiredV2(bytes32,bytes32,bytes32,int256,uint256,address,bytes32)");
        vm.recordLogs();
        lp2.remove(
            btcPool,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: -5000000000000, salt: bytes32(uint256(1))})
        );
        assertTrue(hook.getHedge(hedgeId).executed, "cross-pool hedge executed");

        Vm.Log[] memory entries = vm.getRecordedLogs();
        bytes32 actualTag;
        for (uint256 i = 0; i < entries.length; i++) {
            if (entries[i].topics[0] == v2Sig) {
                (,,, actualTag) = abi.decode(entries[i].data, (int256, uint256, Currency, bytes32));
                break;
            }
        }
        assertEq(actualTag, keccak256("PoolSpotPriceV1"), "cross-pool notional tagged PoolSpotPriceV1");

        // Keeper rebalances against WBTC/USDC.
        uint256 inputAmount = 1e9;
        _impersonateAndPull(UNICHAIN_USDC, address(rebalancer), inputAmount);

        RebalanceSwapParams memory params =
            RebalanceSwapParams({poolKey: btcPool, zeroForOne: true, amountIn: inputAmount, minAmountOut: 0});

        vm.prank(KEEPER);
        uint256 amountOut = rebalancer.rebalance(hedgeId, address(hook), abi.encode(params));
        assertGt(amountOut, 0, "cross-pool rebalance amountOut > 0");
    }

    // -----------------------------------------------------------------------
    // T3 — Pause gate through real PM: blocks remove, unpause allows
    //
    // Adds + pairs two positions. Pauses the hook. Attempts to remove via the
    // real PM → hook.afterRemoveLiquidity's `whenNotPaused` modifier reverts
    // with `Paused()`. The PM catches and bubbles up. After unpause, the same
    // remove succeeds and triggers hedge execution + rebalance.
    // -----------------------------------------------------------------------
    function test_e2e_pause_blocksRemove_unpause_succeeds() public forked {
        _deployOnFork();

        (Currency c0, Currency c1) = _sortPair(Currency.wrap(UNICHAIN_USDC), Currency.wrap(UNICHAIN_WETH));
        PoolKey memory poolKey = _dummyPoolKey(c0, c1);
        pm.initialize(poolKey, SQRT_PRICE_1_0);

        vm.prank(TEST_OWNER);
        hook.setCorrelationParams(poolKey, poolKey, true, 0, address(0));

        ForkLiquidityOperator lp = new ForkLiquidityOperator(pm);
        _impersonateAndPull(UNICHAIN_USDC, address(lp), 5e10);
        _impersonateAndPull(UNICHAIN_WETH, address(lp), 1e17);

        lp.add(
            poolKey,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e13, salt: bytes32(uint256(1))})
        );
        lp.add(
            poolKey,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 5e12, salt: bytes32(uint256(2))})
        );

        bytes32 posId2 = hook.exposed_positionId(poolKey, address(lp), -60, 60, bytes32(uint256(2)));
        bytes32 hedgeId = hook.getPosition(posId2).hedgeId;
        assertTrue(hedgeId != bytes32(0), "paired before pause");

        vm.prank(TEST_OWNER);
        hook.pause();
        assertTrue(hook.paused(), "hook paused");

        // Try removing while paused. The PM catches the hook's Paused() revert
        // and bubbles it up. We expect any revert (not matching a specific selector
        // since the PM wraps it in HookCallFailed).
        ModifyLiquidityParams memory removeParams =
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: -5e12, salt: bytes32(uint256(2))});
        vm.expectRevert();
        lp.remove(poolKey, removeParams);

        // Hedge should NOT be executed after the failed remove.
        assertFalse(hook.getHedge(hedgeId).executed, "hedge NOT executed while paused");

        vm.prank(TEST_OWNER);
        hook.unpause();
        assertFalse(hook.paused(), "hook unpaused");

        // Now remove succeeds and triggers hedge execution.
        lp.remove(poolKey, removeParams);
        assertTrue(hook.getHedge(hedgeId).executed, "hedge executed after unpause");

        // Rebalance.
        uint256 inputAmount = 1e9;
        _impersonateAndPull(UNICHAIN_USDC, address(rebalancer), inputAmount);

        RebalanceSwapParams memory params =
            RebalanceSwapParams({poolKey: poolKey, zeroForOne: true, amountIn: inputAmount, minAmountOut: 0});

        vm.prank(KEEPER);
        uint256 amountOut = rebalancer.rebalance(hedgeId, address(hook), abi.encode(params));
        assertGt(amountOut, 0, "rebalance after unpause");
    }

    // -----------------------------------------------------------------------
    // T4 — Multi-owner auto-pairing
    //
    // Two different ForkLiquidityOperator instances (different owners) add
    // to the same USDC/WETH pool. _maybePairPosition scans across owners,
    // finds the correlated match, and pairs cross-owner positions. One owner
    // removes → hedge executes → keeper rebalances.
    // -----------------------------------------------------------------------
    function test_e2e_multiOwner_autoPairing() public forked {
        _deployOnFork();

        (Currency c0, Currency c1) = _sortPair(Currency.wrap(UNICHAIN_USDC), Currency.wrap(UNICHAIN_WETH));
        PoolKey memory poolKey = _dummyPoolKey(c0, c1);
        pm.initialize(poolKey, SQRT_PRICE_1_0);

        vm.prank(TEST_OWNER);
        hook.setCorrelationParams(poolKey, poolKey, true, 0, address(0));

        // Owner 1 adds.
        ForkLiquidityOperator lp1 = new ForkLiquidityOperator(pm);
        _impersonateAndPull(UNICHAIN_USDC, address(lp1), 5e10);
        _impersonateAndPull(UNICHAIN_WETH, address(lp1), 1e17);
        lp1.add(
            poolKey,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e13, salt: bytes32(uint256(1))})
        );
        bytes32 posId1 = hook.exposed_positionId(poolKey, address(lp1), -60, 60, bytes32(uint256(1)));
        assertEq(hook.getPosition(posId1).hedgeId, bytes32(0), "lp1 unpaired (no other positions yet)");

        // Owner 2 adds → _maybePairPosition scans → finds lp1's position → pairs cross-owner.
        ForkLiquidityOperator lp2 = new ForkLiquidityOperator(pm);
        _impersonateAndPull(UNICHAIN_USDC, address(lp2), 5e10);
        _impersonateAndPull(UNICHAIN_WETH, address(lp2), 1e17);
        lp2.add(
            poolKey,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 5e12, salt: bytes32(uint256(1))})
        );
        bytes32 posId2 = hook.exposed_positionId(poolKey, address(lp2), -60, 60, bytes32(uint256(1)));

        bytes32 hedgeId = hook.getPosition(posId2).hedgeId;
        assertTrue(hedgeId != bytes32(0), "lp2 paired cross-owner");
        assertEq(hook.getPosition(posId1).hedgeId, hedgeId, "lp1 paired to same hedge");

        assertTrue(hook.getPosition(posId1).owner != hook.getPosition(posId2).owner, "different owners");

        // Lp1 removes → hedge executes.
        lp1.remove(
            poolKey,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: -1e13, salt: bytes32(uint256(1))})
        );
        assertTrue(hook.getHedge(hedgeId).executed, "hedge executed after multi-owner remove");

        // Rebalance.
        uint256 inputAmount = 1e9;
        _impersonateAndPull(UNICHAIN_USDC, address(rebalancer), inputAmount);

        RebalanceSwapParams memory params =
            RebalanceSwapParams({poolKey: poolKey, zeroForOne: true, amountIn: inputAmount, minAmountOut: 0});

        vm.prank(KEEPER);
        uint256 amountOut = rebalancer.rebalance(hedgeId, address(hook), abi.encode(params));
        assertGt(amountOut, 0, "multi-owner rebalance");
    }

    // -----------------------------------------------------------------------
    // T5 — Cross-pool rebalance in both zeroForOne directions
    //
    // Sets up a cross-pool hedge (WETH/USDC ↔ WBTC/USDC like T2) and
    // rebalances twice against the same hedgeId:
    //   (a) zeroForOne=true  → rebalancer settles USDC, takes WETH
    //   (b) zeroForOne=false → rebalancer settles WETH, takes USDC
    // Both must emit RebalanceExecuted with amountOut > 0.
    //
    // Uses a mock WBTC (ForkMockERC20) to avoid real-WBTC whale constraints.
    // -----------------------------------------------------------------------
    function test_e2e_crossPool_rebalanceBothDirections() public forked {
        _deployOnFork();

        hook.exposed_setUsdcSentinel(UNICHAIN_USDC);

        // Deploy mock WBTC for the cross-pool.
        ForkMockERC20 mockWbtc = new ForkMockERC20("MockWBTC", "MWBTC");
        Currency mBtc = Currency.wrap(address(mockWbtc));

        (Currency c0, Currency c1) = _sortPair(Currency.wrap(UNICHAIN_USDC), Currency.wrap(UNICHAIN_WETH));
        PoolKey memory ethPool = _dummyPoolKey(c0, c1);
        pm.initialize(ethPool, SQRT_PRICE_1_0);

        (c0, c1) = _sortPair(Currency.wrap(UNICHAIN_USDC), mBtc);
        PoolKey memory btcPool = _dummyPoolKey(c0, c1);
        pm.initialize(btcPool, SQRT_PRICE_1_0);

        vm.prank(TEST_OWNER);
        hook.setCorrelationParams(ethPool, btcPool, true, 0, address(0));

        ForkLiquidityOperator lp1 = new ForkLiquidityOperator(pm);
        _impersonateAndPull(UNICHAIN_USDC, address(lp1), 5e10);
        _impersonateAndPull(UNICHAIN_WETH, address(lp1), 1e17);
        lp1.add(
            ethPool,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e13, salt: bytes32(uint256(1))})
        );

        ForkLiquidityOperator lp2 = new ForkLiquidityOperator(pm);
        _impersonateAndPull(UNICHAIN_USDC, address(lp2), 5e10);
        mockWbtc.mint(address(lp2), 5e10); // permissionless mint
        lp2.add(
            btcPool,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 15000000000000, salt: bytes32(uint256(1))})
        );

        bytes32 posIdBtc = hook.exposed_positionId(btcPool, address(lp2), -60, 60, bytes32(uint256(1)));
        bytes32 hedgeId = hook.getPosition(posIdBtc).hedgeId;
        assertTrue(hedgeId != bytes32(0), "cross-pool paired");

        // Partial remove triggers _executeCrossPoolHedge (sets hedge.executed)
        // while leaving 1e13 liquidity in the pool for the rebalance swaps.
        lp2.remove(
            btcPool,
            ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: -5000000000000, salt: bytes32(uint256(1))})
        );
        assertTrue(hook.getHedge(hedgeId).executed, "hedge executed");

        bytes32 reSig = keccak256("RebalanceExecuted(bytes32,address,uint256,uint256)");

        // (a) zeroForOne=true: settle USDC (c0), take WBTC (c1).
        uint256 usdcInput = 1e9;
        _impersonateAndPull(UNICHAIN_USDC, address(rebalancer), usdcInput);

        RebalanceSwapParams memory p1 =
            RebalanceSwapParams({poolKey: btcPool, zeroForOne: true, amountIn: usdcInput, minAmountOut: 0});

        vm.recordLogs();
        vm.prank(KEEPER);
        rebalancer.rebalance(hedgeId, address(hook), abi.encode(p1));
        uint256 amountOut1 = _extractAmountOut(vm.getRecordedLogs(), reSig);
        assertGt(amountOut1, 0, "zeroForOne=true RebalanceExecuted amountOut > 0");

        // (b) zeroForOne=false: settle WBTC (c1), take USDC (c0).
        uint256 wbtcInput = 1e6;
        mockWbtc.mint(address(rebalancer), wbtcInput); // permissionless mint

        RebalanceSwapParams memory p2 =
            RebalanceSwapParams({poolKey: btcPool, zeroForOne: false, amountIn: wbtcInput, minAmountOut: 0});

        vm.recordLogs();
        vm.prank(KEEPER);
        rebalancer.rebalance(hedgeId, address(hook), abi.encode(p2));
        uint256 amountOut2 = _extractAmountOut(vm.getRecordedLogs(), reSig);
        assertGt(amountOut2, 0, "zeroForOne=false RebalanceExecuted amountOut > 0");
    }

    function _extractAmountOut(Vm.Log[] memory entries, bytes32 sig) internal pure returns (uint256) {
        for (uint256 i = 0; i < entries.length; i++) {
            if (entries[i].topics[0] == sig) {
                (, uint256 amountOut) = abi.decode(entries[i].data, (uint256, uint256));
                return amountOut;
            }
        }
        revert("RebalanceExecuted not emitted");
    }
}
