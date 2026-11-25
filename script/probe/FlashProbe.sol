// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface IUniswapV3PoolSwap {
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1);
}

/// @title FlashProbe
/// @notice Proves that a swap of realistic size through the vault 2.1 hook is filled by the propAMM makers,
/// and that it beats Uniswap v3 doing so, without capital: a round trip through the hook and back, inside
/// one `PoolManager.unlock`, that reverts unless the makers filled and the round trip costs at most `maxLoss`.
/// @dev `run(zeroForOne, amountIn, maxLoss)`, from the owner only, unlocks the PoolManager. In the callback:
///  1. Uniswap v3's output for `amountIn` is quoted (a swap whose callback reverts with the amounts).
///  2. `amountIn` of token A is swapped exact-input through the vault's pool. The swap itself opens the debt of
///     `amountIn` of A at the PoolManager, so no separate `take` of A is needed: nothing is held before it.
///  3. The B it returned is taken from the PoolManager and sold on Uniswap v3's 0.05% pool for A.
///  4. The debt of A is settled: what came back from v3, plus the shortfall from this contract's own balance of A.
///  5. Reverts unless the first leg paid MORE than the v3 quote (the hook's fresh path only completes when it
///     beats v3's output, and its v3 fallback pays exactly that output, so strictly more means the makers
///     filled; `PathFilled.fresh` of the hook's own log says the same) and the shortfall is at most `maxLoss`.
/// The shortfall can only come out of this contract's balance of A, never more than `maxLoss` of it, and
/// the call is atomic: any revert returns everything. The owner takes what is left with `sweep`.
contract FlashProbe is IUnlockCallback {
    using SafeERC20 for IERC20;

    IPoolManager public constant POOL_MANAGER = IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);
    IUniswapV3PoolSwap public constant V3_POOL = IUniswapV3PoolSwap(0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640);
    address public constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address public constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;

    /// @dev Transient slot: 0 idle, 1 quoting on v3, 2 swapping on v3. The v3 callback only answers in 1 or 2.
    bytes32 private constant V3_MODE = keccak256("FlashProbe.v3Mode");
    /// @dev Transient slot: the unlock this contract opened is in progress.
    bytes32 private constant IN_PROGRESS = keccak256("FlashProbe.inProgress");

    address public immutable owner;
    /// @notice The vault's pool (USDC is currency0, WETH currency1).
    PoolKey public poolKey;

    /// @param zeroForOne True when the first leg sells USDC (currency0).
    /// @param amountIn Token A put in the first leg.
    /// @param v3Quote What Uniswap v3 pays for `amountIn` at the same state.
    /// @param firstOut What the vault's pool paid, token B.
    /// @param backA What Uniswap v3 paid for that B, token A.
    /// @param shortfall `amountIn - backA`: the round trip's cost in token A, paid from this contract's balance.
    event FlashProbed(
        bool zeroForOne, uint256 amountIn, uint256 v3Quote, uint256 firstOut, uint256 backA, uint256 shortfall
    );

    error NotOwner();
    error NotPoolManager();
    error NotInProgress();
    error UnauthorizedV3Callback();
    /// @dev The callback's answer to a quote; never leaves a successful transaction.
    error QuoteRevert(int256 amount0Delta, int256 amount1Delta);
    error QuoteFailed();
    error NotMakerPath(uint256 firstOut, uint256 v3Quote);
    error LossTooHigh(uint256 shortfall, uint256 maxLoss);
    error UnexpectedAmounts();

    constructor(address hook) {
        owner = msg.sender;
        poolKey = PoolKey(Currency.wrap(USDC), Currency.wrap(WETH), 500, 10, IHooks(hook));
    }

    /// @param zeroForOne True: sell `amountIn` USDC, buy WETH, sell it back. False: the other way round.
    /// @param amountIn Raw units of the token sold first.
    /// @param maxLoss Most of that token the round trip may cost, raw units.
    function run(bool zeroForOne, uint256 amountIn, uint256 maxLoss) external {
        if (msg.sender != owner) revert NotOwner();
        _tstore(IN_PROGRESS, 1);
        POOL_MANAGER.unlock(abi.encode(zeroForOne, amountIn, maxLoss));
        _tstore(IN_PROGRESS, 0);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();
        if (_tload(IN_PROGRESS) != 1) revert NotInProgress();
        (bool zeroForOne, uint256 amountIn, uint256 maxLoss) = abi.decode(data, (bool, uint256, uint256));
        (address tokenA, address tokenB) = zeroForOne ? (USDC, WETH) : (WETH, USDC);

        // 1. What v3 pays, at the state the hook will see.
        uint256 quote = _quoteV3(zeroForOne, amountIn);

        // 2. The first leg, through the vault's pool.
        BalanceDelta delta = POOL_MANAGER.swap(poolKey, _params(zeroForOne, amountIn), "");
        int256 spent = zeroForOne ? int256(delta.amount0()) : int256(delta.amount1());
        int256 got = zeroForOne ? int256(delta.amount1()) : int256(delta.amount0());
        if (spent != -int256(amountIn) || got <= 0) revert UnexpectedAmounts();
        uint256 firstOut = uint256(got);
        if (firstOut <= quote) revert NotMakerPath(firstOut, quote);

        // 3. The B it paid, taken and sold back on v3.
        POOL_MANAGER.take(Currency.wrap(tokenB), address(this), firstOut);
        uint256 backA = _swapV3(!zeroForOne, firstOut);

        // 4. The debt of A: what came back and the shortfall from this contract's balance.
        uint256 shortfall = amountIn > backA ? amountIn - backA : 0;
        if (shortfall > maxLoss) revert LossTooHigh(shortfall, maxLoss);
        POOL_MANAGER.sync(Currency.wrap(tokenA));
        IERC20(tokenA).safeTransfer(address(POOL_MANAGER), amountIn);
        POOL_MANAGER.settle();

        emit FlashProbed(zeroForOne, amountIn, quote, firstOut, backA, shortfall);
        return "";
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        uint256 mode = _tload(V3_MODE);
        if (msg.sender != address(V3_POOL) || mode == 0) revert UnauthorizedV3Callback();
        if (mode == 1) revert QuoteRevert(amount0Delta, amount1Delta);
        // The pool is paid from the B taken from the PoolManager, which this contract holds.
        if (amount0Delta > 0) IERC20(USDC).safeTransfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(WETH).safeTransfer(msg.sender, uint256(amount1Delta));
    }

    /// @notice Sends this contract's whole balance of `token` to the owner.
    function sweep(address token) external {
        if (msg.sender != owner) revert NotOwner();
        IERC20(token).safeTransfer(owner, IERC20(token).balanceOf(address(this)));
    }

    function _params(bool zeroForOne, uint256 amountIn) private pure returns (SwapParams memory) {
        return SwapParams(
            zeroForOne, -int256(amountIn), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        );
    }

    function _quoteV3(bool zeroForOne, uint256 amountIn) private returns (uint256) {
        _tstore(V3_MODE, 1);
        try V3_POOL.swap(address(this), zeroForOne, int256(amountIn), _limit(zeroForOne), "") {
            _tstore(V3_MODE, 0);
            revert QuoteFailed();
        } catch (bytes memory reason) {
            _tstore(V3_MODE, 0);
            if (reason.length != 68 || bytes4(reason) != QuoteRevert.selector) revert QuoteFailed();
            int256 a0;
            int256 a1;
            assembly ("memory-safe") {
                a0 := mload(add(reason, 36))
                a1 := mload(add(reason, 68))
            }
            int256 out = zeroForOne ? -a1 : -a0;
            if (out <= 0) revert QuoteFailed();
            return uint256(out);
        }
    }

    /// @dev Sells the whole `amountIn` on v3 and returns what it paid. The pool takes it from this contract's balance.
    function _swapV3(bool zeroForOne, uint256 amountIn) private returns (uint256) {
        _tstore(V3_MODE, 2);
        (int256 a0, int256 a1) = V3_POOL.swap(address(this), zeroForOne, int256(amountIn), _limit(zeroForOne), "");
        _tstore(V3_MODE, 0);
        int256 paid = zeroForOne ? a0 : a1;
        int256 out = zeroForOne ? -a1 : -a0;
        if (paid != int256(amountIn) || out <= 0) revert UnexpectedAmounts();
        return uint256(out);
    }

    function _limit(bool zeroForOne) private pure returns (uint160) {
        return zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
    }

    function _tstore(bytes32 slot, uint256 value) private {
        assembly ("memory-safe") {
            tstore(slot, value)
        }
    }

    function _tload(bytes32 slot) private view returns (uint256 value) {
        assembly ("memory-safe") {
            value := tload(slot)
        }
    }
}
