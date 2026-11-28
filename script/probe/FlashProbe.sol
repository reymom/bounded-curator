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
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
}

/// @notice The read of a vault hook's pool key.
interface IHookPoolKey {
    function poolKey()
        external
        view
        returns (Currency currency0, Currency currency1, uint24 fee, int24 tickSpacing, IHooks hooks);
}

/// @notice The two tokens of a Uniswap v3 pool.
interface IUniswapV3PoolTokens {
    function token0() external view returns (address);
    function token1() external view returns (address);
}

/// @title FlashProbe
/// @notice Proves that a swap of realistic size through the vault 2.1 hook is filled by the propAMM makers,
/// and that it beats Uniswap doing so, without capital: a round trip through the hook and back, inside
/// one `PoolManager.unlock`, that reverts unless the makers filled and the round trip costs at most `maxLoss`.
/// Any pair: the hook, the Uniswap v3 pool (the quote and the return leg) and the hook's hookless v4 venue
/// are constructor arguments; the tokens are the hook's pool key's, and the v3 pool must be of the same two.
/// @dev `run(zeroForOne, amountIn, maxLoss)`, from the owner only, unlocks the PoolManager. In the callback:
///  1. Uniswap's output for `amountIn` is quoted: the v3 pool (a swap whose callback reverts with the amounts)
///     and, when the hook has one, the hookless v4 pool (a swap that reverts with the amounts); the baseline
///     is the larger, which is the hook's own baseline.
///  2. `amountIn` of token A is swapped exact-input through the vault's pool. The swap itself opens the debt of
///     `amountIn` of A at the PoolManager, so no separate `take` of A is needed: nothing is held before it.
///  3. The B it returned is sold back for A where Uniswap pays more, quoted for the amount the first leg paid: on the
///     hookless v4 pool against the credit of B at the PoolManager, or, taken from the PoolManager, on the v3 pool.
///  4. The debt of A is settled: what came back, plus the shortfall from this contract's own balance of A.
///  5. Reverts unless the first leg paid MORE than the baseline (the hook's fresh path only completes when it
///     beats the baseline, and its fallback pays exactly the baseline, so strictly more means the makers
///     filled; `PathFilled.venue` of the hook's own log says the same) and the shortfall is at most `maxLoss`.
/// The shortfall can only come out of this contract's balance of A, never more than `maxLoss` of it, and
/// the call is atomic: any revert returns everything. The owner takes what is left with `sweep`.
contract FlashProbe is IUnlockCallback {
    using SafeERC20 for IERC20;

    IPoolManager public constant POOL_MANAGER = IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);
    /// @notice The Uniswap v3 pool of the pair that is quoted against and sold back on.
    IUniswapV3PoolSwap public immutable V3_POOL;
    /// @notice The pair's tokens, in the PoolManager's currency order.
    address public immutable TOKEN0;
    address public immutable TOKEN1;

    /// @dev Transient slot: 0 idle, 1 quoting on v3, 2 swapping on v3. The v3 callback only answers in 1 or 2.
    bytes32 private constant V3_MODE = keccak256("FlashProbe.v3Mode");
    /// @dev Transient slot: the unlock this contract opened is in progress.
    bytes32 private constant IN_PROGRESS = keccak256("FlashProbe.inProgress");

    address public immutable owner;
    /// @notice The vault's pool.
    PoolKey public poolKey;
    /// @notice The hook's hookless Uniswap v4 venue; a tick spacing of zero is none.
    PoolKey public v4Key;

    /// @param zeroForOne True when the first leg sells currency0.
    /// @param amountIn Token A put in the first leg.
    /// @param v3Quote What Uniswap v3 pays for `amountIn` at the same state.
    /// @param firstOut What the vault's pool paid, token B.
    /// @param backA What Uniswap v3 paid for that B, token A.
    /// @param shortfall `amountIn - backA`: the round trip's cost in token A, paid from this contract's balance.
    event FlashProbed(
        bool zeroForOne, uint256 amountIn, uint256 v3Quote, uint256 firstOut, uint256 backA, uint256 shortfall
    );

    /// @notice The hookless v4 venue's quote, emitted next to `FlashProbed` when the hook has one.
    event V4Quoted(uint256 v4Quote);

    /// @notice Where the B was sold back, and what each Uniswap pool quoted for it, token A.
    event ReturnLeg(bool viaV4, uint256 v3Quote, uint256 v4Quote);

    error NotOwner();
    error NotSelf();
    error PoolMismatch(address v3Pool);
    error NotPoolManager();
    error NotInProgress();
    error UnauthorizedV3Callback();
    /// @dev The callback's answer to a quote; never leaves a successful transaction.
    error QuoteRevert(int256 amount0Delta, int256 amount1Delta);
    error QuoteFailed();
    error NotMakerPath(uint256 firstOut, uint256 baseline);
    error LossTooHigh(uint256 shortfall, uint256 maxLoss);
    error UnexpectedAmounts();

    /// @param hook The vault hook; its pool key gives the tokens, the fee and the tick spacing.
    /// @param v3Pool The pair's Uniswap v3 pool, of the same two tokens.
    /// @param v4Fee The fee of the hook's hookless v4 venue, zero with no venue.
    /// @param v4TickSpacing Its tick spacing, zero for no venue.
    constructor(address hook, address v3Pool, uint24 v4Fee, int24 v4TickSpacing) {
        owner = msg.sender;
        (Currency c0, Currency c1, uint24 fee, int24 spacing, IHooks hooks) = IHookPoolKey(hook).poolKey();
        if (address(hooks) != hook) revert PoolMismatch(hook);
        if (
            IUniswapV3PoolTokens(v3Pool).token0() != Currency.unwrap(c0)
                || IUniswapV3PoolTokens(v3Pool).token1() != Currency.unwrap(c1)
        ) revert PoolMismatch(v3Pool);
        TOKEN0 = Currency.unwrap(c0);
        TOKEN1 = Currency.unwrap(c1);
        V3_POOL = IUniswapV3PoolSwap(v3Pool);
        poolKey = PoolKey(c0, c1, fee, spacing, IHooks(hook));
        v4Key = PoolKey(c0, c1, v4Fee, v4TickSpacing, IHooks(address(0)));
    }

    /// @param zeroForOne True: sell `amountIn` of currency0, buy currency1, sell it back. False: the other way round.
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
        // 1. What Uniswap pays, at the state the hook will see: v3, and the hookless v4 pool when the hook has one.
        uint256 v3Quote = _quoteV3(zeroForOne, amountIn);
        uint256 v4Quote = _quoteV4(zeroForOne, amountIn);
        uint256 quote = v4Quote > v3Quote ? v4Quote : v3Quote;

        // 2. The first leg, through the vault's pool.
        BalanceDelta delta = POOL_MANAGER.swap(poolKey, _params(zeroForOne, amountIn), "");
        int256 spent = zeroForOne ? int256(delta.amount0()) : int256(delta.amount1());
        int256 got = zeroForOne ? int256(delta.amount1()) : int256(delta.amount0());
        if (spent != -int256(amountIn) || got <= 0) revert UnexpectedAmounts();
        uint256 firstOut = uint256(got);
        if (firstOut <= quote) revert NotMakerPath(firstOut, quote);

        // 3. The B it paid is sold back where Uniswap pays most: on the hookless v4 pool, against the credit of B the
        // first leg left at the PoolManager (no token moves but the shortfall), or on v3, taking the B first.
        // 4. The debt of A: what came back and the shortfall from this contract's balance.
        (uint256 backA, uint256 shortfall) = _sellBack(zeroForOne, amountIn, firstOut, maxLoss);

        emit FlashProbed(zeroForOne, amountIn, v3Quote, firstOut, backA, shortfall);
        if (v4Key.tickSpacing != 0) emit V4Quoted(v4Quote);
        return "";
    }

    /// @dev Steps 3 and 4: the B sold back where Uniswap pays more, and the debt of A settled.
    function _sellBack(bool zeroForOne, uint256 amountIn, uint256 firstOut, uint256 maxLoss)
        private
        returns (uint256 backA, uint256 shortfall)
    {
        (Currency a, Currency b) = zeroForOne
            ? (Currency.wrap(TOKEN0), Currency.wrap(TOKEN1))
            : (Currency.wrap(TOKEN1), Currency.wrap(TOKEN0));
        // With no v4 venue, v3 is the only way back and is not quoted first.
        bool hasV4 = v4Key.tickSpacing != 0;
        uint256 backV3 = hasV4 ? _quoteV3(!zeroForOne, firstOut) : 0;
        uint256 backV4 = _quoteV4(!zeroForOne, firstOut);
        if (hasV4) emit ReturnLeg(backV4 > backV3, backV3, backV4);
        if (backV4 > backV3) {
            backA = _swapV4(!zeroForOne, firstOut);
            shortfall = amountIn > backA ? amountIn - backA : 0;
            if (shortfall > maxLoss) revert LossTooHigh(shortfall, maxLoss);
            if (shortfall > 0) {
                POOL_MANAGER.sync(a);
                IERC20(Currency.unwrap(a)).safeTransfer(address(POOL_MANAGER), shortfall);
                POOL_MANAGER.settle();
            } else if (backA > amountIn) {
                POOL_MANAGER.take(a, address(this), backA - amountIn);
            }
        } else {
            POOL_MANAGER.take(b, address(this), firstOut);
            backA = _swapV3(!zeroForOne, firstOut);
            shortfall = amountIn > backA ? amountIn - backA : 0;
            if (shortfall > maxLoss) revert LossTooHigh(shortfall, maxLoss);
            POOL_MANAGER.sync(a);
            IERC20(Currency.unwrap(a)).safeTransfer(address(POOL_MANAGER), amountIn);
            POOL_MANAGER.settle();
        }
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        uint256 mode = _tload(V3_MODE);
        if (msg.sender != address(V3_POOL) || mode == 0) revert UnauthorizedV3Callback();
        if (mode == 1) revert QuoteRevert(amount0Delta, amount1Delta);
        // The pool is paid from the B taken from the PoolManager, which this contract holds.
        if (amount0Delta > 0) IERC20(TOKEN0).safeTransfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(TOKEN1).safeTransfer(msg.sender, uint256(amount1Delta));
    }

    /// @notice Sends this contract's whole balance of `token` to the owner.
    function sweep(address token) external {
        if (msg.sender != owner) revert NotOwner();
        IERC20(token).safeTransfer(owner, IERC20(token).balanceOf(address(this)));
    }

    /// @dev What the hookless v4 venue pays for `amountIn`, zero when there is none or it cannot say. The swap is made
    /// by a call to this contract (`quoteV4`) that reverts with the amounts, so it is undone with its balances.
    function _quoteV4(bool zeroForOne, uint256 amountIn) private returns (uint256) {
        if (v4Key.tickSpacing == 0) return 0;
        try this.quoteV4(zeroForOne, amountIn) {
            return 0;
        } catch (bytes memory reason) {
            if (reason.length != 68 || bytes4(reason) != QuoteRevert.selector) return 0;
            int256 a0;
            int256 a1;
            assembly ("memory-safe") {
                a0 := mload(add(reason, 36))
                a1 := mload(add(reason, 68))
            }
            (int256 paidIn, int256 paidOut) = zeroForOne ? (a0, a1) : (a1, a0);
            if (paidIn != -int256(amountIn) || paidOut <= 0) return 0;
            return uint256(paidOut);
        }
    }

    /// @dev Sells `amountIn` on the hookless v4 pool and returns what it paid; the PoolManager books both sides.
    function _swapV4(bool zeroForOne, uint256 amountIn) private returns (uint256) {
        BalanceDelta delta = POOL_MANAGER.swap(v4Key, _params(zeroForOne, amountIn), "");
        int256 paid = zeroForOne ? int256(delta.amount0()) : int256(delta.amount1());
        int256 out = zeroForOne ? int256(delta.amount1()) : int256(delta.amount0());
        if (paid != -int256(amountIn) || out <= 0) revert UnexpectedAmounts();
        return uint256(out);
    }

    /// @notice The v4 venue's quote: a swap that always reverts with the amounts. Only this contract calls it.
    function quoteV4(bool zeroForOne, uint256 amountIn) external {
        if (msg.sender != address(this)) revert NotSelf();
        BalanceDelta delta = POOL_MANAGER.swap(v4Key, _params(zeroForOne, amountIn), "");
        revert QuoteRevert(delta.amount0(), delta.amount1());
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
