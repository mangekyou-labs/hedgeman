// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {ExposedHook} from "./utils/ExposedHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/test/shared/HookMiner.sol";

/// @notice Shared base for CrossPoolHedgeHook tests. Deploys the harness hook via HookMiner
///         so the deployed address satisfies the permission-bit check in BaseHook's constructor.
///         The harness (`ExposedHook`) subclasses `CrossPoolHedgeHook` and re-exposes the two
///         `exposed_*` mutators that F-16 removed from prod. See `test/utils/ExposedHook.sol`.
abstract contract TestBaseCrossPoolHedge is Test {
    IPoolManager public poolManager;
    ExposedHook public hook;

    uint160 internal constant HOOK_FLAGS = uint160(Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG);

    function _deployHook(IPoolManager pm, address ownerAddr) internal returns (ExposedHook) {
        bytes memory ctorArgs = abi.encode(pm, ownerAddr);
        (address mined, bytes32 salt) =
            HookMiner.find(address(this), HOOK_FLAGS, type(ExposedHook).creationCode, ctorArgs);
        hook = new ExposedHook{salt: salt}(pm, ownerAddr);
        require(address(hook) == mined, "HookMiner mismatch");
        return hook;
    }
}
