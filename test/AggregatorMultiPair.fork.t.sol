// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";

import {Deploy} from "../script/Deploy.s.sol";
import {IPermit2, IUniversalRouter, Swap} from "../script/Swap.s.sol";
import {AggregatorVaultHook} from "../src/AggregatorVaultHook.sol";
import {BlockReference} from "../src/BlockReference.sol";
import {PropAmmReference} from "../src/PropAmmReference.sol";
import {AggregatorLib} from "../src/libraries/AggregatorLib.sol";
import {TitanFixture} from "./utils/TitanFixture.sol";

interface IV3Pool {
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function fee() external view returns (uint24);
}

interface IV4QuoterMulti {
    struct QuoteExactSingleParams {
        PoolKey poolKey;
        bool zeroForOne;
        uint128 exactAmount;
        bytes hookData;
    }

    function quoteExactInputSingle(QuoteExactSingleParams memory params)
        external
        returns (uint256 amountOut, uint256 gasEstimate);
}

interface IDecimals {
    function decimals() external view returns (uint8);
}

/// @notice A swap router for the tests: unlocks the PoolManager, swaps and settles with the swapper, like
/// Uniswap's `PoolSwapTest`, but moves tokens with `SafeERC20` so that USDT, which returns nothing from
/// `transferFrom`, can be paid in.
contract SafeSwapRouter is IUnlockCallback {
    using SafeERC20 for IERC20;

    IPoolManager public immutable manager;

    constructor(IPoolManager manager_) {
        manager = manager_;
    }

    function swap(PoolKey memory key, SwapParams memory params) external returns (BalanceDelta delta) {
        delta = abi.decode(manager.unlock(abi.encode(msg.sender, key, params)), (BalanceDelta));
    }

    function unlockCallback(bytes calldata rawData) external returns (bytes memory) {
        require(msg.sender == address(manager), "only the PoolManager");
        (address payer, PoolKey memory key, SwapParams memory params) =
            abi.decode(rawData, (address, PoolKey, SwapParams));
        BalanceDelta delta = manager.swap(key, params, "");
        _settle(key.currency0, payer, delta.amount0());
        _settle(key.currency1, payer, delta.amount1());
        return abi.encode(delta);
    }

    function _settle(Currency currency, address payer, int128 amount) private {
        if (amount < 0) {
            manager.sync(currency);
            IERC20(Currency.unwrap(currency)).safeTransferFrom(payer, address(manager), uint256(uint128(-amount)));
            manager.settle();
        } else if (amount > 0) {
            manager.take(currency, payer, uint256(uint128(amount)));
        }
    }
}

/// @dev The deployment script for the pair a test names, with the swap gas reserve it chooses.
contract DeployPair is Deploy {
    string public pairName;
    uint256 public reserve;

    function setPair(string memory name) external {
        pairName = name;
    }

    function setReserve(uint256 reserve_) external {
        reserve = reserve_;
    }

    function _pairName() internal view override returns (string memory) {
        return pairName;
    }

    function _envUint(string memory name, uint256 fallback_) internal view override returns (uint256) {
        if (reserve != 0 && keccak256(bytes(name)) == keccak256("SWAP_GAS_RESERVE")) return reserve;
        return super._envUint(name, fallback_);
    }
}

