// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {CurrencySettler} from "@openzeppelin/uniswap-hooks/src/utils/CurrencySettler.sol";
import {ILiquidityRebalancer} from "./interfaces/ILiquidityRebalancer.sol";

/// @notice Minimal hook view — only the executed flag is needed for anti-stale guard.
interface IHedgeView {
    struct HedgePair {
        bytes32 positionA;
        bytes32 positionB;
        int256 targetNetDelta;
        uint256 correlationScore;
        bool executed;
    }

    function getHedge(bytes32 hedgeId) external view returns (HedgePair memory);
}

/// @dev ABI shape for `swapParams` argument to `rebalance`. Matches the planning doc.
struct RebalanceSwapParams {
    PoolKey poolKey;
    bool zeroForOne;
    uint256 amountIn;
    uint256 minAmountOut;
}

/// @title LiquidityRebalancer — reference impl for off-chain-keeper-driven rebalancing.
/// @notice Allowlist-gated swap executor. The hook's `rebalancers` mapping + this contract's
///         `allowedHooks` mapping form a two-way gate. Keeper pre-funds the input token to this
///         contract (via ERC20 transfer), then calls `rebalance`; this contract settles the
///         negative delta, takes the positive delta, and forwards the output to the keeper.
///
///         v4 architecture note: state-mutating PoolManager calls (`swap`, `modifyLiquidity`,
///         `donate`) must be wrapped in `poolManager.unlock(...)`, which causes the manager to
///         call back into `IUnlockCallback.unlockCallback` on `msg.sender` while holding the
///         global lock. This contract arms a `CallbackState` struct before `unlock` and checks
///         it in the callback so the swap parameters survive the re-entry boundary.
contract LiquidityRebalancer is ILiquidityRebalancer, IUnlockCallback, Ownable2Step, ReentrancyGuard {
    IPoolManager public immutable poolManager;
    mapping(address => bool) public allowedHooks;

    /// @dev Transient state passed from `rebalance` -> `unlockCallback`. The `armed` flag is the
    ///      single source of truth that a callback is expected. The PoolManager only re-enters
    ///      `msg.sender` of `unlock`, so this contract is the only legitimate caller.
    ///      `keeper` captures the original `msg.sender` of `rebalance` so `unlockCallback` can
    ///      take the output to the keeper (the PoolManager is `msg.sender` inside the callback).
    ///      `amountOut` is computed in the callback and read by `rebalance` post-unlock so the
    ///      return value + `RebalanceExecuted` event can fire from the outer call site.
    struct CallbackState {
        PoolKey poolKey;
        bool zeroForOne;
        uint256 amountIn;
        uint256 minAmountOut;
        bytes32 hedgeId;
        address hook;
        address keeper;
        uint256 amountOut;
        bool armed;
    }
    CallbackState private _cb;

    event RebalanceExecuted(bytes32 indexed hedgeId, address indexed hook, uint256 amountIn, uint256 amountOut);
    event HookAdded(address indexed hook);
    event HookRemoved(address indexed hook);

    error NotAllowedHook();
    error StaleHedge();
    error InsufficientOutput(uint256 amountOut, uint256 minAmountOut);
    error Withdrawable();

    modifier onlyAllowedHook(address hook) {
        if (!allowedHooks[hook]) revert NotAllowedHook();
        _;
    }

    constructor(IPoolManager _poolManager, address _owner) Ownable(_owner) {
        poolManager = _poolManager;
    }

    function addHook(address hook) external onlyOwner {
        if (!allowedHooks[hook]) {
            allowedHooks[hook] = true;
            emit HookAdded(hook);
        }
    }

    function removeHook(address hook) external onlyOwner {
        if (!allowedHooks[hook]) revert NotAllowedHook();
        allowedHooks[hook] = false;
        emit HookRemoved(hook);
    }

    /// @inheritdoc ILiquidityRebalancer
    /// @dev F-20 (2026-06-09) — settle/take + slippage check moved into `unlockCallback`.
    ///      The real v4 `PoolManager.unlock` checks `NonzeroDeltaCount != 0` at unlock end
    ///      and reverts with `CurrencyNotSettled` if any delta is still open. `settle`/`take`
    ///      are `onlyWhenUnlocked`, so they cannot be called after `unlock` returns. The
    ///      F-18 closure landed this flow against `MockPoolManager` (which skips the delta
    ///      check); the mainnet fork tests caught the bug on a real PM.
    function rebalance(bytes32 hedgeId, address hook, bytes calldata swapParams)
        external
        onlyAllowedHook(hook)
        returns (uint256 amountOut)
    {
        RebalanceSwapParams memory p = abi.decode(swapParams, (RebalanceSwapParams));
        if (!IHedgeView(hook).getHedge(hedgeId).executed) revert StaleHedge();

        // Arm the callback state so `unlockCallback` (invoked by the PoolManager after `unlock`)
        // knows the swap parameters. The `nonReentrant` on `unlockCallback` blocks a malicious
        // pool hook from re-entering `rebalance` against the still-armed state. `keeper` is
        // captured here because `msg.sender` inside the callback is the PoolManager.
        _cb = CallbackState({
            poolKey: p.poolKey,
            zeroForOne: p.zeroForOne,
            amountIn: p.amountIn,
            minAmountOut: p.minAmountOut,
            hedgeId: hedgeId,
            hook: hook,
            keeper: msg.sender,
            amountOut: 0,
            armed: true
        });

        // v4 requires state-mutating PoolManager calls to be wrapped in `unlock`; the manager
        // re-enters `IUnlockCallback.unlockCallback` on `msg.sender` while holding the global
        // lock. The callback settles + takes the swap delta before returning, so the real PM's
        // delta-count check at unlock end passes. We ignore the return value and read the
        // computed `amountOut` from `_cb` (set inside the callback).
        poolManager.unlock(abi.encode(hedgeId, hook));
        amountOut = _cb.amountOut;

        // Disarm after the unlock returns so a stale or re-entrant `unlockCallback` call (e.g.,
        // a callback lingering from a prior swap, or a malicious pool re-entering this contract)
        // fails the `armed` check rather than executing a second swap against live state.
        _cb.armed = false;

        emit RebalanceExecuted(hedgeId, hook, p.amountIn, amountOut);
    }

    /// @inheritdoc IUnlockCallback
    /// @dev Invoked by the PoolManager while the global lock is held. The `nonReentrant` modifier
    ///      blocks re-entry from a malicious pool hook into `rebalance` (or this function) while
    ///      the swap is mid-flight; the `armed` flag and `hedgeId`/`hook` checks reject any
    ///      callback that is not the one we armed in `rebalance`.
    ///
    ///      F-20 (2026-06-09) — settle/take + slippage check live here, not in `rebalance`.
    ///      The real v4 PM's `unlock` checks `NonzeroDeltaCount != 0` at unlock end; if the
    ///      callback returns without clearing all deltas, the unlock reverts with
    ///      `CurrencyNotSettled`. `settle`/`take` are `onlyWhenUnlocked`, so they must run
    ///      inside the callback (while the global lock is held).
    function unlockCallback(bytes calldata data) external nonReentrant returns (bytes memory) {
        require(msg.sender == address(poolManager), "only poolManager");
        require(_cb.armed, "unlockCallback not armed");
        (bytes32 hedgeId, address hook) = abi.decode(data, (bytes32, address));
        require(hedgeId == _cb.hedgeId && hook == _cb.hook, "callback data mismatch");

        SwapParams memory sp = SwapParams({
            zeroForOne: _cb.zeroForOne,
            amountSpecified: -int256(_cb.amountIn),
            sqrtPriceLimitX96: _cb.zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });
        BalanceDelta delta = poolManager.swap(_cb.poolKey, sp, abi.encode(hedgeId, hook));

        // Exact-input convention: input side is negative in delta, output side is positive.
        (int256 inDelta, int256 outDelta) =
            _cb.zeroForOne ? (delta.amount0(), delta.amount1()) : (delta.amount1(), delta.amount0());
        uint256 amountOut = uint256(outDelta);

        // Slippage check inside the callback, BEFORE settle/take. If we revert here, the
        // keeper's pre-funded input stays in this contract (settle never ran). The disarm
        // before the revert prevents a re-entrant `unlockCallback` from finding armed state.
        if (amountOut < _cb.minAmountOut) {
            _cb.armed = false;
            revert InsufficientOutput(amountOut, _cb.minAmountOut);
        }

        // Settle the input side from this contract's balance (keeper pre-funds). Take the
        // output to the keeper (captured in `_cb.keeper` because `msg.sender` inside the
        // callback is the PoolManager).
        _settleAndTake(inDelta, amountOut);

        _cb.amountOut = amountOut;
        return abi.encode(delta);
    }

    /// @dev Settle the input side from this contract's balance; take the output to the
    ///      keeper. The zeroForOne branch picks which currency is the input vs output.
    ///      Both calls are `onlyWhenUnlocked` (PM state) so they must run inside
    ///      `unlockCallback` — see F-20 audit entry.
    function _settleAndTake(int256 inDelta, uint256 amountOut) private {
        if (_cb.zeroForOne) {
            CurrencySettler.settle(_cb.poolKey.currency0, poolManager, address(this), uint256(-inDelta), false);
            CurrencySettler.take(_cb.poolKey.currency1, poolManager, _cb.keeper, amountOut, false);
        } else {
            CurrencySettler.settle(_cb.poolKey.currency1, poolManager, address(this), uint256(-inDelta), false);
            CurrencySettler.take(_cb.poolKey.currency0, poolManager, _cb.keeper, amountOut, false);
        }
    }

    /// @dev Refuses raw ETH. The rebalancer has no ETH path — keeper pre-funds the
    ///      input token via ERC20, not ETH. Silently accepting ETH would lock it
    ///      forever (no withdraw function). Forward-compat: if a future version
    ///      adds an ETH path, replace this revert with the path.
    receive() external payable {
        revert Withdrawable();
    }
}
