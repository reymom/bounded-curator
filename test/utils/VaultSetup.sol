// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {CuratedVaultHook} from "../../src/CuratedVaultHook.sol";
import {RecenteringVaultHook} from "../../src/RecenteringVaultHook.sol";
import {ICuratedVault} from "../../src/interfaces/ICuratedVault.sol";
import {IPriceReference} from "../../src/interfaces/IPriceReference.sol";
import {MockReference} from "../mocks/MockReference.sol";

/// @notice A local PoolManager, two tokens, a mock reference and the vault hook over them, laid out
/// like mainnet WETH/USDC: currency0 plays USDC (6 decimals), currency1 plays WETH (18), and the
/// reference prices currency1 in currency0.
abstract contract VaultSetup is Test, Deployers {
    using StateLibrary for IPoolManager;

    // 1,800 USDC per WETH, in the reference's units.
    uint256 internal constant MID = 1800e6;
    uint24 internal constant FEE = 500;
    int24 internal constant SPACING = 10;
    uint32 internal constant CURATOR_DELAY = 2 days;
    int24 internal constant MIN_RANGE_WIDTH = 100;
    uint32 internal constant MAX_REBALANCES_PER_BLOCK = 1;
    uint16 internal constant DEVIATION_CEILING_BPS = 30;
    // The pool's fee, 5 bps: the most the deployment accepts.
    uint16 internal constant POOL_DEVIATION_CEILING_BPS = 5;
    uint16 internal constant INSIDE_MARGIN_BPS = 20;
    uint16 internal constant SHORTFALL_CEILING_BPS = 10;
    uint16 internal constant SWAP_LOSS_CEILING_BPS = 30;
    uint8 internal constant MIN_SWAP_QUOTES = 2;
    int24 internal constant HALF_WIDTH = 600;

    /// @dev What the next vault is deployed with. `_useWidePoolBound` changes the first three.
    uint24 internal fee = FEE;
    uint16 internal poolDeviationCeilingBps = POOL_DEVIATION_CEILING_BPS;
    uint16 internal insideMarginBps = INSIDE_MARGIN_BPS;
    uint32 internal minRebalanceInterval;
    uint16 internal swapLossCeilingBps = SWAP_LOSS_CEILING_BPS;

    CuratedVaultHook internal hook;
    MockReference internal ref;
    PoolKey internal poolKey;
    uint256 internal curatorKey = 0xC0FFEE;
    address internal curator;
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    function _deployVault(bool baseIsCurrency0) internal {
        deployFreshManagerAndRouters();
        (currency0, currency1) = deployMintAndApprove2Currencies();
        curator = vm.addr(curatorKey);

        (Currency base, Currency quote) = baseIsCurrency0 ? (currency0, currency1) : (currency1, currency0);
        ref = new MockReference(Currency.unwrap(base), Currency.unwrap(quote), MID);

        hook = _deployHook(manager, ref, address(this), curator, currency0, currency1);
        poolKey = hook.poolKey();

        int24 centre = _refTick(MID);
        hook.initializePool(hook.referenceSqrtPriceX96(MID), centre - HALF_WIDTH, centre + HALF_WIDTH);

        _fund(alice);
        _fund(bob);
    }

    function _deployHook(
        IPoolManager manager_,
        IPriceReference reference_,
        address owner_,
        address curator_,
        Currency currency0_,
        Currency currency1_
    ) internal returns (CuratedVaultHook deployed) {
        CuratedVaultHook.Params memory params = CuratedVaultHook.Params({
            poolManager: manager_,
            priceReference: reference_,
            owner: owner_,
            curator: curator_,
            currency0: currency0_,
            currency1: currency1_,
            fee: fee,
            tickSpacing: SPACING,
            curatorDelay: CURATOR_DELAY,
            minRangeWidth: MIN_RANGE_WIDTH,
            maxRebalancesPerBlock: MAX_REBALANCES_PER_BLOCK,
            minRebalanceInterval: minRebalanceInterval,
            deviationCeilingBps: DEVIATION_CEILING_BPS,
            poolDeviationCeilingBps: poolDeviationCeilingBps,
            insideMarginBps: insideMarginBps,
            shortfallCeilingBps: SHORTFALL_CEILING_BPS,
            swapLossCeilingBps: swapLossCeilingBps,
            minSwapQuotes: MIN_SWAP_QUOTES
        });
        deployed = new CuratedVaultHook{salt: _mineSalt(params)}(params);
    }

    /// @dev The address carries the permissions: a CREATE2 salt whose address has exactly the hook's flags.
    function _mineSalt(CuratedVaultHook.Params memory params) internal view returns (bytes32 salt) {
        uint160 flags = uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG);
        (, salt) = HookMiner.find(address(this), flags, type(CuratedVaultHook).creationCode, abi.encode(params));
    }

    /// @dev The parameters the next vault is deployed with, over `reference_`.
    function _params(IPriceReference reference_, Currency currency0_, Currency currency1_)
        internal
        view
        returns (CuratedVaultHook.Params memory)
    {
        return CuratedVaultHook.Params({
            poolManager: manager,
            priceReference: reference_,
            owner: address(this),
            curator: curator,
            currency0: currency0_,
            currency1: currency1_,
            fee: fee,
            tickSpacing: SPACING,
            curatorDelay: CURATOR_DELAY,
            minRangeWidth: MIN_RANGE_WIDTH,
            maxRebalancesPerBlock: MAX_REBALANCES_PER_BLOCK,
            minRebalanceInterval: minRebalanceInterval,
            deviationCeilingBps: DEVIATION_CEILING_BPS,
            poolDeviationCeilingBps: poolDeviationCeilingBps,
            insideMarginBps: insideMarginBps,
            shortfallCeilingBps: SHORTFALL_CEILING_BPS,
            swapLossCeilingBps: swapLossCeilingBps,
            minSwapQuotes: MIN_SWAP_QUOTES
        });
    }

    /// @dev A recentering vault at a mined address, like `_deployHook`'s.
    function _deployRecentering(CuratedVaultHook.Params memory params, int24 halfWidth, int24 minDrift)
        internal
        returns (RecenteringVaultHook)
    {
        uint160 flags = uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG);
        bytes memory args = abi.encode(params, halfWidth, minDrift);
        (, bytes32 salt) = HookMiner.find(address(this), flags, type(RecenteringVaultHook).creationCode, args);
        return new RecenteringVaultHook{salt: salt}(params, halfWidth, minDrift);
    }

    function _fund(address account) internal {
        IERC20 token0 = IERC20(Currency.unwrap(currency0));
        IERC20 token1 = IERC20(Currency.unwrap(currency1));
        token0.transfer(account, 1e30);
        token1.transfer(account, 1e30);
        vm.startPrank(account);
        token0.approve(address(hook), type(uint256).max);
        token1.approve(address(hook), type(uint256).max);
        vm.stopPrank();
    }

    //----------//
    // Helpers  //
    //----------//

    /// @dev The next vault has a 30 bps pool and lets its price be 30 bps from the reference: room
    /// for a pool price at the very edge of a new range, which the 5 bps pool never has.
    function _useWidePoolBound() internal {
        (fee, poolDeviationCeilingBps, insideMarginBps) = (3000, 30, 30);
    }

    /// @dev The owner (this contract) names a curator, the delay passes, the curator takes over.
    function _replaceCurator(CuratedVaultHook vault, address newCurator) internal {
        vault.proposeCurator(newCurator);
        skip(CURATOR_DELAY);
        vault.appointCurator();
    }

    /// @dev The tick of the reference price `mid` in the pool's order, rounded down to the spacing.
    function _refTick(uint256 mid) internal view returns (int24 tick) {
        tick = TickMath.getTickAtSqrtPrice(hook.referenceSqrtPriceX96(mid));
        tick = _floor(tick);
    }

    function _floor(int24 tick) internal pure returns (int24) {
        int24 compressed = tick / SPACING;
        if (tick < 0 && tick % SPACING != 0) --compressed;
        return compressed * SPACING;
    }

    function _intent(int24 centre, int24 halfWidth) internal view returns (ICuratedVault.RebalanceIntent memory) {
        return ICuratedVault.RebalanceIntent({
            tickLower: centre - halfWidth,
            tickUpper: centre + halfWidth,
            boundMode: ICuratedVault.BoundMode.Centre,
            maxDeviationBps: DEVIATION_CEILING_BPS,
            swapZeroForOne: false,
            swapAmountIn: 0,
            maxShortfallBps: 0,
            deadline: uint48(block.timestamp + 60),
            nonce: hook.nonce()
        });
    }

    function _sign(ICuratedVault.RebalanceIntent memory intent) internal view returns (bytes memory) {
        return _sign(intent, curatorKey);
    }

    function _sign(ICuratedVault.RebalanceIntent memory intent, uint256 key) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, hook.hashIntent(intent));
        return abi.encodePacked(r, s, v);
    }

    /// @dev Liquidity that `amount0` and `amount1` buy in the vault's current range at the pool's price.
    function _liquidityFor(uint256 amount0, uint256 amount1) internal view returns (uint128) {
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(poolKey.toId());
        return LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(hook.tickLower()),
            TickMath.getSqrtPriceAtTick(hook.tickUpper()),
            amount0,
            amount1
        );
    }

    /// @dev Trades the pool's price to exactly `tick`, whatever it takes.
    function _movePool(int24 tick) internal {
        _movePoolTo(TickMath.getSqrtPriceAtTick(tick));
    }

    /// @dev Trades the pool's price to the pool price of the reference mid `mid`.
    function _movePoolToMid(uint256 mid) internal {
        _movePoolTo(hook.referenceSqrtPriceX96(mid));
    }

    function _movePoolTo(uint160 target) internal {
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(poolKey.toId());
        if (target == sqrtPriceX96) return;
        SwapParams memory params = SwapParams(target < sqrtPriceX96, -int256(1e30), target);
        swapRouter.swap(poolKey, params, PoolSwapTest.TestSettings(false, false), "");
    }

    /// @dev The reference mid whose pool price is `tick`, when the base is currency1: the pool
    /// price falls as the mid rises, so a binary search on the conversion.
    function _midAtTick(int24 tick) internal view returns (uint256) {
        uint160 target = TickMath.getSqrtPriceAtTick(tick);
        (uint256 lo, uint256 hi) = (1e6, 1e13);
        while (hi - lo > 1) {
            uint256 midpoint = (lo + hi) / 2;
            if (hook.referenceSqrtPriceX96(midpoint) > target) lo = midpoint;
            else hi = midpoint;
        }
        return hi;
    }

    /// @dev On a vault with the wide pool bound. A seeded vault after the market fell through its
    /// whole range and the curator followed:
    /// the pool and the reference are 10% lower, the vault held only currency0 and all of it went
    /// into a range a twelfth as wide, just above the pool's price. More liquidity than shares,
    /// and nothing idle.
    function _seedAndConcentrate() internal {
        _seed(alice);
        int24 lower = _refTick(MID) - 1000;
        _movePool(lower);
        ref.setMid(_midAtTick(lower + 25));
        ICuratedVault.RebalanceIntent memory intent = _intent(lower + 50, 50);
        hook.rebalance(intent, _sign(intent));
        vm.roll(block.number + 1);

        (uint256 idle0, uint256 idle1) = hook.idleBalances();
        assertEq(idle0 + idle1, 0, "idle balances");
        assertGt(hook.positionLiquidity(), hook.totalSupply(), "liquidity per share");
    }

    /// @dev First deposit: about 18,000 "USDC" and 10 "WETH".
    function _seed(address account) internal returns (uint256 shares) {
        shares = _liquidityFor(18_000e6, 10 ether);
        vm.prank(account);
        hook.deposit(shares, type(uint256).max, type(uint256).max, account);
    }
}
