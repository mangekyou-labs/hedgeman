// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {CrossPoolHedgeHook} from "../src/CrossPoolHedgeHook.sol";
import {LiquidityRebalancer} from "../src/LiquidityRebalancer.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/test/shared/HookMiner.sol";

/// @notice End-to-end deploy for Unichain (mainnet = 130, default).
///         Sequences in a single broadcast:
///           1. Mine CREATE2 salt + deploy CrossPoolHedgeHook
///           2. Deploy LiquidityRebalancer
///           3. hook.addRebalancer(rebalancer)         (closes F-15 gate, hook side)
///           4. rebalancer.addHook(hook)               (closes F-15 gate, rebalancer side)
///         Owner at deploy = deployer EOA. Transfer to Safe is a separate post-broadcast step
///         (must be done on the hook AND the rebalancer; both are `onlyOwner` for the gate setters
///         but `transferOwnership` is also `onlyOwner`, so doing it before step 3/4 would brick
///         the wiring — keep the deployer EOA owner until both gates are set, then hand off to Safe).
///
/// @dev    Env:
///           UNICHAIN_PM_ADDRESS       — required. v4 PoolManager.
///           UNICHAIN_DEPLOYER_PK      — required. Owner at deploy (also the broadcaster).
///           UNICHAIN_SAFE_ADDRESS     — required. Post-deploy transferOwnership target.
///           UNICHAIN_EXPECTED_CHAIN_ID — optional. Default 130. Set to 1301 for Sepolia dry-runs.
contract DeployAll is Script {
    error WrongChain(uint256 actual, uint256 expected);
    error MissingEnvVar(string name);

    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    uint256 constant DEFAULT_CHAIN_ID = 130;
    uint160 constant HOOK_FLAGS = uint160(Hooks.AFTER_ADD_LIQUIDITY_FLAG | Hooks.AFTER_REMOVE_LIQUIDITY_FLAG);

    function run() external returns (address hookAddr, address rebalancerAddr) {
        address poolManager = _readEnvAddress("UNICHAIN_PM_ADDRESS");
        uint256 deployerKey = _readEnvUint("UNICHAIN_DEPLOYER_PK");
        address safe = _readEnvAddress("UNICHAIN_SAFE_ADDRESS");
        uint256 expectedChainId = vm.envOr("UNICHAIN_EXPECTED_CHAIN_ID", DEFAULT_CHAIN_ID);

        if (block.chainid != expectedChainId) revert WrongChain(block.chainid, expectedChainId);

        address deployer = vm.addr(deployerKey);
        bytes memory ctorArgs = abi.encode(IPoolManager(poolManager), deployer);

        console2.log("=== DeployAll ===");
        console2.log("Chain ID:", block.chainid);
        console2.log("Deployer:", deployer);
        console2.log("Safe (post-deploy owner):", safe);
        console2.log("PoolManager:", poolManager);
        console2.log("Target hook flags:", uint256(HOOK_FLAGS));

        // --- Phase 1: mine salt (off-chain, no broadcast) ---
        (address minedAddress, bytes32 salt) =
            HookMiner.find(CREATE2_DEPLOYER, HOOK_FLAGS, type(CrossPoolHedgeHook).creationCode, ctorArgs);

        console2.log("Mined hook address:", minedAddress);
        console2.log("Salt:", uint256(salt));
        console2.log("Mined bits:", uint256(uint160(minedAddress) & Hooks.ALL_HOOK_MASK));

        // --- Phase 2: single broadcast for deploy + gate wiring ---
        vm.startBroadcast(deployerKey);

        CrossPoolHedgeHook hook = new CrossPoolHedgeHook{salt: salt}(IPoolManager(poolManager), deployer);
        LiquidityRebalancer rebalancer = new LiquidityRebalancer(IPoolManager(poolManager), deployer);

        // F-15 closure: wire both gates in the same transaction. Reverts if hook not at mined address.
        require(address(hook) == minedAddress, "salt mismatch: HookMiner lied");
        require(
            uint160(address(hook)) & Hooks.ALL_HOOK_MASK == (HOOK_FLAGS & Hooks.ALL_HOOK_MASK),
            "permission bits mismatch"
        );

        hook.addRebalancer(address(rebalancer));
        rebalancer.addHook(address(hook));

        vm.stopBroadcast();

        hookAddr = address(hook);
        rebalancerAddr = address(rebalancer);

        console2.log("=== Deployed ===");
        console2.log("HOOK_ADDRESS:", hookAddr);
        console2.log("REBALANCER_ADDRESS:", rebalancerAddr);
        console2.log("Gate wired (hook.rebalancers[rebalancer]=true, rebalancer.allowedHooks[hook]=true):", true);
        console2.log(
            "Next step: Ownable2Step handoff to safe - (1) deployer EOA calls transferOwnership(safe), (2) safe calls acceptOwnership() (two txs)"
        );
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
