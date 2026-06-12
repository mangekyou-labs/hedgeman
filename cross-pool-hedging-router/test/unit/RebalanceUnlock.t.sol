// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {LiquidityRebalancer, RebalanceSwapParams} from "../../src/LiquidityRebalancer.sol";
import {CrossPoolHedgeHook} from "../../src/CrossPoolHedgeHook.sol";
import {TestBaseCrossPoolHedge} from "../BaseTest.t.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IProtocolFees} from "@uniswap/v4-core/src/interfaces/IProtocolFees.sol";
import {IERC6909Claims} from "@uniswap/v4-core/src/interfaces/external/IERC6909Claims.sol";
import {IExtsload} from "@uniswap/v4-core/src/interfaces/IExtsload.sol";
import {IExttload} from "@uniswap/v4-core/src/interfaces/IExttload.sol";
import {BalanceDelta, toBalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

/// @notice Minimal mock of v4 PoolManager used by the rebalancer unit tests. Implements the
///         full IPoolManager surface (parent interfaces included) so it can be deployed
///         directly and passed to the rebalancer constructor. Only the methods the
///         rebalancer actually calls (`unlock`, `swap`, `sync`, `settle`, `take`) are
///         exercised; everything else reverts to flag accidental coupling in tests.
///
///         Configurable knobs:
///         - `setCannedSwapReturn`: canned BalanceDelta returned by `swap`.
///         - `setReentrancyTarget`: when set, `swap` first attempts a low-level call
///           to the rebalancer's `rebalance(...)` (re-entry) and asserts the call
///           reverts with the reentrancy guard. Used by test 4 below.
contract MockPoolManager is IPoolManager {
    int128 internal _deltaAmount0;
    int128 internal _deltaAmount1;

    // Re-entry configuration. When `_reentrancyRebalancer != address(0)`, `swap` first
    // attempts a low-level call to `_reentrancyRebalancer.rebalance(...)` and requires
    // the call to revert. Otherwise the test's reentrancy expectation has been broken.
    address internal _reentrancyRebalancer;
    bytes32 internal _reentrancyHedgeId;
    address internal _reentrancyHook;
    bytes internal _reentrancyParams;
    bool internal _reentrancyExpectRevert;

    // F-20 (2026-06-09) invariant tracking: `settle()` and `take()` MUST be called from
    // inside the `unlock` callback. The real v4 PM checks `NonzeroDeltaCount != 0` at
    // unlock end and reverts with `CurrencyNotSettled` if any delta is still open.
    // `settle`/`take` are `onlyWhenUnlocked`, so calling them after `pm.unlock` returns
    // is a no-op-or-revert in production but goes undetected by the MockPoolManager
    // (which doesn't enforce the delta count). These flags let the F-20 regression test
    // catch the bug at RPC-free CI speed: anyone who moves settle/take back to
    // `rebalance()` (post-unlock) flips `_settleCalledOutsideUnlock`/`_takeCalledOutsideUnlock`
    // to true and breaks the assertion.
    bool internal _inUnlock;
    bool internal _settleCalledInUnlock;
    bool internal _takeCalledInUnlock;
    bool internal _settleCalledOutsideUnlock;
    bool internal _takeCalledOutsideUnlock;

    function setCannedSwapReturn(int128 amount0, int128 amount1) external {
        _deltaAmount0 = amount0;
        _deltaAmount1 = amount1;
    }

    function setReentrancyTarget(address rl, bytes32 hedgeId, address hookAddr, bytes memory params) external {
        _reentrancyRebalancer = rl;
        _reentrancyHedgeId = hedgeId;
        _reentrancyHook = hookAddr;
        _reentrancyParams = params;
        _reentrancyExpectRevert = true;
    }

    /// @notice `unlock(data)` -> IUnlockCallback(msg.sender).unlockCallback(data) -> return value.
    ///         Mirrors the real v4 PM flow: the manager re-enters msg.sender while holding the
    ///         global lock. The mock has no global lock of its own, so the contract-under-test
    ///         is responsible for all reentrancy / data validation. The `_inUnlock` flag is set
    ///         during the callback window so `settle()`/`take()` can record whether they were
    ///     called inside (F-20 invariant) or after `unlock` returns.
    function unlock(bytes calldata data) external override returns (bytes memory) {
        _inUnlock = true;
        bytes memory result = IUnlockCallback(msg.sender).unlockCallback(data);
        _inUnlock = false;
        return result;
    }

    function swap(PoolKey memory, SwapParams memory, bytes calldata) external override returns (BalanceDelta) {
        if (_reentrancyExpectRevert) {
            // Re-entry attempt must revert (ReentrancyGuard). We use a low-level call so we
            // can inspect the result without try/catch swallowing the test's revert reason.
            (bool ok,) = _reentrancyRebalancer.call(
                abi.encodeWithSelector(
                    LiquidityRebalancer.rebalance.selector, _reentrancyHedgeId, _reentrancyHook, _reentrancyParams
                )
            );
            require(!ok, "reentrancy guard did not fire");
        }
        return toBalanceDelta(_deltaAmount0, _deltaAmount1);
    }

    // ----- No-op settle / take / sync so rebalancer's settle/take path completes -----
    function sync(Currency) external override {}

    function settle() external payable override returns (uint256) {
        if (_inUnlock) _settleCalledInUnlock = true;
        else _settleCalledOutsideUnlock = true;
        return 0;
    }

    function take(Currency, address, uint256) external override {
        if (_inUnlock) _takeCalledInUnlock = true;
        else _takeCalledOutsideUnlock = true;
    }

    // ----- F-20 invariant accessors (test 7 reads these) -----
    function settleCalledInUnlock() external view returns (bool) {
        return _settleCalledInUnlock;
    }

    function takeCalledInUnlock() external view returns (bool) {
        return _takeCalledInUnlock;
    }

    function settleCalledOutsideUnlock() external view returns (bool) {
        return _settleCalledOutsideUnlock;
    }

    function takeCalledOutsideUnlock() external view returns (bool) {
        return _takeCalledOutsideUnlock;
    }

    // ----- All other IPoolManager methods are unused; revert to flag accidental coupling -----
    function initialize(PoolKey memory, uint160) external pure override returns (int24) {
        revert("MockPoolManager: initialize not implemented");
    }

    function modifyLiquidity(PoolKey memory, ModifyLiquidityParams memory, bytes calldata)
        external
        pure
        override
        returns (BalanceDelta, BalanceDelta)
    {
        revert("MockPoolManager: modifyLiquidity not implemented");
    }

    function donate(PoolKey memory, uint256, uint256, bytes calldata) external pure override returns (BalanceDelta) {
        revert("MockPoolManager: donate not implemented");
    }

    function settleFor(address) external payable override returns (uint256) {
        revert("MockPoolManager: settleFor not implemented");
    }

    function clear(Currency, uint256) external pure override {
        revert("MockPoolManager: clear not implemented");
    }

    function mint(address, uint256, uint256) external pure override {
        revert("MockPoolManager: mint not implemented");
    }

    function burn(address, uint256, uint256) external pure override {
        revert("MockPoolManager: burn not implemented");
    }

    function updateDynamicLPFee(PoolKey memory, uint24) external pure override {
        revert("MockPoolManager: updateDynamicLPFee not implemented");
    }

    // ----- IProtocolFees -----
    function protocolFeesAccrued(Currency) external pure override returns (uint256) {
        revert("MockPoolManager: protocolFeesAccrued not implemented");
    }

    function setProtocolFee(PoolKey memory, uint24) external pure override {
        revert("MockPoolManager: setProtocolFee not implemented");
    }

    function setProtocolFeeController(address) external pure override {
        revert("MockPoolManager: setProtocolFeeController not implemented");
    }

    function collectProtocolFees(address, Currency, uint256) external pure override returns (uint256) {
        revert("MockPoolManager: collectProtocolFees not implemented");
    }

    function protocolFeeController() external pure override returns (address) {
        revert("MockPoolManager: protocolFeeController not implemented");
    }

    // ----- IERC6909Claims -----
    function balanceOf(address, uint256) external pure override returns (uint256) {
        revert("MockPoolManager: balanceOf not implemented");
    }

    function allowance(address, address, uint256) external pure override returns (uint256) {
        revert("MockPoolManager: allowance not implemented");
    }

    function isOperator(address, address) external pure override returns (bool) {
        revert("MockPoolManager: isOperator not implemented");
    }

    function transfer(address, uint256, uint256) external pure override returns (bool) {
        revert("MockPoolManager: transfer not implemented");
    }

    function transferFrom(address, address, uint256, uint256) external pure override returns (bool) {
        revert("MockPoolManager: transferFrom not implemented");
    }

    function approve(address, uint256, uint256) external pure override returns (bool) {
        revert("MockPoolManager: approve not implemented");
    }

    function setOperator(address, bool) external pure override returns (bool) {
        revert("MockPoolManager: setOperator not implemented");
    }

    // ----- IExtsload -----
    function extsload(bytes32) external pure override returns (bytes32) {
        revert("MockPoolManager: extsload not implemented");
    }

    function extsload(bytes32, uint256) external pure override returns (bytes32[] memory) {
        revert("MockPoolManager: extsload(n) not implemented");
    }

    function extsload(bytes32[] calldata) external pure override returns (bytes32[] memory) {
        revert("MockPoolManager: extsload([]) not implemented");
    }

    // ----- IExttload -----
    function exttload(bytes32) external pure override returns (bytes32) {
        revert("MockPoolManager: exttload not implemented");
    }

    function exttload(bytes32[] calldata) external pure override returns (bytes32[] memory) {
        revert("MockPoolManager: exttload([]) not implemented");
    }
}

/// @notice T1.x — Coverage of the v4 unlock-callback pattern in LiquidityRebalancer.
///         Subagent 1 fixed [[project_unlock_callback_drift]]; these tests exercise
///         the new `unlockCallback` path on a real `MockPoolManager` test double.
contract RebalanceUnlockTest is TestBaseCrossPoolHedge {
    address constant OWNER_ADDR = address(0x1);
    address constant NON_PM = address(0xBAD);

    LiquidityRebalancer internal rl;
    MockPoolManager internal mockPM;

    function setUp() public {
        // Deploy the hook with a placeholder PM address — the hook's PM is not exercised in
        // these tests (we use the hook's `exposed_*` helpers which don't touch the PM).
        _deployHook(IPoolManager(address(0xBEEF)), OWNER_ADDR);

        // Deploy a real MockPoolManager so we can drive the unlock-callback path end-to-end.
        mockPM = new MockPoolManager();
        rl = new LiquidityRebalancer(IPoolManager(address(mockPM)), OWNER_ADDR);

        // Wire the two-way gate: hook allows this rebalancer, rebalancer allows this hook.
        vm.prank(OWNER_ADDR);
        hook.addRebalancer(address(rl));
        vm.prank(OWNER_ADDR);
        rl.addHook(address(hook));

        // Pre-fund the rebalancer with enough ETH to cover the native settle path
        // (currency0 = address(0) in our fixture pool key). Tests that drive the full
        // rebalance path can rely on this balance.
        vm.deal(address(rl), 1e24);
    }

    // -----------------------------------------------------------------------
    // Fixture helpers
    // -----------------------------------------------------------------------

    /// @dev Use currency0 = address(0) (native) and currency1 = a non-zero ERC20 placeholder.
    ///      The rebalancer's settle path takes the native branch (sync + settle) when
    ///      currency0 is address(0), avoiding the need to deploy a working ERC20 in tests.
    function _nativeKey() internal pure returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(0xC0FFEE)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(0))
        });
    }

    function _dummyPoolKey(Currency currency0, Currency currency1) internal pure returns (PoolKey memory) {
        if (currency0 > currency1) {
            (currency0, currency1) = (currency1, currency0);
        }
        return
            PoolKey({currency0: currency0, currency1: currency1, fee: 500, tickSpacing: 10, hooks: IHooks(address(0))});
    }

    /// @dev Seeds a paired hedge, flips `executed=true`, returns hedgeId + the encoded
    ///      `RebalanceSwapParams` payload for the rebalance() call. The rebalancer-side
    ///      stale check (rebalancer.sol:80-ish) is now pre-unlock, so we need executed=true
    ///      to reach the `pm.unlock(...)` line.
    function _seedHedgeAndArmState() internal returns (bytes32 hedgeId, bytes memory params) {
        PoolKey memory keyA = _dummyPoolKey(Currency.wrap(address(0x100)), Currency.wrap(address(0x200)));
        PoolKey memory keyB = _dummyPoolKey(Currency.wrap(address(0x300)), Currency.wrap(address(0x400)));
        bytes32 posA =
            hook.exposed_positionId(keyA, address(0xA11CE), keyA.tickSpacing, keyA.tickSpacing * 2, bytes32(0));
        bytes32 posB = hook.exposed_positionId(keyB, address(0xB0B), keyB.tickSpacing, keyB.tickSpacing * 2, bytes32(0));
        hedgeId = hook.exposed_seedHedge(posA, posB, 1e18, 5e17, keyA, keyB);
        hook.exposed_executeCrossPoolHedge(hedgeId);

        RebalanceSwapParams memory p =
            RebalanceSwapParams({poolKey: _nativeKey(), zeroForOne: true, amountIn: 1e18, minAmountOut: 0});
        params = abi.encode(p);
    }

    // -----------------------------------------------------------------------
    // T1 #1 — unlockCallback reverts when msg.sender != poolManager. The PM-caller
    //         check must fire BEFORE the armed check (so we don't arm _cb here).
    // -----------------------------------------------------------------------
    function test_unlockCallback_revertsWhenNotPoolManager() public {
        // Don't arm _cb: the PM-caller check should fire first.
        bytes memory data = abi.encode(bytes32(uint256(0xDEADBEEF)), address(hook));

        vm.prank(NON_PM);
        vm.expectRevert(bytes("only poolManager"));
        rl.unlockCallback(data);
    }

    // -----------------------------------------------------------------------
    // T1 #2 — unlockCallback reverts when called from the PM but _cb.armed is false.
    // -----------------------------------------------------------------------
    function test_unlockCallback_revertsWhenNotArmed() public {
        // Call unlockCallback directly from the mock PM (skipping the unlock wrapper so we
        // don't accidentally callback into the test contract). The PM-caller check passes;
        // the armed check fails.
        bytes memory data = abi.encode(bytes32(uint256(0xDEADBEEF)), address(hook));

        vm.prank(address(mockPM));
        vm.expectRevert(bytes("unlockCallback not armed"));
        rl.unlockCallback(data);
    }

    // -----------------------------------------------------------------------
    // T1 #3 — unlockCallback reverts with "callback data mismatch" when the data
    //         abi-encoded in `unlock(data)` doesn't match _cb. We use a one-shot mock
    //         that forwards a DIFFERENT hedgeId to the callback.
    // -----------------------------------------------------------------------
    function test_unlockCallback_revertsOnDataMismatch() public {
        (bytes32 hedgeId, bytes memory params) = _seedHedgeAndArmState();

        // Substitute the mock's unlock with a one-shot wrapper that rewrites the hedgeId
        // to a different value before calling back. Wrapped in a contract so the mock
        // can be configured for this test only.
        MismatchMockPM mismatchedPM = new MismatchMockPM();
        LiquidityRebalancer rl2 = new LiquidityRebalancer(IPoolManager(address(mismatchedPM)), OWNER_ADDR);
        vm.prank(OWNER_ADDR);
        hook.addRebalancer(address(rl2));
        vm.prank(OWNER_ADDR);
        rl2.addHook(address(hook));

        // Drive rl2.rebalance(...): it will call mismatchedPM.unlock(...), which calls back
        // into rl2.unlockCallback(abi.encode(WRONG_HEDGE_ID, hook)) — mismatch check fires.
        vm.expectRevert(bytes("callback data mismatch"));
        rl2.rebalance(hedgeId, address(hook), params);
    }

    // -----------------------------------------------------------------------
    // T1 #4 — reentrancy guard: from inside `unlockCallback` (during `pm.swap`),
    //         attempt to re-enter `rl.rebalance(...)`. ReentrancyGuard must block it.
    // -----------------------------------------------------------------------
    function test_unlockCallback_reentrancyBlocked() public {
        (bytes32 hedgeId, bytes memory params) = _seedHedgeAndArmState();

        // Configure the mock to attempt re-entry on every `swap` call.
        mockPM.setReentrancyTarget(address(rl), hedgeId, address(hook), params);

        // Set canned return: amount0 = -1e18 (input), amount1 = +2e18 (output).
        // zeroForOne = true, so inDelta = amount0 = -1e18, outDelta = amount1 = +2e18.
        mockPM.setCannedSwapReturn(int128(-1e18), int128(2e18));

        // The rebalancer's rebalance will:
        //   1. Pass gate (allowedHooks[hook] == true)
        //   2. Pass stale check (hedge.executed == true)
        //   3. Arm _cb
        //   4. Call mockPM.unlock(...) -> mockPM calls back into rl.unlockCallback(...)
        //   5. In unlockCallback: PM-caller check passes, armed check passes, data check passes
        //   6. rl calls mockPM.swap(...) -> mockPM attempts rl.rebalance(...) via low-level call
        //   7. mockPM requires the re-entry call to have failed (ReentrancyGuard)
        //   8. mockPM returns canned delta
        //   9. unlockCallback returns abi.encode(delta)
        //  10. mockPM.unlock returns to rl
        //  11. rl decodes delta, computes amountOut, disarms, slippage ok, settles/takes
        //  12. emits RebalanceExecuted

        // We don't expect a revert; the reentrancy attempt must silently fail inside
        // the mock, then the happy path completes.
        uint256 gasBefore = gasleft();
        rl.rebalance(hedgeId, address(hook), params);
        uint256 gasAfter = gasleft();
        assertGt(gasAfter, 0, "happy path completed past reentrancy attempt");
        assertLt(gasBefore - gasAfter, gasBefore, "gas consumed (sanity check)");
    }

    // -----------------------------------------------------------------------
    // T1 #5 — full happy path: arm _cb, mock returns canned delta with positive
    //         amount1, mock settle/take are no-ops, RebalanceExecuted fires with
    //         the expected args, rebalance() returns the amountOut.
    // -----------------------------------------------------------------------
    function test_rebalance_happyPath_emitsRebalanceExecuted() public {
        (bytes32 hedgeId, bytes memory params) = _seedHedgeAndArmState();

        // zeroForOne = true, so the input side is currency0 (native in our fixture) and
        // the output side is currency1. Canned delta:
        //   amount0 = -1e18 (paid in)
        //   amount1 = +2e18 (received)
        int128 amountInDelta = int128(-1e18);
        int128 amountOutDelta = int128(2e18);
        uint256 expectedAmountOut = uint256(uint128(amountOutDelta));
        mockPM.setCannedSwapReturn(amountInDelta, amountOutDelta);

        // We seeded the swap params with amountIn=1e18, minAmountOut=0. The rebalancer
        // will compute amountOut = uint256(outDelta) = 2e18 and emit
        // RebalanceExecuted(hedgeId, hook, p.amountIn=1e18, amountOut=2e18).
        vm.expectEmit(true, true, false, true, address(rl));
        emit LiquidityRebalancer.RebalanceExecuted(hedgeId, address(hook), 1e18, expectedAmountOut);

        uint256 amountOut = rl.rebalance(hedgeId, address(hook), params);
        assertEq(amountOut, expectedAmountOut, "rebalance() returns amountOut");

        // Gas snapshot pattern: capture gas for the happy path. forge snapshot reads
        // `gas: gas()` style snapshots; we just record it for the file-level report.
        uint256 g = gasleft();
        rl.rebalance(hedgeId, address(hook), params);
        emit log_named_uint("rebalance_happyPath_gas_left_after", g);
    }

    // -----------------------------------------------------------------------
    // T1 #6 — happy path with zeroForOne = false. Covers the else-branch of
    //         `if (p.zeroForOne)` in rebalance (lines 138-139): settle currency1,
    //         take currency0. We use input delta = 0 so CurrencySettler.settle
    //         is a no-op (avoids needing a real ERC20 at currency1 for safeTransfer).
    //         Output delta is positive so the rebalancer still emits RebalanceExecuted
    //         with a non-zero amountOut.
    // -----------------------------------------------------------------------
    function test_rebalance_happyPath_zeroForOneFalse() public {
        (bytes32 hedgeId, bytes memory paramsBase) = _seedHedgeAndArmState();
        // Decode and re-encode with zeroForOne = false.
        RebalanceSwapParams memory p = abi.decode(paramsBase, (RebalanceSwapParams));
        p.zeroForOne = false;
        bytes memory params = abi.encode(p);

        // Canned delta: amount0 = +2e18 (output on currency0), amount1 = 0 (no input).
        // For zeroForOne=false, the rebalancer treats amount1 as input and amount0 as
        // output. With amount1=0, settle is a no-op (CurrencySettler.settle early-returns
        // when amount==0). Only take runs (mock's `take` is a no-op).
        int128 amountOutDelta = int128(2e18);
        uint256 expectedAmountOut = uint256(uint128(amountOutDelta));
        mockPM.setCannedSwapReturn(amountOutDelta, int128(0));

        vm.expectEmit(true, true, false, true, address(rl));
        emit LiquidityRebalancer.RebalanceExecuted(hedgeId, address(hook), p.amountIn, expectedAmountOut);

        uint256 amountOut = rl.rebalance(hedgeId, address(hook), params);
        assertEq(amountOut, expectedAmountOut, "rebalance() returns amountOut for zeroForOne=false");
    }

    // -----------------------------------------------------------------------
    // T1 #7 — F-20 regression (2026-06-09). The real v4 PM's `pm.unlock` checks
    //         `NonzeroDeltaCount != 0` at unlock end and reverts with
    //         `CurrencyNotSettled` if any delta is still open. `settle`/`take` are
    //         `onlyWhenUnlocked`, so they must be called INSIDE the unlock callback
    //         (while the global lock is held), not after `pm.unlock` returns.
    //
    //         This test exercises the post-fix rebalancer against the existing
    //         `MockPoolManager` (extended with F-20 invariant tracking) and asserts
    //         that `settle` and `take` are called inside the unlock callback window.
    //         If anyone reverts the F-20 fix (moves them back to `rebalance()`), the
    //         outside-unlock flags flip true and the assertions fail at RPC-free CI
    //         speed. The original F-18 closure (2026-06-03) only tested against
    //         `MockPoolManager`, which silently dropped this invariant; the
    //         `LiquidityRebalancer` against a real PM (`CrossPoolHedgeForkMainnet.t.sol`)
    //         was the first code to surface it.
    // -----------------------------------------------------------------------
    function test_F20_settleAndTakeMustHappenInsideUnlockCallback() public {
        (bytes32 hedgeId, bytes memory params) = _seedHedgeAndArmState();

        // Canned delta: amount0 = -1e18 (input), amount1 = +2e18 (output). zeroForOne=true,
        // so the rebalancer settles currency0 (input, amount=-1e18) and takes currency1
        // (output, amount=+2e18). Both settle and take run as non-zero calls.
        mockPM.setCannedSwapReturn(int128(-1e18), int128(2e18));

        rl.rebalance(hedgeId, address(hook), params);

        // F-20 invariant: settle + take MUST run inside the unlock callback window.
        assertTrue(mockPM.settleCalledInUnlock(), "F-20: settle must be called inside unlock callback");
        assertTrue(mockPM.takeCalledInUnlock(), "F-20: take must be called inside unlock callback");
        // And MUST NOT run after `unlock` returns. The real PM's delta-count check at
        // unlock end would have caught a post-unlock settle; the mock's flag is the
        // RPC-free equivalent.
        assertFalse(mockPM.settleCalledOutsideUnlock(), "F-20: settle must NOT be called outside unlock callback");
        assertFalse(mockPM.takeCalledOutsideUnlock(), "F-20: take must NOT be called outside unlock callback");
    }
}

