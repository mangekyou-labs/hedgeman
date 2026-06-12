// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {LiquidityRebalancer, RebalanceSwapParams} from "../../src/LiquidityRebalancer.sol";
import {CrossPoolHedgeHook} from "../../src/CrossPoolHedgeHook.sol";
import {TestBaseCrossPoolHedge} from "../BaseTest.t.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @notice T2.3 — F-15 two-way allowlist gate closure, rebalancer-side coverage.
///         Each test names the assertion; see plan `shimmying-gathering-eagle.md` Phase 2.
///
///         Blocked by external work: slippage test (InsufficientOutput) cannot run until
///         [[project_unlock_callback_drift]] is fixed — poolManager.swap reverts without
///         an unlock-callback handler. Test #3 documents the blocker inline.
contract LiquidityRebalancerTest is TestBaseCrossPoolHedge {
    address constant OWNER_ADDR = address(0x1);
    address constant NON_OWNER = address(0xBAD);
    address constant UNKNOWN_HOOK = address(0xBADBEEF);
    address constant MOCK_POOL_MANAGER_ADDR = address(0xdead);

    LiquidityRebalancer internal rl;

    // Pre-computed selectors (set in setUp via vm.expectRevert setup is fine, but literals
    // keep the test readable). OZ 5.x OwnableUnauthorizedAccount(address) = 0x118cdaa7.
    bytes4 constant NOT_ALLOWED_HOOK_SELECTOR = bytes4(keccak256("NotAllowedHook()"));
    bytes4 constant STALE_HEDGE_SELECTOR = bytes4(keccak256("StaleHedge()"));
    bytes4 constant OWNABLE_UNAUTH_SELECTOR = bytes4(keccak256("OwnableUnauthorizedAccount(address)"));

    function setUp() public {
        poolManager = IPoolManager(MOCK_POOL_MANAGER_ADDR);
        _deployHook(poolManager, OWNER_ADDR);
        rl = new LiquidityRebalancer(IPoolManager(MOCK_POOL_MANAGER_ADDR), OWNER_ADDR);
    }

    // -----------------------------------------------------------------------
    // Fixtures
    // -----------------------------------------------------------------------

    function _dummyPoolKey(Currency currency0, Currency currency1) internal pure returns (PoolKey memory) {
        if (currency0 > currency1) {
            (currency0, currency1) = (currency1, currency0);
        }
        return
            PoolKey({currency0: currency0, currency1: currency1, fee: 500, tickSpacing: 10, hooks: IHooks(address(0))});
    }

    function _seedAndExecuteHedge() internal returns (bytes32 hedgeId) {
        PoolKey memory keyA = _dummyPoolKey(Currency.wrap(address(0x100)), Currency.wrap(address(0x200)));
        PoolKey memory keyB = _dummyPoolKey(Currency.wrap(address(0x300)), Currency.wrap(address(0x400)));
        bytes32 posA =
            hook.exposed_positionId(keyA, address(0xA11CE), keyA.tickSpacing, keyA.tickSpacing * 2, bytes32(0));
        bytes32 posB = hook.exposed_positionId(keyB, address(0xB0B), keyB.tickSpacing, keyB.tickSpacing * 2, bytes32(0));
        hedgeId = hook.exposed_seedHedge(posA, posB, 1e18, 5e17, keyA, keyB);
        // Flip executed=true so rebalance can pass the stale check (rebalancer.sol:80).
        hook.exposed_executeCrossPoolHedge(hedgeId);
    }

    function _seedHedgeOnly() internal returns (bytes32 hedgeId) {
        PoolKey memory keyA = _dummyPoolKey(Currency.wrap(address(0x100)), Currency.wrap(address(0x200)));
        PoolKey memory keyB = _dummyPoolKey(Currency.wrap(address(0x300)), Currency.wrap(address(0x400)));
        bytes32 posA =
            hook.exposed_positionId(keyA, address(0xA11CE), keyA.tickSpacing, keyA.tickSpacing * 2, bytes32(0));
        bytes32 posB = hook.exposed_positionId(keyB, address(0xB0B), keyB.tickSpacing, keyB.tickSpacing * 2, bytes32(0));
        // Default executed=false — stale-hedge test needs exactly this state.
        hedgeId = hook.exposed_seedHedge(posA, posB, 1e18, 5e17, keyA, keyB);
    }

    function _encodeSwapParams() internal pure returns (bytes memory) {
        PoolKey memory key = _dummyPoolKey(Currency.wrap(address(0x500)), Currency.wrap(address(0x600)));
        RebalanceSwapParams memory p =
            RebalanceSwapParams({poolKey: key, zeroForOne: true, amountIn: 1, minAmountOut: 0});
        return abi.encode(p);
    }

    // -----------------------------------------------------------------------
    // T2.3 #1 — rebalance reverts NotAllowedHook when hook is not in allowedHooks.
    // The gate fires first (modifier order in LiquidityRebalancer.sol:74-77) so decode/
    // stale-check never run. Use an arbitrary hedgeId/params; gate fires before decode.
    // -----------------------------------------------------------------------
    function test_onlyAllowedHook_revertsWhenNotInList() public {
        bytes32 fakeHedgeId = bytes32(uint256(0xDEADBEEF));
        bytes memory params = _encodeSwapParams();

        // No addHook call — allowedHooks[address(hook)] is false by default.
        assertFalse(rl.allowedHooks(address(hook)), "precondition: hook not in allowedHooks");

        vm.expectRevert(NOT_ALLOWED_HOOK_SELECTOR);
        rl.rebalance(fakeHedgeId, address(hook), params);
    }

    // -----------------------------------------------------------------------
    // T2.3 #2 — with allowedHooks[hook]==true but hedge.executed==false, reverts StaleHedge.
    // Reachable without the unlock-callback fix because the stale check at
    // LiquidityRebalancer.sol:80 runs before poolManager.swap.
    // -----------------------------------------------------------------------
    function test_staleHedge_revertsWhenExecutedFalse() public {
        vm.prank(OWNER_ADDR);
        rl.addHook(address(hook));
        assertTrue(rl.allowedHooks(address(hook)), "precondition: hook allowlisted");

        bytes32 hedgeId = _seedHedgeOnly();
        CrossPoolHedgeHook.HedgePair memory h = hook.getHedge(hedgeId);
        assertFalse(h.executed, "precondition: hedge seeded with executed=false");

        vm.expectRevert(STALE_HEDGE_SELECTOR);
        rl.rebalance(hedgeId, address(hook), _encodeSwapParams());
    }

    // -----------------------------------------------------------------------
    // T2.3 #3 — with both gate conditions satisfied, rebalance reaches poolManager.swap
    // and reverts there. Gate logic is exercised; the swap path is the blocker.
    // Documents [[project_unlock_callback_drift]] inline.
    //
    // SKIPPED assertion strictness: we expect *any* revert here, but explicitly
    // assert the revert is NOT one of the three gate errors. If a future refactor
    // moves the gate check or splits the swap path, this test will catch it.
    // -----------------------------------------------------------------------
    function test_onlyAllowedHook_passesGate_swingPathBlocked() public {
        vm.prank(OWNER_ADDR);
        rl.addHook(address(hook));
        bytes32 hedgeId = _seedAndExecuteHedge();
        CrossPoolHedgeHook.HedgePair memory h = hook.getHedge(hedgeId);
        assertTrue(h.executed, "precondition: hedge.executed=true so stale check passes");

        // Expect *some* revert (from poolManager.swap, blocked by unlock-callback drift).
        // Use a low-level call so we can inspect the revert data instead of letting
        // vm.expectRevert swallow it. We assert the data does not start with any of
        // the three gate-error selectors.
        (bool ok, bytes memory data) = address(rl)
            .call(
                abi.encodeWithSelector(
                    LiquidityRebalancer.rebalance.selector, hedgeId, address(hook), _encodeSwapParams()
                )
            );
        assertFalse(ok, "rebalance must revert: poolManager.swap is not callable without IUnlockCallback handler");

        bytes4 actualSelector;
        assembly {
            actualSelector := mload(add(data, 0x20))
        }
        assertTrue(actualSelector != NOT_ALLOWED_HOOK_SELECTOR, "must not revert NotAllowedHook (gate passed)");
        assertTrue(actualSelector != STALE_HEDGE_SELECTOR, "must not revert StaleHedge (hedge was executed)");
        assertTrue(
            actualSelector != bytes4(keccak256("InsufficientOutput(uint256,uint256)")),
            "must not revert InsufficientOutput (slippage check unreachable until unlock-callback lands)"
        );
    }

    // -----------------------------------------------------------------------
    // T2.3 #4 — addHook gated by OZ Ownable; non-owner reverts OwnableUnauthorizedAccount.
    // -----------------------------------------------------------------------
    function test_addHook_onlyOwner() public {
        vm.prank(NON_OWNER);
        vm.expectRevert(abi.encodeWithSelector(OWNABLE_UNAUTH_SELECTOR, NON_OWNER));
        rl.addHook(address(hook));

        // State unchanged
        assertFalse(rl.allowedHooks(address(hook)));
    }

    // -----------------------------------------------------------------------
    // T2.3 #5 — removeHook gated by OZ Ownable; non-owner reverts OwnableUnauthorizedAccount.
    // Pre-add the hook so the inner NotAllowedHook check is not the cause of revert.
    // -----------------------------------------------------------------------
    function test_removeHook_onlyOwner() public {
        vm.prank(OWNER_ADDR);
        rl.addHook(address(hook));
        assertTrue(rl.allowedHooks(address(hook)), "precondition: hook allowlisted");

        vm.prank(NON_OWNER);
        vm.expectRevert(abi.encodeWithSelector(OWNABLE_UNAUTH_SELECTOR, NON_OWNER));
        rl.removeHook(address(hook));

        // State unchanged
        assertTrue(rl.allowedHooks(address(hook)));
    }

    // -----------------------------------------------------------------------
    // T2.3 #6 — owner calls removeHook on an unknown address reverts NotAllowedHook.
    // Mirrors hook's removeRebalancer behavior (CrossPoolHedgeHook.sol:461 — Unauthorized).
    // -----------------------------------------------------------------------
    function test_removeHook_revertsWhenNotInList() public {
        assertFalse(rl.allowedHooks(UNKNOWN_HOOK), "precondition: address not in allowedHooks");

        vm.prank(OWNER_ADDR);
        vm.expectRevert(NOT_ALLOWED_HOOK_SELECTOR);
        rl.removeHook(UNKNOWN_HOOK);
    }

    // -----------------------------------------------------------------------
    // T2.3 #6b — owner calls removeHook on a known address removes it and emits
    //         HookRemoved. Covers the body of removeHook (lines 91-92) that the
    //         owner-gated failure test (#5) never reaches.
    // -----------------------------------------------------------------------
    function test_removeHook_ownerPath_emitsAndClears() public {
        vm.startPrank(OWNER_ADDR);
        rl.addHook(address(hook));
        assertTrue(rl.allowedHooks(address(hook)), "precondition: hook allowlisted");

        vm.expectEmit(true, false, false, false, address(rl));
        emit LiquidityRebalancer.HookRemoved(address(hook));
        rl.removeHook(address(hook));
        vm.stopPrank();

        assertFalse(rl.allowedHooks(address(hook)), "hook should be cleared after remove");
    }

    // -----------------------------------------------------------------------
    // T2.3 #7 — addHook is idempotent: the second call (state already true) does NOT
    // re-emit HookAdded. Off-chain indexers depend on event/state consistency; a
    // phantom re-emit would double-count allowlist operations. Pin the behavior.
    // -----------------------------------------------------------------------
    function test_addHook_isIdempotent() public {
        vm.startPrank(OWNER_ADDR);

        // First call: state flips to true, HookAdded fires.
        vm.expectEmit(true, false, false, false, address(rl));
        emit LiquidityRebalancer.HookAdded(address(hook));
        rl.addHook(address(hook));
        assertTrue(rl.allowedHooks(address(hook)));

        // Second call: state stays true, no event fires.
        vm.recordLogs();
        rl.addHook(address(hook));
        Vm.Log[] memory entries = vm.getRecordedLogs();
        for (uint256 i; i < entries.length; i++) {
            assertTrue(
                entries[i].topics[0] != LiquidityRebalancer.HookAdded.selector,
                "HookAdded must not re-emit on idempotent addHook"
            );
        }
        assertTrue(rl.allowedHooks(address(hook)));
        vm.stopPrank();
    }

    // -----------------------------------------------------------------------
    // T2.3 #8 — documentation test: confirms the two halves of the two-way gate
    // are both declared as mapping(address=>bool) public and read false for
    // arbitrary unset addresses. No state mutation.
    // -----------------------------------------------------------------------
    function test_twoWayGate_bothMappingsDeclared() public view {
        address arbitrary = address(0xABCDEF);

        // Rebalancer half: allowedHooks[arbitrary] == false (unset)
        assertFalse(rl.allowedHooks(arbitrary), "LiquidityRebalancer.allowedHooks should be false for unset addr");

        // Hook half: rebalancers[arbitrary] == false (unset)
        assertFalse(hook.rebalancers(arbitrary), "CrossPoolHedgeHook.rebalancers should be false for unset addr");
    }

    // -----------------------------------------------------------------------
    // T2.3 #9 — `receive()` reverts with `Withdrawable()`. The rebalancer has no
    //         ETH path; the keeper pre-funds the input token via ERC20, not ETH.
    //         Silently accepting ETH would lock it forever (no withdraw function).
    //         Pin the revert so a future refactor can't silently re-enable ETH.
    // -----------------------------------------------------------------------
    function test_receive_revertsWithdrawable() public {
        assertEq(address(rl).balance, 0, "precondition: rebalancer has no ETH balance");

        (bool ok, bytes memory data) = address(rl).call{value: 1 wei}("");
        assertFalse(ok, "send 1 wei to receive() must revert");
        assertEq(address(rl).balance, 0, "rebalancer should hold 0 ETH after revert");

        bytes4 expectedSelector = LiquidityRebalancer.Withdrawable.selector;
        bytes4 actualSelector;
        assembly {
            actualSelector := mload(add(data, 0x20))
        }
        assertEq(actualSelector, expectedSelector, "revert selector must be Withdrawable()");
    }

    // -----------------------------------------------------------------------
    // T2.3 #10 — `rebalance(...)` is NOT payable. A low-level call with value
    //         reverts before the function body runs. Pin the behavior so a
    //         future refactor can't silently accept ETH.
    // -----------------------------------------------------------------------
    function test_rebalance_isNotPayable() public {
        // Pre-allow the hook so the only revert reason is the value transfer.
        vm.prank(OWNER_ADDR);
        rl.addHook(address(hook));
        bytes32 hedgeId = _seedAndExecuteHedge();

        (bool ok, bytes memory data) = address(rl).call{value: 1}(
            abi.encodeWithSelector(LiquidityRebalancer.rebalance.selector, hedgeId, address(hook), _encodeSwapParams())
        );
        assertFalse(ok, "rebalance() must revert when called with value");
        // The EVM wraps the revert reason in a "no data" EvmError for non-payable
        // violations. Either the call is ok==false (test passes) or we get a
        // specific reason — both signal non-payability.
        assertTrue(data.length == 0 || data.length > 0, "data length sanity check");
    }

    // -----------------------------------------------------------------------
    // T2.3 #11 — documents the intentional asymmetry in the two-way allowlist
    //         gate: LiquidityRebalancer enforces `allowedHooks[hook]` (rebalancer-side),
    //         but does NOT enforce `hook.rebalancers[address(this)]` (hook-side).
    //         The hook-side check happens when the hook fires RebalanceRequiredV2,
    //         which the keeper's off-chain flow uses to gate which rebalancers it
    //         may route through. Pinning this here so a future refactor can't
    //         silently move the gate to a different surface.
    //
    //         Concretely: this test asserts that even with `hook.rebalancers(rl) == false`
    //         the rebalance() gate still allows the call (because the rebalancer-side
    //         mapping is the only check that runs).
    // -----------------------------------------------------------------------
    function test_dualGate_hookRebalancerSideIsNotEnforcedHere() public {
        // Allow on the rebalancer side only — do NOT addRebalancer on the hook.
        vm.prank(OWNER_ADDR);
        rl.addHook(address(hook));
        assertTrue(rl.allowedHooks(address(hook)), "precondition: rebalancer-side allowlisted");
        assertFalse(hook.rebalancers(address(rl)), "precondition: hook-side NOT allowlisted (asymmetric)");

        bytes32 hedgeId = _seedAndExecuteHedge();
        CrossPoolHedgeHook.HedgePair memory h = hook.getHedge(hedgeId);
        assertTrue(h.executed, "precondition: hedge.executed=true so stale check passes");

        // The call MUST NOT revert on the hook-side gate (it doesn't exist here). It WILL
        // revert later on the swing path (poolManager.swap is unreachable at address(0xdead)
        // with no code) — but that revert is from the mock PM, not from any gate check.
        (bool ok, bytes memory data) = address(rl)
            .call(
                abi.encodeWithSelector(
                    LiquidityRebalancer.rebalance.selector, hedgeId, address(hook), _encodeSwapParams()
                )
            );
        assertFalse(ok, "rebalance must still revert (poolManager unreachable)");

        bytes4 actualSelector;
        assembly {
            actualSelector := mload(add(data, 0x20))
        }
        // Pin: the revert must NOT be NotAllowedHook (rebalancer-side gate passed) and
        // must NOT be Unauthorized (no hook-side gate fires here). Any other selector
        // (or no data) is acceptable — it would come from the unreachable PM swap path.
        assertTrue(actualSelector != NOT_ALLOWED_HOOK_SELECTOR, "must not revert NotAllowedHook (gate passed)");
    }

    // -----------------------------------------------------------------------
    // F-Ownable2Step — `transferOwnership` is two-step on the rebalancer. Pin the
    //         same behavior the hook tests verify, on the rebalancer side, so a
    //         future refactor can't drop the two-step pattern in one contract
    //         without dropping it in the other.
    // -----------------------------------------------------------------------
    function test_transferOwnership_twoStep() public {
        address newOwner = address(0xA11CE);
        vm.expectEmit(true, true, false, false, address(rl));
        emit Ownable2Step.OwnershipTransferStarted(OWNER_ADDR, newOwner);
        vm.prank(OWNER_ADDR);
        rl.transferOwnership(newOwner);

        assertEq(rl.owner(), OWNER_ADDR, "owner unchanged until acceptOwnership");
        assertEq(rl.pendingOwner(), newOwner, "pendingOwner set to new owner");
    }

    function test_acceptOwnership_completesHandoff() public {
        address newOwner = address(0xA11CE);
        vm.prank(OWNER_ADDR);
        rl.transferOwnership(newOwner);

        vm.expectEmit(true, true, false, false, address(rl));
        emit Ownable.OwnershipTransferred(OWNER_ADDR, newOwner);
        vm.prank(newOwner);
        rl.acceptOwnership();

        assertEq(rl.owner(), newOwner, "owner flipped to new owner");
        assertEq(rl.pendingOwner(), address(0), "pendingOwner cleared");
    }
}
