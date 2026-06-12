// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {LiquidityRebalancer} from "../src/LiquidityRebalancer.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

/// @notice Deploys LiquidityRebalancer to Unichain (mainnet = 130, default).
///         Standalone — does NOT wire the two-way allowlist gate. Use DeployAll.s.sol
///         for same-tx wiring of hook.addRebalancer + rebalancer.addHook.
///
/// @dev    Env:
///           UNICHAIN_PM_ADDRESS       — required. v4 PoolManager.
///           UNICHAIN_DEPLOYER_PK      — required. Owner of the rebalancer at deploy.
///           UNICHAIN_SAFE_ADDRESS     — required. Recorded for the post-deploy transferOwnership runbook step.
///           UNICHAIN_EXPECTED_CHAIN_ID — optional. Default 130. Set to 1301 for Sepolia dry-runs.
contract DeployLiquidityRebalancer is Script {
    error WrongChain(uint256 actual, uint256 expected);
    error MissingEnvVar(string name);

    uint256 constant DEFAULT_CHAIN_ID = 130;

    function run() external {
        address poolManager = _readEnvAddress("UNICHAIN_PM_ADDRESS");
        uint256 deployerKey = _readEnvUint("UNICHAIN_DEPLOYER_PK");
        address safe = _readEnvAddress("UNICHAIN_SAFE_ADDRESS");
        uint256 expectedChainId = vm.envOr("UNICHAIN_EXPECTED_CHAIN_ID", DEFAULT_CHAIN_ID);

        if (block.chainid != expectedChainId) revert WrongChain(block.chainid, expectedChainId);

        address deployer = vm.addr(deployerKey);

        console2.log("Deploying LiquidityRebalancer");
        console2.log("Chain ID:", block.chainid);
        console2.log("Deployer:", deployer);
        console2.log("Safe (post-deploy owner):", safe);
        console2.log("PoolManager:", poolManager);

        vm.startBroadcast(deployerKey);

        LiquidityRebalancer rebalancer = new LiquidityRebalancer(IPoolManager(poolManager), deployer);

        vm.stopBroadcast();

        console2.log("Deployed at:", address(rebalancer));
        console2.log("Next step: run WireAllowlist.s.sol or DeployAll.s.sol to wire the two-way gate");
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
