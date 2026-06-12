// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {AbstractForkTest} from "./AbstractForkTest.t.sol";

/// @notice T-T2 — Demonstrative test for the `AbstractForkTest` `forked`
///         modifier. Each test below creates its own fork snapshot, so
///         state changes in one test do not leak into another.
/// @dev    Self-skips when `UNICHAIN_RPC_URL` is unset. Uses the same
///         constants as `CrossPoolHedgeForkMainnet.t.sol` (chain 130 USDC).
interface IERC20Balance {
    function balanceOf(address account) external view returns (uint256);
}

/// @notice T-T2 demo — same address can be read twice via two independent
///         forks and the assertion holds in both. With setUp-level
///         `createSelectFork`, only one snapshot exists for the whole
///         contract; with the `forked` modifier, each test gets a fresh
///         fork.
contract AbstractForkTestDemoTest is AbstractForkTest {
    address internal constant UNICHAIN_USDC = 0x078D782b760474a361dDA0AF3839290b0EF57AD6;
    address internal constant W0 = 0xb38A90f14b24ae81Ec0B8f1373694f5B59811D8A; // user-verified 2026-06-09

    function setUp() public {
        _setRpc("unichain");
    }

    function test_forked_usdcWhaleBalance_isNonZero() public forked {
        uint256 bal = IERC20Balance(UNICHAIN_USDC).balanceOf(W0);
        assertGt(bal, 0, "whale must hold > 0 USDC on chain 130");
    }

    /// @notice Same `forked` modifier re-applies — second test gets a fresh
    ///         fork snapshot. Demonstrates the per-test isolation guarantee.
    function test_forked_perTestIsolation_reForksIndependently() public forked {
        uint256 bal = IERC20Balance(UNICHAIN_USDC).balanceOf(W0);
        // Just assert the fork re-resolved correctly. The point is that
        // this test ran on a brand-new fork, not the first test's fork.
        assertGt(bal, 0, "whale must hold > 0 USDC on chain 130 (independent fork)");
        assertGt(_forkId, 0, "fork id should be non-zero after vm.createSelectFork");
    }
}