/// @notice Vault 2.1 for one pair, on a mainnet fork at the block Titan built on the state of
/// `titan_26493826.json`, against the real Uniswap v3 pool of the pair and the makers of its reference
/// (`Deploy.pair`). The stale state is the target block with the makers' parent-block quotes; the fresh
/// state adds Titan's state overrides, which make the makers fresh. Swaps go through the PoolManager
/// (`SafeSwapRouter`) and, for one pair, the Universal Router. Sizes are about $1,000 and $10,000 of
/// the token sold, a stablecoin counted as $1.
abstract contract MultiPairBase is TitanFixture {
    using StateLibrary for IPoolManager;
    using SafeERC20 for IERC20;

    string constant FIXTURE = "test/fixtures/titan_26493826.json";
    IPoolManager constant MANAGER = IPoolManager(0x000000000004444c5dc75cB358380D2e3dE08A90);
    IV4QuoterMulti constant QUOTER = IV4QuoterMulti(0x52F0E24D1c21C8A0cB1e5a5dD6198556BD9E1203);
    bytes32 constant TRANSFER = keccak256("Transfer(address,address,uint256)");
    bytes32 constant PATH_FILLED = keccak256("PathFilled(bytes32,address,bool,uint256)");
    uint256 constant GWEI = 1e9;
    uint256 constant Q96 = 1 << 96;

    Fixture fixture;
    DeployPair script;
    Swap urSwap;
    SafeSwapRouter router;
    BlockReference blockRef;
    AggregatorVaultHook vault;
    PoolKey key;
    Deploy.Pair info;
    address[] venues;
    address swapper = makeAddr("swapper");
    address lp = makeAddr("lp");
    /// @dev The vault's currencies and the Uniswap v3 pool it is priced against.
    address t0;
    address t1;
    address v3;
    uint256 deployed;

    /// @dev What `_swapPM` reports.
    struct Result {
        bool ok;
        bytes revertData;
        uint256 gasUsed;
        uint256 out;
        bool filled;
        bool fresh;
        uint256 quote;
        uint256 makerTransfers;
    }

    /// @dev The name `Deploy.pair` knows the pair by.
    function _pairId() internal pure virtual returns (string memory);

    /// @dev Whether the fresh path is expected to fill a swap at this block: the makers' price against
    /// Uniswap v3's, which the fork test measured for each direction and size.
    function _expectFresh(bool zeroForOne, uint256 usd) internal pure virtual returns (bool);

    /// @dev The decimals of the pair's base token, which the deployment checks on chain.
    function _baseDecimals() internal pure virtual returns (uint8);

    function setUp() public virtual {
        fixture = _loadFixture(vm.envOr("WAKE_FIXTURE", FIXTURE));
        vm.createSelectFork(vm.envOr("MAINNET_RPC_URL", string("mainnet")), fixture.forkBlock);
        script = new DeployPair();
        script.setPair(_pairId());
        urSwap = new Swap();
        router = new SafeSwapRouter(MANAGER);
        _deployStack(_reserve());
        deployed = vm.snapshotState();
    }

    /// @dev The swap gas reserve of the deployment: zero for the script's default.
    function _reserve() internal view virtual returns (uint256) {
        return 0;
    }

    //----------//
    // Setup    //
    //----------//

    function _deployStack(uint256 reserve) internal {
        script.setReserve(reserve);
        info = script.pair();
        PropAmmReference ref = script.deployAggregatorReference();
        (blockRef, vault) = script.deployAggregator(address(script), ref);
        venues = ref.venues();
        key = vault.poolKey();
        (t0, t1) = (Currency.unwrap(key.currency0), Currency.unwrap(key.currency1));
        v3 = info.v3Pool;

        // The vault's position holds $200,000 of the quote token, the other side by the pool's price.
        (uint160 price,,,) = MANAGER.getSlot0(vault.poolId());
        bool quoteIs0 = info.quote == t0;
        uint256 stable = 200_000e6;
        uint256 shares = uint256(
            LiquidityAmounts.getLiquidityForAmounts(
                price,
                TickMath.getSqrtPriceAtTick(vault.tickLower()),
                TickMath.getSqrtPriceAtTick(vault.tickUpper()),
                quoteIs0 ? stable : _baseFor(100_000_000e6),
                quoteIs0 ? _baseFor(100_000_000e6) : stable
            )
        );
        _fund(lp, 2_000_000e6, _baseFor(2_000_000e6));
        vm.startPrank(lp);
        IERC20(t0).forceApprove(address(vault), type(uint256).max);
        IERC20(t1).forceApprove(address(vault), type(uint256).max);
        vault.deposit(shares, type(uint256).max, type(uint256).max, lp);
        vm.stopPrank();

        _fund(swapper, 2_000_000e6, _baseFor(2_000_000e6));
        vm.startPrank(swapper);
        IERC20(t0).forceApprove(address(router), type(uint256).max);
        IERC20(t1).forceApprove(address(router), type(uint256).max);
        IERC20(t0).forceApprove(urSwap.PERMIT2(), type(uint256).max);
        IERC20(t1).forceApprove(urSwap.PERMIT2(), type(uint256).max);
        IPermit2(urSwap.PERMIT2())
            .approve(t0, urSwap.UNIVERSAL_ROUTER(), type(uint160).max, uint48(block.timestamp + 1 days));
        IPermit2(urSwap.PERMIT2())
            .approve(t1, urSwap.UNIVERSAL_ROUTER(), type(uint160).max, uint48(block.timestamp + 1 days));
        vm.stopPrank();
        _fund(address(this), 20_000_000e6, _baseFor(20_000_000e6));
    }

    /// @dev `stable` of the quote token and `baseAmount` of the base token, as `account`'s whole balance.
    function _fund(address account, uint256 stable, uint256 baseAmount) internal {
        deal(info.quote, account, stable);
        deal(info.base, account, baseAmount);
    }

    //----------//
    // Helpers  //
    //----------//

    /// @dev How much of the base token `quoteAmount` of the quote token is worth at Uniswap v3's spot
    /// price on the vault's pair.
    function _baseFor(uint256 quoteAmount) internal view returns (uint256) {
        (uint160 sqrtPrice,,,,,,) = IV3Pool(info.v3Pool).slot0();
        // The pool's price is token1 per token0.
        if (info.base == IV3Pool(info.v3Pool).token0()) {
            return FullMath.mulDiv(FullMath.mulDiv(quoteAmount, Q96, sqrtPrice), Q96, sqrtPrice);
        }
        return FullMath.mulDiv(FullMath.mulDiv(quoteAmount, sqrtPrice, Q96), sqrtPrice, Q96);
    }

    /// @dev The input of a swap of about `usd` dollars that sells currency0 (`zeroForOne`) or currency1.
    function _amount(bool zeroForOne, uint256 usd) internal view returns (uint256) {
        address tokenIn = zeroForOne ? t0 : t1;
        uint256 quoteAmount = usd * 1e6;
        return tokenIn == info.quote ? quoteAmount : _baseFor(quoteAmount);
    }

    function _stale() internal {
        vm.revertToState(deployed);
        _pinBlock(fixture);
    }

    function _fresh() internal {
        vm.revertToState(deployed);
        _applyOverrides(fixture);
    }

    function _freshAt(uint256 gasPrice) internal {
        _fresh();
        vm.txGasPrice(gasPrice);
    }

    /// @dev Uniswap v3's callback for the test's own direct swaps.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        require(msg.sender == v3, "only the pool");
        if (amount0Delta > 0) IERC20(t0).safeTransfer(msg.sender, uint256(amount0Delta));
        if (amount1Delta > 0) IERC20(t1).safeTransfer(msg.sender, uint256(amount1Delta));
    }

    /// @dev What Uniswap v3 pays for `amountIn`, by a swap of the test's own.
    function _v3Direct(bool zeroForOne, uint256 amountIn) internal returns (uint256 out) {
        (int256 a0, int256 a1) = IV3Pool(v3)
            .swap(
                address(this),
                zeroForOne,
                int256(amountIn),
                zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1,
                ""
            );
        out = uint256(-(zeroForOne ? a1 : a0));
    }

    function _params(bool zeroForOne, uint256 amountIn) internal pure returns (SwapParams memory) {
        return SwapParams(
            zeroForOne, -int256(amountIn), zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        );
    }

    /// @dev One swap through the PoolManager's test router, sent by the swapper with `gasLimit` (zero:
    /// all the gas there is). Reports its output, gas and which path the logs say filled it.
    function _swapPM(bool zeroForOne, uint256 amountIn, uint256 gasLimit, SwapParams memory params)
        internal
        returns (Result memory r)
    {
        (address tokenIn, address tokenOut) = zeroForOne ? (t0, t1) : (t1, t0);
        uint256 outBefore = IERC20(tokenOut).balanceOf(swapper);
        bytes memory data = abi.encodeCall(router.swap, (key, params));
        vm.recordLogs();
        vm.prank(swapper);
        uint256 g = gasleft();
        if (gasLimit == 0) {
            (r.ok, r.revertData) = address(router).call(data);
        } else {
            (r.ok, r.revertData) = address(router).call{gas: gasLimit}(data);
        }
        r.gasUsed = g - gasleft();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!r.ok) return r;
        r.out = IERC20(tokenOut).balanceOf(swapper) - outBefore;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vault) && logs[i].topics[0] == PATH_FILLED) {
                r.filled = true;
                (r.fresh, r.quote) = abi.decode(logs[i].data, (bool, uint256));
            }
            if (logs[i].emitter == tokenIn && logs[i].topics[0] == TRANSFER && logs[i].topics.length == 3) {
                address to = address(uint160(uint256(logs[i].topics[2])));
                for (uint256 v; v < venues.length; ++v) {
                    if (to == venues[v]) ++r.makerTransfers;
                }
            }
        }
    }

    function _swapPM(bool zeroForOne, uint256 amountIn) internal returns (Result memory) {
        return _swapPM(zeroForOne, amountIn, 0, _params(zeroForOne, amountIn));
    }

    /// @dev The swap as a wallet sends it, through the Universal Router, with `gasLimit` for the call.
    function _swapUR(bool zeroForOne, uint256 amountIn, uint256 gasLimit) internal returns (Result memory r) {
        address tokenOut = zeroForOne ? t1 : t0;
        (bytes memory commands, bytes[] memory inputs) = urSwap.encode(key, zeroForOne, uint128(amountIn), 1);
        bytes memory data = abi.encodeCall(IUniversalRouter.execute, (commands, inputs, block.timestamp + 600));
        address universalRouter = urSwap.UNIVERSAL_ROUTER();
        uint256 outBefore = IERC20(tokenOut).balanceOf(swapper);
        vm.recordLogs();
        vm.prank(swapper);
        uint256 g = gasleft();
        (r.ok, r.revertData) = universalRouter.call{gas: gasLimit}(data);
        r.gasUsed = g - gasleft();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!r.ok) return r;
        r.out = IERC20(tokenOut).balanceOf(swapper) - outBefore;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vault) && logs[i].topics[0] == PATH_FILLED) {
                r.filled = true;
                (r.fresh, r.quote) = abi.decode(logs[i].data, (bool, uint256));
            }
        }
    }

    function _venueBalances() internal view returns (uint256 total) {
        for (uint256 v; v < venues.length; ++v) {
            total += IERC20(t0).balanceOf(venues[v]) + IERC20(t1).balanceOf(venues[v]);
        }
    }

    /// @dev What the vault's pool and the vault itself hold: the position must not move on a v3 fill.
    function _poolFingerprint() internal view returns (bytes32) {
        (uint160 price, int24 tick,,) = MANAGER.getSlot0(vault.poolId());
        (uint256 idle0, uint256 idle1) = vault.idleBalances();
        return keccak256(
            abi.encode(
                price,
                tick,
                MANAGER.getLiquidity(vault.poolId()),
                vault.positionLiquidity(),
                idle0,
                idle1,
                IERC20(t0).balanceOf(address(vault)),
                IERC20(t1).balanceOf(address(vault))
            )
        );
    }

    function _contains(bytes memory data, bytes4 selector) internal pure returns (bool) {
        if (data.length < 4) return false;
        for (uint256 i; i + 4 <= data.length; ++i) {
            bytes4 word;
            assembly ("memory-safe") {
                word := mload(add(add(data, 32), i))
            }
            if (word == selector) return true;
        }
        return false;
    }

    /// @dev The least gas limit, between `lo` and `hi`, at which the swap succeeds (and, when
    /// `needFresh`, the fresh path fills it), on the state `base`. This is what `eth_estimateGas` does.
    function _minGas(uint256 base, bool zeroForOne, uint256 amountIn, bool needFresh, uint256 lo, uint256 hi)
        internal
        returns (uint256)
    {
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            vm.revertToState(base);
            Result memory r = _swapPM(zeroForOne, amountIn, mid, _params(zeroForOne, amountIn));
            if (r.ok && (!needFresh || r.fresh)) hi = mid;
            else lo = mid;
        }
        return hi;
    }

    /// @dev How far `out` is above `ref`, in basis points, rounded towards zero.
    function _bps(uint256 out, uint256 ref) internal pure returns (int256) {
        return (int256(out) - int256(ref)) * 10_000 / int256(ref);
    }

    function _name(bool zeroForOne, uint256 usd) internal view returns (string memory) {
        return string.concat(_pairId(), zeroForOne ? ", sell currency0, $" : ", sell currency1, $", vm.toString(usd));
    }

    //-------------------//
    // The deployment    //
    //-------------------//

    /// @dev The pair's tokens and pools are what the script says, the reference has its makers and a
    /// quorum of three, and the vault is priced against the pool the script chose.
    function test_deployment_theVaultIsOfThePairAndItsPools() public view {
        assertEq(Currency.unwrap(key.currency0) < Currency.unwrap(key.currency1) ? 1 : 0, 1, "currencies are sorted");
        assertTrue(
            (t0 == info.base && t1 == info.quote) || (t0 == info.quote && t1 == info.base), "the vault's currencies"
        );
        assertEq(IV3Pool(v3).token0(), t0, "the v3 pool's token0 is currency0");
        assertEq(IV3Pool(v3).token1(), t1, "the v3 pool's token1 is currency1");
        (address pool, uint256 edgeBps,,) = AggregatorLib.unpackV3(vault.v3Config());
        assertEq(pool, v3);
        assertEq(edgeBps, 4);
        (,, uint8 minVenues) = _referenceQuorum();
        assertEq(minVenues, 3, "quorum of three");
        assertEq(venues.length, info.makers.length);
        assertEq(IDecimals(info.base).decimals(), _baseDecimals(), "the base token's decimals");
        assertEq(IDecimals(info.quote).decimals(), 6, "the quote token is a 6-decimal stablecoin");
        console2.log(_pairId(), "decimals of currency0 and currency1");
        console2.log(IDecimals(t0).decimals(), IDecimals(t1).decimals());
        console2.log("v3 fee tier", IV3Pool(v3).fee());
        console2.log("makers in the reference", venues.length);
    }

    function _referenceQuorum() internal view returns (uint16 tolerance, uint32 venueGas, uint8 minVenues) {
        (tolerance, minVenues, venueGas) = PropAmmReference(address(blockRef.priceReference())).config();
    }

    //-----------------//
    // Stale makers    //
    //-----------------//

    /// @dev The makers' quotes are of the parent block. The swap through the PoolManager pays what
    /// Uniswap v3 pays for the same whole input at the same state, and the vault's position, pool and
    /// balances do not change; both directions, at about $1,000 and $10,000.
    function test_stale_swapPaysWhatUniswapV3PaysAndTheVaultDoesNotMove() public {
        uint256[2] memory sizes = [uint256(1_000), 10_000];
        for (uint256 s; s < 2; ++s) {
            for (uint256 d; d < 2; ++d) {
                bool zeroForOne = d == 0;
                uint256 x = _amount(zeroForOne, sizes[s]);
                _stale();
                uint256 direct = _v3Direct(zeroForOne, x);

                _stale();
                bytes32 before_ = _poolFingerprint();
                uint256 venuesBefore = _venueBalances();
                Result memory r = _swapPM(zeroForOne, x);

                assertTrue(r.ok, "the swap succeeds");
                assertTrue(r.filled && !r.fresh, "filled by Uniswap v3");
                assertEq(r.quote, direct, "the quote is what a v3 swap pays");
                assertEq(r.out, direct, "the output is what a v3 swap pays");
                assertEq(_poolFingerprint(), before_, "the vault's position and balances did not move");
                assertEq(_venueBalances(), venuesBefore, "the dust sales were undone");
                (bool stored,) = blockRef.stored();
                assertFalse(stored, "no reading was stored by the undone call");
                console2.log(_name(zeroForOne, sizes[s]));
                console2.log("  stale: v3 pays and the swap pays", direct, r.out);
            }
        }
    }

    /// @dev The V4 Quoter simulates the swap and, on stale makers, returns what Uniswap v3 pays instead of
    /// reverting.
    function test_stale_quoterReturnsWhatUniswapV3Pays() public {
        uint256[2] memory sizes = [uint256(1_000), 10_000];
        for (uint256 s; s < 2; ++s) {
            for (uint256 d; d < 2; ++d) {
                bool zeroForOne = d == 0;
                uint256 x = _amount(zeroForOne, sizes[s]);
                _stale();
                uint256 direct = _v3Direct(zeroForOne, x);

                _stale();
                (uint256 quoted, uint256 gasEstimate) =
                    QUOTER.quoteExactInputSingle(IV4QuoterMulti.QuoteExactSingleParams(key, zeroForOne, uint128(x), ""));
                assertEq(quoted, direct, "the Quoter returns the v3 output");
                console2.log(_name(zeroForOne, sizes[s]));
                console2.log("  Quoter output and gas estimate", quoted, gasEstimate);
            }
        }
    }

    //-----------------//
    // Fresh makers    //
    //-----------------//

    /// @dev Titan's overrides make the makers fresh. Where they beat Uniswap v3 at this block the fresh
    /// path fills and the swapper receives more than v3 pays; where they do not, the fresh path's call
    /// is undone, no dust sale, reading or position change stays, and Uniswap v3 fills the whole input.
    /// Which of the two happens at each direction and size is what the fork test measured (`_expectFresh`).
    function test_fresh_theFreshPathFillsWhereTheMakersBeatUniswapV3AndUniswapV3FillsWhereTheyDoNot() public {
        uint256[2] memory sizes = [uint256(1_000), 10_000];
        uint256 mismatches;
        for (uint256 s; s < 2; ++s) {
            for (uint256 d; d < 2; ++d) {
                bool zeroForOne = d == 0;
                uint256 x = _amount(zeroForOne, sizes[s]);
                _fresh();
                uint256 direct = _v3Direct(zeroForOne, x);

                _fresh();
                bytes32 fingerprint = _poolFingerprint();
                uint256 venuesBefore = _venueBalances();
                Result memory r = _swapPM(zeroForOne, x);
                assertTrue(r.ok && r.filled, "filled");
                assertEq(r.quote, direct, "the quote is what a v3 swap pays");
                assertGe(r.out, direct, "never less than Uniswap v3 pays");
                console2.log(_name(zeroForOne, sizes[s]));
                console2.log(r.fresh ? "  fresh path filled; out, v3 out" : "  v3 filled; out, v3 out", r.out, direct);
                console2.logInt(_bps(r.out, direct));
                if (r.fresh != _expectFresh(zeroForOne, sizes[s])) ++mismatches;
                (bool stored, BlockReference.BlockReading memory reading) = blockRef.stored();
                if (r.fresh) {
                    assertGt(r.out, direct, "more than Uniswap v3 pays");
                    assertGe(r.makerTransfers, venues.length, "dust sales and the maker leg");
                    assertTrue(stored && reading.woken, "the reading was kept");
                } else {
                    assertEq(r.out, direct, "Uniswap v3's output");
                    assertEq(_venueBalances(), venuesBefore, "the dust sales were undone");
                    assertEq(_poolFingerprint(), fingerprint, "the vault did not move");
                    assertFalse(stored, "the reading formed in the undone call is gone");
                }
            }
        }
        assertEq(mismatches, 0, "which path filled, as measured");
    }

    /// @dev The makers are worse than Uniswap v3: its price is moved in the swap's favour by a large trade
    /// before the swap. The fresh path reverts in its own call, the dust sales and the stored reading go with
    /// it, and v3 fills the whole input.
    function test_fresh_makersWorseThanUniswapV3_theFrameIsUndoneAndUniswapV3Fills() public {
        for (uint256 d; d < 2; ++d) {
            bool zeroForOne = d == 0;
            uint256 x = _amount(zeroForOne, 1_000);
            _fresh();
            // Somebody trades on v3 the other way, with more than the pool's depth near the price: v3
            // then pays more for this swap's input than the makers do.
            bool moveDown = !zeroForOne;
            uint256 big = _amount(moveDown, 3_000_000);
            _v3Direct(moveDown, big);
            uint256 worse = vm.snapshotState();
            uint256 direct = _v3Direct(zeroForOne, x);
            vm.revertToState(worse);

            bytes32 fingerprint = _poolFingerprint();
            uint256 venuesBefore = _venueBalances();
            Result memory r = _swapPM(zeroForOne, x);
            assertTrue(r.ok && r.filled, "filled");
            assertFalse(r.fresh, "by Uniswap v3");
            assertEq(r.out, direct);
            assertEq(_venueBalances(), venuesBefore, "the dust sales were undone");
            assertEq(_poolFingerprint(), fingerprint, "the vault did not move");
            (bool stored,) = blockRef.stored();
            assertFalse(stored, "the reading formed in the undone call is gone");
        }
    }

    //-------------------//
    // The gas per path  //
    //-------------------//

    /// @dev Gas of a $10,000 swap that sells currency1 and of one that sells currency0, by path: the gate
    /// shut (v3 only), the fresh path tried on stale makers and then v3, and the fresh path's fill.
    function test_gas_perPath() public {
        for (uint256 d; d < 2; ++d) {
            bool zeroForOne = d == 0;
            uint256 x = _amount(zeroForOne, 10_000);
            _freshAt(50 * GWEI);
            Result memory skipped = _swapPM(zeroForOne, x);
            _stale();
            Result memory failed = _swapPM(zeroForOne, x);
            _fresh();
            Result memory filled = _swapPM(zeroForOne, x);
            console2.log(_name(zeroForOne, 10_000));
            console2.log("  gas, gate shut (v3 only)", skipped.gasUsed);
            console2.log("  gas, fresh tried on stale makers, then v3", failed.gasUsed);
            console2.log(filled.fresh ? "  gas, fresh filled" : "  gas, fresh tried, v3 filled", filled.gasUsed);
            assertTrue(skipped.ok && failed.ok && filled.ok);
            assertEq(skipped.makerTransfers, 0, "no maker was called with the gate shut");
        }
    }

    //-----------------//
    // The gas gate    //
    //-----------------//

    /// @dev The gate is `value in wei * edgeBps / 10_000 >= premiumGas * gasprice`. At 1 gwei and the
    /// default edge and premium that is 3.25 ETH: a swap just under it goes straight to v3, one just over
    /// tries the makers, whichever token it sells. The value in wei is the swap's WETH when the pair has
    /// one and otherwise the other token's amount at the ETH pool's price.
    function test_gate_theThresholdIsInEthWhateverThePair() public {
        (, uint256 edgeBps, uint256 premiumGas,) = AggregatorLib.unpackV3(vault.v3Config());
        uint256 thresholdWei = premiumGas * GWEI * 10_000 / edgeBps;
        console2.log(_pairId(), "threshold in wei at 1 gwei", thresholdWei);
        uint256 thresholdUsd = _weiToUsd(thresholdWei);
        console2.log("  worth about $", thresholdUsd);

        for (uint256 d; d < 2; ++d) {
            bool zeroForOne = d == 0;
            _freshAt(GWEI);
            Result memory below = _swapPM(zeroForOne, _amount(zeroForOne, thresholdUsd * 96 / 100));
            assertTrue(below.ok && !below.fresh, "below: straight to v3");
            assertEq(below.makerTransfers, 0, "below: no maker was called");
            _freshAt(GWEI);
            Result memory above = _swapPM(zeroForOne, _amount(zeroForOne, thresholdUsd * 115 / 100));
            assertTrue(above.ok, "above: the swap succeeds");
            assertGt(above.makerTransfers, 0, "above: the makers were tried");
        }
    }

    /// @dev `weiAmount` in dollars, at the price of the pool the vault's gate uses: the ETH pool, or the
    /// pair's own v3 pool when the base is WETH.
    function _weiToUsd(uint256 weiAmount) internal view returns (uint256) {
        address pool = info.ethPool == address(0) ? info.v3Pool : info.ethPool;
        (uint160 sqrtPrice,,,,,,) = IV3Pool(pool).slot0();
        address weth = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
        // The dollars side is the pool's stablecoin (6 decimals).
        if (IV3Pool(pool).token0() == weth) {
            // price = stable per WETH raw
            return FullMath.mulDiv(FullMath.mulDiv(weiAmount, sqrtPrice, Q96), sqrtPrice, Q96) / 1e6;
        }
        return FullMath.mulDiv(FullMath.mulDiv(weiAmount, Q96, sqrtPrice), Q96, sqrtPrice) / 1e6;
    }

    //-----------------//
    // The gas reserve //
    //-----------------//

    /// @dev With the gate saying try, a gas limit that leaves less than the reserve at that point
    /// reverts `GasReserveNotMet`. The gas limit `eth_estimateGas` finds on stale makers, which is
    /// the lowest at which the swap succeeds, also lets the fresh path fill when the makers are fresh.
    function test_gasReserve_belowItTheSwapReverts_theEstimateOnStaleMakersSufficesWhenTheyAreFresh() public {
        for (uint256 d; d < 2; ++d) {
            bool zeroForOne = d == 0;
            uint256 x = _amount(zeroForOne, 10_000);
            _stale();
            uint256 stale = vm.snapshotState();
            uint256 estimate = _minGas(stale, zeroForOne, x, false, 1_000_000, 10_000_000);
            console2.log(
                zeroForOne ? "estimateGas on stale, currency0 in" : "estimateGas on stale, currency1 in", estimate
            );

            // Just under it, the reserve is what fails.
            vm.revertToState(stale);
            Result memory low = _swapPM(zeroForOne, x, estimate - 20_000, _params(zeroForOne, x));
            assertFalse(low.ok);
            assertTrue(_contains(low.revertData, AggregatorLib.GasReserveNotMet.selector), "GasReserveNotMet");

            // At it, the swap succeeds on stale makers, through Uniswap v3...
            vm.revertToState(stale);
            Result memory atStale = _swapPM(zeroForOne, x, estimate, _params(zeroForOne, x));
            assertTrue(atStale.ok && !atStale.fresh);

            // ...and the same limit lets the fresh path fill on the block whose makers are fresh.
            _fresh();
            Result memory atFresh = _swapPM(zeroForOne, x, estimate, _params(zeroForOne, x));
            assertTrue(atFresh.ok, "succeeds");
            assertEq(
                atFresh.fresh, _expectFresh(zeroForOne, 10_000), "and the fresh path fills where the makers beat v3"
            );
        }
    }

    /// @dev The same with the Universal Router, which is what a wallet's estimate is of.
    function test_gasReserve_theUniversalRoutersEstimateOnStaleMakersSufficesWhenTheyAreFresh() public {
        uint256 x = _amount(true, 10_000);
        _stale();
        uint256 stale = vm.snapshotState();
        uint256 lo = 500_000;
        uint256 hi = 10_000_000;
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            vm.revertToState(stale);
            if (_swapUR(true, x, mid).ok) hi = mid;
            else lo = mid;
        }
        console2.log("Universal Router, estimateGas on stale makers", hi);
        _fresh();
        Result memory r = _swapUR(true, x, hi);
        assertTrue(r.ok, "succeeds");
        assertEq(r.fresh, _expectFresh(true, 10_000), "and the fresh path fills where the makers beat v3");
        console2.log("Universal Router, fresh fill, gas used", r.gasUsed);
    }
}

