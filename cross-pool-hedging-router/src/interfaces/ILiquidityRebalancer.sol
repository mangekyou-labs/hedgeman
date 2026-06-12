// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title ILiquidityRebalancer — interface for off-chain-keeper-driven rebalancer contracts
/// @notice Reference impl lives at `src/LiquidityRebalancer.sol`. The hook calls
///         `rebalance(...)` on an allowlisted rebalancer; the rebalancer performs the swap
///         and emits `RebalanceExecuted`. The rebalancer itself enforces a two-way allowlist
///         with the hook (complement to the hook's `rebalancers` mapping).
interface ILiquidityRebalancer {
    /// @notice Execute a rebalance for a previously-emitted `RebalanceRequiredV2` hedge.
    /// @param hedgeId   The hedge id from the `RebalanceRequiredV2` event.
    /// @param hook      The hook that emitted the event. Must be in `allowedHooks`.
    /// @param swapParams ABI-encoded `(PoolKey key, bool zeroForOne, uint256 amountIn, uint256 minAmountOut)`.
    /// @return amountOut The amount of `swapCurrency` received from the swap.
    function rebalance(bytes32 hedgeId, address hook, bytes calldata swapParams) external returns (uint256 amountOut);
}
