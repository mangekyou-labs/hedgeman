// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {CurrencySettler} from "@openzeppelin/uniswap-hooks/src/utils/CurrencySettler.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Minimal mock ERC20 used as the pool currency in fork tests. Mints are permissionless
///         so the test can pre-fund helpers + the rebalancer without a minter role.
contract ForkMockERC20 is ERC20 {
    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice Helper that adds liquidity to a real v4 PM via the unlock + modifyLiquidity flow.
///         Test pre-funds this contract with both pool currencies, then calls `addLiquidity`.
///         In `unlockCallback`, the helper:
///           1. Calls `pm.modifyLiquidity` to mint an LP position.
///           2. Settles the resulting negative delta (transfers the input tokens to the PM).
///           3. Takes any positive delta (returns it to itself; excess is irrelevant).
///         The contract MUST be deployed on the same fork as the PM so `pm.unlock` re-enters it.
contract ForkLiquidityAdder is IUnlockCallback {
    IPoolManager public immutable pm;

    struct AddParams {
        PoolKey key;
        ModifyLiquidityParams params;
    }

    constructor(IPoolManager _pm) {
        pm = _pm;
    }

    function addLiquidity(AddParams memory p) external returns (BalanceDelta delta) {
        delta = abi.decode(pm.unlock(abi.encode(p)), (BalanceDelta));
    }

    function unlockCallback(bytes calldata data) external override returns (bytes memory) {
        require(msg.sender == address(pm), "only pm");
        AddParams memory p = abi.decode(data, (AddParams));

        (BalanceDelta delta,) = pm.modifyLiquidity(p.key, p.params, "");

        int256 a0 = delta.amount0();
        int256 a1 = delta.amount1();
        if (a0 < 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            CurrencySettler.settle(p.key.currency0, pm, address(this), uint256(-a0), false);
        } else if (a0 > 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            CurrencySettler.take(p.key.currency0, pm, address(this), uint256(a0), false);
        }
        if (a1 < 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            CurrencySettler.settle(p.key.currency1, pm, address(this), uint256(-a1), false);
        } else if (a1 > 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            CurrencySettler.take(p.key.currency1, pm, address(this), uint256(a1), false);
        }

        return abi.encode(delta);
    }
}

/// @notice Unified add+remove liquidity helper for a real v4 PM. The `unlockCallback`
///         handles both settle (for add) and take (for remove) delta directions via
///         symmetric settle/take branches. A single instance can add positions then
///         later remove them from the same address so the PM identifies the position
///         by (owner, tickLower, tickUpper, salt).
contract ForkLiquidityOperator is IUnlockCallback {
    IPoolManager public immutable pm;

    constructor(IPoolManager _pm) {
        pm = _pm;
    }

    function add(PoolKey memory key, ModifyLiquidityParams memory params) external returns (BalanceDelta delta) {
        delta = abi.decode(pm.unlock(abi.encode(true, key, params)), (BalanceDelta));
    }

    function remove(PoolKey memory key, ModifyLiquidityParams memory params) external returns (BalanceDelta delta) {
        delta = abi.decode(pm.unlock(abi.encode(false, key, params)), (BalanceDelta));
    }

    function unlockCallback(bytes calldata data) external override returns (bytes memory) {
        require(msg.sender == address(pm), "only pm");
        (, PoolKey memory key, ModifyLiquidityParams memory p) =
            abi.decode(data, (bool, PoolKey, ModifyLiquidityParams));

        (BalanceDelta delta,) = pm.modifyLiquidity(key, p, "");

        int256 a0 = delta.amount0();
        int256 a1 = delta.amount1();
        if (a0 < 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            CurrencySettler.settle(key.currency0, pm, address(this), uint256(-a0), false);
        } else if (a0 > 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            CurrencySettler.take(key.currency0, pm, address(this), uint256(a0), false);
        }
        if (a1 < 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            CurrencySettler.settle(key.currency1, pm, address(this), uint256(-a1), false);
        } else if (a1 > 0) {
            // forge-lint: disable-next-line(unsafe-typecast)
            CurrencySettler.take(key.currency1, pm, address(this), uint256(a1), false);
        }

        return abi.encode(delta);
    }
}
