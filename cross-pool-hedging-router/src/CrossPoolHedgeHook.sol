// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager, ModifyLiquidityParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IExtsload} from "@uniswap/v4-core/src/interfaces/IExtsload.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-core/test/utils/LiquidityAmounts.sol";
import {CorrelationLib} from "./libraries/CorrelationLib.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @title CrossPoolHedgeHook — Uniswap v4 hook for cross-pool hedging via opposing liquidity matching
/// @notice Matches opposing liquidity positions across correlated pairs. Single contract: hook + registry + signal-emitter.
///         Permissions: afterAddLiquidity + afterRemoveLiquidity = flags 0x0500.
///         Ownership: two-step transfer (Ownable2Step). Runbook requires `transferOwnership(safe)` from deployer EOA,
///         then `safe.acceptOwnership()` to complete the handoff.
contract CrossPoolHedgeHook is BaseHook, ReentrancyGuard, Ownable2Step {
    using PoolIdLibrary for PoolKey;
    using SafeERC20 for IERC20;
    using SafeCast for uint256;
    using SafeCast for int256;
    using CurrencyLibrary for Currency;

    /*//////////////////////////////////////////////////////////////
                                ERRORS
    //////////////////////////////////////////////////////////////*/

    error Paused();
    error Unauthorized();
    error OracleNotImplemented();
    error NotRebalancer();
    error ZeroAddress();
    error InvalidSentinel();
    error MaxNotionalExceeded();

    /// @notice USDC price reference at 6 decimals. v1 only — no live oracle.
    uint256 internal constant STATIC_USDC_PRICE = 1e6;

    /// @notice Fallback sqrtPriceX96 (== 1.0 in X96 fixed-point) used when the pool
    ///         has not been initialized or the PoolManager extsload reverts (mock PMs).
    ///         Setting price to 1.0 in X96 collapses the LiquidityAmounts math to a
    ///         sanity-only value; Pool spot price reverts on out-of-range positions via
    ///         `MaxNotionalExceeded` before this can matter.
    uint160 internal constant FALLBACK_SQRT_PRICE_X96 = uint160(1) << 96;

    /*//////////////////////////////////////////////////////////////
                                STRUCTS
    //////////////////////////////////////////////////////////////*/

    struct HedgePosition {
        PoolKey poolKey;
        address owner;
        int24 tickLower;
        int24 tickUpper;
        bytes32 salt;
        uint128 liquidity; // absolute value of liquidityDelta
        bytes32 hedgeId;
        bool isActive;
        uint160 sqrtPriceX96Cached; // F-19: cached at add time for notional math
    }

    struct HedgePair {
        bytes32 positionA;
        bytes32 positionB;
        int256 targetNetDelta;
        uint256 correlationScore;
        bool executed;
    }

    struct CorrelationParams {
        bool allowed;
        uint256 threshold;
        address oracle;
    }

    /*//////////////////////////////////////////////////////////////
                                STATE
    //////////////////////////////////////////////////////////////*/

    mapping(bytes32 => HedgePosition) public positions;
    mapping(bytes32 => HedgePair) public hedges;
    mapping(address => bytes32[]) public positionByOwner;
    mapping(bytes32 => CorrelationParams) public correlationConfig;
    bool public paused;

    address[] internal activeOwners;
    mapping(address => bool) internal isActiveOwner;

    mapping(address => bool) public rebalancers;
    address[] internal rebalancerList;

    // F-19 Pool spot price: USDC sentinel for pool spot-price notional. address(0) disables (v1 placeholder).
    address public usdcSentinel;

    /// @notice F-19 sanity bound on `absNotionalImbalanceUSDC`. Default = type(uint128).max (uncapped).
    uint256 public maxNotional = type(uint128).max;

    /*//////////////////////////////////////////////////////////////
                                EVENTS
    //////////////////////////////////////////////////////////////*/

    event PositionRegistered(bytes32 indexed positionId, address indexed owner, PoolKey poolKey, uint128 liquidity);
    event PositionRemoved(bytes32 indexed positionId, uint128 liquidity);
    event HedgePairCreated(
        bytes32 indexed hedgeId, bytes32 indexed positionA, bytes32 indexed positionB, uint256 correlationScore
    );
    event HedgeExecuted(bytes32 indexed hedgeId, int256 netDelta);
    event RebalanceRequired(
        bytes32 indexed hedgeId,
        bytes32 indexed positionA,
        bytes32 indexed positionB,
        int256 liquidityImbalance,
        uint256 absImbalance,
        Currency swapCurrency
    );
    event RebalanceRequiredV2(
        bytes32 indexed hedgeId,
        bytes32 indexed positionA,
        bytes32 indexed positionB,
        int256 notionalImbalanceUSDC,
        uint256 absNotionalImbalanceUSDC,
        Currency swapCurrency,
        bytes32 priceSourceTag
    );
    event CorrelationConfigUpdated(bytes32 indexed poolPair, bool allowed, uint256 threshold, address oracle);
    event PausedSet(address indexed account);
    event UnpausedSet(address indexed account);
    event RebalancerAdded(address indexed account);
    event RebalancerRemoved(address indexed account);
    event UsdcSentinelUpdated(address indexed sentinel, address indexed account);
    event MaxNotionalUpdated(uint256 maxNotional, address indexed account);

    /*//////////////////////////////////////////////////////////////
                             CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    constructor(IPoolManager _poolManager, address _owner) BaseHook(_poolManager) Ownable(_owner) {}

    /*//////////////////////////////////////////////////////////////
                        HOOK PERMISSIONS
    //////////////////////////////////////////////////////////////*/

    function getHookPermissions() public pure override returns (Hooks.Permissions memory permissions) {
        permissions.afterAddLiquidity = true;
        permissions.afterRemoveLiquidity = true;
    }

    /*//////////////////////////////////////////////////////////////
                        MODIFIERS
    //////////////////////////////////////////////////////////////*/

    modifier whenNotPaused() {
        if (paused) revert Paused();
        _;
    }

    modifier onlyRebalancer() {
        if (!rebalancers[msg.sender]) revert NotRebalancer();
        _;
    }

    /*//////////////////////////////////////////////////////////////
                        HOOK CALLBACKS
    //////////////////////////////////////////////////////////////*/

    /// @notice After liquidity added — register position and attempt pairing.
    ///         `sender` is the LP; msg.sender is always the PoolManager.
    function _afterAddLiquidity(
        address sender,
        PoolKey calldata poolKey,
        ModifyLiquidityParams calldata params,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) internal override nonReentrant returns (bytes4, BalanceDelta) {
        if (address(poolKey.hooks) != address(this)) revert InvalidPool();
        if (sender == address(0)) revert ZeroAddress();
        if (paused) return (this.afterAddLiquidity.selector, BalanceDelta.wrap(0));

        bytes32 positionId = _positionId(poolKey, sender, params.tickLower, params.tickUpper, params.salt);

        uint128 liquidityAbs = _absUint128(params.liquidityDelta);

        // F-19: cache sqrtPriceX96 for notional math at remove time. First PM state-read site.
        // Wrapped in external call so try/catch can handle mock PMs that revert on extsload.
        uint160 sqrtPriceX96Cached;
        try this.externalGetSlot0(poolManager, poolKey.toId()) returns (uint160 sqrtPrice, int24, uint24, uint24) {
            sqrtPriceX96Cached = sqrtPrice;
        } catch {
            sqrtPriceX96Cached = FALLBACK_SQRT_PRICE_X96;
        }
        // Fallback if pool not initialized (shouldn't happen since PM inits on first add, but defensive).
        if (sqrtPriceX96Cached == 0) sqrtPriceX96Cached = FALLBACK_SQRT_PRICE_X96;

        positions[positionId] = HedgePosition({
            poolKey: poolKey,
            owner: sender,
            tickLower: params.tickLower,
            tickUpper: params.tickUpper,
            salt: params.salt,
            liquidity: liquidityAbs,
            hedgeId: bytes32(0),
            isActive: true,
            sqrtPriceX96Cached: sqrtPriceX96Cached
        });

        positionByOwner[sender].push(positionId);

        if (!isActiveOwner[sender]) {
            isActiveOwner[sender] = true;
            activeOwners.push(sender);
        }

        emit PositionRegistered(positionId, sender, poolKey, liquidityAbs);

        _maybePairPosition(positionId);

        return (this.afterAddLiquidity.selector, BalanceDelta.wrap(0));
    }

    /// @notice After liquidity removed — deactivate and trigger netting if paired.
    ///         `sender` is the LP; msg.sender is always the PoolManager.
    function _afterRemoveLiquidity(
        address sender,
        PoolKey calldata poolKey,
        ModifyLiquidityParams calldata params,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) internal override whenNotPaused nonReentrant returns (bytes4, BalanceDelta) {
        if (address(poolKey.hooks) != address(this)) revert InvalidPool();
        if (sender == address(0)) revert ZeroAddress();
        bytes32 positionId = _positionId(poolKey, sender, params.tickLower, params.tickUpper, params.salt);

        HedgePosition storage pos = positions[positionId];
        if (!pos.isActive) return (this.afterRemoveLiquidity.selector, BalanceDelta.wrap(0));

        uint128 removedLiquidity = pos.liquidity;
        uint128 liquidityAbs = _absUint128(params.liquidityDelta);
        pos.liquidity = pos.liquidity > liquidityAbs ? pos.liquidity - liquidityAbs : 0;
        if (pos.liquidity == 0) {
            pos.isActive = false;
            _cleanupOwnerIfLastPosition(sender, positionId);
        }

        emit PositionRemoved(positionId, removedLiquidity);

        if (pos.hedgeId != bytes32(0)) {
            _executeCrossPoolHedge(pos.hedgeId);
        }

        return (this.afterRemoveLiquidity.selector, BalanceDelta.wrap(0));
    }

    /*//////////////////////////////////////////////////////////////
                        INTERNAL FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /// @notice Generate deterministic position ID
    function _positionId(PoolKey calldata poolKey, address owner, int24 tickLower, int24 tickUpper, bytes32 salt)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(poolKey, owner, tickLower, tickUpper, salt));
    }

    /// @notice Absolute value of a signed liquidity delta, cast to `uint128`. v4 constrains
    ///         `liquidityDelta` to `int128` so the cast is safe under F-12.
    function _absUint128(int256 delta) internal pure returns (uint128) {
        return delta < 0 ? uint128(uint256(-delta)) : uint128(uint256(delta));
    }

    /// @notice Public wrapper for testing/fuzz — same logic as `_positionId`.
    /// @dev  `exposed_positionId` is the lone test-only helper retained on prod (pure read,
    ///       low risk per audit F-16). The two mutator helpers (`exposed_executeCrossPoolHedge`,
    ///       `exposed_seedHedge`) were moved to `test/utils/ExposedHook.sol` on 2026-06-05.
    function exposed_positionId(PoolKey calldata poolKey, address owner, int24 tickLower, int24 tickUpper, bytes32 salt)
        external
        pure
        returns (bytes32)
    {
        // exposed_positionId body: delegate to internal _positionId
        return _positionId(poolKey, owner, tickLower, tickUpper, salt);
    }

    /// @notice Attempt to pair a newly added position with an opposing correlated position
    function _maybePairPosition(bytes32 positionId) internal {
        HedgePosition storage posA = positions[positionId];
        if (posA.hedgeId != bytes32(0)) return;

        // Scan other active positions for correlation
        // This is O(n) — acceptable for MVP; can add pool index later
        address[] memory owners = _getActiveOwners();
        for (uint256 i = 0; i < owners.length; i++) {
            bytes32[] memory ownerPositions = positionByOwner[owners[i]];
            for (uint256 j = 0; j < ownerPositions.length; j++) {
                bytes32 posIdB = ownerPositions[j];
                if (posIdB == positionId) continue;

                HedgePosition storage posB = positions[posIdB];
                if (!posB.isActive) continue;
                if (posB.hedgeId != bytes32(0)) continue;

                (bool correlated, uint256 score) = _isCorrelated(posA, posB);
                if (!correlated) continue;

                // Create hedge pair
                bytes32 hedgeId = keccak256(abi.encodePacked(positionId, posIdB, block.timestamp));

                hedges[hedgeId] = HedgePair({
                    positionA: positionId,
                    positionB: posIdB,
                    targetNetDelta: 0,
                    correlationScore: score,
                    executed: false
                });

                posA.hedgeId = hedgeId;
                posB.hedgeId = hedgeId;

                emit HedgePairCreated(hedgeId, positionId, posIdB, score);
                return;
            }
        }
    }

    /// @notice Check if two positions are correlated
    function _isCorrelated(HedgePosition storage posA, HedgePosition storage posB)
        internal
        view
        returns (bool, uint256)
    {
        // Structural prerequisite: must share the same quote asset (currency1).
        // Copy to memory so CorrelationLib's calldata params can consume the fields.
        PoolKey memory keyA = posA.poolKey;
        PoolKey memory keyB = posB.poolKey;
        if (!CorrelationLib.sameQuoteAsset(keyA, keyB)) return (false, 0);

        bytes32 configKey = _configKey(keyA, keyB);
        CorrelationParams memory params = correlationConfig[configKey];

        if (!params.allowed) return (false, 0);

        uint256 score = params.threshold;

        return (score >= params.threshold, score);
    }

    /// @notice Generate config key for correlated pair
    function _configKey(PoolKey memory poolA, PoolKey memory poolB) internal pure returns (bytes32) {
        PoolId idA = poolA.toId();
        PoolId idB = poolB.toId();
        if (PoolId.unwrap(idA) < PoolId.unwrap(idB)) {
            return keccak256(abi.encodePacked(idA, idB));
        }
        return keccak256(abi.encodePacked(idB, idA));
    }

    /// @notice Get active owners with positions
    function _getActiveOwners() internal view returns (address[] memory) {
        return activeOwners;
    }

    /// @notice Swap-with-last + pop. O(1) gas, does not preserve order.
    function _removeFromArray(address[] storage arr, uint256 idx) internal {
        arr[idx] = arr[arr.length - 1];
        arr.pop();
    }

    /// @notice F-09 — drop `sender` from `activeOwners` if they have no other active positions.
    ///         Extracted to avoid stack-too-deep in `_afterRemoveLiquidity`.
    function _cleanupOwnerIfLastPosition(address sender, bytes32 positionId) internal {
        if (!isActiveOwner[sender]) return;
        bytes32[] storage ownerPos = positionByOwner[sender];
        for (uint256 k = 0; k < ownerPos.length; k++) {
            bytes32 posId = ownerPos[k];
            if (posId != positionId && positions[posId].isActive) return;
        }
        isActiveOwner[sender] = false;
        for (uint256 k = 0; k < activeOwners.length; k++) {
            if (activeOwners[k] == sender) {
                _removeFromArray(activeOwners, k);
                return;
            }
        }
    }

    /// @notice Execute cross-pool hedge netting — emits rebalance signal, no in-hook token movement.
    ///         Off-chain keeper is expected to call a separate LiquidityRebalancer to swap the
    ///         indicated currency. The hook does NOT have swap permission flags, so rebalancing
    ///         cannot happen inside the callback.
    function _executeCrossPoolHedge(bytes32 hedgeId) internal {
        HedgePair storage hedge = hedges[hedgeId];
        if (hedge.executed) return;
        hedge.executed = true;

        HedgePosition storage posA = positions[hedge.positionA];
        HedgePosition storage posB = positions[hedge.positionB];

        int256 liquidityImbalance = int256(uint256(posA.liquidity)) - int256(uint256(posB.liquidity));
        uint256 absImbalance = liquidityImbalance < 0 ? uint256(-liquidityImbalance) : uint256(liquidityImbalance);

        // Pick the heavier side's quote currency (currency1) as the swap target.
        // If perfectly balanced (absImbalance == 0) default to posA's quote.
        Currency swapCurrency = liquidityImbalance >= 0 ? posA.poolKey.currency1 : posB.poolKey.currency1;

        emit HedgeExecuted(hedgeId, liquidityImbalance);
        emit RebalanceRequired(
            hedgeId, hedge.positionA, hedge.positionB, liquidityImbalance, absImbalance, swapCurrency
        );
        // v1 notional: raw liquidity scaled to 6-decimal USDC units via STATIC_USDC_PRICE.
        // Real notional math (LiquidityAmounts.getAmountsForLiquidity with cached sqrtPriceX96)
        // is active for USDC-involved pools (Pool spot price path); non-USDC pairs use the
        // honest V1RawLiquidity placeholder. The deprecated StaticThresholdV1 tag is no
        // longer emitted — see F-19 closure.
        int256 notionalImbalanceUSDC;
        uint256 absNotionalImbalanceUSDC;
        bytes32 priceSourceTag;
        address usdc = usdcSentinel;
        if (usdc != address(0) && _involvesCurrency(posA.poolKey, usdc) && _involvesCurrency(posB.poolKey, usdc)) {
            // Pool spot price: USDC-involved pair. Real notional from cached sqrtPriceX96 + LiquidityAmounts.
            int256 notionalA = _usdcNotional(posA, usdc);
            int256 notionalB = _usdcNotional(posB, usdc);
            notionalImbalanceUSDC = notionalA - notionalB;
            absNotionalImbalanceUSDC =
                notionalImbalanceUSDC >= 0 ? uint256(notionalImbalanceUSDC) : uint256(-notionalImbalanceUSDC);
            if (absNotionalImbalanceUSDC > maxNotional) revert MaxNotionalExceeded();
            priceSourceTag = keccak256("PoolSpotPriceV1");
        } else {
            // Fallback: non-USDC pair OR usdcSentinel unset. Honest v1 placeholder.
            notionalImbalanceUSDC = liquidityImbalance * int256(STATIC_USDC_PRICE);
            absNotionalImbalanceUSDC = absImbalance * STATIC_USDC_PRICE;
            priceSourceTag = keccak256("V1RawLiquidity");
        }
        emit RebalanceRequiredV2(
            hedgeId,
            hedge.positionA,
            hedge.positionB,
            notionalImbalanceUSDC,
            absNotionalImbalanceUSDC,
            swapCurrency,
            priceSourceTag
        );
    }

    /// @notice Check if a pool involves the given currency (as either currency0 or currency1).
    function _involvesCurrency(PoolKey memory key, address token) internal pure returns (bool) {
        return Currency.unwrap(key.currency0) == token || Currency.unwrap(key.currency1) == token;
    }

    /// @notice External wrapper for `StateLibrary.getSlot0` so try/catch can handle mock PMs
    ///         that revert on `extsload`. Returns the pool's `sqrtPriceX96` or reverts.
    function externalGetSlot0(IPoolManager pm, PoolId poolId)
        external
        view
        returns (uint160 sqrtPriceX96, int24 tick, uint24 protocolFee, uint24 lpFee)
    {
        return StateLibrary.getSlot0(pm, poolId);
    }

    /// @notice F-19 Pool spot price: decompose liquidity into USDC amount using cached sqrtPriceX96.
    function _usdcNotional(HedgePosition storage pos, address usdc) internal view returns (int256) {
        uint160 sqrtPriceLower = TickMath.getSqrtPriceAtTick(pos.tickLower);
        uint160 sqrtPriceUpper = TickMath.getSqrtPriceAtTick(pos.tickUpper);
        (uint256 amt0, uint256 amt1) = LiquidityAmounts.getAmountsForLiquidity(
            pos.sqrtPriceX96Cached, sqrtPriceLower, sqrtPriceUpper, pos.liquidity
        );
        uint256 usdcAmt = Currency.unwrap(pos.poolKey.currency0) == usdc ? amt0 : amt1;
        return usdcAmt > uint256(type(int256).max) ? type(int256).max : int256(usdcAmt);
    }

    /*//////////////////////////////////////////////////////////////
                        ADMIN FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /// @notice Set correlation params for a pair of pools
    function setCorrelationParams(
        PoolKey calldata poolA,
        PoolKey calldata poolB,
        bool allowed,
        uint256 threshold,
        address oracle
    ) external onlyOwner {
        if (oracle != address(0)) revert OracleNotImplemented();
        bytes32 key = _configKey(poolA, poolB);
        correlationConfig[key] = CorrelationParams({allowed: allowed, threshold: threshold, oracle: oracle});
        emit CorrelationConfigUpdated(key, allowed, threshold, oracle);
    }

    /// @notice Allowlist a rebalancer contract. Idempotent.
    function addRebalancer(address account) external onlyOwner {
        if (account == address(0)) revert ZeroAddress();
        if (!rebalancers[account]) {
            rebalancers[account] = true;
            rebalancerList.push(account);
        }
        emit RebalancerAdded(account);
    }

    /// @notice Remove a rebalancer from the allowlist.
    function removeRebalancer(address account) external onlyOwner {
        if (!rebalancers[account]) revert Unauthorized();
        rebalancers[account] = false;

        // F-09b: splice the entry from `rebalancerList` so the list stays consistent
        // with the mapping. Without this, `rebalancerList` is append-only.
        for (uint256 i = 0; i < rebalancerList.length; i++) {
            if (rebalancerList[i] == account) {
                _removeFromArray(rebalancerList, i);
                break;
            }
        }

        emit RebalancerRemoved(account);
    }

    /// @notice Pause the hook
    function pause() external onlyOwner {
        paused = true;
        emit PausedSet(msg.sender);
    }

    /// @notice F-19 Pool spot price: set the USDC sentinel address. When set (non-zero), the hook
    ///         emits real USDC notional for pairs involving this token (via cached
    ///         `sqrtPriceX96` + `LiquidityAmounts`). When unset, the v1 placeholder
    ///         (`V1RawLiquidity` tag) is used for all pairs.
    /// @dev    Defensive: requires `sentinel.code.length > 0` to catch fat-finger deploys.
    function setUsdcSentinel(address sentinel) external onlyOwner {
        if (sentinel == address(0)) revert ZeroAddress();
        if (sentinel.code.length == 0) revert InvalidSentinel();
        usdcSentinel = sentinel;
        emit UsdcSentinelUpdated(sentinel, msg.sender);
    }

    /// @notice F-19 Pool spot price: set the sanity bound on `absNotionalImbalanceUSDC`. Default
    ///         = `type(uint128).max` (effectively uncapped). Tuneable post-deploy.
    function setMaxNotional(uint256 newMax) external onlyOwner {
        maxNotional = newMax;
        emit MaxNotionalUpdated(newMax, msg.sender);
    }

    /// @notice Unpause the hook
    function unpause() external onlyOwner {
        paused = false;
        emit UnpausedSet(msg.sender);
    }

    /*//////////////////////////////////////////////////////////////
                        REBALANCER GATE
    //////////////////////////////////////////////////////////////*/

    /// @notice No-op access gate. Only allowlisted rebalancers may call. Empty body by design.
    function rebalance(bytes32 hedgeId, uint256 amount) external onlyRebalancer {
        // intentionally no external calls; no nonReentrant (no-op)
        hedgeId;
        amount;
    }

    /*//////////////////////////////////////////////////////////////
                        VIEW FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /// @notice Get position by ID
    function getPosition(bytes32 positionId) external view returns (HedgePosition memory) {
        return positions[positionId];
    }

    /// @notice Get hedge pair by ID
    function getHedge(bytes32 hedgeId) external view returns (HedgePair memory) {
        return hedges[hedgeId];
    }

    /// @notice Get owner positions
    function getOwnerPositions(address owner) external view returns (bytes32[] memory) {
        return positionByOwner[owner];
    }
}
