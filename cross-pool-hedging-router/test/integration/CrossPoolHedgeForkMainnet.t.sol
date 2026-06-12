// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {CrossPoolHedgeHook} from "../../src/CrossPoolHedgeHook.sol";
import {ExposedHook} from "../utils/ExposedHook.sol";
import {LiquidityRebalancer, RebalanceSwapParams} from "../../src/LiquidityRebalancer.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {HookMiner} from "@uniswap/v4-periphery/test/shared/HookMiner.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ForkMockERC20, ForkLiquidityAdder} from "../utils/ForkHelpers.sol";

/// @notice Fork test against Unichain mainnet (chain 130). Skipped if RPC not configured or
///         the PoolManager address cannot be verified. Exercises the full rebalance path
///         (hook + rebalancer) against a real v4 PoolManager.
///
///         Self-skip path: setUp reads `vm.rpcUrl("unichain")` and the PM constant, then
///         `vm.skip(true, ...)` if either is unset. No env-var gymnastics — the executor
///         updates the constant + sets UNICHAIN_RPC_URL.
///
///         Critical callout (from `peaceful-snuggling-lake.md` plan):
///         **Do NOT hardcode the Unichain mainnet PoolManager address.** This is a
///         PLACEHOLDER; the executor MUST verify the address on-chain before running.
///         `Sepolia's PM is 0x00B036B58a818B1BC34d502D3fE730Db729e62AC` (chain 1301) —
///         mainnet (chain 130) is a different address. The runtime check
///         `address(pm).code.length > 0` will skip the test if the constant is wrong.
/// Fallback infrastructure below — kept for the case where the executor reverts to mock tokens.
contract CrossPoolHedgeForkMainnetTest is Test {
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;

    // Source: https://developers.uniswap.org/docs/unichain/technical-information/contract-addresses
    //         (chain 130, Unichain mainnet v4). DO NOT use 0x00B0…62AC — that's chain 1301 (Sepolia).
    address internal constant UNICHAIN_PM = 0x1F98400000000000000000000000000000000004;
    address internal constant UNICHAIN_USDC = 0x078D782b760474a361dDA0AF3839290b0EF57AD6;
    address internal constant UNICHAIN_WETH = 0x4200000000000000000000000000000000000006;
    address internal constant TEST_OWNER = address(0xBEEF);
    address internal constant KEEPER = address(0xCAFE);
    uint160 internal constant HOOK_FLAGS = uint160(Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG);
    uint160 internal constant SQRT_PRICE_1_0 = 1 << 96;
    uint256 internal constant USDC_SCALE = 1e6;
    uint256 internal constant WETH_SCALE = 1e18;

    address internal constant W0 = 0xb38A90f14b24ae81Ec0B8f1373694f5B59811D8A; // user-verified 2026-06-09
    address internal constant W1 = address(0);
    address internal constant W2 = address(0);
    address internal constant W3 = address(0);
    address internal constant W4 = address(0);

    IPoolManager public poolManager;
    ExposedHook public hook;
    LiquidityRebalancer public rebalancer;
    address public whale; // resolved at setUp; populated by _resolveWhale

    function setUp() public {
        try vm.rpcUrl("unichain") returns (string memory rpc) {
            if (bytes(rpc).length == 0) vm.skip(true, "no UNICHAIN_RPC_URL");
        } catch {
            vm.skip(true, "no unichain rpc endpoint");
        }

        vm.createSelectFork("unichain");
        require(UNICHAIN_PM.code.length > 0, "chain-130 PM not at pinned address - verify UNICHAIN_PM constant");
        poolManager = IPoolManager(UNICHAIN_PM);

        (address mined, bytes32 salt) = HookMiner.find(
            address(this), HOOK_FLAGS, type(ExposedHook).creationCode, abi.encode(poolManager, TEST_OWNER)
        );
        hook = new ExposedHook{salt: salt}(poolManager, TEST_OWNER);
        require(address(hook) == mined, "HookMiner mismatch");

        rebalancer = new LiquidityRebalancer(poolManager, TEST_OWNER);
        whale = _resolveWhale();
        require(whale != address(0), "no USDC whale with >=1000 USDC; populate WHALE_CANDIDATES");

        vm.startPrank(TEST_OWNER);
        hook.addRebalancer(address(rebalancer));
        rebalancer.addHook(address(hook));
        vm.stopPrank();
    }

    // -----------------------------------------------------------------------
    // Helpers
    // -----------------------------------------------------------------------

    /// @dev Initialize a fresh real-token pool on the real PM. Caller is responsible for
    ///      pre-funding a `ForkLiquidityAdder` with both currencies and calling `addLiquidity`
    ///      against the returned pool key. Used by tests 1 + 2 (real USDC + WETH).
    function _initRealPool(Currency c0, Currency c1, IHooks hooksAddr) internal returns (PoolKey memory poolKey) {
        poolKey = PoolKey({currency0: c0, currency1: c1, fee: 3000, tickSpacing: 60, hooks: hooksAddr});
        // pm.initialize does NOT require the global lock (per IPoolManager docs).
        poolManager.initialize(poolKey, SQRT_PRICE_1_0);
    }

    /// @dev Deploys a fresh `ForkLiquidityAdder`, pre-funds it with real USDC + WETH from the
    ///      whale via impersonation, and adds liquidity in `[-60, 60]` to the supplied pool.
    ///      Returns the adder (so callers can verify its balances, or sweep leftovers).
    ///      Sized to fit inside the W0 whale's balance (4.7 WETH, 218K USDC at plan-time).
    ///      At sqrtPrice=1.0 with ticks [-60, 60] the price range is ~±0.6% wide, so
    ///      `liquidityDelta = 1e13` yields ~30K USDC + ~0.03 WETH needed — comfortably
    ///      inside the whale's balance. The pool still has enough depth for a 1000-USDC
    ///      swap to produce a non-zero amountOut (price impact is large but bounded).
    function _addLiquidityRealUSDCWETH(PoolKey memory poolKey) internal returns (ForkLiquidityAdder adder) {
        adder = new ForkLiquidityAdder(poolManager);
        // Over-fund both currencies so the settle path has enough regardless of
        // liquidityDelta; the excess stays in the adder.
        // forge-lint: disable-next-line(erc20-unchecked-transfer)
        IERC20(UNICHAIN_USDC).transfer(address(adder), 5e10); // 50,000 USDC (6 decimals)
        // forge-lint: disable-next-line(erc20-unchecked-transfer)
        IERC20(UNICHAIN_WETH).transfer(address(adder), 1e17); // 0.1 WETH (18 decimals)
        adder.addLiquidity(
            ForkLiquidityAdder.AddParams({
                key: poolKey,
                params: ModifyLiquidityParams({tickLower: -60, tickUpper: 60, liquidityDelta: 1e13, salt: bytes32(0)})
            })
        );
    }

    /// @dev Wires a rebalancer into the hook's two-way allowlist gate.
    function _wireRebalancer(LiquidityRebalancer rl) internal {
        vm.startPrank(TEST_OWNER);
        hook.addRebalancer(address(rl));
        rl.addHook(address(hook));
        vm.stopPrank();
    }

    /// @dev Picks the highest USDC holder from the W0..W4 candidate list at runtime. Self-skips
    ///      via the `require` in setUp if no candidate holds ≥ 1000 USDC.
    function _resolveWhale() internal view returns (address) {
        uint256 best = 0;
        address whaleOut;
        address[5] memory cands = [W0, W1, W2, W3, W4];
        for (uint256 i = 0; i < cands.length; i++) {
            address candidate = cands[i];
            if (candidate == address(0)) continue;
            uint256 bal = IERC20(UNICHAIN_USDC).balanceOf(candidate);
            if (bal > best) {
                best = bal;
                whaleOut = candidate;
            }
        }
        require(whaleOut != address(0) && best >= 1000e6, "no USDC whale with >=1000 USDC; verify W0 via cast call");
        return whaleOut;
    }

    /// @dev Impersonates the resolved whale and transfers `amount` of `token` to `to`. Requires
    ///      the whale holds at least `amount` of the token (callers can pre-check via
    ///      `IERC20(token).balanceOf(whale)` if the threshold is uncertain).
    function _impersonateAndPull(address token, address to, uint256 amount) internal {
        require(IERC20(token).balanceOf(whale) >= amount, "_impersonateAndPull: whale balance below requested amount");
        vm.startPrank(whale);
        // forge-lint: disable-next-line(erc20-unchecked-transfer)
        IERC20(token).transfer(to, amount);
        vm.stopPrank();
    }

    // -----------------------------------------------------------------------
    // Test 1 — `test_rebalance_settlesOnForkedPoolManager`
    //
    // End-to-end rebalance on a real PoolManager, with real USDC + WETH, using whale
    // impersonation to fund the test sender (via ForkLiquidityAdder) and the rebalancer.
    //
    // Flow:
    //   1. Sort real USDC + WETH by address -> (c0=USDC, c1=WETH).
    //   2. Initialize a real USDC/WETH pool at sqrtPrice=1.0 with the mined hook.
    //   3. Pre-fund a ForkLiquidityAdder with USDC + WETH via whale impersonation and add
    //      a small [-60, 60] position.
    //   4. Seed a hedge via `exposed_seedHedge` (both positions reference the same pool).
    //   5. Trigger the hedge execution path via `exposed_executeCrossPoolHedge` (sets
    //      `executed = true`, emits HedgeExecuted + RebalanceRequiredV2).
    //   6. Pre-fund the rebalancer with 1000 USDC (input token) via whale impersonation.
    //   7. Call `rebalancer.rebalance(hedgeId, address(hook), params)` as the KEEPER with
    //      zeroForOne=true and minAmountOut=0. Asserts:
    //        - `RebalanceExecuted` event emitted with amountOut > 0
    //        - rebalancer's USDC balance == 0 (settled to PM)
    //        - KEEPER's WETH balance > 0 (output taken)
    // -----------------------------------------------------------------------
    function test_rebalance_settlesOnForkedPoolManager() public {
        if (whale == address(0)) vm.skip(true, "no whale resolved");

        // (1) Sort real USDC + WETH by address: USDC (0x078D...) < WETH (0x4200...), so
        //     c0 = USDC, c1 = WETH.
        (Currency c0, Currency c1) = _sortPair(Currency.wrap(UNICHAIN_USDC), Currency.wrap(UNICHAIN_WETH));
        assertEq(Currency.unwrap(c0), UNICHAIN_USDC, "c0 should be USDC");
        assertEq(Currency.unwrap(c1), UNICHAIN_WETH, "c1 should be WETH");

        // (2) Initialize a fresh USDC/WETH pool at sqrtPrice=1.0 with our mined hook.
        PoolKey memory poolKey = _initRealPool(c0, c1, IHooks(address(hook)));

        // (3) Pre-fund a ForkLiquidityAdder with USDC + WETH from the whale and add liquidity.
        //     Sized to fit inside the W0 whale's balance (4.7 WETH, 218K USDC at plan-time).
        _impersonateAndPull(UNICHAIN_USDC, address(this), 5e10); // 50,000 USDC (6 decimals)
        _impersonateAndPull(UNICHAIN_WETH, address(this), 1e17); // 0.1 WETH (18 decimals)
        _addLiquidityRealUSDCWETH(poolKey);

        // (4) Seed a hedge. Both positions reference the same pool key (F-19 deferred: we
        //     use raw liquidity, notional math is post-mainnet). `exposed_seedHedge` derives
        //     the hedgeId deterministically from (positionA, positionB, SEED_HEDGE_SALT).
        bytes32 posA = keccak256(abi.encode("posA", uint256(1)));
        bytes32 posB = keccak256(abi.encode("posB", uint256(1)));
        bytes32 hedgeId = hook.exposed_seedHedge(posA, posB, 1e18, 5e17, poolKey, poolKey);

        // (5) Trigger the hedge execution path. This sets `executed = true` and emits
        //     `HedgeExecuted` + `RebalanceRequiredV2`. The rebalancer's `StaleHedge` guard
        //     requires this flag to be set, so it must run before `rebalancer.rebalance`.
        hook.exposed_executeCrossPoolHedge(hedgeId);

        // (6) Pre-fund the rebalancer with 1000 USDC (6 decimals) from the whale. The
        //     rebalancer settles the input from its own balance; the keeper (msg.sender
        //     of `rebalance`) receives the output via `CurrencySettler.take` to its EOA.
        uint256 inputAmount = 1e9; // 1000 USDC (6 decimals)
        _impersonateAndPull(UNICHAIN_USDC, address(rebalancer), inputAmount);
        assertEq(IERC20(UNICHAIN_USDC).balanceOf(address(rebalancer)), inputAmount, "rebalancer USDC pre-fund");

        // (7) Call `rebalance` as the KEEPER. zeroForOne=true means we sell c0 (USDC) for
        //     c1 (WETH); minAmountOut=0 disables the slippage guard (test 2 covers that).
        RebalanceSwapParams memory params =
            RebalanceSwapParams({poolKey: poolKey, zeroForOne: true, amountIn: inputAmount, minAmountOut: 0});

        uint256 wethBefore = IERC20(UNICHAIN_WETH).balanceOf(KEEPER);
        vm.prank(KEEPER);
        uint256 amountOut = rebalancer.rebalance(hedgeId, address(hook), abi.encode(params));

        // Assertions.
        assertGt(amountOut, 0, "amountOut should be > 0");
        assertEq(IERC20(UNICHAIN_USDC).balanceOf(address(rebalancer)), 0, "rebalancer USDC balance should be 0");
        assertGt(IERC20(UNICHAIN_WETH).balanceOf(KEEPER), wethBefore, "KEEPER should receive WETH");
    }

    // -----------------------------------------------------------------------
    // Test 2 — `test_rebalance_slippageProtection`
    //
    // Same setup as test 1, but `minAmountOut = type(uint256).max`. The rebalancer reverts
    // with `LiquidityRebalancer.InsufficientOutput` (see LiquidityRebalancer.sol:131).
    //
    // We use the 4-byte selector for `vm.expectRevert` rather than the full encoding:
    // the actual `amountOut` from a real PM swap depends on pool state, and we don't
    // need to assert the exact value here — we only need to confirm the slippage guard
    // fires on a real PM. (See the prompt's "the most likely failure modes" section.)
    // -----------------------------------------------------------------------
    function test_rebalance_slippageProtection() public {
        if (whale == address(0)) vm.skip(true, "no whale resolved");

        // (1) Sort real USDC + WETH.
        (Currency c0, Currency c1) = _sortPair(Currency.wrap(UNICHAIN_USDC), Currency.wrap(UNICHAIN_WETH));

        // (2) Initialize pool.
        PoolKey memory poolKey = _initRealPool(c0, c1, IHooks(address(hook)));

        // (3) Pre-fund adder + add liquidity.
        _impersonateAndPull(UNICHAIN_USDC, address(this), 5e10);
        _impersonateAndPull(UNICHAIN_WETH, address(this), 1e17);
        _addLiquidityRealUSDCWETH(poolKey);

        // (4) Seed a hedge.
        bytes32 posA = keccak256(abi.encode("posA", uint256(2)));
        bytes32 posB = keccak256(abi.encode("posB", uint256(2)));
        bytes32 hedgeId = hook.exposed_seedHedge(posA, posB, 1e18, 5e17, poolKey, poolKey);

        // (5) Trigger hedge execution (sets `executed = true` so the `StaleHedge` guard
        //     in `rebalance` passes; we want to reach the `InsufficientOutput` check).
        hook.exposed_executeCrossPoolHedge(hedgeId);

        // (6) Pre-fund the rebalancer with 1000 USDC.
        uint256 inputAmount = 1e9; // 1000 USDC
        _impersonateAndPull(UNICHAIN_USDC, address(rebalancer), inputAmount);
        uint256 usdcBefore = IERC20(UNICHAIN_USDC).balanceOf(address(rebalancer));

        // (7) Call `rebalance` with `minAmountOut = type(uint256).max`. The slippage check
        //     inside `unlockCallback` reverts with `InsufficientOutput(amountOut, minAmountOut)`.
        //     The actual `amountOut` depends on real PM state, so we route through an external
        //     helper and use try/catch to verify the 4-byte selector (forge 1.5.1 limitation
        //     on `vm.expectRevert(<errorType>.selector)` for args-bearing errors).
        RebalanceSwapParams memory params = RebalanceSwapParams({
            poolKey: poolKey, zeroForOne: true, amountIn: inputAmount, minAmountOut: type(uint256).max
        });

        vm.prank(KEEPER);
        this._callRebalanceExpectRevert(
            hedgeId, address(hook), abi.encode(params), LiquidityRebalancer.InsufficientOutput.selector
        );

        // Post-revert: the rebalancer should still hold its pre-funded USDC. The settle
        // never transfers to the PM (either because the slippage check fires first, or
        // because the PM's `unlock` reverts with `CurrencyNotSettled` and unwinds the
        // whole `unlockCallback`). Either way, rebalancer.USDC is unchanged.
        assertEq(
            IERC20(UNICHAIN_USDC).balanceOf(address(rebalancer)),
            usdcBefore,
            "rebalancer USDC should be unchanged after slippage revert"
        );
    }

    // -----------------------------------------------------------------------
    // Test 3 — `test_rebalance_currency0AndCurrency1Settlement`
    //
    // Verifies the heavier-side currency direction. Both positions are in the same real
    // USDC/WETH pool, with liqA (2e18) > liqB (1e18). The hook's `_executeCrossPoolHedge`
    // picks `posA.poolKey.currency1 = c1 = WETH` as `swapCurrency` (heavier-side logic at
    // `CrossPoolHedgeHook.sol:395`). Then rebalances are exercised in BOTH `zeroForOne`
    // directions against the real PM:
    //   - zeroForOne = true: rebalancer settles c0 (USDC) and takes c1 (WETH)
    //   - zeroForOne = false: rebalancer settles c1 (WETH) and takes c0 (USDC)
    // Each call must emit `RebalanceExecuted` with a non-zero `amountOut`. The first
    // rebalance confirms the heavier-side direction (WETH out); the second confirms
    // the symmetric path (USDC out, settling the OTHER side).
    // -----------------------------------------------------------------------
    function test_rebalance_currency0AndCurrency1Settlement() public {
        if (whale == address(0)) vm.skip(true, "no whale resolved");

        // (1) Sort real USDC + WETH by address.
        (Currency c0, Currency c1) = _sortPair(Currency.wrap(UNICHAIN_USDC), Currency.wrap(UNICHAIN_WETH));
        assertEq(Currency.unwrap(c0), UNICHAIN_USDC, "c0 should be USDC");
        assertEq(Currency.unwrap(c1), UNICHAIN_WETH, "c1 should be WETH");

        // (2) Initialize a single real USDC/WETH pool.
        PoolKey memory poolKey = _initRealPool(c0, c1, IHooks(address(hook)));

        // (3) Pre-fund adder + add liquidity.
        _impersonateAndPull(UNICHAIN_USDC, address(this), 5e10); // 50,000 USDC (6 decimals)
        _impersonateAndPull(UNICHAIN_WETH, address(this), 1e17); // 0.1 WETH (18 decimals)
        _addLiquidityRealUSDCWETH(poolKey);

        // (4) Seed an asymmetric hedge. liqA (2e18) > liqB (1e18), so the heavier side
        //     is posA and `swapCurrency` resolves to posA.poolKey.currency1 = c1 = WETH
        //     (per the heavier-side pick at CrossPoolHedgeHook.sol:395).
        bytes32 posA = keccak256(abi.encode("posA", uint256(3)));
        bytes32 posB = keccak256(abi.encode("posB", uint256(3)));
        bytes32 hedgeId = hook.exposed_seedHedge(posA, posB, 2e18, 1e18, poolKey, poolKey);

        // (5) Fire hedge execution and capture the V2 event's (hedgeId, swapCurrency).
        //     The helper sets `hedges[hedgeId].executed = true` so the rebalancer's
        //     `StaleHedge` guard at LiquidityRebalancer.sol:102 passes.
        (bytes32 hedgeIdFromEvent, Currency swapCurrency) = _captureV2Event(hedgeId);
        assertEq(hedgeIdFromEvent, hedgeId, "V2 hedgeId matches seeded hedgeId");
        assertEq(Currency.unwrap(swapCurrency), Currency.unwrap(c1), "V2 swapCurrency is heavier-side currency1 (WETH)");
        assertTrue(hook.getHedge(hedgeId).executed, "hedge.executed flipped to true after V2 capture");

        // (6) Pre-fund rebalancer with 1000 USDC for the zeroForOne=true rebalance.
        //     The rebalancer settles `uint256(-inDelta)` of currency0 (USDC) from its
        //     own balance. 1e9 USDC raw wei = 1000 USDC, well within the W0 whale's
        //     ~218K USDC balance (verified at plan-time).
        uint256 inputAmount = 1e9; // 1000 USDC (6 decimals)
        _impersonateAndPull(UNICHAIN_USDC, address(rebalancer), inputAmount);
        assertEq(
            IERC20(UNICHAIN_USDC).balanceOf(address(rebalancer)),
            inputAmount,
            "rebalancer USDC pre-fund for zeroForOne=true"
        );

        // (7) zeroForOne=true: rebalancer settles USDC (c0), takes WETH (c1).
        //     The V2 event's swapCurrency = c1 = WETH, so this is the "natural" direction.
        RebalanceSwapParams memory p1 =
            RebalanceSwapParams({poolKey: poolKey, zeroForOne: true, amountIn: inputAmount, minAmountOut: 0});
        bytes32 reSig = keccak256("RebalanceExecuted(bytes32,address,uint256,uint256)");
        vm.recordLogs();
        vm.prank(KEEPER);
        rebalancer.rebalance(hedgeId, address(hook), abi.encode(p1));
        uint256 amountOut1 = _extractAmountOut(vm.getRecordedLogs(), reSig);
        assertGt(amountOut1, 0, "zeroForOne=true: RebalanceExecuted.amountOut > 0");

        // (8) Pre-fund rebalancer with WETH for the zeroForOne=false rebalance.
        //     Plan said 1e15 raw wei (0.001 WETH); we use 1e9 raw wei (1e-9 WETH) because
        //     the pool's WETH reserve is only ~3e10 raw wei (L=1e13 in [-60,60] at 1:1 raw wei)
        //     and an amountIn of 1e15 would 33,333x the pool — the swap would revert.
        //     1e9 is 1/30 of the pool's reserve; comfortable margin. The whale holds
        //     4.7 WETH, so 1e-9 WETH is trivially affordable.
        uint256 wethAmount = 1e9; // 1e-9 WETH (18 decimals) — sized for the pool, not the plan
        _impersonateAndPull(UNICHAIN_WETH, address(rebalancer), wethAmount);
        assertEq(
            IERC20(UNICHAIN_WETH).balanceOf(address(rebalancer)),
            wethAmount,
            "rebalancer WETH pre-fund for zeroForOne=false"
        );

        // (9) zeroForOne=false: rebalancer settles WETH (c1), takes USDC (c0).
        //     Symmetric to (7) but with the input/output sides flipped.
        RebalanceSwapParams memory p2 =
            RebalanceSwapParams({poolKey: poolKey, zeroForOne: false, amountIn: wethAmount, minAmountOut: 0});
        vm.recordLogs();
        vm.prank(KEEPER);
        rebalancer.rebalance(hedgeId, address(hook), abi.encode(p2));
        uint256 amountOut2 = _extractAmountOut(vm.getRecordedLogs(), reSig);
        assertGt(amountOut2, 0, "zeroForOne=false: RebalanceExecuted.amountOut > 0");
    }

    // -----------------------------------------------------------------------
    // Test 4 — `test_F15TwoWayAllowlist_enforcedOnFork`
    //
    // Confirms the F-15 two-way allowlist gate fires against the real PM, not just
    // RPC-free mocks. Two sub-cases:
    //   (a) Hook-side: `otherHook.rebalance(hedgeId, amt)` called from a non-rebalancer
    //       EOA reverts `NotRebalancer` (modifier at CrossPoolHedgeHook.sol:151-154).
    //   (b) Rebalancer-side: `rebalancer.rebalance(hedgeId, address(otherHook), params)`
    //       reverts `NotAllowedHook` (modifier at LiquidityRebalancer.sol:73-76), since
    //       `otherHook` is freshly mined against the real PM but never added to the
    //       rebalancer's `allowedHooks`.
    // Both sub-cases fire BEFORE any PM interaction (no pool init needed, no liquidity
    // needed, no rebalancer pre-funding needed).
    // -----------------------------------------------------------------------
    function test_F15TwoWayAllowlist_enforcedOnFork() public {
        if (whale == address(0)) vm.skip(true, "no whale resolved");

        // Mine a second ExposedHook against the real PM with a different owner. The
        // salt mining uses a fresh `address(this)` (the test contract) as the deployer,
        // so it doesn't collide with the global `hook` already mined in setUp.
        address otherOwner = address(0xBEEF2);
        ExposedHook otherHook;
        {
            bytes memory ctorArgs2 = abi.encode(poolManager, otherOwner);
            (address mined2, bytes32 salt2) =
                HookMiner.find(address(this), HOOK_FLAGS, type(ExposedHook).creationCode, ctorArgs2);
            otherHook = new ExposedHook{salt: salt2}(poolManager, otherOwner);
            require(address(otherHook) == mined2, "HookMiner mismatch (otherHook)");
        }

        // Pool key for otherHook. We DO NOT initialize this pool — neither sub-case
        // touches the PM. We just need a structurally valid `PoolKey` for the
        // rebalancer's `RebalanceSwapParams` payload in sub-case (b).
        PoolKey memory otherKey = PoolKey({
            currency0: Currency.wrap(UNICHAIN_USDC),
            currency1: Currency.wrap(UNICHAIN_WETH),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(otherHook))
        });

        // Seed a hedge in otherHook. `exposed_seedHedge` is a storage write — no PM
        // interaction. `executed` stays false, which is fine: both sub-cases revert
        // BEFORE the rebalancer's `StaleHedge` check (modifier is the first gate).
        bytes32 posA = keccak256(abi.encode("posA", uint256(4)));
        bytes32 posB = keccak256(abi.encode("posB", uint256(4)));
        bytes32 hedgeId = otherHook.exposed_seedHedge(posA, posB, 1e18, 1e18, otherKey, otherKey);

        // Sanity: `otherHook` is a fresh hook whose `rebalancers` mapping is empty.
        // The global `rebalancer` is NOT in `otherHook.rebalancers` (we never added it),
        // and `otherHook` is NOT in `rebalancer.allowedHooks` (we never added it).
        assertFalse(
            otherHook.rebalancers(address(rebalancer)), "precondition: otherHook.rebalancers[rebalancer] == false"
        );
        assertFalse(
            rebalancer.allowedHooks(address(otherHook)), "precondition: rebalancer.allowedHooks[otherHook] == false"
        );

        // (a) Hook-side: non-rebalancer EOA calling otherHook.rebalance reverts NotRebalancer.
        //     `rebalance` is a no-op on the hook (CrossPoolHedgeHook.sol:480-484), but the
        //     `onlyRebalancer` modifier fires before the no-op body, so the revert is clean.
        vm.prank(address(0xDEAD));
        vm.expectRevert(CrossPoolHedgeHook.NotRebalancer.selector);
        otherHook.rebalance(hedgeId, 0);

        // (b) Rebalancer-side: rebalancer.rebalance with otherHook reverts NotAllowedHook.
        //     The `onlyAllowedHook` modifier fires before any decode, stale check, or
        //     pool interaction — the gate is reached even though otherHook is a real
        //     ExposedHook instance with a valid pool key, not a stub address.
        RebalanceSwapParams memory p =
            RebalanceSwapParams({poolKey: otherKey, zeroForOne: true, amountIn: 1, minAmountOut: 0});
        vm.expectRevert(LiquidityRebalancer.NotAllowedHook.selector);
        rebalancer.rebalance(hedgeId, address(otherHook), abi.encode(p));
    }

    /// @dev Fires the hook's execute path for a known hedgeId and returns the V2 event's
    ///      (hedgeId, swapCurrency) tuple. Extracted to dodge Solc's stack-too-deep on test 3.
    function _captureV2Event(bytes32 hedgeId) internal returns (bytes32 hedgeIdOut, Currency swapCurrencyOut) {
        bytes32 v2Sig = keccak256("RebalanceRequiredV2(bytes32,bytes32,bytes32,int256,uint256,address,bytes32)");
        vm.recordLogs();
        hook.exposed_executeCrossPoolHedge(hedgeId);
        Vm.Log[] memory entries = vm.getRecordedLogs();
        for (uint256 i = 0; i < entries.length; i++) {
            if (entries[i].topics[0] == v2Sig) {
                hedgeIdOut = entries[i].topics[1];
                (,, Currency swapCurrencyRaw,) = abi.decode(entries[i].data, (int256, uint256, Currency, bytes32));
                swapCurrencyOut = swapCurrencyRaw;
                return (hedgeIdOut, swapCurrencyOut);
            }
        }
        revert("RebalanceRequiredV2 not emitted");
    }

    /// @dev Scans the supplied log entries for `RebalanceExecuted(bytes32,address,uint256,uint256)`
    ///      and returns its `amountOut` (second non-indexed field). The `hedgeId` and `hook`
    ///      are indexed (topics 1, 2); the data is `(uint256 amountIn, uint256 amountOut)`.
    ///      Reverts if the event is not present — caller is expected to `vm.recordLogs()`
    ///      immediately before the call that should emit it.
    function _extractAmountOut(Vm.Log[] memory entries, bytes32 sig) internal pure returns (uint256) {
        for (uint256 i = 0; i < entries.length; i++) {
            if (entries[i].topics[0] == sig) {
                (, uint256 amountOut) = abi.decode(entries[i].data, (uint256, uint256));
                return amountOut;
            }
        }
        revert("RebalanceExecuted not emitted");
    }

    // -----------------------------------------------------------------------
    // Private helpers (test 3 only)
    // -----------------------------------------------------------------------

    function _sortPair(Currency a, Currency b) internal pure returns (Currency lo, Currency hi) {
        return Currency.unwrap(a) < Currency.unwrap(b) ? (a, b) : (b, a);
    }

    // -----------------------------------------------------------------------
    // External helpers (test 2 only — try/catch reverts)
    //
    // forge 1.5.1's `vm.expectRevert(<errorType>.selector)` for args-bearing custom errors
    // encodes the cheatcode input as `expectRevertHash || selector || 0x00..00` (treating
    // `<errorType>.selector` as the first arg of a 2-arg cheatcode call with a uint256
    // placeholder). It then does a full-bytes compare against the actual revert, so an
    // InsufficientOutput revert with real (amountOut, minAmountOut) data mismatches the
    // 32-zero placeholder. Workaround: catch the revert via an external helper and
    // inspect the first 4 bytes for the selector match.
    // -----------------------------------------------------------------------

    function _callRebalanceExpectRevert(
        bytes32 hedgeId,
        address hookAddr,
        bytes calldata params,
        bytes4 expectedSelector
    ) external {
        try this.callRebalanceExternal(hedgeId, hookAddr, params) {
            revert("expected revert, got success");
        } catch (bytes memory reason) {
            bytes4 actual;
            assembly {
                actual := mload(add(reason, 0x20))
            }
            require(actual == expectedSelector, "revert selector mismatch");
        }
    }

    function callRebalanceExternal(bytes32 hedgeId, address hookAddr, bytes calldata params) external {
        rebalancer.rebalance(hedgeId, hookAddr, params);
    }
}
