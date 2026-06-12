// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CrossPoolHedgeHook} from "../../src/CrossPoolHedgeHook.sol";
import {IPoolManager, ModifyLiquidityParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";

/// @title ExposedHook — test-only harness that re-exposes the two `exposed_*` mutators
///         removed from `CrossPoolHedgeHook` by audit finding F-16. The pure-read
///         `exposed_positionId` remains on prod (low risk) and is inherited here.
///         Never deployed on-chain; created only by `TestBaseCrossPoolHedge`.
contract ExposedHook is CrossPoolHedgeHook {
    /// @dev Deterministic salt used by `exposed_seedHedge` to derive `hedgeId`.
    ///      Mirrors the literal that previously lived in `src/CrossPoolHedgeHook.sol:425`.
    uint256 private constant SEED_HEDGE_SALT = 0xC0FFEE;

    constructor(IPoolManager _poolManager, address _owner) CrossPoolHedgeHook(_poolManager, _owner) {}

    /// @dev Re-exposes the internal `_executeCrossPoolHedge` for tests.
    function exposed_executeCrossPoolHedge(bytes32 hedgeId) external {
        _executeCrossPoolHedge(hedgeId);
    }

    /// @dev F-14 — re-exposes the internal `_afterAddLiquidity` so tests can call it
    ///      directly with arbitrary `sender` to verify the zero-sender guard.
    function exposed_afterAddLiquidity(
        address sender,
        PoolKey calldata poolKey,
        ModifyLiquidityParams calldata params,
        bytes calldata hookData
    ) external {
        _afterAddLiquidity(sender, poolKey, params, BalanceDelta.wrap(0), BalanceDelta.wrap(0), hookData);
    }

    /// @dev F-14 — re-exposes the internal `_afterRemoveLiquidity` so tests can call it
    ///      directly with arbitrary `sender` to verify the zero-sender guard.
    function exposed_afterRemoveLiquidity(
        address sender,
        PoolKey calldata poolKey,
        ModifyLiquidityParams calldata params,
        bytes calldata hookData
    ) external {
        _afterRemoveLiquidity(sender, poolKey, params, BalanceDelta.wrap(0), BalanceDelta.wrap(0), hookData);
    }

    /// @dev F-09b — exposes the length of the internal `rebalancerList` so tests can
    ///      verify splice behavior of `removeRebalancer`.
    function exposed_rebalancerListLength() external view returns (uint256) {
        return rebalancerList.length;
    }

    /// @dev F-09 — exposes the internal `activeOwners` array so tests can verify the
    ///      cleanup path in `_afterRemoveLiquidity`.
    function exposed_activeOwners() external view returns (address[] memory) {
        return activeOwners;
    }

    /// @dev F-19 Pool spot price — flips path between fallback (sentinel == address(0)) and
    ///      USDC-involved (sentinel set). Writes storage directly; harness is trusted
    ///      and never deployed on-chain. Bypasses the prod `setUsdcSentinel` `onlyOwner`
    ///      gate to avoid `this.` external-call `msg.sender` reset, which breaks prank.
    function exposed_setUsdcSentinel(address sentinel) external {
        usdcSentinel = sentinel;
        emit UsdcSentinelUpdated(sentinel, msg.sender);
    }

    /// @dev F-19 Pool spot price — sanity-bound test seam. Direct write to `maxNotional` storage.
    function exposed_setMaxNotional(uint256 newMax) external {
        maxNotional = newMax;
        emit MaxNotionalUpdated(newMax, msg.sender);
    }

    /// @dev F-19 Pool spot price — direct write to a position's cached sqrtPriceX96. Real-PM path
    ///      writes this in `_afterAddLiquidity` via `StateLibrary.getSlot0`; tests on
    ///      MockPoolManager (which reverts on getSlot0) need this seam to inject prices.
    function exposed_setSqrtPriceX96Cached(bytes32 positionId, uint160 sqrtPriceX96) external {
        positions[positionId].sqrtPriceX96Cached = sqrtPriceX96;
    }

    /// @dev Re-exposes the seed-hedge body verbatim. Body duplicated from prod
    ///      (which never had an internal counterpart) so prod surface stays clean.
    ///      Body byte-identical to former `src/CrossPoolHedgeHook.sol:405-430`.
    function exposed_seedHedge(
        bytes32 positionA,
        bytes32 positionB,
        uint128 liqA,
        uint128 liqB,
        PoolKey calldata keyA,
        PoolKey calldata keyB
    ) external returns (bytes32 hedgeId) {
        positions[positionA] = HedgePosition({
            poolKey: keyA,
            owner: address(0xA11CE),
            tickLower: keyA.tickSpacing,
            tickUpper: keyA.tickSpacing * 2,
            salt: bytes32(0),
            liquidity: liqA,
            hedgeId: bytes32(0),
            isActive: true,
            sqrtPriceX96Cached: uint160(1) << 96
        });
        positions[positionB] = HedgePosition({
            poolKey: keyB,
            owner: address(0xB0B),
            tickLower: keyB.tickSpacing,
            tickUpper: keyB.tickSpacing * 2,
            salt: bytes32(0),
            liquidity: liqB,
            hedgeId: bytes32(0),
            isActive: true,
            sqrtPriceX96Cached: uint160(1) << 96
        });
        hedgeId = keccak256(abi.encodePacked(positionA, positionB, SEED_HEDGE_SALT));
        hedges[hedgeId] = HedgePair({
            positionA: positionA, positionB: positionB, targetNetDelta: 0, correlationScore: 1, executed: false
        });
        positions[positionA].hedgeId = hedgeId;
        positions[positionB].hedgeId = hedgeId;
    }
}
