// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {CrossPoolHedgeHook} from "../../src/CrossPoolHedgeHook.sol";
import {TestBaseCrossPoolHedge} from "../BaseTest.t.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @notice T3.1 — #1-6. Hook-side two-way allowlist gate coverage: `onlyRebalancer`
///         modifier on `rebalance()`, plus owner-gated allowlist mutation. Documents
///         the `addRebalancer` emit-on-duplicate quirk (same shape as rebalancer
///         `addHook` — see F-15 audit entry, do not fix in this pass).
contract HookRebalanceGateTest is TestBaseCrossPoolHedge {
    address constant OWNER_ADDR = address(0x1);
    address constant MOCK_POOL_MANAGER_ADDR = address(0xdead);
    address constant REBALANCER_ADDR = address(0xCAFE);

    bytes32 constant REBALANCER_ADDED_SELECTOR = keccak256("RebalancerAdded(address)");
    bytes32 constant REBALANCER_REMOVED_SELECTOR = keccak256("RebalancerRemoved(address)");

    function setUp() public {
        poolManager = IPoolManager(MOCK_POOL_MANAGER_ADDR);
        _deployHook(poolManager, OWNER_ADDR);
    }

    /// @notice T3.1 #1 — caller is not in `rebalancers` mapping → `NotRebalancer()` revert.
    ///         This is the hook half of the two-way gate. Without it, anyone could call
    ///         `rebalance()` and probe hedge IDs.
    function test_rebalance_revertsForNonRebalancer() public {
        vm.prank(REBALANCER_ADDR);
        vm.expectRevert(CrossPoolHedgeHook.NotRebalancer.selector);
        hook.rebalance(bytes32(0), 0);
    }

    /// @notice T3.1 #2 — allowlisted caller invokes `rebalance()`. Function is a no-op
    ///         by design: accepts the call (gate passes), emits nothing, modifies no
    ///         state. Confirms `rebalancers[addr] == true` is the only on-hook check
    ///         and that the keeper-side decision lives in the off-chain algorithm.
    function test_rebalance_isNoOp_whenCallerAllowed() public {
        vm.prank(OWNER_ADDR);
        hook.addRebalancer(REBALANCER_ADDR);
        assertTrue(hook.rebalancers(REBALANCER_ADDR), "rebalancer must be allowlisted post-add");

        // Snapshot pre-call state. Default struct for unknown IDs.
        CrossPoolHedgeHook.HedgePair memory preHedge = hook.getHedge(bytes32(0));
        CrossPoolHedgeHook.HedgePosition memory prePosition = hook.getPosition(bytes32(0));

        vm.recordLogs();
        vm.prank(REBALANCER_ADDR);
        hook.rebalance(bytes32(uint256(0xDEADBEEF)), 12345);

        Vm.Log[] memory entries = vm.getRecordedLogs();
        assertEq(entries.length, 0, "rebalance() must emit no events");

        // State unchanged after no-op.
        CrossPoolHedgeHook.HedgePair memory postHedge = hook.getHedge(bytes32(0));
        CrossPoolHedgeHook.HedgePosition memory postPosition = hook.getPosition(bytes32(0));
        assertEq(postHedge.positionA, preHedge.positionA, "hedge.positionA unchanged");
        assertEq(postHedge.positionB, preHedge.positionB, "hedge.positionB unchanged");
        assertEq(postHedge.executed, preHedge.executed, "hedge.executed unchanged");
        assertEq(postPosition.liquidity, prePosition.liquidity, "position.liquidity unchanged");
        assertEq(postPosition.isActive, prePosition.isActive, "position.isActive unchanged");
    }

    /// @notice T3.1 #3 — `addRebalancer` is `onlyOwner`. Non-owner caller reverts with
    ///         OZ 5.x `OwnableUnauthorizedAccount(address)` selector.
    function test_addRebalancer_onlyOwner() public {
        address nonOwner = address(0xBEEF);
        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", nonOwner));
        hook.addRebalancer(REBALANCER_ADDR);
    }

    /// @notice T3.1 #4 — `removeRebalancer` is `onlyOwner`. Non-owner caller reverts with
    ///         OZ 5.x `OwnableUnauthorizedAccount(address)` selector.
    function test_removeRebalancer_onlyOwner() public {
        address nonOwner = address(0xBEEF);
        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", nonOwner));
        hook.removeRebalancer(REBALANCER_ADDR);
    }

    /// @notice T3.1 #5 — owner calls `removeRebalancer(addr)` for an address that was
    ///         never added → `Unauthorized()` revert (hook-defined error at
    ///         `CrossPoolHedgeHook.sol:38`, distinct from OZ `OwnableUnauthorizedAccount`).
    function test_removeRebalancer_revertsWhenNotInList() public {
        vm.prank(OWNER_ADDR);
        vm.expectRevert(CrossPoolHedgeHook.Unauthorized.selector);
        hook.removeRebalancer(REBALANCER_ADDR);
    }

    /// @notice T3.1 #6 — `addRebalancer` is **not** idempotent in the current source:
    ///         the second call still emits `RebalancerAdded` even when the address is
    ///         already in the mapping (the inner `if (!rebalancers[account])` skips
    ///         the list push but the emit is unconditional). Documents the existing
    ///         quirk — same shape as `LiquidityRebalancer.addHook`. Do not fix here.
    function test_addRebalancer_emitsAndIdempotent() public {
        vm.prank(OWNER_ADDR);
        vm.expectEmit(true, false, false, false, address(hook));
        emit CrossPoolHedgeHook.RebalancerAdded(REBALANCER_ADDR);
        hook.addRebalancer(REBALANCER_ADDR);

        // Second call: quirk — still emits even though `rebalancers[addr]` is already true.
        vm.prank(OWNER_ADDR);
        vm.expectEmit(true, false, false, false, address(hook));
        emit CrossPoolHedgeHook.RebalancerAdded(REBALANCER_ADDR);
        hook.addRebalancer(REBALANCER_ADDR);

        assertTrue(hook.rebalancers(REBALANCER_ADDR), "rebalancers[addr] must be true after both calls");
    }

    /// @notice F-17 — `addRebalancer` must reject `address(0)`. Without this guard the
    ///         zero address could be pushed to `rebalancerList` and used to satisfy
    ///         the allowlist check for any caller using an EOA-initiated zero call.
    function test_addRebalancer_revertsForZeroAddress() public {
        vm.prank(OWNER_ADDR);
        vm.expectRevert(CrossPoolHedgeHook.ZeroAddress.selector);
        hook.addRebalancer(address(0));
    }

    /// @notice F-Ownable2Step — `transferOwnership` is two-step: owner stays put,
    ///         `pendingOwner` is set, `OwnershipTransferStarted` fires. The current
    ///         owner remains `onlyOwner` until the new owner calls `acceptOwnership()`.
    function test_transferOwnership_twoStep() public {
        address newOwner = address(0xA11CE);
        vm.expectEmit(true, true, false, false, address(hook));
        emit Ownable2Step.OwnershipTransferStarted(OWNER_ADDR, newOwner);
        vm.prank(OWNER_ADDR);
        hook.transferOwnership(newOwner);

        assertEq(hook.owner(), OWNER_ADDR, "owner unchanged until acceptOwnership");
        assertEq(hook.pendingOwner(), newOwner, "pendingOwner set to new owner");
    }

    /// @notice F-Ownable2Step — after `transferOwnership`, the new owner calls
    ///         `acceptOwnership()` to complete the handoff. Owner flips, `pendingOwner`
    ///         clears, `OwnershipTransferred` fires.
    function test_acceptOwnership_completesHandoff() public {
        address newOwner = address(0xA11CE);
        vm.prank(OWNER_ADDR);
        hook.transferOwnership(newOwner);

        vm.expectEmit(true, true, false, false, address(hook));
        emit Ownable.OwnershipTransferred(OWNER_ADDR, newOwner);
        vm.prank(newOwner);
        hook.acceptOwnership();

        assertEq(hook.owner(), newOwner, "owner flipped to new owner");
        assertEq(hook.pendingOwner(), address(0), "pendingOwner cleared");
    }

    /// @notice F-Ownable2Step — a non-pending caller cannot complete the handoff.
    ///         Reverts with OZ `OwnableUnauthorizedAccount`.
    function test_acceptOwnership_revertsForNonPending() public {
        address newOwner = address(0xA11CE);
        address imposter = address(0xBAD);
        vm.prank(OWNER_ADDR);
        hook.transferOwnership(newOwner);

        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", imposter));
        vm.prank(imposter);
        hook.acceptOwnership();
    }
}
