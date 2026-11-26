// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {RecenteringVaultHook} from "./RecenteringVaultHook.sol";
import {AggregatorLib} from "./libraries/AggregatorLib.sol";
import {RecenterLib} from "./libraries/RecenterLib.sol";

/// @title AggregatorVaultHook
/// @notice The recentering vault with a swap path: a swap of the vault's pool trades with the
/// makers behind the vault's price reference, from inside `beforeSwap`.
///
/// One price path. The vault's `BlockReference` gives the swap path the same reading of the block
/// that `recenter` and the curator's intents use, and whichever of them comes first in a block
/// takes it. A swap sells a dust amount of its input to every maker before the reference is read
/// whenever the block's reading was not taken after such a wake: a reading stored by a plain read,
/// or by a recentre, is replaced by the swap's. The wake runs inside the block reference's lock.
/// The pool's liquidity is never a fallback for a missing price.
///
/// Vault 2.1 (this contract) prices every exact-input swap against the better of two Uniswap pools
/// of the vault's pair, chosen at deployment: one Uniswap v3 pool and, optionally, one hookless
/// Uniswap v4 pool of the same two currencies (a v4 pool of native ETH is out of scope). Each is
/// quoted first, for the whole input; the larger output is the baseline, and the venue that gave it
/// is where a swap that is not filled by the fresh path goes. It works for any pair the makers
/// quote, in either token order and at any fee tier of the pools. It then tries the fresh path, the
/// one above, in a call it makes to itself, and keeps it only when the swapper ends with more than
/// the better of the two pays; when the fresh path cannot form a reading, no maker fills what it must,
/// or the total is not better, the call is undone, dust sales included, and the whole input is swapped
/// on the venue that paid more (Uniswap v3 on a tie), with the pool's own position left alone. A
/// venue that cannot take the whole input within the swapper's price limit, or whose quote needs more
/// than `AggregatorLib.V4_QUOTE_GAS` (the v4 pool), is no venue; with a v4 venue the swap reverts
/// `NoBaselineVenue` when neither can. Nothing reverts for a missing reading, so a simulation (an
/// `eth_call`, an `eth_estimateGas`, the V4 Quoter) quotes what the better Uniswap pool pays unless the
/// makers' quotes are fresh in the simulated block. The fresh path is tried only when the swap is large
/// enough to pay for its gas at the transaction's gas price, and only with `swapGasReserve` gas
/// left, so a gas limit estimated on stale makers also suffices when they are fresh. Vault 2,
/// deployed on mainnet, reverted `NoFreshPrice` instead of falling back.
///
/// The pool's liquidity, which is the vault's position, trades only on a reading taken after a
/// wake of every maker, and only when the pool's price is already on the side of that reading's
/// mid the swap moves it towards, so it never trades through the mid. Everything else goes to the
/// makers. See `AggregatorLib`.
///
/// `recenter` differs from the recentering vault's in one rule. Swaps of this pool leave its
/// price on the far side of the mid and nothing trades it back, so a recentre does not ask the
/// pool's price to be near the reference. It removes the position, moves the empty pool's price to
/// the block's reading, and places the new range around it. No liquidity is ever placed between a
/// pushed price and the reference, which is what that rule guards against. The other checks stand:
/// a reading of this block, the rate limit, the drift.
///
/// Depositors are paid a fixed share of what the makers pay, at most 2 basis points, donated to the position in the swap.
///
/// Only swaps of an exact input are filled. A swap that names its output reverts, and
/// `getIndicativeQuote` returns zero for it.
///
/// For routers it has the four views of Uniswap's URC-4 (`IALFHook`): `isLive`,
/// `getIndicativeQuote`, `maxGas` and `swapToPrice`, which is not supported and returns zeros.
///
/// `getProtocolFee` opts the pool into Uniswap's protocol fee at the rate of the pool with the
/// same currencies, fee and tick spacing and no hook. The PoolManager charges the protocol fee it
/// holds for this pool on the part of a swap the position fills; the makers' part does not pass
/// through the PoolManager's swap and pays none.
///
/// @dev Hook permissions: those of the vault, plus `beforeSwap` and `beforeSwapReturnDelta`.
///
/// The swap path is `AggregatorLib`, linked at deployment and run by delegatecall. The vault's lock
/// is held for the whole of `beforeSwap`: a maker called during a swap cannot deposit, withdraw,
/// rebalance, recentre or swap this pool.
/// @dev The two token getters of a Uniswap v3 pool, which the constructor checks.
interface IUniswapV3PoolTokens {
    function token0() external view returns (address);
    function token1() external view returns (address);
}

