// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";

/// @notice Minimal correlation detection library for cross-pool hedging
library CorrelationLib {
    using PoolIdLibrary for PoolKey;

    /// @notice Check if two pools share the same quote currency
    function sameQuoteAsset(PoolKey calldata poolA, PoolKey calldata poolB) internal pure returns (bool) {
        return poolA.currency1 == poolB.currency1;
    }

    /// @notice Check if two pools share the same base asset
    function sameBaseAsset(PoolKey calldata poolA, PoolKey calldata poolB) internal pure returns (bool) {
        return poolA.currency0 == poolB.currency0;
    }

    /// @notice Generate a canonical key for a pool pair (deterministic regardless of order)
    function poolPairKey(PoolKey calldata poolA, PoolKey calldata poolB) internal pure returns (bytes32) {
        PoolId idA = poolA.toId();
        PoolId idB = poolB.toId();
        if (PoolId.unwrap(idA) < PoolId.unwrap(idB)) {
            return keccak256(abi.encodePacked(idA, idB));
        }
        return keccak256(abi.encodePacked(idB, idA));
    }
}