/// @notice WETH/USDT, the pair of two tokens where WETH is the base: the gate reads the WETH side of the
/// swap, as for USDC/WETH.
contract AggregatorMultiPairWethUsdtForkTest is MultiPairBase {
    function _pairId() internal pure override returns (string memory) {
        return "WETH_USDT";
    }

    function _baseDecimals() internal pure override returns (uint8) {
        return 18;
    }

    /// @dev Selling WETH the makers pay about 30 bps more than Uniswap v3's 0.05% pool at both sizes. Selling
    /// USDT they pay less, so v3 fills it.
    function _expectFresh(bool zeroForOne, uint256) internal pure override returns (bool) {
        return zeroForOne;
    }
}

/// @notice USDC/WBTC: neither token is WETH, so the gate converts USDC to wei at the USDC/WETH 0.05%
/// pool's price. currency0 is WBTC.
contract AggregatorMultiPairUsdcWbtcForkTest is MultiPairBase {
    function _pairId() internal pure override returns (string memory) {
        return "USDC_WBTC";
    }

    function _baseDecimals() internal pure override returns (uint8) {
        return 8;
    }

    function _expectFresh(bool, uint256) internal pure override returns (bool) {
        return true;
    }
}

/// @notice USDC/cbBTC: the same gate; currency0 is USDC and the makers are the three that answer cbBTC.
contract AggregatorMultiPairUsdcCbbtcForkTest is MultiPairBase {
    function _pairId() internal pure override returns (string memory) {
        return "USDC_CBBTC";
    }

    function _baseDecimals() internal pure override returns (uint8) {
        return 8;
    }

    function _expectFresh(bool, uint256) internal pure override returns (bool) {
        return true;
    }
}
