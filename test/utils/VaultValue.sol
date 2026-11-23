// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

import {CuratedVaultHook} from "../../src/CuratedVaultHook.sol";

/// @notice Everything a vault's depositors own, for tests: the position's principal at the pool's
/// price, the idle balances and the position's fees not yet collected.
library VaultValue {
    using StateLibrary for IPoolManager;

    function assets(IPoolManager manager, CuratedVaultHook vault)
        internal
        view
        returns (uint256 amount0, uint256 amount1)
    {
        (amount0, amount1) = vault.totalAssets();
        (uint256 fees0, uint256 fees1) = uncollectedFees(manager, vault);
        amount0 += fees0;
        amount1 += fees1;
    }

    function uncollectedFees(IPoolManager manager, CuratedVaultHook vault)
        internal
        view
        returns (uint256 fees0, uint256 fees1)
    {
        PoolId id = vault.poolId();
        (int24 lower, int24 upper) = (vault.tickLower(), vault.tickUpper());
        (uint128 liquidity, uint256 last0, uint256 last1) =
            manager.getPositionInfo(id, address(vault), lower, upper, bytes32(0));
        (uint256 inside0, uint256 inside1) = manager.getFeeGrowthInside(id, lower, upper);
        unchecked {
            fees0 = FullMath.mulDiv(inside0 - last0, liquidity, 1 << 128);
            fees1 = FullMath.mulDiv(inside1 - last1, liquidity, 1 << 128);
        }
    }

    /// @notice `amount0` and `amount1` in currency0, at the reference mid `mid`, when the reference
    /// prices currency1 in currency0 (1e18 scale).
    function at(uint256 amount0, uint256 amount1, uint256 mid) internal pure returns (uint256) {
        return amount0 + FullMath.mulDiv(amount1, mid, 1e18);
    }
}
