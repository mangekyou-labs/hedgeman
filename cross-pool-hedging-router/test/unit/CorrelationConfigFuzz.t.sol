// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {CrossPoolHedgeHook} from "../../src/CrossPoolHedgeHook.sol";
import {TestBaseCrossPoolHedge} from "../BaseTest.t.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

/// @notice T-T1 — Fuzz the `setCorrelationParams` setter with the two
///         `forge-std` fuzz-constraining patterns from the uniswap-ai
///         "Testing and Deploying a Hook" article:
///           - `bound()` clamps a fuzzed `uint256` into a practical range so
///             the fuzzer explores the meaningful domain (here: thresholds
///             in `[0, type(uint128).max]`) instead of all-2^256.
///           - `vm.assume()` filters out inputs that violate a pre-condition
///             so the fuzzer only exercises the target path (here: the
///             `OracleNotImplemented` revert when `oracle != address(0)`).
/// @dev    Reads back stored values via the `CorrelationConfigUpdated` event
///         rather than adding a new `exposed_*` helper, per the F-16
///         prod-surface-minimization rule.
contract CorrelationConfigFuzzTest is TestBaseCrossPoolHedge {
    address constant OWNER_ADDR = address(0x1);
    address constant MOCK_POOL_MANAGER_ADDR = address(0xdead);

    bytes32 constant CONFIG_UPDATED_SELECTOR = keccak256("CorrelationConfigUpdated(bytes32,bool,uint256,address)");

    function setUp() public {
        poolManager = IPoolManager(MOCK_POOL_MANAGER_ADDR);
        _deployHook(poolManager, OWNER_ADDR);
    }

    function _dummyPoolKey(Currency c0, Currency c1) internal pure returns (PoolKey memory) {
        if (Currency.unwrap(c0) > Currency.unwrap(c1)) (c0, c1) = (c1, c0);
        return PoolKey({currency0: c0, currency1: c1, fee: 500, tickSpacing: 10, hooks: IHooks(address(0))});
    }

    /// @notice T-T1 #1 — `bound()` demo. Clamp a fuzzed `uint256` threshold
    ///         into `[0, type(uint128).max]` and assert the setter stores it
    ///         verbatim (no silent clamping in prod). Boundary cases `0` and
    ///         `type(uint128).max` are reachable on the first and last fuzz
    ///         iterations respectively.
    function testFuzz_setCorrelationParams_thresholdStoredVerbatim(uint256 threshold) public {
        threshold = bound(threshold, 0, type(uint128).max);

        PoolKey memory poolA = _dummyPoolKey(Currency.wrap(address(0x100)), Currency.wrap(address(0x200)));
        PoolKey memory poolB = _dummyPoolKey(Currency.wrap(address(0x300)), Currency.wrap(address(0x400)));

        vm.recordLogs();
        vm.prank(OWNER_ADDR);
        hook.setCorrelationParams(poolA, poolB, true, threshold, address(0));

        Vm.Log[] memory entries = vm.getRecordedLogs();
        (bool actualAllowed, uint256 actualThreshold, address actualOracle) = _decodeConfigEvent(entries);
        assertTrue(actualAllowed, "allowed should be true");
        assertEq(actualThreshold, threshold, "threshold should be stored verbatim");
        assertEq(actualOracle, address(0), "oracle should be address(0)");
    }

    /// @notice T-T1 #2 — `vm.assume()` demo. The setter reverts with
    ///         `OracleNotImplemented` when `oracle != address(0)`. Filter out
    ///         the rare zero-oracle input so the fuzzer only exercises the
    ///         revert path; assert the exact custom-error selector.
    function testFuzz_setCorrelationParams_revertsOnNonZeroOracle(bool allowed, uint256 threshold, address oracle)
        public
    {
        vm.assume(oracle != address(0));

        PoolKey memory poolA = _dummyPoolKey(Currency.wrap(address(0x500)), Currency.wrap(address(0x600)));
        PoolKey memory poolB = _dummyPoolKey(Currency.wrap(address(0x700)), Currency.wrap(address(0x800)));

        vm.prank(OWNER_ADDR);
        vm.expectRevert(CrossPoolHedgeHook.OracleNotImplemented.selector);
        hook.setCorrelationParams(poolA, poolB, allowed, threshold, oracle);
    }

    function _decodeConfigEvent(Vm.Log[] memory entries)
        internal
        pure
        returns (bool allowed, uint256 threshold, address oracle)
    {
        for (uint256 i; i < entries.length; i++) {
            if (entries[i].topics[0] == CONFIG_UPDATED_SELECTOR) {
                (allowed, threshold, oracle) = abi.decode(entries[i].data, (bool, uint256, address));
                return (allowed, threshold, oracle);
            }
        }
        revert("CorrelationConfigUpdated event not emitted");
    }
}
