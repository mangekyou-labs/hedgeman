// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";

/// @title AbstractForkTest — per-test fork isolation helper.
/// @notice Adopts the `forked` modifier pattern from the uniswap-ai
///         "Testing and Deploying a Hook" article. The modifier creates a
///         fresh fork per test, so tests that mutate mainnet state (e.g.
///         impersonate a whale and drain USDC) get clean isolation without
///         each test hand-rolling `vm.createSelectFork` + bookkeeping.
/// @dev    Hedgeman's existing fork tests (`CrossPoolHedgeFork.t.sol`,
///         `CrossPoolHedgeForkMainnet.t.sol`) share a single setUp-level
///         fork because they are read-mostly. They are intentionally NOT
///         migrated to this base — the article's pattern is for tests that
///         need per-test state isolation.
/// @dev    Subclasses must call `_setRpc(alias)` in `setUp()` BEFORE applying
///         the modifier. The modifier uses `vm.createSelectFork` which reads
///         the RPC URL from `foundry.toml` `[rpc_endpoints]`.
abstract contract AbstractForkTest is Test {
    uint256 internal _forkId;
    string internal _rpcAlias;

    /// @notice Set the `[rpc_endpoints]` alias used by the `forked` modifier.
    ///         Call from `setUp()` before any test that uses the modifier.
    function _setRpc(string memory rpcAlias_) internal {
        _rpcAlias = rpcAlias_;
    }

    /// @notice Per-test fork isolation. Re-applies for every test in the
    ///         inheriting contract (each test gets a fresh fork snapshot).
    ///         The fork id is stashed on `_forkId` for callers that need to
    ///         reference it (e.g. `vm.selectFork(_forkId)` after a separate
    ///         `vm.createFork`).
    /// @dev    Self-skips when the RPC alias is unset OR the fork creation
    ///         fails (which is what `vm.createSelectFork` does when the
    ///         resolved RPC URL is empty — returns fork id 0 and silently
    ///         continues on the in-memory EVM, producing false-positive
    ///         test passes against phantom state).
    modifier forked() {
        if (bytes(_rpcAlias).length == 0) {
            vm.skip(true, "AbstractForkTest: call _setRpc(alias) in setUp");
        }
        _forkId = vm.createSelectFork(_rpcAlias);
        if (_forkId == 0) {
            vm.skip(true, "AbstractForkTest: fork creation failed, set the RPC env var");
        }
        _;
    }
}