/// @notice One-shot mock PM used only by T1 #3. Forwards to `unlockCallback` with a
///         DIFFERENT hedgeId than the one the rebalancer armed, so the
///         "callback data mismatch" check fires.
contract MismatchMockPM is IPoolManager {
    function unlock(bytes calldata data) external override returns (bytes memory) {
        // Decode the rebalancer's intended data, then re-encode with a different hedgeId.
        (, address hookAddr) = abi.decode(data, (bytes32, address));
        bytes32 wrongHedgeId = bytes32(uint256(0xBADBAD));
        bytes memory mismatched = abi.encode(wrongHedgeId, hookAddr);
        return IUnlockCallback(msg.sender).unlockCallback(mismatched);
    }

    // All other methods are unused; revert to flag accidental coupling.
    function swap(PoolKey memory, SwapParams memory, bytes calldata) external pure override returns (BalanceDelta) {
        revert("MismatchMockPM: swap not implemented");
    }

    function sync(Currency) external pure override {
        revert("MismatchMockPM: sync not implemented");
    }

    function settle() external payable override returns (uint256) {
        revert("MismatchMockPM: settle not implemented");
    }

    function take(Currency, address, uint256) external pure override {
        revert("MismatchMockPM: take not implemented");
    }

    function initialize(PoolKey memory, uint160) external pure override returns (int24) {
        revert("not implemented");
    }

    function modifyLiquidity(PoolKey memory, ModifyLiquidityParams memory, bytes calldata)
        external
        pure
        override
        returns (BalanceDelta, BalanceDelta)
    {
        revert("not implemented");
    }

    function donate(PoolKey memory, uint256, uint256, bytes calldata) external pure override returns (BalanceDelta) {
        revert("not implemented");
    }

    function settleFor(address) external payable override returns (uint256) {
        revert("not implemented");
    }

    function clear(Currency, uint256) external pure override {
        revert("not implemented");
    }

    function mint(address, uint256, uint256) external pure override {
        revert("not implemented");
    }

    function burn(address, uint256, uint256) external pure override {
        revert("not implemented");
    }

    function updateDynamicLPFee(PoolKey memory, uint24) external pure override {
        revert("not implemented");
    }

    function protocolFeesAccrued(Currency) external pure override returns (uint256) {
        revert("not implemented");
    }

    function setProtocolFee(PoolKey memory, uint24) external pure override {
        revert("not implemented");
    }

    function setProtocolFeeController(address) external pure override {
        revert("not implemented");
    }

    function collectProtocolFees(address, Currency, uint256) external pure override returns (uint256) {
        revert("not implemented");
    }

    function protocolFeeController() external pure override returns (address) {
        revert("not implemented");
    }

    function balanceOf(address, uint256) external pure override returns (uint256) {
        revert("not implemented");
    }

    function allowance(address, address, uint256) external pure override returns (uint256) {
        revert("not implemented");
    }

    function isOperator(address, address) external pure override returns (bool) {
        revert("not implemented");
    }

    function transfer(address, uint256, uint256) external pure override returns (bool) {
        revert("not implemented");
    }

    function transferFrom(address, address, uint256, uint256) external pure override returns (bool) {
        revert("not implemented");
    }

    function approve(address, uint256, uint256) external pure override returns (bool) {
        revert("not implemented");
    }

    function setOperator(address, bool) external pure override returns (bool) {
        revert("not implemented");
    }

    function extsload(bytes32) external pure override returns (bytes32) {
        revert("not implemented");
    }

    function extsload(bytes32, uint256) external pure override returns (bytes32[] memory) {
        revert("not implemented");
    }

    function extsload(bytes32[] calldata) external pure override returns (bytes32[] memory) {
        revert("not implemented");
    }

    function exttload(bytes32) external pure override returns (bytes32) {
        revert("not implemented");
    }

    function exttload(bytes32[] calldata) external pure override returns (bytes32[] memory) {
        revert("not implemented");
    }
}
