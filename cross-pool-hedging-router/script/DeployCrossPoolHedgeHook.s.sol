// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {CrossPoolHedgeHook} from "../src/CrossPoolHedgeHook.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/test/shared/HookMiner.sol";

/// @notice Mines CREATE2 salt for CrossPoolHedgeHook with correct permission bits via
///         canonical HookMiner, then deploys to Unichain (mainnet = 130, default).
///
///         Permissions: afterAddLiquidity + afterRemoveLiquidity
///         = AFTER_ADD_LIQUIDITY_FLAG (1 << 10) | AFTER_REMOVE_LIQUIDITY_FLAG (1 << 8) = 0x0500.
///         The address's lower 14 bits must equal this mask (Hooks.ALL_HOOK_MASK = 0x3FFF).
///
/// @dev    Env:
///           UNICHAIN_PM_ADDRESS       — required. v4 PoolManager (same addr on Sepolia + mainnet).
///           UNICHAIN_DEPLOYER_PK      — required. Owner of the hook at deploy (transfer to Safe post-broadcast).
///           UNICHAIN_SAFE_ADDRESS     — required. Recorded in logs for the post-deploy transferOwnership runbook step.
///           UNICHAIN_EXPECTED_CHAIN_ID — optional. Default 130 (mainnet). Set to 1301 for Sepolia dry-runs.
contract DeployCrossPoolHedgeHook is Script {
    error WrongChain(uint256 actual, uint256 expected);
    error MissingEnvVar(string name);

    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    uint256 constant DEFAULT_CHAIN_ID = 130;

    uint160 constant HOOK_FLAGS = uint160(Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG);

    function run() external {
        address poolManager = _readEnvAddress("UNICHAIN_PM_ADDRESS");
        uint256 deployerKey = _readEnvUint("UNICHAIN_DEPLOYER_PK");
        address safe = _readEnvAddress("UNICHAIN_SAFE_ADDRESS");
        uint256 expectedChainId = vm.envOr("UNICHAIN_EXPECTED_CHAIN_ID", DEFAULT_CHAIN_ID);

        if (block.chainid != expectedChainId) revert WrongChain(block.chainid, expectedChainId);

        address deployer = vm.addr(deployerKey);
        bytes memory ctorArgs = abi.encode(IPoolManager(poolManager), deployer);

        console2.log("Phase 1: Mining CREATE2 salt via HookMiner");
        console2.log("Chain ID:", block.chainid);
        console2.log("Deployer:", deployer);
        console2.log("Safe (post-deploy owner):", safe);
        console2.log("PoolManager:", poolManager);
        console2.log("Target flags:", uint256(HOOK_FLAGS));

        (address minedAddress, bytes32 salt) =
            HookMiner.find(CREATE2_DEPLOYER, HOOK_FLAGS, type(CrossPoolHedgeHook).creationCode, ctorArgs);

        console2.log("Mined address:", minedAddress);
        console2.log("Salt:", uint256(salt));
        console2.log("Mined bits:", uint256(uint160(minedAddress) & Hooks.ALL_HOOK_MASK));

        console2.log("Phase 2: Deploying...");
        vm.startBroadcast(deployerKey);

        CrossPoolHedgeHook hook = new CrossPoolHedgeHook{salt: salt}(IPoolManager(poolManager), deployer);

        vm.stopBroadcast();

        require(address(hook) == minedAddress, "salt mismatch: HookMiner lied");
        require(
            uint160(address(hook)) & Hooks.ALL_HOOK_MASK == (HOOK_FLAGS & Hooks.ALL_HOOK_MASK),
            "permission bits mismatch"
        );

        console2.log("Deployed at:", address(hook));
        console2.log("Match:", address(hook) == minedAddress);
        console2.log("Next step: transferOwnership(safe) + run DeployAll.s.sol or WireAllowlist.s.sol");
    }

    function _readEnvAddress(string memory name) internal view returns (address) {
        if (vm.envExists(name)) return vm.envAddress(name);
        revert MissingEnvVar(name);
    }

    function _readEnvUint(string memory name) internal view returns (uint256) {
        if (vm.envExists(name)) return vm.envUint(name);
        revert MissingEnvVar(name);
    }
}
