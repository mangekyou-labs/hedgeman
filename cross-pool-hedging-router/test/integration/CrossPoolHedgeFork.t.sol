// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {CrossPoolHedgeHook} from "../../src/CrossPoolHedgeHook.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";

/// @notice Fork test against Unichain Sepolia (chain 1301). Skipped if RPC not configured.
contract CrossPoolHedgeForkTest is Test {
    address constant POOL_MANAGER = 0x00B036B58a818B1BC34d502D3fE730Db729e62AC;
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address constant TEST_OWNER = address(0xBEEF);

    uint160 constant HOOK_FLAGS = uint160(Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG);

    IPoolManager public poolManager;
    CrossPoolHedgeHook public hook;

    function setUp() public {
        try vm.rpcUrl("unichain_sepolia") returns (string memory rpc) {
            if (bytes(rpc).length == 0) {
                vm.skip(true, "no UNICHAIN_SEPOLIA_RPC_URL configured");
            }
        } catch {
            vm.skip(true, "no unichain_sepolia rpc endpoint");
        }

        vm.createSelectFork("unichain_sepolia");
        poolManager = IPoolManager(POOL_MANAGER);

        // Verify the real PoolManager exists at the expected address
        require(address(poolManager).code.length > 0, "PoolManager not at expected address");

        // Deploy hook directly (not via HookMiner) — we just want to test the contract logic
        // against a real PoolManager. Salt mining is exercised in the deploy script test.
        hook = new CrossPoolHedgeHook(poolManager, TEST_OWNER);
    }

    function test_hookPermissions_correctlySet() public view {
        Hooks.Permissions memory perms = hook.getHookPermissions();
        assertTrue(perms.afterAddLiquidity);
        assertTrue(perms.afterRemoveLiquidity);
        assertFalse(perms.beforeAddLiquidity);
    }

    function test_poolManager_codeExists() public view {
        assertTrue(address(poolManager).code.length > 0);
    }

    function test_pause_unpause_ownerGated() public {
        vm.prank(TEST_OWNER);
        hook.pause();
        assertTrue(hook.paused());

        vm.prank(TEST_OWNER);
        hook.unpause();
        assertFalse(hook.paused());
    }
}
