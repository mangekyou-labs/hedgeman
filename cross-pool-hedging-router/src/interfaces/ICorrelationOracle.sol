// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @title ICorrelationOracle — correlation score oracle for cross-pool hedging
/// @notice v1 stub interface. No concrete adapter ships in v1 — `setCorrelationParams`
///         reverts with `OracleNotImplemented()` if a non-zero oracle is set (F-11).
///         A concrete adapter is a v1.x follow-up (TWAP or Chainlink).
interface ICorrelationOracle {
    /// @notice Return a correlation score for two pools.
    /// @param poolA First pool key
    /// @param poolB Second pool key
    /// @return score Correlation score (higher = more correlated)
    /// @return timestamp When the score was computed
    function getCorrelationScore(PoolKey calldata poolA, PoolKey calldata poolB)
        external
        view
        returns (uint256 score, uint256 timestamp);
}