contract AggregatorVaultHook is RecenteringVaultHook {
    using SafeERC20 for IERC20;
    using PoolIdLibrary for PoolKey;

    /// @notice What the swap path is deployed with. Nobody can change it.
    /// @param lpShareBps The depositors' share of what the makers pay in a swap, in basis points:
    /// 2 at most. It is taken from the swapper's output and donated to the vault's position.
    /// @param legGas Gas given to each maker leg, so a maker that burns gas cannot take the swap's.
    /// @param dust0 What the first swap of a block sells to each maker before the reference is
    /// read, when the swap sells currency0. Same for `dust1` and currency1.
    /// @param recenterPoolBound Ticks between the pool's price and the reading beyond which
    /// `recenter` is due on that alone, whether or not the range would change. At least one.
    /// @param maxRecenterMoveBps The most one `recenter` may move the range's centre, in basis points
    /// of price: a recentre that would move it further reverts. The curator's rebalances are not
    /// bound by it. At least one.
    /// @param v3Pool The Uniswap v3 pool every swap is priced against and falls back to: the pair's
    /// deepest one, whose token0 and token1 are the vault's currency0 and currency1.
    /// @param edgeBps The fresh path is tried when the swap's value in wei times this, over 10,000,
    /// is at least `premiumGas` times the transaction's gas price. The edge, in basis points of the
    /// swap, that the fresh path is expected to earn over Uniswap v3.
    /// @param ethPool Where the swap's value in wei comes from when neither currency is WETH: a
    /// Uniswap v3 pool of WETH and exactly one of the vault's two currencies (for USDC/WBTC, the USDC/WETH
    /// 0.05% pool). The swap's amount of that currency is converted to wei at the pool's spot price,
    /// which is enough for a gate on gas. Zero when the reference's base token is WETH: the value is then
    /// the WETH side of the swap. The constructor cannot tell that the pool's other token is WETH, so the
    /// deployment must name a pool of WETH.
    /// @param premiumGas The gas the fresh path costs more than the Uniswap v3 path, in the gate above.
    /// @param minNotionalUnits The size below which the fresh path is never tried, whatever the gas price:
    /// the swap's value in wei (the same value the gate uses) must be at least this many times 1e15 wei.
    /// Zero for no floor. A constant `edgeBps` cannot fit every size: the makers' edge over Uniswap grows
    /// faster than the gas it costs, and small swaps lose what the edge does not cover.
    /// @param swapGasReserve When the fresh path is to be tried, the gas that must be left: at
    /// least what the block reference's read needs (`minReadGas`) and the rest of the path. Below it
    /// the swap reverts, so a gas estimate is enough for the fresh path.
    /// @param v4Fee The fee of the second baseline venue, a hookless Uniswap v4 pool of exactly the
    /// vault's two currencies (`hooks` is the zero address), when `v4TickSpacing` is not zero. At most
    /// 1,000,000, and not the dynamic-fee flag. The vault's currencies are ERC-20s, so a v4 pool of native
    /// ETH is out of scope.
    /// @param v4TickSpacing That pool's tick spacing, 1 to 32,767, or zero for no second venue: the
    /// vault is then priced against and falls back to the Uniswap v3 pool alone, as before. The pool
    /// must be initialised. The baseline of a swap is then the larger of the two venues' outputs for
    /// its whole input.
    struct Aggregation {
        uint256 lpShareBps;
        uint256 legGas;
        uint256 dust0;
        uint256 dust1;
        uint256 recenterPoolBound;
        uint256 maxRecenterMoveBps;
        address v3Pool;
        uint256 edgeBps;
        uint256 premiumGas;
        uint256 swapGasReserve;
        uint256 minNotionalUnits;
        address ethPool;
        uint24 v4Fee;
        int24 v4TickSpacing;
    }

    /// @dev The most `lpShareBps` can be.
    uint256 internal constant MAX_LP_SHARE_BPS = 2;

    /// @dev The four values of `Aggregation`, packed by `AggregatorLib.pack`.
    uint256 internal immutable _aggregation;

    /// @dev The Uniswap v3 side's values, packed by `AggregatorLib.packV3`.
    uint256 internal immutable _v3Config;

    /// @dev The ETH pool and which tokens it prices, packed by `AggregatorLib.packEth`.
    uint256 internal immutable _ethConfig;

    /// @notice The pool the swap's value in wei is taken from, when neither currency is WETH. Emitted
    /// by the constructor only, because the hook has no room for a getter of its own: read it here, or
    /// from the constructor's arguments.
    /// @param ethPool The Uniswap v3 pool of WETH and one of the vault's currencies.
    /// @param tokenIsCurrency0 Whether the currency it prices is currency0.
    /// @param tokenIsPoolToken0 Whether that currency is the pool's token0.
    event EthPoolSet(address indexed ethPool, bool tokenIsCurrency0, bool tokenIsPoolToken0);

    /// @notice The hookless Uniswap v4 pool the swap is also priced against and falls back to. Emitted
    /// by the constructor only, when there is one, because the hook has no room for a getter: read it
    /// here, or from the constructor's arguments.
    /// @param poolId The pool's id: the vault's two currencies, `fee`, `tickSpacing` and no hook.
    event V4BaselineSet(PoolId indexed poolId, uint24 fee, int24 tickSpacing);

    error InvalidAggregation();

    constructor(Params memory p, int24 recenterHalfWidth_, int24 recenterMinDrift_, Aggregation memory a)
        RecenteringVaultHook(p, recenterHalfWidth_, recenterMinDrift_)
    {
        // A read that may store starts with `minReadGas` left. When that is at least a sale's gas
        // and the 64th its call keeps back, every dust sale before the read had its full
        // allowance: a swap sent with little gas cannot have the reading formed from fewer makers.
        // The same holds for a maker leg's gas.
        uint256 minReadGas = blockReference.minReadGas();
        // The dust of the base token and of the quote token must be what makes a wake count.
        (uint256 baseDust, uint256 quoteDust) =
            blockReference.base() == Currency.unwrap(p.currency0) ? (a.dust0, a.dust1) : (a.dust1, a.dust0);
        if (
            a.lpShareBps > MAX_LP_SHARE_BPS || a.legGas == 0 || a.dust0 == 0 || a.dust1 == 0 || a.recenterPoolBound == 0
                || a.maxRecenterMoveBps == 0 || minReadGas < a.legGas * 64 / 63
                || minReadGas < blockReference.WAKE_GAS() * 64 / 63 || baseDust < blockReference.minWakeBase()
                || quoteDust < blockReference.minWakeQuote() || a.swapGasReserve <= minReadGas || a.edgeBps == 0
                || a.premiumGas == 0 || a.v3Pool == address(0)
                || IUniswapV3PoolTokens(a.v3Pool).token0() != Currency.unwrap(p.currency0)
                || IUniswapV3PoolTokens(a.v3Pool).token1() != Currency.unwrap(p.currency1)
        ) revert InvalidAggregation();
        // The block reference sells the dust of a wake from the vault's balance.
        IERC20(Currency.unwrap(p.currency0)).forceApprove(address(blockReference), type(uint256).max);
        IERC20(Currency.unwrap(p.currency1)).forceApprove(address(blockReference), type(uint256).max);
        _aggregation =
            AggregatorLib.pack(a.lpShareBps, a.legGas, a.dust0, a.dust1, a.recenterPoolBound, a.maxRecenterMoveBps);
        _v3Config = AggregatorLib.packV3(a.v3Pool, a.edgeBps, a.premiumGas, a.swapGasReserve, a.minNotionalUnits);
        // The ETH pool's word, and above its two flags the hookless v4 venue's tick spacing and fee.
        uint256 ethPoolWord = _packEthPool(a.ethPool, p.currency0, p.currency1);
        _ethConfig =
            ethPoolWord | AggregatorLib.packV4(p.poolManager, p.currency0, p.currency1, a.v4Fee, a.v4TickSpacing);
        if (a.ethPool != address(0)) {
            emit EthPoolSet(a.ethPool, ethPoolWord >> 160 & 1 == 1, ethPoolWord >> 161 & 1 == 1);
        }
        if (a.v4TickSpacing != 0) {
            emit V4BaselineSet(
                PoolKey(p.currency0, p.currency1, a.v4Fee, a.v4TickSpacing, IHooks(address(0))).toId(),
                a.v4Fee,
                a.v4TickSpacing
            );
        }
    }

    /// @dev The ETH pool's word: the pool must hold exactly one of the vault's two currencies, which
    /// is the token whose amount is converted to wei. Zero for no pool.
    function _packEthPool(address ethPool, Currency currency0, Currency currency1) private view returns (uint256) {
        if (ethPool == address(0)) return 0;
        address token0 = IUniswapV3PoolTokens(ethPool).token0();
        address token1 = IUniswapV3PoolTokens(ethPool).token1();
        (address c0, address c1) = (Currency.unwrap(currency0), Currency.unwrap(currency1));
        bool firstIsOurs = token0 == c0 || token0 == c1;
        bool secondIsOurs = token1 == c0 || token1 == c1;
        if (firstIsOurs == secondIsOurs) revert InvalidAggregation();
        address priced = firstIsOurs ? token0 : token1;
        return AggregatorLib.packEth(ethPool, priced == c0, firstIsOurs);
    }

    /// @notice What the swap path was deployed with, in one word. `AggregatorLib.unpack` gives the
    /// values of `Aggregation` back.
    function aggregation() external view returns (uint256) {
        return _config().aggregation;
    }

    /// @notice What the Uniswap v3 side was deployed with, in one word: `AggregatorLib.unpackV3`
    /// gives the pool, `edgeBps`, `premiumGas`, `swapGasReserve` and the size floor in wei back.
    function v3Config() external view returns (uint256) {
        return _config().v3Config;
    }

    //-------------------//
    // Hook permissions  //
    //-------------------//

    /// @notice The callbacks this hook has, which are the ones its address carries: the vault's,
    /// `beforeSwap` and its return delta.
    function getHookPermissions() public pure override returns (Hooks.Permissions memory permissions) {
        permissions.beforeInitialize = true;
        permissions.beforeAddLiquidity = true;
        permissions.beforeSwap = true;
        permissions.beforeSwapReturnDelta = true;
    }

    //-----------//
    // Recentre  //
    //-----------//

    /// @dev A recentre of this vault executes at any distance of the pool's price from the
    /// reference, because it does not place liquidity at that price: see `_afterRemoval`.
    function _recenterPoolCeilingBps() internal pure override returns (uint256) {
        return type(uint256).max;
    }

    /// @dev A recentre is also due when the pool's price is further than `recenterPoolBound` ticks
    /// from the reading: a swap's price moves are the position's own, but nothing else brings the
    /// pool back to the reference.
    function _recenterPoolBound() internal view override returns (uint256) {
        return uint24(_config().aggregation >> 216);
    }

    /// @dev One recentre moves the range's centre `maxRecenterMoveBps` at most. A reference that
    /// moved further than that, which a quorum of makers can make it do in one reading, is the
    /// curator's to follow.
    function _checkRecenterMove(int24 lower, int24 upper, int24 tickLower_, int24 tickUpper_) internal view override {
        uint256 moveBps = RecenterLib.moveBps(lower, upper, tickLower_, tickUpper_);
        if (moveBps > uint16(_config().aggregation >> 240)) revert RecenterTooFar(moveBps);
    }

    /// @dev With the position removed the pool is empty: the vault is its only liquidity
    /// provider. The pool's price is moved to the reference by a swap the vault makes itself,
    /// which trades nothing and skips `beforeSwap`, and the new range is placed around that price.
    function _afterRemoval(Recentre memory move) internal override {
        poolManager.unlock(abi.encode(move.refSqrtPriceX96));
    }

    /// @dev The vault's unlocks, and the one above: all in the libraries, which run as the vault.
    function unlockCallback(bytes calldata data) external override onlyPoolManager returns (bytes memory) {
        return AggregatorLib.unlocked(_position, poolManager, poolKey(), totalSupply(), data);
    }

    //-------//
    // Swap  //
    //-------//

    function _beforeSwap(address sender, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        internal
        override
        nonReentrant
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        (int128 specified, int128 unspecified) = AggregatorLib.fill(_config(), key, sender, params);
        return (this.beforeSwap.selector, toBeforeSwapDelta(specified, unspecified), 0);
    }

    /// @notice The swap path's functions that only this contract or the Uniswap v3 pool calls are
    /// `AggregatorLib`'s, which this fallback runs by delegatecall, so that this contract, at the size
    /// limit, does not declare them. From this contract itself: `freshFill`, the fresh path of a swap,
    /// which `beforeSwap` runs as a call to itself so that, when it reverts, the dust sales, the
    /// legs and the stored reading go with it and the swap goes to Uniswap v3; and `leg`, one maker
    /// leg, which is a call to itself so that a leg that fails is undone on its own. From the
    /// vault's Uniswap v3 pool, `uniswapV3SwapCallback` only: the callback of its swap, which pays
    /// the pool from the PoolManager and works only inside a swap of the vault's own.
    /// @dev Everyone else is refused here, before the library runs.
    fallback() external {
        if (
            msg.sender != address(this)
                && (msg.sig != AggregatorLib.uniswapV3SwapCallback.selector
                    || msg.sender != address(uint160(_config().v3Config)))
        ) revert OnlySelf();
        _toLibrary();
    }

    /// @dev Runs the library function with the selector of this call, with this call's data, as this
    /// contract, and returns what it returns or reverts with what it reverts with.
    function _toLibrary() private {
        address library_ = address(AggregatorLib);
        assembly ("memory-safe") {
            let data := mload(0x40)
            calldatacopy(data, 0, calldatasize())
            let ok := delegatecall(gas(), library_, data, calldatasize(), 0, 0)
            returndatacopy(data, 0, returndatasize())
            if iszero(ok) { revert(data, returndatasize()) }
            return(data, returndatasize())
        }
    }

    //---------------//
    // Protocol fee  //
    //---------------//

    /// @notice The protocol fee this hook accepts for its pool: the one the PoolManager holds for
    /// the pool with the same currencies, fee and tick spacing and no hook. The two directions
    /// packed, each in hundredths of a basis point, as the PoolManager keeps a protocol fee. Zero
    /// for any other pool.
    function getProtocolFee(PoolKey calldata key) external view returns (uint24) {
        return AggregatorLib.hooklessProtocolFee(poolManager, poolId, key);
    }

    //----------------------//
    // For routers (URC-4)  //
    //----------------------//

    /// @notice Whether the pool has liquidity in range and the block reference stored a reading
    /// within the last 300 blocks. A coarse signal: a swap needs a reading of its own block.
    function isLive() external view returns (bool) {
        return AggregatorLib.live(_config(), poolId);
    }

    /// @notice A non-binding estimate of what an exact-input swap pays, from the last stored
    /// reading, which may be up to 300 blocks old, and the pool's own arithmetic. Zero for a swap
    /// that names its output, which this hook does not fill, for another pool and without a
    /// recent reading. See `AggregatorLib.indicativeQuote`.
    function getIndicativeQuote(PoolKey calldata key, bool zeroForOne, int256 amountSpecified, bytes calldata)
        external
        view
        returns (uint256)
    {
        return AggregatorLib.indicativeQuote(_config(), poolId, key, zeroForOne, amountSpecified);
    }

    /// @notice The gas `getIndicativeQuote` is declared to use: measured, and half as much again.
    function maxGas() external pure returns (uint32) {
        return AggregatorLib.QUOTE_GAS;
    }

    /// @notice Not supported: zero and zero, as the interface allows.
    function swapToPrice(PoolKey calldata, bool, int256, uint160, bytes calldata)
        external
        pure
        returns (uint256, uint256)
    {
        return (0, 0);
    }

    function _config() internal view returns (AggregatorLib.Vault memory) {
        return AggregatorLib.Vault(
            poolManager, blockReference, _aggregation, _v3Config, _ethConfig, _position.tickLower, _position.tickUpper
        );
    }
}
